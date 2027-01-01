// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// `wavecrux unknowns`: every signal still x or z at a time, on a design whose
// flop has no reset and feeds itself.
//
// The dumps are Icarus Verilog's (`test/fixtures/unknowns/`, with the source
// and the command that wrote them in its PROVENANCE.md). Every expectation
// below is read from the dumps' own lines, not from the command's output.
// The oracle lists how an answer differs from that reading; the mutation
// proof runs it against a test that calls a partly unknown bus known and
// asserts the oracle catches it.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crux_mcp/crux_mcp.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/headless/wave_commands.dart';
import 'package:wavecrux/headless/wavecrux_cli.dart';
import 'package:wavecrux/services/wave_session/wave_queries.dart';

import '../helpers/fake_waveform_data_source.dart';
import '../helpers/wellen_ffi_library_gate.dart';

final String _dump = p.absolute(
  'test',
  'fixtures',
  'unknowns',
  'no_reset_loop.vcd',
);

final String _late = p.absolute(
  'test',
  'fixtures',
  'unknowns',
  'no_reset_loop_late.vcd',
);

/// `wavecrux unknowns <args> --json` through [command], decoded, and its
/// exit code.
Future<(Map<String, Object?>, int)> _run(
  List<String> args, {
  UnknownsCommand? command,
}) async {
  final cli = WaveCruxCli(
    commands: <WaveCommand>[command ?? UnknownsCommand()],
    telemetry: () => null,
  );
  final out = StringBuffer();
  final code = await cli.run(
    <String>['unknowns', ...args, '--json'],
    out: out,
    err: StringBuffer(),
  );
  return (jsonDecode(out.toString()) as Map<String, Object?>, code);
}

/// The body's signals as `path -> (value, since)`, in the order listed.
Map<String, (String, int?)> _listed(Map<String, Object?> doc) {
  final body = doc['body']! as Map<String, Object?>;
  return <String, (String, int?)>{
    for (final g
        in (body['scopes']! as List<Object?>).cast<Map<String, Object?>>())
      for (final s
          in (g['signals']! as List<Object?>).cast<Map<String, Object?>>())
        s['path']! as String: (s['value']! as String, s['since'] as int?),
  };
}

/// What `no_reset_loop.vcd` says is unknown at tick 30 (its PROVENANCE.md):
/// path, value and since, in hierarchy order and by path within a scope.
const Map<String, (String, int?)> _at30 = <String, (String, int?)>{
  'tb.floating': ('z', 0),
  'tb.mixed': ('xx01', 25),
  'tb.never': ('xxxxxxxx', 0),
  'tb.parity': ('x', 0),
  'tb.u_core.mixed': ('xx01', 25),
  'tb.u_core.never': ('xxxxxxxx', 0),
  // The aliases: `spare_in` shares `floating`'s identifier (`!`) and
  // `u_core.parity` shares `parity`'s (`"`), so each is listed under its own
  // name with the value and since of the signal it names.
  'tb.u_core.parity': ('x', 0),
  'tb.u_core.spare_in': ('z', 0),
};

/// How [command]'s answer at tick 30 differs from the dump's own lines;
/// empty when it agrees.
Future<List<String>> _differencesAt30(UnknownsCommand command) async {
  final (doc, code) = await _run(<String>[
    _dump,
    '--at',
    '30ns',
  ], command: command);
  final problems = <String>[];
  if (doc['outcome'] != 'completed' || code != 0) {
    return <String>['outcome ${doc['outcome']}, exit $code'];
  }
  final listed = _listed(doc);
  for (final entry in _at30.entries) {
    final got = listed[entry.key];
    if (got == null) {
      problems.add('${entry.key} is not listed');
    } else if (got != entry.value) {
      problems.add('${entry.key} is $got, not ${entry.value}');
    }
  }
  for (final path in listed.keys) {
    if (!_at30.containsKey(path)) problems.add('$path is listed');
  }
  if (problems.isEmpty &&
      listed.keys.toList().join(' ') != _at30.keys.join(' ')) {
    problems.add('the order is ${listed.keys.join(' ')}');
  }
  final body = doc['body']! as Map<String, Object?>;
  if (body['total'] != _at30.length) problems.add('total ${body['total']}');
  return problems;
}

void main() {
  if (!requireWellenFfiLibrary('unknowns')) return;

  group('on an Icarus dump with a flop that has no reset', () {
    test('the answer at tick 30 is what the dump says', () async {
      expect(await _differencesAt30(UnknownsCommand()), isEmpty);
    });

    test(
      'mutation proof: calling a partly unknown bus known is caught',
      () async {
        // Unknown only when every bit is: `xx01` reads as known.
        bool everyBit(Variable v, String value) =>
            isUnknownValue(v, value) &&
            value.split('').every((c) => isUnknownValue(v, c));
        final problems = await _differencesAt30(
          UnknownsCommand(isUnknown: everyBit),
        );
        expect(problems, <String>[
          'tb.mixed is not listed',
          'tb.u_core.mixed is not listed',
          'total 6',
        ]);
      },
    );

    test('the flop is listed after reset, with the tick it went x', () async {
      final (doc, _) = await _run(<String>[_dump, '--at', '55']);
      final listed = _listed(doc);
      // Reset was released at tick 12; parity has been x since the dump began.
      expect(listed['tb.parity'], ('x', 0));
      expect(listed['tb.mixed'], ('xx00', 55));
    });

    test('a reset, a counter, a real and a parameter are not listed', () async {
      final (doc, _) = await _run(<String>[_dump, '--at', '30']);
      final listed = _listed(doc);
      for (final path in <String>[
        'tb.rst_n',
        'tb.u_core.rst_n',
        'tb.clk',
        'tb.count',
        'tb.u_core.count',
        'tb.ratio',
        'tb.u_core.WIDTH',
      ]) {
        expect(listed.containsKey(path), isFalse, reason: path);
      }
    });

    test(
      'an aliased signal is listed under every name, with one value',
      () async {
        final (doc, _) = await _run(<String>[_dump, '--at', '30']);
        final listed = _listed(doc);
        expect(listed['tb.parity'], ('x', 0));
        expect(listed['tb.u_core.parity'], ('x', 0));
        expect(listed['tb.floating'], ('z', 0));
        expect(listed['tb.u_core.spare_in'], ('z', 0));
      },
    );

    test('alias.vcd: one identifier under two names is two unknowns', () async {
      final alias = p.absolute('test', 'fixtures', 'unknowns', 'alias.vcd');
      final (doc, _) = await _run(<String>[alias, '--at', '0']);
      // The dump's own lines: `!` is declared as top.a and top.u.b, and
      // `x!` at #0 makes both unknown since tick 0.
      expect(_listed(doc), <String, (String, int?)>{
        'top.a': ('x', 0),
        'top.u.b': ('x', 0),
      });
      final body = doc['body']! as Map<String, Object?>;
      expect(body['total'], 2);
      expect(body['truncated'], isFalse);
      final cli = WaveCruxCli(telemetry: () => null);
      final out = StringBuffer();
      await cli.run(
        <String>['unknowns', alias, '--at', '0'],
        out: out,
        err: StringBuffer(),
      );
      expect(out.toString().split('\n'), <String>[
        'top',
        '  top.a  x  since tick 0',
        'top.u',
        '  top.u.b  x  since tick 0',
        '2 unknown at tick 0',
        '',
      ]);
      // The scoped query is as it was.
      final (scoped, _) = await _run(<String>[
        alias,
        '--at',
        '0',
        '--scope',
        'top.u',
      ]);
      expect(_listed(scoped), <String, (String, int?)>{'top.u.b': ('x', 0)});
    });

    test('the scan budget counts signals read, the answer counts names', () {
      final a = testVariable('a', '0', 'top');
      final b = testVariable('b', '0', 'top.u');
      final c = testVariable('c', '1', 'top');
      final source = FakeWaveformDataSource(
        scopes: <Scope>[
          testScope(
            'top',
            'top',
            <Variable>[a, c],
            children: <Scope>[
              testScope('u', 'top.u', <Variable>[b]),
            ],
          ),
        ],
        signals: <String, List<SignalChange>>{
          for (final ref in <String>['0', '1'])
            ref: const <SignalChange>[SignalChange(time: 0, value: 'x')],
        },
      );
      return unknownsAt(
        source,
        source.rootScopes,
        time: 5,
        limit: 10,
        scanBudget: 2,
      ).then((answer) {
        // Two signals read, within the budget of 2; three names listed.
        expect(answer.complete, isTrue);
        expect(answer.scanned, 2);
        expect(answer.total, 3);
        expect(answer.returned.map((u) => u.variable.fullPath), <String>[
          'top.a',
          'top.c',
          'top.u.b',
        ]);
      });
    });

    test('the published body schema gives the alias rule the answer keeps', () {
      // The schema is the public spec of this body: its description must
      // give the alias rule the answer follows (every name listed, total
      // counts names, the budget counts signals read), not the rule before.
      final schema =
          jsonDecode(
                File(
                  p.join('spec', 'mcp', 'schemas', 'unknowns.body.schema.json'),
                ).readAsStringSync(),
              )
              as Map<String, Object?>;
      final description = schema['description']! as String;
      expect(description, isNot(contains('listed once')));
      expect(description, contains('is listed under each name'));
      expect(description, contains('total counts names'));
      expect(description, contains('the 50,000 budget counts signals read'));
    });

    test(
      '--scope lists that scope and below, aliases there included',
      () async {
        final (doc, code) = await _run(<String>[
          _dump,
          '--at',
          '30',
          '--scope',
          'tb.u_core',
        ]);
        expect(code, 0);
        final body = doc['body']! as Map<String, Object?>;
        expect(
          (body['scopes']! as List<Object?>).cast<Map<String, Object?>>().map(
            (g) => g['scope'],
          ),
          <String>['tb.u_core'],
        );
        expect(_listed(doc), <String, (String, int?)>{
          'tb.u_core.mixed': ('xx01', 25),
          'tb.u_core.never': ('xxxxxxxx', 0),
          'tb.u_core.parity': ('x', 0),
          'tb.u_core.spare_in': ('z', 0),
        });
        expect(body['total'], 4);
        expect(body['truncated'], isFalse);
      },
    );

    test('--scope names a scope, not a prefix of a name', () async {
      final (doc, code) = await _run(<String>[
        _dump,
        '--at',
        '30',
        '--scope',
        'tb.u_co',
      ]);
      expect(doc['outcome'], 'input_error');
      expect(code, 65);
      final diagnostics = (doc['diagnostics']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(diagnostics.single['code'], 'scope.not_found');
    });

    test(
      '--limit returns the first in order, with total and truncated',
      () async {
        final (doc, _) = await _run(<String>[
          _dump,
          '--at',
          '30',
          '--limit',
          '2',
        ]);
        final body = doc['body']! as Map<String, Object?>;
        expect(_listed(doc).keys, <String>['tb.floating', 'tb.mixed']);
        expect(body['total'], 8);
        expect(body['truncated'], isTrue);
        expect(body['scopes']! as List<Object?>, hasLength(1));
      },
    );

    test('every signal carries its link at the time asked', () async {
      final (doc, _) = await _run(<String>[_dump, '--at', '30']);
      final body = doc['body']! as Map<String, Object?>;
      for (final g
          in (body['scopes']! as List<Object?>).cast<Map<String, Object?>>()) {
        for (final s
            in (g['signals']! as List<Object?>).cast<Map<String, Object?>>()) {
          final location = s['location']! as Map<String, Object?>;
          expect(location['signal'], s['path']);
          expect(location['time'], <String, Object?>{
            'at': 30,
            'unit': 'tick',
          });
          expect(location['link'], endsWith('&t=30'));
        }
      }
    });

    test(
      'nothing recorded by then: listed as x with since null (late dump)',
      () async {
        // `$dumpvars` runs at #20 in this dump; at tick 15 nothing is
        // recorded for `never`, or for the real `ratio`, yet.
        final (doc, _) = await _run(<String>[_late, '--at', '15']);
        final listed = _listed(doc);
        expect(listed['tb.never'], ('x', null));
        expect(listed['tb.u_core.never'], ('x', null));
        expect(listed['tb.ratio'], ('x', null));
        // From tick 20 on it is recorded, and since is that tick.
        final (later, _) = await _run(<String>[_late, '--at', '25']);
        expect(_listed(later)['tb.never'], ('xxxxxxxx', 20));
        expect(_listed(later)['tb.mixed'], ('xx01', 25));
        expect(_listed(later).containsKey('tb.ratio'), isFalse);
      },
    );

    test('without --json it prints the scopes for a person', () async {
      final cli = WaveCruxCli(telemetry: () => null);
      final out = StringBuffer();
      final code = await cli.run(
        <String>['unknowns', _dump, '--at', '30', '--limit', '1'],
        out: out,
        err: StringBuffer(),
      );
      expect(code, 0);
      expect(out.toString().split('\n'), <String>[
        'tb',
        '  tb.floating  z  since tick 0',
        '1 of 8 unknown at tick 30; narrow with --scope or raise --limit',
        '',
      ]);
    });
  });

  group('isUnknownValue', () {
    final wire = testVariable('w', '0', 'top', bitWidth: 4);

    test('any x, z, u or w bit is unknown', () {
      for (final value in <String>['x', 'z', 'xx01', '01z0', 'X', 'u', 'W']) {
        expect(isUnknownValue(wire, value), isTrue, reason: value);
      }
    });

    test("0, 1, weak and don't-care bits are known", () {
      for (final value in <String>['0', '1', '0101', 'h', 'l', '-', '01hl']) {
        expect(isUnknownValue(wire, value), isFalse, reason: value);
      }
    });

    test('a value not written in logic characters is not unknown', () {
      // An enumeration literal or any other text, whatever letters it holds.
      for (final value in <String>['idle_x', 'zero', '', '3.14']) {
        expect(isUnknownValue(wire, value), isFalse, reason: value);
      }
    });

    test('a real or a string is never unknown by what it holds', () {
      final real = testVariable('r', '1', 'top', varType: VarType.real);
      final text = testVariable('s', '2', 'top', varType: VarType.string);
      expect(isUnknownValue(real, 'x'), isFalse);
      expect(isUnknownValue(text, 'x'), isFalse);
      expect(isUnknownValue(text, 'z'), isFalse);
    });
  });

  group('unknownsAt', () {
    test('since moves back over records of the same value', () async {
      final v = testVariable('v', '0', 'top');
      final source = FakeWaveformDataSource(
        scopes: <Scope>[
          testScope('top', 'top', <Variable>[v]),
        ],
        signals: <String, List<SignalChange>>{
          '0': const <SignalChange>[
            SignalChange(time: 0, value: 'x'),
            SignalChange(time: 10, value: 'x'),
            SignalChange(time: 20, value: '1'),
            SignalChange(time: 30, value: 'x'),
          ],
        },
      );
      Future<int?> sinceAt(int t) async {
        final answer = await unknownsAt(
          source,
          source.rootScopes,
          time: t,
          limit: 10,
        );
        return answer.returned.isEmpty ? -1 : answer.returned.single.since;
      }

      expect(await sinceAt(15), 0);
      expect(await sinceAt(10), 0);
      expect(await sinceAt(25), -1);
      expect(await sinceAt(30), 30);
      expect(await sinceAt(99), 30);
    });

    test('at the largest tick, since is still the change before it', () async {
      // 2^63 - 1, the largest tick the readers accept (`--at` rejects more).
      // `time + 1` would wrap to the smallest int here and find nothing.
      const largest = 9223372036854775807;
      final v = testVariable('v', '0', 'top');
      final source = FakeWaveformDataSource(
        scopes: <Scope>[
          testScope('top', 'top', <Variable>[v]),
        ],
        signals: <String, List<SignalChange>>{
          '0': const <SignalChange>[
            SignalChange(time: 0, value: 'x'),
            SignalChange(time: 10, value: 'x'),
          ],
        },
      );
      final answer = await unknownsAt(
        source,
        source.rootScopes,
        time: largest,
        limit: 10,
      );
      expect(answer.returned.single.value, 'x');
      expect(answer.returned.single.since, 0);
    });

    test('skips events, and unloads only what it loaded', () async {
      final kept = testVariable('kept', '0', 'top');
      final fresh = testVariable('fresh', '1', 'top');
      final event = testVariable('ev', '2', 'top', varType: VarType.event);
      final source = FakeWaveformDataSource(
        scopes: <Scope>[
          testScope('top', 'top', <Variable>[kept, fresh, event]),
        ],
        signals: <String, List<SignalChange>>{
          '0': const <SignalChange>[SignalChange(time: 0, value: 'x')],
        },
      );
      expect(source.isSignalLoaded('0'), isTrue);
      expect(source.isSignalLoaded('1'), isFalse);
      final answer = await unknownsAt(
        source,
        source.rootScopes,
        time: 5,
        limit: 10,
      );
      expect(answer.returned.map((u) => u.variable.fullPath), <String>[
        'top.fresh',
        'top.kept',
      ]);
      expect(answer.returned.first.value, 'x');
      expect(answer.returned.first.since, isNull);
      expect(source.isSignalLoaded('0'), isTrue);
      expect(source.isSignalLoaded('1'), isFalse);
    });

    // Three x signals in `top`, one in `top.sub`.
    FakeWaveformDataSource fourUnknowns() => FakeWaveformDataSource(
      scopes: <Scope>[
        testScope(
          'top',
          'top',
          <Variable>[
            testVariable('a', '0', 'top'),
            testVariable('b', '1', 'top'),
            testVariable('c', '2', 'top'),
          ],
          children: <Scope>[
            testScope('sub', 'top.sub', <Variable>[
              testVariable('d', '3', 'top.sub'),
            ]),
          ],
        ),
      ],
      signals: <String, List<SignalChange>>{
        for (final ref in <String>['0', '1', '2', '3'])
          ref: const <SignalChange>[SignalChange(time: 0, value: 'x')],
      },
    );

    test(
      'stops at its scan budget and says it did not read the rest',
      () async {
        final source = fourUnknowns();
        final full = await unknownsAt(
          source,
          source.rootScopes,
          time: 5,
          limit: 10,
          scanBudget: 4,
        );
        expect(full.complete, isTrue);
        expect(full.total, 4);
        expect(full.truncated, isFalse);

        final cut = await unknownsAt(
          source,
          source.rootScopes,
          time: 5,
          limit: 10,
          scanBudget: 2,
        );
        expect(cut.complete, isFalse);
        expect(cut.scanned, 2);
        expect(cut.total, 2);
        expect(cut.truncated, isTrue);
        expect(cut.returned.map((u) => u.variable.fullPath), <String>[
          'top.a',
          'top.b',
        ]);
      },
    );

    test('stops reading as soon as the caller gives up', () async {
      final source = fourUnknowns();
      var reads = 0;
      final answer = await unknownsAt(
        source,
        source.rootScopes,
        time: 5,
        limit: 10,
        // Cancelled once the first signal has been read.
        isCancelled: () => reads++ >= 1,
      );
      expect(answer.complete, isFalse);
      expect(answer.scanned, 1);
    });
  });

  group('unknowns past its scan budget', () {
    test('answers what it read, truncated, with a warning', () async {
      final (doc, code) = await _run(<String>[
        _dump,
        '--at',
        '30',
      ], command: UnknownsCommand(scanBudget: 2));
      expect(doc['outcome'], 'completed');
      expect(code, 0);
      final body = doc['body']! as Map<String, Object?>;
      expect(body['truncated'], isTrue);
      final warnings = (doc['diagnostics']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(warnings.map((d) => d['code']), contains('unknowns.scan_budget'));
    });
  });

  group('over MCP', () {
    test('a cancelled call stops, and the call after it is answered', () async {
      final command = _WaitsForCancel();
      final cli = WaveCruxCli(
        commands: <WaveCommand>[command],
        telemetry: () => null,
      );
      final server = cli.server(root: p.absolute('test'));
      final input = StreamController<List<int>>();
      final output = StreamController<List<int>>();
      final replies = output.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .map((line) => jsonDecode(line) as Map<String, Object?>);
      final answered = <Object?>[];
      final listening = replies.listen((r) => answered.add(r['id']));
      final serving = server.serve(input.stream, output.sink);

      void send(Map<String, Object?> message) => input.add(
        utf8.encode(
          '${jsonEncode(<String, Object?>{'jsonrpc': '2.0', ...message})}\n',
        ),
      );
      send(<String, Object?>{
        'id': 1,
        'method': 'tools/call',
        'params': <String, Object?>{
          'name': 'wait',
          'arguments': <String, Object?>{},
        },
      });
      await command.started.future;
      send(<String, Object?>{
        'method': 'notifications/cancelled',
        'params': <String, Object?>{'requestId': 1},
      });
      send(<String, Object?>{'id': 2, 'method': 'ping'});
      await input.close();
      await serving.timeout(const Duration(seconds: 10));
      await listening.cancel();

      expect(command.sawCancel, isTrue);
      expect(answered, <Object?>[2], reason: 'the cancelled call is dropped');
      expect(
        cli.commandContext.isCancelled(),
        isFalse,
        reason: 'the cancel belongs to the call, not to the next one',
      );
    });
  });
}

/// A command that runs until its context says the call was cancelled.
class _WaitsForCancel extends WaveCommand {
  final Completer<void> started = Completer<void>();
  bool sawCancel = false;

  @override
  String get name => 'wait';

  @override
  String get summary => 'Waits to be cancelled.';

  @override
  String get invocation => 'wavecrux wait';

  @override
  late final McpTool tool = McpTool(
    name: 'wait',
    description: 'Waits to be cancelled.',
    fields: const <McpField>[],
  );

  @override
  void addFlags(ArgParser parser) {}

  @override
  Future<McpDocument> run(WaveCommandContext context, ArgResults args) async {
    started.complete();
    for (var i = 0; i < 1000 && !context.isCancelled(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    sawCancel = context.isCancelled();
    return McpDocument(
      tool: context.program,
      command: name,
      outcome: McpOutcome.completed,
    );
  }

  @override
  List<String> describe(Map<String, Object?> body) => const <String>[];
}
