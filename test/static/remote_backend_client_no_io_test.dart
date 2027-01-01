// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Dump bytes never reach the client's disk: the remote backend's client code
// (the data source, the caches, the protocol it decodes) imports no file API,
// so nothing it receives can be written out. The webview build compiles the
// same files, which is a second reason they stay free of dart:io.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('remote backend client and protocol code import no file API', () {
    final dirs = [
      'lib/services/remote_backend/client',
      'lib/services/remote_backend/protocol',
    ];
    final offenders = <String>[];
    for (final d in dirs) {
      for (final f in Directory(
        d,
      ).listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        // The io codec is the one protocol file that needs dart:io (zlib);
        // it reads and writes memory only.
        if (f.path.endsWith('compression_io.dart')) continue;
        final text = f.readAsStringSync();
        for (final banned in [
          RegExp("import 'dart:io'"),
          RegExp('package:path_provider'),
          RegExp(r'\bFile\('),
          RegExp(r'\bRandomAccessFile\b'),
          RegExp(r'\bDirectory\('),
        ]) {
          if (banned.hasMatch(text)) {
            offenders.add('${f.path}: ${banned.pattern}');
          }
        }
      }
    }
    expect(offenders, isEmpty);
  });
}
