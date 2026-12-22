// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:wavecrux/app.dart';

/// `wavecrux --help` on a desktop build must end the process.
///
/// A Flutter desktop runner creates its window at launch and keeps its event
/// loop alive after Dart's `main` returns. bootstrap's `--help` branch printed
/// the usage and returned, so the executable then sat there with an empty
/// window. runWaveCrux exits after a headless invocation; the exit is
/// injected here.
void main() {
  test('--help ends the process with exit code 0', () async {
    for (final flag in ['--help', '-h']) {
      int? exitedWith;
      await runWaveCrux(
        args: [flag],
        exitProcess: (code) async => exitedWith = code,
      );
      expect(exitedWith, 0, reason: flag);
    }
  });

  test('bootstrap reports --help as headless, before any GUI starts', () async {
    expect(await bootstrap(args: const ['--help']), isTrue);
  });

  group('--version', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      PackageInfo.setMockInitialValues(
        appName: 'WaveCrux',
        packageName: 'wavecrux',
        version: '9.8.7-rc.6',
        buildNumber: '54',
        buildSignature: '',
      );
    });

    test('prints the running build\'s version and ends the process', () async {
      final out = _CapturedStdout();
      int? exitedWith;
      await IOOverrides.runZoned(
        () => runWaveCrux(
          args: const ['--version'],
          exitProcess: (code) async => exitedWith = code,
        ),
        stdout: () => out,
      );
      expect(out.text, 'wavecrux 9.8.7-rc.6\n');
      expect(exitedWith, 0);
    });

    test('bootstrap reports --version as headless', () async {
      final out = _CapturedStdout();
      final headless = await IOOverrides.runZoned(
        () => bootstrap(args: const ['--version']),
        stdout: () => out,
      );
      expect(headless, isTrue);
    });
  });

  test('the open-core entry point goes through runWaveCrux', () {
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('runWaveCrux(args: args)'));
  });
}

/// Collects what [bootstrap] writes to stdout under [IOOverrides].
class _CapturedStdout implements Stdout {
  final StringBuffer _buffer = StringBuffer();

  String get text => _buffer.toString();

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
