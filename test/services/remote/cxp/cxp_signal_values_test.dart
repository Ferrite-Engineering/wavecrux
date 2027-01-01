// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WaveCrux's answer to a CXP `request_signal_values` (CXP §9.13, §9.14),
// read from `test/fixtures/cxp_signal_values/values.vcd` through wellen, the
// reader the app and `wavecrux values` use.
//
// Every expected value is derived by hand from the fixture's own lines, as
// its PROVENANCE.md sets out, or taken from `wavecrux values --json` for the
// same signals and tick; none comes from the code under test.

@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpSignalValuesResult;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/tab_id.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/headless/wave_commands.dart';
import 'package:wavecrux/headless/wave_file_cache.dart';
import 'package:wavecrux/headless/wavecrux_cli.dart';
import 'package:wavecrux/services/remote/cxp/cxp_signal_values.dart';
import 'package:wavecrux/services/remote/cxp/cxp_value_traces.dart';
import 'package:wavecrux/services/wave_session/wave_queries.dart';

import '../../../helpers/wellen_ffi_library_gate.dart';
import '../../../support/fake_waveform_source.dart';

final String _fixture = p.absolute(
  'test',
  'fixtures',
  'cxp_signal_values',
  'values.vcd',
);

/// A request for [paths] (all of [kind]) at [time].
RequestSignalValues _request(
  String time,
  List<String> paths, {
  ElementKind kind = ElementKind.net,
  String? root,
  String? radixHint,
}) => RequestSignalValues(
  time: CxpTime.parse(time),
  elements: <ElementId>[
    for (final path in paths) ElementId(kind: kind, path: path),
  ],
  root: root,
  radixHint: radixHint,
);

/// The values of [result] as `path -> (state, value, radix, width)`.
List<(String, String, String?, String?, int?)> _rows(
  CruxCxpSignalValuesResult result,
) => <(String, String, String?, String?, int?)>[
  for (final v in result.values) (v.path, v.state, v.value, v.radix, v.width),
];

/// `wavecrux values <fixture> --signal ... --at <at> --json`, decoded: each
/// signal's first value by path.
Future<Map<String, String?>> _cliValues(List<String> signals, String at) async {
  final cli = WaveCruxCli(
    commands: <WaveCommand>[ValuesCommand()],
    telemetry: () => null,
  );
  final out = StringBuffer();
  final code = await cli.run(
    <String>[
      'values',
      _fixture,
      for (final s in signals) ...<String>['--signal', s],
      '--at',
      at,
      '--json',
    ],
    out: out,
    err: StringBuffer(),
  );
  expect(code, 0, reason: out.toString());
  final doc = jsonDecode(out.toString()) as Map<String, Object?>;
  final body = doc['body']! as Map<String, Object?>;
  return <String, String?>{
    for (final s
        in (body['signals']! as List<Object?>).cast<Map<String, Object?>>())
      s['path']! as String: (s['values']! as List<Object?>).single as String?,
  };
}

void main() {
  group('cxpTraceIdFor', () {
    test('the same for one file in one tab, another for another file or '
        'tab, and never the path itself', () {
      final a = cxpTraceIdFor('t1', '/work/cpu/run.vcd');
      expect(cxpTraceIdFor('t1', '/work/cpu/run.vcd'), a);
      expect(cxpTraceIdFor('t1', '/work/cpu/run2.vcd'), isNot(a));
      expect(cxpTraceIdFor('t2', '/work/cpu/run.vcd'), isNot(a));
      expect(a, isNot(contains('run.vcd')));
      expect(
        cxpTraceIdFor(
          '8f2d1c3e-0000-4000-8000-000000000000',
          '/x' * 4000,
        ).length,
        lessThanOrEqualTo(kCxpTraceIdMaxLength),
      );
    });

    test('FNV-1a 32 of the path: the published test vector for "a"', () {
      // FNV-1a 32 of the single byte 0x61 is 0xe40c292c (the FNV reference
      // test vectors, http://www.isthe.com/chongo/tech/comp/fnv/).
      expect(cxpTraceIdFor('t', 'a'), 'tab-t-e40c292c');
      expect(cxpTraceIdFor('t', ''), 'tab-t-811c9dc5');
    });
  });

  group('cxpValueRadix and the shown format', () {
    test('the shown radix, else a registered hint, else hex', () {
      expect(cxpValueRadix(shown: 'binary', hint: 'octal'), 'binary');
      expect(cxpValueRadix(hint: 'octal'), 'octal');
      expect(cxpValueRadix(hint: 'ascii'), 'hex');
      expect(cxpValueRadix(), 'hex');
    });

    test('a format CXP registers maps to its radix; any other to none', () {
      expect(cxpRadixForDisplayFormat(DisplayFormat.binary), 'binary');
      expect(cxpRadixForDisplayFormat(DisplayFormat.hexadecimal), 'hex');
      expect(cxpRadixForDisplayFormat(DisplayFormat.octal), 'octal');
      expect(
        cxpRadixForDisplayFormat(DisplayFormat.unsignedDecimal),
        'unsigned',
      );
      expect(cxpRadixForDisplayFormat(DisplayFormat.signedDecimal), 'signed');
      for (final f in <DisplayFormat>[
        DisplayFormat.ascii,
        DisplayFormat.ieee754Single,
        DisplayFormat.grayCode,
        DisplayFormat.namedEnum,
      ]) {
        expect(cxpRadixForDisplayFormat(f), isNull, reason: f.name);
      }
    });

    test('the canvas rows give the radix, the first row of a signal wins, '
        'and groups are searched', () {
      final radixes = cxpShownRadixes(<SignalEntry>[
        SignalEntry.signal(
          signalRef: 'a',
          displayName: 'a',
          format: DisplayFormat.binary,
        ),
        SignalEntry.group(
          groupName: 'g',
          children: <SignalEntry>[
            SignalEntry.signal(
              signalRef: 'a',
              displayName: 'a again',
              format: DisplayFormat.octal,
            ),
            SignalEntry.signal(
              signalRef: 'b',
              displayName: 'b',
              format: DisplayFormat.signedDecimal,
            ),
            SignalEntry.signal(
              signalRef: 'c',
              displayName: 'c',
              format: DisplayFormat.ascii,
            ),
          ],
        ),
      ]);
      expect(radixes, <String, String>{'a': 'binary', 'b': 'signed'});
    });
  });

  group('selectCxpValueTrace (CXP §9.13.1)', () {
    CxpOpenTrace trace(String id, {String? design, bool active = false}) =>
        CxpOpenTrace(
          tabId: TabId.fromString(id),
          source: FakeWaveformSource.reference(),
          traceId: id,
          designId: design,
          read: <T>(_) => throw UnimplementedError(),
          isActive: active,
        );
    final traces = <CxpOpenTrace>[
      trace('t-active', design: 'd1', active: true),
      trace('t-other', design: 'd2'),
    ];
    RequestSignalValues ask({String? traceId, String? designId}) =>
        RequestSignalValues(
          time: CxpTime.ticks(0),
          elements: const <ElementId>[
            ElementId(kind: ElementKind.net, path: 'top.a'),
          ],
          traceId: traceId,
          designId: designId,
        );

    test('a trace_id names that trace, and one no longer open is declined, '
        'never answered from another', () {
      expect(
        selectCxpValueTrace(traces, ask(traceId: 't-other')).trace?.traceId,
        't-other',
      );
      final gone = selectCxpValueTrace(traces, ask(traceId: 't-closed'));
      expect(gone.trace, isNull);
      expect(gone.reason, kCxpValuesTraceClosedReason);
    });

    test('a design_id names an open trace of that design, or is declined', () {
      expect(
        selectCxpValueTrace(traces, ask(designId: 'd2')).trace?.traceId,
        't-other',
      );
      final none = selectCxpValueTrace(traces, ask(designId: 'd9'));
      expect(none.trace, isNull);
      expect(none.reason, kCxpValuesNoDesignTraceReason);
    });

    test('otherwise the active tab, or declined when nothing is open', () {
      expect(selectCxpValueTrace(traces, ask()).trace?.traceId, 't-active');
      final empty = selectCxpValueTrace(const <CxpOpenTrace>[], ask());
      expect(empty.reason, kCxpValuesNoTraceReason);
    });
  });

  group('the time of a request', () {
    test('a unit on a trace with no timescale is declined, never guessed; '
        'ticks need none', () async {
      final reference = FakeWaveformSource.reference();
      final source = FakeWaveformSource(
        endTime: 40,
        rootScopes: reference.rootScopes,
        changes: const {},
      );
      final withUnit = await readCxpSignalValues(
        request: _request('10ns', <String>['x.clk']),
        source: source,
      );
      expect(withUnit.honored, isFalse);
      expect(withUnit.reason, kCxpValuesNoTimescaleReason);
      final ticks = await readCxpSignalValues(
        request: _request('10', <String>['x.nope']),
        source: source,
      );
      expect(ticks.honored, isTrue);
      expect(ticks.time, CxpTime.ticks(10));
    });
  });

  group('loading', () {
    test('the matched signals load in one call, and one that will not load '
        'is unavailable while the others are read', () async {
      final source = _BatchSource();
      final r = await readCxpSignalValues(
        request: _request('20ns', <String>[
          'x.clk',
          'x.data',
          'x.state',
          'x.nope',
        ]),
        source: source,
      );
      expect(source.batches, <Set<String>>[
        <String>{'s_clk', 's_data', 's_state'},
      ]);
      // The fake's own changes: clk 0 from tick 20, data 10101010 from 15.
      expect(
        r.values.map((v) => (v.state, v.value)).toList(),
        <(String, String?)>[
          ('known', '0'),
          ('known', 'aa'),
          ('unavailable', null),
          ('unknown_path', null),
        ],
      );
    });
  });

  if (!requireWellenFfiLibrary('cxp signal values')) return;

  late WaveFile wave;
  late WaveformDataSource source;
  late WaveSignalIndex index;

  setUpAll(() async {
    wave = await openWithWellen(_fixture);
    source = wave.source;
    index = WaveSignalIndex(source.rootScopes);
  });

  tearDownAll(() => wave.close());

  String refOf(String path) => index.byPath[path]!.signalRef;

  Future<CruxCxpSignalValuesResult> read(
    RequestSignalValues request, {
    Map<String, String> shown = const <String, String>{},
  }) => readCxpSignalValues(
    request: request,
    source: source,
    traceId: 'tab-1',
    shownRadix: shown,
  );

  group('values.vcd: what the trace holds', () {
    test('the fixture is the trace its PROVENANCE.md describes', () {
      expect(source.endTime, 30);
      expect(index.byPath.keys, contains('tb.other.q'));
    });

    test(
      'a known value, in hex by default, read under the testbench root',
      () async {
        final r = await read(_request('0ns', <String>['top.data']));
        expect(r.honored, isTrue);
        expect(r.time, CxpTime.parse('0s'));
        expect(r.root, 'tb.dut');
        expect(r.traceId, 'tab-1');
        expect(_rows(r), <(String, String, String?, String?, int?)>[
          ('top.data', 'known', 'a5', 'hex', 8),
        ]);
      },
    );

    test('x and z are kept, and a group of mixed bits is x', () async {
      final at10 = await read(
        _request('10ns', <String>['top.data', 'top.bus', 'top.q']),
      );
      expect(_rows(at10), <(String, String, String?, String?, int?)>[
        ('top.data', 'x', 'x6', 'hex', 8),
        ('top.bus', 'x', 'x', 'hex', 4),
        ('top.q', 'known', '1', 'hex', 1),
      ]);
      final at0 = await read(
        _request('0ns', <String>['top.data', 'top.bus', 'top.q']),
      );
      expect(_rows(at0).sublist(1), <(String, String, String?, String?, int?)>[
        ('top.bus', 'z', 'z', 'hex', 4),
        ('top.q', 'x', 'x', 'hex', 1),
      ]);
      final binary = await read(
        _request('10ns', <String>['top.data']),
        shown: <String, String>{refOf('tb.dut.data'): 'binary'},
      );
      expect(binary.values.single.value, '1x0z0110');
    });

    test(
      'the value at or before the instant, named by the trace tick',
      () async {
        final mid = await read(_request('15ns', <String>['top.data']));
        expect(mid.values.single.value, 'x6');
        expect(mid.time, CxpTime.parse('15ns'));
        final ticks = await read(_request('15', <String>['top.data']));
        expect(ticks.time, CxpTime.parse('15ns'));
        // 15.5 ticks rounds half up to 16 (CXP §9.3.3).
        final rounded = await read(_request('15500ps', <String>['top.data']));
        expect(rounded.time, CxpTime.parse('16ns'));
        final last = await read(_request('30ns', <String>['top.data']));
        expect(last.values.single.value, 'ff');
      },
    );

    test(
      'a time after the end of the trace is declined, not clamped',
      () async {
        final r = await read(_request('31ns', <String>['top.data']));
        expect(r.honored, isFalse);
        expect(r.reason, kCxpValuesAfterEndReason);
      },
    );

    test('the radix: as shown, else a registered hint, else hex', () async {
      final data = refOf('tb.dut.data');
      Future<String?> valueIn(
        Map<String, String> shown, {
        String? hint,
      }) async => (await read(
        _request('0ns', <String>['top.data'], radixHint: hint),
        shown: shown,
      )).values.single.value;
      expect(await valueIn(<String, String>{data: 'binary'}), '10100101');
      expect(await valueIn(<String, String>{data: 'unsigned'}), '165');
      expect(await valueIn(<String, String>{data: 'signed'}), '-91');
      expect(
        await valueIn(<String, String>{data: 'binary'}, hint: 'octal'),
        '10100101',
      );
      expect(await valueIn(const <String, String>{}, hint: 'octal'), '245');
      expect(await valueIn(const <String, String>{}, hint: 'ascii'), 'a5');
    });

    test('a vector written short is extended to its declared width', () async {
      final r = await read(_request('0ns', <String>['top.short']));
      expect(_rows(r).single, ('top.short', 'known', '01', 'hex', 8));
    });

    test('a bit or part select reads the selected bits of the declared '
        '[7:0], index i first; an index outside it is unknown_path', () async {
      // data is b10100101 at #0 (PROVENANCE.md): bits 3..0 are 0101 (hex
      // 5), bit 7 is 1, bits 0..3 read index 0 first are 1010 (hex a).
      final r = await read(
        _request('0ns', <String>[
          'top.data[3:0]',
          'top.data[7]',
          'top.data[0:3]',
          'top.data[8]',
          'top.data',
        ]),
      );
      expect(_rows(r), <(String, String, String?, String?, int?)>[
        ('top.data[3:0]', 'known', '5', 'hex', 4),
        ('top.data[7]', 'known', '1', 'hex', 1),
        ('top.data[0:3]', 'known', 'a', 'hex', 4),
        ('top.data[8]', 'unknown_path', null, null, null),
        ('top.data', 'known', 'a5', 'hex', 8),
      ]);
      expect(r.root, 'tb.dut');
    });
  });

  group('declared_ranges.vcd: selects read against the declared range', () {
    late WaveFile ranges;
    final gold =
        jsonDecode(
              File(
                p.absolute(
                  'test',
                  'fixtures',
                  'cxp_signal_values',
                  'declared_ranges.expected.json',
                ),
              ).readAsStringSync(),
            )
            as Map<String, Object?>;

    setUpAll(() async {
      ranges = await openWithWellen(
        p.absolute(
          'test',
          'fixtures',
          'cxp_signal_values',
          'declared_ranges.vcd',
        ),
      );
    });

    tearDownAll(() => ranges.close());

    test('the reader gives each variable the range its var line '
        'declares, and none where it declares none', () {
      final byPath = <String, Variable>{
        for (final v in ranges.source.findVariables(const SignalFilter()))
          v.fullPath: v,
      };
      final expected = gold['index_ranges']! as Map<String, Object?>;
      for (final MapEntry(key: path, value: range) in expected.entries) {
        final pair = range as List<Object?>?;
        expect(
          byPath[path]!.indexRange,
          pair == null
              ? isNull
              : VarIndexRange(pair[0]! as int, pair[1]! as int),
          reason: path,
        );
      }
    });

    for (final request
        in (gold['requests']! as List<Object?>).cast<Map<String, Object?>>()) {
      test(
        'at ${request['time']}: every value as the gold derives it',
        () async {
          final values = (request['values']! as List<Object?>)
              .cast<Map<String, Object?>>();
          final answer = await readCxpSignalValues(
            request: _request(
              request['time']! as String,
              <String>[for (final v in values) v['path']! as String],
              root: request['root']! as String,
            ),
            source: ranges.source,
          );
          expect(answer.honored, isTrue);
          expect(answer.root, request['root']);
          expect(_rows(answer), <(String, String, String?, String?, int?)>[
            for (final v in values)
              (
                v['path']! as String,
                v['state']! as String,
                v['value'] as String?,
                v['radix'] as String?,
                v['width'] as int?,
              ),
          ]);
        },
      );
    }
  });

  group('bit_declared.vcd: a path two variables hold is read only by the '
      'declared index of one of them', () {
    late WaveFile bits;

    setUpAll(() async {
      bits = await openWithWellen(
        p.absolute('test', 'fixtures', 'cxp_signal_values', 'bit_declared.vcd'),
      );
    });

    tearDownAll(() => bits.close());

    test('the reader names q [3] and q [1] both tb.dut.q with their own '
        'index, and joins r [3] and r [2] into one 2-bit r [3:2], as '
        'PROVENANCE.md says', () {
      final variables = bits.source.findVariables(const SignalFilter());
      expect(
        variables
            .where((v) => v.fullPath == 'tb.dut.q')
            .map((v) => v.indexRange),
        <VarIndexRange>[const VarIndexRange(3, 3), const VarIndexRange(1, 1)],
      );
      final r = variables.where((v) => v.fullPath == 'tb.dut.r');
      expect(r.map((v) => v.bitWidth), <int?>[2]);
      expect(r.single.indexRange, const VarIndexRange(3, 2));
    });

    test('the whole name states no value; a select names the one wire '
        'whose declared index holds it', () async {
      // Hand-derived (PROVENANCE.md): q[3] is 1 at #0 and 0 at #10, q[1]
      // the reverse; r [3:2] is 10 at #0 (hex 2), 01 at #10 (hex 1). No
      // wire is declared q[2], so q[2] and q[3:1] name nothing.
      for (final (at, q3, q1, r, r3, r2)
          in <(String, String, String, String, String, String)>[
            ('0ns', '1', '0', '2', '1', '0'),
            ('10ns', '0', '1', '1', '0', '1'),
          ]) {
        final answer = await readCxpSignalValues(
          request: _request(at, <String>[
            'top.q',
            'top.q[3]',
            'top.q[1]',
            'top.q[2]',
            'top.q[3:1]',
            'top.r',
            'top.r[3]',
            'top.r[2]',
            'top.r[1]',
            'top.data',
          ]),
          source: bits.source,
        );
        expect(answer.honored, isTrue, reason: at);
        expect(answer.root, 'tb.dut', reason: at);
        expect(_rows(answer), <(String, String, String?, String?, int?)>[
          ('top.q', 'unavailable', null, null, null),
          ('top.q[3]', 'known', q3, 'hex', 1),
          ('top.q[1]', 'known', q1, 'hex', 1),
          ('top.q[2]', 'unknown_path', null, null, null),
          ('top.q[3:1]', 'unknown_path', null, null, null),
          ('top.r', 'known', r, 'hex', 2),
          ('top.r[3]', 'known', r3, 'hex', 1),
          ('top.r[2]', 'known', r2, 'hex', 1),
          ('top.r[1]', 'unknown_path', null, null, null),
          ('top.data', 'known', 'a5', 'hex', 8),
        ], reason: at);
      }
    });
  });

  test('reopened_scope.vcd: one wire declared twice under one path reads, '
      'whole and by select', () async {
    final wave = await openWithWellen(
      p.absolute('test', 'fixtures', 'cxp_signal_values', 'reopened_scope.vcd'),
    );
    addTearDown(wave.close);
    // Hand-derived (PROVENANCE.md): a is 1 at #0, 0 at #10; v [3:0] is 1010
    // at #0 (hex a; [3] 1, [0] 0, [2:1] 01) and 0110 at #10 (hex 6; [3] 0,
    // [0] 0, [2:1] 11 = hex 3); [4] is outside [3:0].
    for (final (at, a, v, v3, v0, v21)
        in <
          (
            String,
            String,
            String,
            String,
            String,
            String,
          )
        >[
          ('0ns', '1', 'a', '1', '0', '1'),
          ('10ns', '0', '6', '0', '0', '3'),
        ]) {
      final r = await readCxpSignalValues(
        request: _request(at, <String>[
          'top.a',
          'top.v',
          'top.v[3]',
          'top.v[0]',
          'top.v[2:1]',
          'top.v[4]',
        ], root: 'tb'),
        source: wave.source,
      );
      expect(_rows(r), <(String, String, String?, String?, int?)>[
        ('top.a', 'known', a, 'hex', 1),
        ('top.v', 'known', v, 'hex', 4),
        ('top.v[3]', 'known', v3, 'hex', 1),
        ('top.v[0]', 'known', v0, 'hex', 1),
        ('top.v[2:1]', 'known', v21, 'hex', 2),
        ('top.v[4]', 'unknown_path', null, null, null),
      ], reason: at);
    }
  });

  test('a select two wires could answer and one spanning two wires state '
      'no value; an index no wire declares is unknown_path', () async {
    final dir = await Directory.systemTemp.createTemp('wavecrux_cxp_sel_');
    addTearDown(() => dir.delete(recursive: true));
    // q [5] and q [4] are kept apart by s between them (wellen joins only a
    // bit declared straight after its neighbour); d [2] is declared twice.
    final file = File(p.join(dir.path, 'selects.vcd'))
      ..writeAsStringSync(
        '\$timescale 1ns \$end\n'
        '\$scope module tb \$end\n'
        '\$var wire 1 ! q [5] \$end\n'
        '\$var wire 1 " s \$end\n'
        '\$var wire 1 # q [4] \$end\n'
        '\$var wire 1 \$ d [2] \$end\n'
        '\$var wire 1 % s2 \$end\n'
        '\$var wire 1 & d [2] \$end\n'
        '\$upscope \$end\n'
        '\$enddefinitions \$end\n'
        '#0\n'
        '1!\n'
        '0"\n'
        '0#\n'
        '1\$\n'
        '0%\n'
        '0&\n'
        '#10\n',
      );
    final wave = await openWithWellen(file.path);
    addTearDown(wave.close);
    final r = await readCxpSignalValues(
      request: _request('0ns', <String>[
        'top.q[5]',
        'top.q[4]',
        'top.q[5:4]',
        'top.q[3]',
        'top.d[2]',
      ], root: 'tb'),
      source: wave.source,
    );
    expect(_rows(r), <(String, String, String?, String?, int?)>[
      ('top.q[5]', 'known', '1', 'hex', 1),
      ('top.q[4]', 'known', '0', 'hex', 1),
      ('top.q[5:4]', 'unavailable', null, null, null),
      ('top.q[3]', 'unknown_path', null, null, null),
      ('top.d[2]', 'unavailable', null, null, null),
    ]);
  });

  test('a select of a vector whose declared range disagrees with its width '
      'states no value; the whole vector still reads', () async {
    // A reader that gave `[7:0]` for a 4-bit vector: which character is
    // bit 0 cannot be known, so no select is read.
    final source = FakeWaveformSource(
      endTime: 10,
      rootScopes: const <Scope>[
        Scope(
          name: 'tb',
          type: ScopeType.module,
          path: 'tb',
          variables: <Variable>[
            Variable(
              name: 'w',
              varType: VarType.wire,
              direction: VarDirection.unknown,
              signalRef: 's_w',
              scopePath: 'tb',
              bitWidth: 4,
              indexRange: VarIndexRange(7, 0),
            ),
          ],
        ),
      ],
      changes: const <String, List<SignalChange>>{
        's_w': <SignalChange>[SignalChange(time: 0, value: '1010')],
      },
    );
    final r = await readCxpSignalValues(
      request: _request('0', <String>['top.w', 'top.w[0]', 'top.w[7]']),
      source: source,
    );
    expect(_rows(r), <(String, String, String?, String?, int?)>[
      ('top.w', 'known', 'a', 'hex', 4),
      ('top.w[0]', 'unavailable', null, null, null),
      ('top.w[7]', 'unavailable', null, null, null),
    ]);
  });

  group('values.vcd: paths that name nothing are answered, never dropped', () {
    test(
      'unknown paths, other kinds and a real are each answered in order',
      () async {
        final r = await readCxpSignalValues(
          request: RequestSignalValues(
            time: CxpTime.parse('0ns'),
            elements: const <ElementId>[
              ElementId(kind: ElementKind.net, path: 'top.nope'),
              ElementId(kind: ElementKind.net, path: 'top.data'),
              ElementId(kind: ElementKind.net, path: 'top'),
              ElementId(kind: ElementKind.cell, path: 'top.data'),
              ElementId(kind: ElementKind.signal, path: 'top.level'),
              ElementId(kind: ElementKind.port, path: 'top.data'),
            ],
          ),
          source: source,
        );
        expect(r.honored, isTrue);
        expect(
          r.values.map((v) => (v.path, v.state)).toList(),
          <(String, String)>[
            ('top.nope', 'unknown_path'),
            ('top.data', 'known'),
            ('top', 'unknown_path'),
            ('top.data', 'unavailable'),
            ('top.level', 'unavailable'),
            ('top.data', 'known'),
          ],
        );
      },
    );

    test(
      'a name at two levels is never read by its last segment alone',
      () async {
        // `q` is under tb.dut and tb.other: alone, the roots tie.
        final alone = await read(_request('0ns', <String>['top.q']));
        expect(alone.values.single.state, 'ambiguous_path');
        expect(alone.root, isNull);
        // With `data`, the root is tb.dut, and q is tb.dut.q (x at #0), not
        // tb.other.q (1).
        final withData = await read(
          _request('0ns', <String>['top.data', 'top.q']),
        );
        expect(withData.root, 'tb.dut');
        expect(withData.values[1].state, 'x');
        // The requester's root wins; data has no tail under tb.other.
        final other = await read(
          _request('0ns', <String>['top.data', 'top.q'], root: 'tb.other'),
        );
        expect(other.root, 'tb.other');
        expect(other.values[0].state, 'unknown_path');
        expect(other.values[1].value, '1');
      },
    );
  });

  group('values.vcd: the same answer as `wavecrux values --json`', () {
    const signals = <String>[
      'tb.dut.data',
      'tb.dut.bus',
      'tb.dut.q',
      'tb.dut.short',
      'tb.other.q',
    ];
    for (final at in <String>['0', '10', '15', '20', '30']) {
      test(
        'at tick $at, bit for bit, and in hex as CXP encodes those bits',
        () async {
          final cli = await _cliValues(signals, at);
          final shown = <String, String>{
            for (final s in signals) refOf(s): 'binary',
          };
          final request = _request(
            at,
            <String>[for (final s in signals) 'x.${s.substring(3)}'],
            root: 'tb',
          );
          final binary = await read(request, shown: shown);
          final hex = await read(request);
          for (var i = 0; i < signals.length; i++) {
            final bits = cli[signals[i]]!;
            expect(binary.values[i].value, bits, reason: signals[i]);
            expect(binary.values[i].width, bits.length, reason: signals[i]);
            expect(
              hex.values[i].value,
              CxpSignalValue.fromBits(
                path: request.elements[i].path,
                bits: bits,
                radix: CxpSignalRadix.hex,
              ).value,
              reason: signals[i],
            );
          }
        },
      );
    }
  });

  group('the bounds of CXP §9.13.3', () {
    test('256 elements are answered one for one', () async {
      final paths = <String>[
        for (var i = 0; i < kCxpSignalValuesMaxElements - 1; i++) 'top.n$i',
        'top.data',
      ];
      final r = await read(_request('0ns', paths));
      expect(r.values, hasLength(kCxpSignalValuesMaxElements));
      expect(r.values.last.value, 'a5');
      expect(r.values.first.state, 'unknown_path');
    });

    test('a value longer than 1,024 characters goes in hex, and one longer '
        'still is unavailable', () async {
      final dir = await Directory.systemTemp.createTemp('wavecrux_cxp_wide_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File(p.join(dir.path, 'wide.vcd'))
        ..writeAsStringSync(
          '\$timescale 1ns \$end\n'
          '\$scope module tb \$end\n'
          '\$var wire 1100 ! wide \$end\n'
          '\$var wire 4100 " huge \$end\n'
          '\$upscope \$end\n'
          '\$enddefinitions \$end\n'
          '#0\n'
          'b${'1' * 1100} !\n'
          'b${'1' * 4100} "\n'
          '#10\n',
        );
      final wide = await openWithWellen(file.path);
      addTearDown(wide.close);
      final wideIndex = WaveSignalIndex(wide.source.rootScopes);
      final r = await readCxpSignalValues(
        request: _request('0ns', <String>['top.wide', 'top.huge'], root: 'tb'),
        source: wide.source,
        shownRadix: <String, String>{
          wideIndex.byPath['tb.wide']!.signalRef: 'binary',
          wideIndex.byPath['tb.huge']!.signalRef: 'binary',
        },
      );
      // 1,100 bits are 1,100 binary digits, over the bound; in hex 275
      // digits (274 groups of four and a top group of four), all f.
      expect(r.values[0].radix, 'hex');
      expect(r.values[0].value, 'f' * 275);
      expect(r.values[0].width, 1100);
      // 4,100 bits are 1,025 hex digits, still over: unavailable.
      expect(r.values[1].state, 'unavailable');
    });
  });
}

/// The reference fake's hierarchy as a source that loads sets together and
/// will not load `s_state`, recording each set it was asked for.
class _BatchSource extends FakeWaveformSource implements BatchSignalSource {
  _BatchSource()
    : super(
        endTime: 40,
        timescale: FakeWaveformSource.reference().timescale,
        rootScopes: FakeWaveformSource.reference().rootScopes,
        changes: const {
          's_clk': [
            SignalChange(time: 0, value: '1'),
            SignalChange(time: 20, value: '0'),
          ],
          's_data': [
            SignalChange(time: 0, value: '00000000'),
            SignalChange(time: 15, value: '10101010'),
          ],
          's_state': [SignalChange(time: 0, value: '00')],
        },
      );

  final List<Set<String>> batches = <Set<String>>[];

  @override
  Future<void> loadSignals(Iterable<String> signalRefs) async {
    batches.add(signalRefs.toSet());
    for (final ref in signalRefs) {
      if (ref != 's_state') await super.loadSignal(ref);
    }
    throw StateError('s_state will not load');
  }

  @override
  Future<void> loadSignal(String signalRef) async {
    if (signalRef == 's_state') throw StateError('s_state will not load');
    await super.loadSignal(signalRef);
  }
}
