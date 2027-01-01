// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';
import 'dart:typed_data';

import 'package:wavecrux/services/remote_backend/protocol/compression.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';

/// Raw deflate (RFC 1951, no zlib or gzip wrapper) through dart:io, which
/// the server and the desktop client both have.
class RawDeflate implements BodyCompression {
  const RawDeflate();

  static final ZLibCodec _codec = ZLibCodec(raw: true);

  @override
  String get name => 'deflate';

  @override
  Uint8List compress(Uint8List body) =>
      Uint8List.fromList(_codec.encoder.convert(body));

  @override
  Uint8List decompress(Uint8List body) {
    try {
      return Uint8List.fromList(_codec.decoder.convert(body));
    } on FormatException {
      throw const BackendProtocolException(
        'A compressed body that does not inflate',
      );
    }
  }
}
