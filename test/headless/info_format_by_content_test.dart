// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// `wavecrux info` names the format from the file's contents, not its
// extension. Expected formats come from how each fixture was made: the FST
// was written by an FST writer, the VCD is ASCII text with VCD keywords, the
// GHW was written by GHDL.

@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/headless/wavecrux_cli.dart';

Future<(int, String)> _run(List<String> argv) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await WaveCruxCli(
    telemetry: () => null,
  ).run(argv, out: out, err: err);
  return (code, out.toString());
}

void main() {
  late Directory dir;

  setUpAll(
    () => dir = Directory.systemTemp.createTempSync('info_format_content'),
  );
  tearDownAll(() => dir.deleteSync(recursive: true));

  Future<void> expectFormat(
    String fixture,
    String asName,
    String format,
  ) async {
    final path = p.join(dir.path, asName);
    File(fixture).copySync(path);

    final (jsonCode, jsonOut) = await _run(<String>['info', path, '--json']);
    expect(jsonCode, 0);
    final doc = jsonDecode(jsonOut) as Map<String, Object?>;
    expect((doc['body']! as Map<String, Object?>)['format'], format);

    final (textCode, textOut) = await _run(<String>['info', path]);
    expect(textCode, 0);
    expect(textOut, contains('($format)'));
  }

  test('an FST named .vcd is reported as FST', () {
    return expectFormat(
      'test/fixtures/fst/scalar_basics.fst',
      'renamed_fst.vcd',
      'FST',
    );
  });

  test('a VCD named .fst is reported as VCD', () {
    return expectFormat(
      'test/fixtures/vcd/scalar_basics.vcd',
      'renamed_vcd.fst',
      'VCD',
    );
  });

  test('a GHW named .vcd is reported as GHW', () {
    return expectFormat(
      'test/fixtures/ghw/vhdl_types.ghw',
      'renamed_ghw.vcd',
      'GHW',
    );
  });
}
