// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:typed_data';

/// Bodies above this size are compressed when both ends agreed on a codec.
const int kCompressAboveBytes = 1024;

/// A body codec the two ends can agree on in `hello` (`z`).
abstract interface class BodyCompression {
  /// The codec's name on the wire (`deflate`).
  String get name;

  Uint8List compress(Uint8List body);

  Uint8List decompress(Uint8List body);
}

/// The codec names this end can use, best first: [available] then `none`.
List<String> compressionNames(List<BodyCompression> available) => [
  for (final c in available) c.name,
  'none',
];
