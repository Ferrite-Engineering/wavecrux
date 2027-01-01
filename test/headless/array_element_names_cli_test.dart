// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Array elements keep the name the dump gives them, through the command
// line's `search` and `values` (wavecrux#132, wavecrux#139).
//
// Every expected name and value is read from the dump text or from GTKWave's
// display of it, never from WaveCrux's output; see
// test/fixtures/array_elements/PROVENANCE.md:
// - esc.vcd is the issue's file verbatim: `$var reg 8 ! \mem[0] $end` in
//   `top`, `b00000000 !` at #0.
// - array_scope.vcd is the shape the issue reports from Verilator: scope
//   `cam_dphy_dat` holding `cam_dphy_dat[0]` and `cam_dphy_dat[1]`.
// - verilator_unpacked_array.{vcd,fst} are Verilator 5.052's own dumps of
//   top.sv (the VCD names elements `cam_dphy_dat[0] [1:0]` in `top`; the FST
//   puts them under an array scope, as fst2vcd prints).

@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/headless/wavecrux_cli.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

import '../helpers/wellen_ffi_library_gate.dart';

Future<(int, Map<String, Object?>)> _json(List<String> argv) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await WaveCruxCli(
    telemetry: () => null,
  ).run([...argv, '--json'], out: out, err: err);
  return (code, jsonDecode(out.toString()) as Map<String, Object?>);
}

Map<String, Object?> _body(Map<String, Object?> doc) =>
    doc['body']! as Map<String, Object?>;

List<String> _searchPaths(Map<String, Object?> doc) => [
  for (final s in _body(doc)['signals']! as List<Object?>)
    (s! as Map<String, Object?>)['path']! as String,
];

Future<List<String>> _allPaths(String file) async {
  final (code, doc) = await _json(['search', file, '*', '--glob']);
  expect(code, 0, reason: '$doc');
  return _searchPaths(doc);
}

Future<String?> _valueAt(String file, String signal, int at) async {
  final (code, doc) = await _json([
    'values',
    file,
    '--signal',
    signal,
    '--at',
    '$at',
  ]);
  expect(code, 0, reason: '$doc');
  final signals = _body(doc)['signals']! as List<Object?>;
  final only = signals.single! as Map<String, Object?>;
  expect(only['path'], signal);
  return (only['values']! as List<Object?>).single as String?;
}

String _fixture(String name) =>
    p.absolute('test', 'fixtures', 'array_elements', name);

void main() {
  if (!requireWellenFfiLibrary('array element names')) return;

  group(r'wavecrux#132: Icarus escaped words such as \mem[0]', () {
    final esc = _fixture('esc.vcd');

    test('a substring search for mem finds both signals', () async {
      final (code, doc) = await _json(['search', esc, 'mem']);
      expect(code, 0);
      expect(_body(doc)['mode'], 'substring');
      expect(_body(doc)['matchCount'], 2);
      expect(
        _searchPaths(doc),
        unorderedEquals([r'top.\mem[0]', 'top.memory']),
      );
    });

    test('a glob search for *mem* finds both signals', () async {
      final (code, doc) = await _json(['search', esc, '*mem*', '--glob']);
      expect(code, 0);
      expect(
        _searchPaths(doc),
        unorderedEquals([r'top.\mem[0]', 'top.memory']),
      );
    });

    test('a search for mem[0] finds the word', () async {
      final (code, doc) = await _json(['search', esc, 'mem[0]']);
      expect(code, 0);
      expect(_searchPaths(doc), [r'top.\mem[0]']);
    });

    test('values accepts the name the file uses', () async {
      expect(await _valueAt(esc, r'top.\mem[0]', 0), '00000000');
    });

    test('every signal is listed under the name the file uses', () async {
      expect(await _allPaths(esc), [
        'top.memory',
        'top.clk',
        r'top.\mem[0]',
      ]);
    });
  });

  group('wavecrux#139: Verilator unpacked arrays', () {
    test('an element under its scope is named in full', () async {
      final file = _fixture('array_scope.vcd');
      expect(await _allPaths(file), [
        'top.clk',
        'top.cam_dphy_dat.cam_dphy_dat[0]',
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      ]);
      // `b10 !` at #10.
      expect(
        await _valueAt(file, 'top.cam_dphy_dat.cam_dphy_dat[0]', 10),
        '10',
      );
    });

    test(
      "Verilator's VCD: elements named as declared, in their module",
      () async {
        final file = _fixture('verilator_unpacked_array.vcd');
        expect(await _allPaths(file), [
          'TOP.clk',
          'TOP.top.clk',
          'TOP.top.cam_dphy_dat[0]',
          'TOP.top.cam_dphy_dat[1]',
          'TOP.top.m[0][0]',
          'TOP.top.m[0][1]',
          'TOP.top.m[0][2]',
          'TOP.top.m[1][0]',
          'TOP.top.m[1][1]',
          'TOP.top.m[1][2]',
        ]);
        // `b00010010 '` (m[1][2]) at #0; `b10 )` (cam_dphy_dat[0]) at #5.
        expect(await _valueAt(file, 'TOP.top.m[1][2]', 0), '00010010');
        expect(await _valueAt(file, 'TOP.top.cam_dphy_dat[0]', 5), '10');
      },
    );

    test(
      "Verilator's FST: elements named in full under the array scope",
      () async {
        final file = _fixture('verilator_unpacked_array.fst');
        final paths = await _allPaths(file);
        expect(
          paths,
          containsAll(<String>[
            'TOP.top.cam_dphy_dat.cam_dphy_dat[0]',
            'TOP.top.cam_dphy_dat.cam_dphy_dat[1]',
            'TOP.top.m.[0].m[0][1]',
            'TOP.top.m.[0].m[0][2]',
            'TOP.top.m.[1].m[1][0]',
            'TOP.top.m.[1].m[1][2]',
          ]),
        );
        // `b10 "` (cam_dphy_dat[0]) at #5; `b00010010 )` (m[1][2]) at #0.
        expect(
          await _valueAt(file, 'TOP.top.cam_dphy_dat.cam_dphy_dat[0]', 5),
          '10',
        );
        expect(await _valueAt(file, 'TOP.top.m.[1].m[1][2]', 0), '00010010');
        // wellen 0.25.7 loses the name of m[0][0] and m[1][1] (an element whose
        // last index equals its parent scope's; upstream ekiwi/wellen#153). It
        // must not be given a plausible wrong one.
        expect(
          paths.where((s) => s.endsWith('.m[0]') || s.endsWith('.m[1]')),
          isEmpty,
        );
      },
    );
  });

  group('wavecrux#139: an SV_ARRAY scope is an array', () {
    // fst2vcd prints `$scope sv_array` for the fixture's array scopes
    // (PROVENANCE.md); `type.name` is what wavecrux.getHierarchy sends.
    test("Verilator's FST: the array scopes read as arrays", () async {
      final provider = WellenProvider();
      addTearDown(provider.close);
      await provider.openFile(_fixture('verilator_unpacked_array.fst'));
      final types = <String, String>{};
      void visit(Scope scope) {
        types[scope.path] = scope.type.name;
        scope.childScopes.forEach(visit);
      }

      provider.rootScopes.forEach(visit);
      expect(types['TOP.top'], 'module');
      expect(types['TOP.top.cam_dphy_dat'], 'svArray');
      expect(types['TOP.top.m'], 'svArray');
    });
  });

  group('GHW is never rewritten', () {
    test('a VHDL array keeps its level (tool/ghw_fixtures)', () async {
      final provider = WellenProvider();
      addTearDown(provider.close);
      await provider.openFile(
        'test/fixtures/real_world/wavecrux_vhdl_types.ghw',
      );
      final paths = {
        for (final v in provider.findVariables(const SignalFilter()))
          v.fullPath,
      };
      for (final i in [0, 1, 2, 3]) {
        expect(paths, contains('wavecrux_vhdl_types_tb.mem.[$i]'));
        expect(paths, isNot(contains('wavecrux_vhdl_types_tb.mem[$i]')));
      }
    });
  });
}
