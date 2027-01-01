// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:typed_data';

import 'package:wavecrux/services/remote_backend/protocol/compression.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';

/// One reply (or one part of a `range` reply): its header and its body,
/// decompressed.
class BackendReply {
  const BackendReply(this.header, this.body);

  final Map<String, Object?> header;
  final Uint8List body;

  /// Whether more parts follow (a `range` reply).
  bool get more => header['more'] == true;
}

/// What the server said in `hello`.
class BackendHello {
  const BackendHello({
    required this.product,
    required this.minor,
    required this.caps,
    required this.budget,
  });

  final String product;
  final int minor;
  final Set<String> caps;
  final int budget;
}

/// The client end of the protocol: ids, pipelining, parts, cancellation,
/// and the `hello` handshake. Every pending request fails with
/// [BackendDisconnectedException] when the transport ends.
class BackendClient {
  BackendClient(this.transport, {this.compression = const []}) {
    _sub = transport.frames.listen(
      _onPayload,
      onError: _fail,
      onDone: () => _fail(BackendDisconnectedException(transport.endDetail)),
    );
  }

  final BackendTransport transport;

  /// The codecs this end can decompress, best first.
  final List<BodyCompression> compression;

  late final StreamSubscription<Uint8List> _sub;
  int _nextId = 1;
  final Map<int, _Pending> _pending = {};
  Object? _ended;
  BackendHello? _hello;
  int _bytesReceived = 0;
  int _bytesSent = 0;

  /// Frame bytes received so far.
  int get bytesReceived => _bytesReceived;

  /// Frame bytes sent so far.
  int get bytesSent => _bytesSent;

  /// The server's `hello`, once [connect] has completed.
  BackendHello? get hello => _hello;

  /// Whether the connection has ended.
  bool get isClosed => _ended != null;

  /// Sends `hello` and checks the reply: the server's protocol major, its
  /// capabilities, the compression it chose.
  Future<BackendHello> connect({String product = 'wavecrux'}) async {
    final reply = await request(BackendOp.hello, {
      'protocol': kBackendProtocolMajor,
      'minor': kBackendProtocolMinor,
      'product': product,
      'caps': BackendOp.all,
      'z': compressionNames(compression),
    });
    final h = reply.header;
    if (h['protocol'] != kBackendProtocolMajor) {
      throw BackendVersionException(serverMajor: (h['protocol'] as int?) ?? 0);
    }
    return _hello = BackendHello(
      product: h['product'] as String? ?? '',
      minor: h['minor'] as int? ?? 0,
      caps: {...?(h['caps'] as List?)?.whereType<String>()},
      budget: h['budget'] as int? ?? 0,
    );
  }

  /// Whether the server listed [op] (every op before [connect]).
  bool supports(String op) => _hello?.caps.contains(op) ?? true;

  /// Sends [op] and returns its single reply; throws
  /// [BackendRequestException] for an error reply.
  Future<BackendReply> request(String op, Map<String, Object?> fields) async {
    final parts = await requestParts(op, fields).toList();
    return parts.last;
  }

  /// Sends [op] and streams its reply parts until the last (`more` false).
  /// Cancelling the subscription sends `cancel`.
  Stream<BackendReply> requestParts(String op, Map<String, Object?> fields) {
    final ended = _ended;
    if (ended != null) return Stream.error(ended);
    if (!supports(op)) {
      return Stream.error(
        BackendRequestException(
          BackendErrorCode.unsupported,
          'The server does not serve `$op`',
        ),
      );
    }
    final id = _nextId++;
    late final StreamController<BackendReply> controller;
    controller = StreamController<BackendReply>(
      onCancel: () {
        if (_pending.remove(id) != null && _ended == null) {
          _sendRaw({'id': _nextId++, 'op': BackendOp.cancel, 'target': id});
        }
      },
    );
    _pending[id] = _Pending(controller);
    _sendRaw({...fields, 'id': id, 'op': op});
    return controller.stream;
  }

  void _sendRaw(Map<String, Object?> header) {
    try {
      final payload = BackendFrame(header).encodePayload();
      transport.send(payload);
      _bytesSent += payload.length + 4;
    } on Object catch (e) {
      _fail(e);
    }
  }

  void _onPayload(Uint8List payload) {
    _bytesReceived += payload.length + 4;
    final BackendFrame frame;
    try {
      frame = BackendFrame.decode(payload);
    } on BackendProtocolException catch (e) {
      _fail(e);
      unawaited(transport.close());
      return;
    }
    final h = frame.header;
    final id = h['id'];
    final pending = _pending[id];
    if (pending == null) return; // a reply to a cancelled request
    if (h['ok'] != true) {
      final err = h['error'];
      final e = err is Map ? err : const <String, Object?>{};
      _pending.remove(id);
      pending.controller.addError(
        BackendRequestException(
          BackendErrorCode.fromWire(e['code'] as String?),
          e['message'] as String? ?? 'The server failed the request',
          changes: e['changes'] as int?,
        ),
      );
      unawaited(pending.controller.close());
      return;
    }
    var body = frame.body;
    final z = h['z'];
    if (z is String && body.isNotEmpty) {
      final codec = compression.where((c) => c.name == z).firstOrNull;
      if (codec == null) {
        _fail(BackendProtocolException('A body compressed with `$z`'));
        return;
      }
      body = codec.decompress(body);
    }
    final reply = BackendReply(h, body);
    pending.controller.add(reply);
    if (!reply.more) {
      _pending.remove(id);
      unawaited(pending.controller.close());
    }
  }

  void _fail(Object error) {
    _ended ??= error;
    final pending = _pending.values.toList();
    _pending.clear();
    for (final p in pending) {
      p.controller.addError(error);
      unawaited(p.controller.close());
    }
  }

  /// Ends the connection; pending requests fail.
  Future<void> close() async {
    _fail(const BackendDisconnectedException('closed by the client'));
    await _sub.cancel();
    await transport.close();
  }
}

class _Pending {
  _Pending(this.controller);

  final StreamController<BackendReply> controller;
}
