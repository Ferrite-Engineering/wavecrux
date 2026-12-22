// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:test/test.dart';
import 'package:wavecrux_ctl/src/runner.dart';
import 'package:wavecrux_ctl/src/version.dart';

void main() {
  test(
    '--version prints the name and version, and connects to nothing',
    () async {
      final dir = await Directory.systemTemp.createTemp('wavecrux-ctl-version');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/out.txt');
      final sink = file.openWrite();
      var connected = false;
      final runner = WavecruxCtlRunner(
        output: sink,
        clientFactory: (h, p) {
          connected = true;
          throw StateError('--version must not connect');
        },
      );
      await runner.run(const <String>['--version']);
      await sink.close();
      expect(connected, isFalse);
      expect(file.readAsStringSync(), 'wavecrux-ctl $kWavecruxCtlVersion\n');
    },
  );

  test('--version is listed in the usage', () {
    expect(WavecruxCtlRunner().usage, contains('--version'));
  });

  test('kWavecruxCtlVersion is the pubspec version', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(
      r'^version:\s*([^\s+]+)',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(match, isNotNull);
    expect(kWavecruxCtlVersion, match!.group(1));
  });
}
