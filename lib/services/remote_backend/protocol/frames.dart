// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The remote backend's framing (spec/remote-backend/protocol.md §2): a fixed
// preamble from the server, then length-prefixed frames, each a small JSON
// header and a binary body. Pure Dart: the server, the desktop client and the
// webview's client share it.

import 'dart:convert';
import 'dart:typed_data';

/// The server's first 8 bytes on stdout: `WCXB`, NUL, the protocol major,
/// CR LF.
const List<int> kBackendPreamble = [
  0x57,
  0x43,
  0x58,
  0x42,
  0x00,
  kBackendProtocolMajor,
  0x0D,
  0x0A,
];

/// The protocol's major version: a different major cannot talk.
const int kBackendProtocolMajor = 1;

/// The protocol's minor version: fields and operations are additive within a
/// major. 1.1 adds `search` and `range`'s `magnitude`.
const int kBackendProtocolMinor = 1;

/// The largest frame either end sends or accepts, length prefix excluded.
const int kMaxFrameBytes = 16 * 1024 * 1024;

/// How much of a banner (text before the preamble) a client keeps to quote.
const int kMaxBannerBytes = 4096;

/// A violation of the framing: either end closes the connection on one.
class BackendProtocolException implements Exception {
  const BackendProtocolException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A frame this end was about to send is over the frame limit: the content
/// is too large for one frame, not a malformed request, so a server answers
/// it `too_large`, never `bad_request`.
class BackendFrameTooLargeException extends BackendProtocolException {
  BackendFrameTooLargeException({required this.bytes, required this.limit})
    : super('A frame of $bytes bytes is over the $limit-byte limit');

  /// The frame's size, length prefix excluded.
  final int bytes;

  /// The limit it passed.
  final int limit;
}

/// One frame: its header and its body (empty when it has none).
class BackendFrame {
  BackendFrame(this.header, [Uint8List? body]) : body = body ?? _empty;

  /// The frame held in [payload] (see [encodePayload]).
  factory BackendFrame.decode(Uint8List payload) {
    if (payload.length < 4) {
      throw const BackendProtocolException('A frame shorter than its header');
    }
    final h = ByteData.sublistView(payload).getUint32(0, Endian.little);
    if (4 + h > payload.length) {
      throw const BackendProtocolException('A frame header past its frame');
    }
    final Object? header;
    try {
      header = jsonDecode(
        utf8.decode(Uint8List.sublistView(payload, 4, 4 + h)),
      );
    } on FormatException {
      throw const BackendProtocolException('A frame header that is not JSON');
    }
    if (header is! Map<String, Object?>) {
      throw const BackendProtocolException(
        'A frame header that is not an object',
      );
    }
    return BackendFrame(header, Uint8List.sublistView(payload, 4 + h));
  }

  static final Uint8List _empty = Uint8List(0);

  final Map<String, Object?> header;
  final Uint8List body;

  /// The frame's payload: `u32` header length, the header's UTF-8 JSON, the
  /// body. The transport adds the outer `u32` length prefix. Throws
  /// [BackendFrameTooLargeException] past [limit] (a test lowers it).
  Uint8List encodePayload({int limit = kMaxFrameBytes}) {
    final headerBytes = utf8.encode(jsonEncode(header));
    final n = 4 + headerBytes.length + body.length;
    if (n > limit) {
      throw BackendFrameTooLargeException(bytes: n, limit: limit);
    }
    final out = Uint8List(n);
    ByteData.sublistView(out).setUint32(0, headerBytes.length, Endian.little);
    out
      ..setRange(4, 4 + headerBytes.length, headerBytes)
      ..setRange(4 + headerBytes.length, n, body);
    return out;
  }
}

/// Adds the `u32` little-endian length prefix to a frame payload.
Uint8List lengthPrefixed(Uint8List payload) {
  if (payload.length > kMaxFrameBytes) {
    throw BackendProtocolException(
      'A frame of ${payload.length} bytes is over the limit',
    );
  }
  final out = Uint8List(4 + payload.length);
  ByteData.sublistView(out).setUint32(0, payload.length, Endian.little);
  out.setRange(4, out.length, payload);
  return out;
}

/// Splits a byte stream into frame payloads at their length prefixes. Feed it
/// chunks as they arrive with [add]; it returns every payload completed.
/// Throws [BackendProtocolException] on a length over [kMaxFrameBytes].
class FrameSplitter {
  final BytesBuilder _pending = BytesBuilder(copy: false);
  Uint8List _buf = Uint8List(0);

  /// Bytes received that do not complete a frame yet.
  int get pendingBytes => _buf.length + _pending.length;

  List<Uint8List> add(List<int> chunk) {
    _pending.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
    if (_buf.isNotEmpty) {
      final rest = _pending.takeBytes();
      _pending
        ..add(_buf)
        ..add(rest);
    }
    _buf = _pending.takeBytes();
    final out = <Uint8List>[];
    var at = 0;
    while (_buf.length - at >= 4) {
      final n = ByteData.sublistView(_buf, at).getUint32(0, Endian.little);
      if (n > kMaxFrameBytes) {
        throw BackendProtocolException(
          'A frame of $n bytes is over the $kMaxFrameBytes-byte limit',
        );
      }
      if (_buf.length - at - 4 < n) break;
      out.add(
        Uint8List.fromList(Uint8List.sublistView(_buf, at + 4, at + 4 + n)),
      );
      at += 4 + n;
    }
    _buf = at == 0 ? _buf : Uint8List.fromList(Uint8List.sublistView(_buf, at));
    return out;
  }
}

/// Checks the start of a server's output for [kBackendPreamble]. Feed it
/// chunks with [add] until it returns non-null: the bytes after the preamble,
/// which belong to the first frames. Throws [BackendBannerException] when the
/// output starts with anything else, once it has [kMaxBannerBytes] of it or
/// the output ends ([end]).
class PreambleReader {
  final BytesBuilder _seen = BytesBuilder();

  /// The bytes after the preamble once it has arrived; null while waiting.
  Uint8List? add(List<int> chunk) {
    _seen.add(chunk);
    final bytes = _seen.toBytes();
    final n = bytes.length < kBackendPreamble.length
        ? bytes.length
        : kBackendPreamble.length;
    for (var i = 0; i < n; i++) {
      if (bytes[i] != kBackendPreamble[i]) {
        // A different protocol major gets its own message.
        if (i == 5 && _isPreambleExceptMajor(bytes)) {
          throw BackendVersionException(serverMajor: bytes[5]);
        }
        if (bytes.length >= kMaxBannerBytes || _looksComplete(bytes)) {
          throw BackendBannerException(_text(bytes));
        }
        return null;
      }
    }
    if (bytes.length < kBackendPreamble.length) return null;
    return Uint8List.sublistView(bytes, kBackendPreamble.length);
  }

  /// The output ended before the preamble: whatever arrived is a banner.
  Never end() {
    final bytes = _seen.toBytes();
    throw BackendBannerException(_text(bytes));
  }

  static bool _isPreambleExceptMajor(Uint8List b) =>
      b.length >= kBackendPreamble.length &&
      b[0] == 0x57 &&
      b[1] == 0x43 &&
      b[2] == 0x58 &&
      b[3] == 0x42 &&
      b[4] == 0x00 &&
      b[6] == 0x0D &&
      b[7] == 0x0A;

  // A banner followed by the preamble is quoted at once: the server started
  // after it and now waits for the client.
  static bool _looksComplete(Uint8List b) {
    outer:
    for (var i = 1; i + kBackendPreamble.length <= b.length; i++) {
      for (var j = 0; j < kBackendPreamble.length; j++) {
        if (b[i + j] != kBackendPreamble[j]) continue outer;
      }
      return true;
    }
    return false;
  }

  static String _text(Uint8List b) => utf8
      .decode(
        b.length > kMaxBannerBytes ? b.sublist(0, kMaxBannerBytes) : b,
        allowMalformed: true,
      )
      .trimRight();
}

/// The remote shell printed text before the server started (a login script's
/// `echo`, a message of the day): stdio protocols cannot share stdout with it.
class BackendBannerException implements Exception {
  const BackendBannerException(this.banner);

  /// What arrived instead of the preamble, at most [kMaxBannerBytes].
  final String banner;

  @override
  String toString() =>
      'The remote shell printed text before the server started: $banner';
}

/// Nothing arrived within [timeout] of starting the server: the host is
/// unreachable, or the launcher or the server hangs. Not a banner: no text
/// came before the preamble.
class BackendTimeoutException implements Exception {
  const BackendTimeoutException(this.timeout, this.stderr);

  /// How long the client waited for the preamble.
  final Duration timeout;

  /// The launcher's last stderr lines when the wait ended (ssh reports its
  /// own progress and failures there).
  final List<String> stderr;

  @override
  String toString() =>
      'No answer within ${timeout.inSeconds} s'
      '${stderr.isEmpty ? '' : ': ${stderr.last}'}';
}

/// The server speaks another protocol major.
class BackendVersionException implements Exception {
  const BackendVersionException({required this.serverMajor});

  final int serverMajor;

  @override
  String toString() =>
      'The server speaks protocol $serverMajor; this client speaks '
      '$kBackendProtocolMajor';
}
