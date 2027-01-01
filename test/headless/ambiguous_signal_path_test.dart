// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A `--signal` path that more than one variable holds is refused, never read.
//
// `test/fixtures/cxp_signal_values/bit_declared.vcd` declares `q [3]` and
// `q [1]` one bit at a time; the reader (wellen) takes the index off each
// name, so both are `tb.dut.q`. `r [3]` and `r [2]`, declared one after the
// other, are joined into one 2-bit `tb.dut.r`. Its PROVENANCE.md gives every
// value; nothing below is taken from the commands' own output.

@TestOn('vm')
library;

import 'dart:convert';

import 'package:crux_mcp/crux_mcp.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/headless/wave_file_cache.dart';
import 'package:wavecrux/headless/wavecrux_cli.dart';
import 'package:wavecrux/services/wave_session/wave_queries.dart';

import '../helpers/wellen_ffi_library_gate.dart';

final String _dir = p.absolute('test', 'fixtures', 'cxp_signal_values');
final String _file = p.join(_dir, 'bit_declared.vcd');

/// `wavecrux <args>`: stdout and the exit code.
Future<(String, int)> _cli(List<String> args) async {
  final (out, _, code) = await _cliWithErr(args);
  return (out, code);
}

/// `wavecrux <args>`: stdout, stderr and the exit code.
Future<(String, String, int)> _cliWithErr(List<String> args) async {
  final cli = WaveCruxCli(telemetry: () => null);
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await cli.run(args, out: out, err: err);
  await cli.commandContext.cache.closeAll();
  return (out.toString(), err.toString(), code);
}

/// The `wavecrux mcp` tool's `content[0]` text for [tool] with [arguments],
/// and the command line the server builds for them.
Future<(String, List<String>)> _tool(
  String tool,
  Map<String, Object?> arguments,
) async {
  final cli = WaveCruxCli(telemetry: () => null);
  final server = cli.server(root: _dir);
  final line = await server.handleLine(
    jsonEncode(<String, Object?>{
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': <String, Object?>{'name': tool, 'arguments': arguments},
    }),
  );
  await cli.commandContext.cache.closeAll();
  final result =
      (jsonDecode(line!) as Map<String, Object?>)['result']!
          as Map<String, Object?>;
  final text =
      ((result['content']! as List<Object?>).single!
              as Map<String, Object?>)['text']!
          as String;
  final checked = cli.commands
      .firstWhere((c) => c.name == tool)
      .tool
      .check(arguments, Confinement(_dir));
  if (checked is! McpArguments) throw StateError('refused: $arguments');
  return (text, <String>[tool, ...checked.argv, '--json']);
}

void main() {
  _distinctHoldersTests();
  if (!requireWellenFfiLibrary('ambiguous signal paths')) return;

  test('the index records the path two variables hold, and only that '
      'one', () async {
    final wave = await openWithWellen(_file);
    addTearDown(wave.close);
    final index = WaveSignalIndex(wave.source.rootScopes);
    expect(index.ambiguous.keys, <String>['tb.dut.q']);
    expect(index.ambiguous['tb.dut.q'], hasLength(2));
    expect(index.resolve('tb.dut.q'), isNull);
    expect(index.byPath.containsKey('tb.dut.q'), isFalse);
    expect(index.resolve('tb.dut.r')?.bitWidth, 2);
    expect(index.resolve('tb.dut.data')?.bitWidth, 8);
  });

  test('the refusal names each holder by its declared index and signal '
      'reference, and the reference reads that bit', () async {
    final wave = await openWithWellen(_file);
    addTearDown(wave.close);
    final index = WaveSignalIndex(wave.source.rootScopes);
    final q3 = index.ambiguous['tb.dut.q']!.firstWhere(
      (v) => v.indexRange?.msb == 3,
    );
    final (out, _) = await _cli(<String>[
      'values',
      _file,
      '--signal',
      'tb.dut.q',
      '--at',
      '0',
      '--json',
    ]);
    final d =
        ((jsonDecode(out) as Map<String, Object?>)['diagnostics']!
                    as List<Object?>)
                .single!
            as Map<String, Object?>;
    expect(d['message'], contains('`tb.dut.q[3]`'));
    expect(d['message'], contains('`tb.dut.q[1]`'));
    expect(d['message'], contains('`${q3.signalRef}`'));
    // q [3] is 1 at #0 (PROVENANCE.md).
    final (byRef, _) = await _cli(<String>[
      'values',
      _file,
      '--signal',
      q3.signalRef,
      '--at',
      '0',
      '--json',
    ]);
    final signal =
        (((jsonDecode(byRef) as Map<String, Object?>)['body']!
                        as Map<String, Object?>)['signals']!
                    as List<Object?>)
                .single!
            as Map<String, Object?>;
    expect(signal['values'], <Object?>['1']);
  });

  group('values', () {
    test('--json: input_error, signal.not_found naming the path '
        'ambiguous, and no value', () async {
      final (out, code) = await _cli(<String>[
        'values',
        _file,
        '--signal',
        'tb.dut.q',
        '--at',
        '0',
        '--json',
      ]);
      final doc = jsonDecode(out) as Map<String, Object?>;
      expect(doc['outcome'], 'input_error');
      expect(code, McpExitCodes.suite.exitCodeFor(McpOutcome.inputError));
      expect(doc['body'], isNull);
      final diagnostics = (doc['diagnostics']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(diagnostics, hasLength(1));
      expect(diagnostics.single['severity'], 'error');
      expect(diagnostics.single['code'], 'signal.not_found');
      expect(diagnostics.single['message'], contains('`tb.dut.q`'));
      expect(diagnostics.single['message'], contains('ambiguous'));
    });

    test('text: the same refusal, and no value', () async {
      final (out, err, code) = await _cliWithErr(<String>[
        'values',
        _file,
        '--signal',
        'tb.dut.q',
        '--at',
        '0',
      ]);
      expect(code, McpExitCodes.suite.exitCodeFor(McpOutcome.inputError));
      // No value is printed; the refusal names the path as ambiguous.
      expect(out, isEmpty);
      expect(err, contains('`tb.dut.q`'));
      expect(err, contains('ambiguous'));
    });

    test('beside a signal that reads, a warning, and the other signal is '
        'read', () async {
      // tb.dut.r is joined from r [3] and r [2]: 10 at #0 (PROVENANCE.md).
      final (out, _) = await _cli(<String>[
        'values',
        _file,
        '--signal',
        'tb.dut.q',
        '--signal',
        'tb.dut.r',
        '--at',
        '0',
        '--json',
      ]);
      final doc = jsonDecode(out) as Map<String, Object?>;
      expect(doc['outcome'], 'completed');
      final signals =
          ((doc['body']! as Map<String, Object?>)['signals']! as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(signals, hasLength(1));
      expect(signals.single['path'], 'tb.dut.r');
      expect(signals.single['values'], <Object?>['10']);
      final diagnostics = (doc['diagnostics']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(
        diagnostics.map((d) => (d['severity'], d['code'])),
        <Object?>[('warning', 'signal.not_found')],
      );
      expect(diagnostics.single['message'], contains('ambiguous'));
    });

    test('a clock path two variables hold is refused the same way', () async {
      final (out, _) = await _cli(<String>[
        'values',
        _file,
        '--signal',
        'tb.dut.r',
        '--clock',
        'tb.dut.q',
        '--from',
        '0',
        '--to',
        '10',
        '--json',
      ]);
      final doc = jsonDecode(out) as Map<String, Object?>;
      expect(doc['outcome'], 'input_error');
      final d =
          (doc['diagnostics']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(d['code'], 'signal.not_found');
      expect(d['message'], contains('ambiguous'));
    });

    test('the MCP tool writes the same bytes as the command line', () async {
      final (text, argv) = await _tool('values', <String, Object?>{
        'file': 'bit_declared.vcd',
        'signals': <String>['tb.dut.q'],
        'at': 0,
      });
      final (out, _) = await _cli(argv);
      expect(text, out);
      expect(text, contains('ambiguous'));
    });
  });

  group('transitions', () {
    test('refused the same way, and the MCP tool writes the same '
        'bytes', () async {
      final (text, argv) = await _tool('transitions', <String, Object?>{
        'file': 'bit_declared.vcd',
        'signals': <String>['tb.dut.q'],
        'from': 0,
        'to': 20,
      });
      final (out, _) = await _cli(argv);
      expect(text, out);
      final doc = jsonDecode(out) as Map<String, Object?>;
      expect(doc['outcome'], 'input_error');
      expect(doc['body'], isNull);
      final d =
          (doc['diagnostics']! as List<Object?>).single!
              as Map<String, Object?>;
      expect(d['code'], 'signal.not_found');
      expect(d['message'], contains('ambiguous'));
    });

    test('a joined vector still reads', () async {
      // r: 10 at #0, 01 at #10 (PROVENANCE.md).
      final (out, _) = await _cli(<String>[
        'transitions',
        _file,
        '--signal',
        'tb.dut.r',
        '--from',
        '0',
        '--to',
        '20',
        '--json',
      ]);
      final doc = jsonDecode(out) as Map<String, Object?>;
      expect(doc['outcome'], 'completed');
      final s =
          ((doc['body']! as Map<String, Object?>)['signals']! as List<Object?>)
                  .single!
              as Map<String, Object?>;
      expect(s['signal'], 'tb.dut.r');
      expect(
        (s['transitions']! as List<Object?>).cast<Map<String, Object?>>().map(
          (t) => (t['time'], t['value']),
        ),
        <Object?>[(0, '10'), (10, '01')],
      );
    });
  });

  // `reopened_scope.vcd` opens `tb` twice and declares `a` (code `!`) and
  // `v [3:0]` (code `"`) in both: one wire each, read, never ambiguous.
  // Values from its PROVENANCE.md: a is 1 at #0 and 0 at #10; v is 1010 at
  // #0 and 0110 at #10.
  group('reopened_scope.vcd: one wire declared twice under one path', () {
    final reopened = p.join(_dir, 'reopened_scope.vcd');

    test('the reader gives two variables with one signal reference, and '
        'the index names the wire', () async {
      final wave = await openWithWellen(reopened);
      addTearDown(wave.close);
      final index = WaveSignalIndex(wave.source.rootScopes);
      final a = <Variable>[
        for (final scope in wave.source.rootScopes)
          for (final v in scope.variables)
            if (v.fullPath == 'tb.a') v,
      ];
      // The premise: without the merge this path would have two holders.
      expect(a, hasLength(2));
      expect(a.map((v) => v.signalRef).toSet(), hasLength(1));
      expect(index.ambiguous, isEmpty);
      expect(index.resolve('tb.a')?.signalRef, a.first.signalRef);
      expect(index.resolve('tb.v')?.bitWidth, 4);
    });

    test('values reads each path, in --json and text', () async {
      for (final (at, a, v) in <(String, String, String)>[
        ('0', '1', '1010'),
        ('10', '0', '0110'),
      ]) {
        final (out, code) = await _cli(<String>[
          'values',
          reopened,
          '--signal',
          'tb.a',
          '--signal',
          'tb.v',
          '--at',
          at,
          '--json',
        ]);
        expect(code, 0, reason: out);
        final doc = jsonDecode(out) as Map<String, Object?>;
        expect(doc['outcome'], 'completed', reason: at);
        expect(doc['diagnostics'], isEmpty, reason: at);
        final signals =
            ((doc['body']! as Map<String, Object?>)['signals']!
                    as List<Object?>)
                .cast<Map<String, Object?>>();
        expect(
          signals.map(
            (s) => (s['path'], (s['values']! as List<Object?>).single),
          ),
          <Object?>[('tb.a', a), ('tb.v', v)],
          reason: at,
        );
      }
      final (out, err, code) = await _cliWithErr(<String>[
        'values',
        reopened,
        '--signal',
        'tb.a',
        '--at',
        '0',
      ]);
      expect(code, 0, reason: err);
      expect(err, isNot(contains('ambiguous')));
      expect(out, contains('tb.a'));
    });

    test('transitions reads the path, and the MCP tools write the same '
        'bytes', () async {
      final (text, argv) = await _tool('transitions', <String, Object?>{
        'file': 'reopened_scope.vcd',
        'signals': <String>['tb.a'],
        'from': 0,
        'to': 20,
      });
      final (out, _) = await _cli(argv);
      expect(text, out);
      final doc = jsonDecode(out) as Map<String, Object?>;
      expect(doc['outcome'], 'completed');
      final s =
          ((doc['body']! as Map<String, Object?>)['signals']! as List<Object?>)
                  .single!
              as Map<String, Object?>;
      expect(s['signal'], 'tb.a');
      expect(
        (s['transitions']! as List<Object?>).cast<Map<String, Object?>>().map(
          (t) => (t['time'], t['value']),
        ),
        <Object?>[(0, '1'), (10, '0')],
      );
      final (valuesText, valuesArgv) = await _tool('values', <String, Object?>{
        'file': 'reopened_scope.vcd',
        'signals': <String>['tb.a'],
        'at': 0,
      });
      final (valuesOut, _) = await _cli(valuesArgv);
      expect(valuesText, valuesOut);
      expect(valuesText, isNot(contains('ambiguous')));
    });
  });
}

/// A 1-bit wire `tb.q` with [signalRef], [range] and [width].
Variable _wire(String signalRef, {VarIndexRange? range, int width = 1}) =>
    Variable(
      name: 'q',
      varType: VarType.wire,
      direction: VarDirection.unknown,
      signalRef: signalRef,
      scopePath: 'tb',
      bitWidth: width,
      indexRange: range,
    );

void _distinctHoldersTests() {
  group('distinctHolders', () {
    test('repeats of one wire are one holder, the first kept', () {
      final first = _wire('s1', range: const VarIndexRange(3, 3));
      final repeat = _wire('s1', range: const VarIndexRange(3, 3));
      final other = _wire('s2', range: const VarIndexRange(1, 1));
      expect(
        distinctHolders(<Variable>[first, other, repeat]),
        orderedEquals(<Variable>[first, other]),
      );
      expect(
        identical(distinctHolders(<Variable>[first, repeat]).single, first),
        isTrue,
      );
    });

    test('one signal reference with another range or width stays two '
        'holders', () {
      expect(
        distinctHolders(<Variable>[
          _wire('s1', range: const VarIndexRange(3, 3)),
          _wire('s1', range: const VarIndexRange(1, 1)),
        ]),
        hasLength(2),
      );
      expect(
        distinctHolders(<Variable>[_wire('s1'), _wire('s1', width: 2)]),
        hasLength(2),
      );
      expect(
        distinctHolders(<Variable>[
          _wire('s1'),
          _wire('s1', range: const VarIndexRange(0, 0)),
        ]),
        hasLength(2),
      );
    });
  });
}
