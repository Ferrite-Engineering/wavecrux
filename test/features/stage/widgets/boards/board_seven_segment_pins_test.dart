// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The board widgets bind their seven-segment displays the way the real
// boards' constraint files name them:
//
// * Basys 3 and Nexys A7: a shared active-low cathode bus `seg[6:0]`, an
//   optional active-low `dp`, and active-low anode enables `an[N-1:0]`
//   (an[0] = rightmost digit), multiplexed. Source: the Digilent Basys 3
//   master XDC and Reference Manual, section "Seven-Segment Display"; the
//   Nexys A7 manual describes the same scheme with eight anodes.
// * DE10-Lite: one active-low cathode bus per digit, `HEX0[7:0]` ..
//   `HEX5[7:0]`, bit 7 the decimal point. Source: the Terasic DE10-Lite
//   User Manual, section "Using the 7-segment Displays" (a segment lights
//   when its pin is driven low).
//
// Segment patterns are read with the standard lettering (a top, b upper
// right, c lower right, d bottom, e lower left, f upper left, g middle):
// 1 = b c, 2 = a b d e g, 3 = a b c d g, 4 = b c f g.
//
// The trace below is the scan of
// test/fixtures/stage/boards/basys3/basys3_mux_scan_1234.vcd ("12.34" at
// 1 kHz, 250 us per digit), built in memory so the widget tests need no
// native parser.

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/cursor_state.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/stage/widgets/boards/arty_a7_stage_widget.dart'
    show resolveBindingDescription;
import 'package:wavecrux/features/stage/widgets/boards/basys3_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/boards/de10_lite_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/boards/nexys_a7_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/primitives/seven_segment_stage_widget.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/waveform/wellen_provider.dart';

import '_board_test_helpers.dart';

class _FixedSource extends WaveformSourceNotifier {
  _FixedSource(this._source);
  final WellenProvider _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

class _FixedCursor extends CursorStateNotifier {
  _FixedCursor(this._time);
  final int _time;

  @override
  CursorState build() => CursorState(primaryCursorTime: _time);
}

Variable _var(String name, String ref, int width) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.unknown,
  signalRef: ref,
  scopePath: 'top',
  bitWidth: width,
);

const _anRef = '1';
const _segRef = '2';
const _dpRef = '3';

/// an / seg / dp for [digits] digits scanning [patterns] (digit 0 first,
/// g..a active low) with the decimal point lit on [dpDigit]: three full
/// scans of 250 us per digit, then the scan stops (all anodes high).
WellenProvider _scanSource(
  List<String> patterns, {
  required int dpDigit,
}) {
  final digits = patterns.length;
  final an = <SignalChange>[];
  final seg = <SignalChange>[];
  final dp = <SignalChange>[];
  for (var k = 0; k < 3; k++) {
    for (var d = 0; d < digits; d++) {
      final t = (k * digits + d) * 250;
      final enables = List.filled(digits, '1');
      enables[digits - 1 - d] = '0';
      an.add(SignalChange(time: t, value: 'b${enables.join()}'));
      seg.add(SignalChange(time: t, value: 'b${patterns[d]}'));
      dp.add(SignalChange(time: t, value: d == dpDigit ? '0' : '1'));
    }
  }
  an.add(SignalChange(time: 3 * digits * 250, value: 'b${'1' * digits}'));
  return WellenProvider()
    ..injectHierarchy([])
    ..injectLoadedSignal(_anRef, an)
    ..injectLoadedSignal(_segRef, seg)
    ..injectLoadedSignal(_dpRef, dp);
}

Widget _wrap(
  Widget child, {
  required WellenProvider source,
  required Map<String, Variable> variables,
  required int cursor,
  Size size = const Size(800, 480),
}) => ProviderScope(
  overrides: [
    waveformSourceProvider.overrideWith(() => _FixedSource(source)),
    cursorStateProvider.overrideWith(() => _FixedCursor(cursor)),
    signalVariablesMapProvider.overrideWith((ref) => variables),
  ],
  child: MaterialApp(
    localizationsDelegates: L10N.localizationsDelegates,
    supportedLocales: L10N.supportedLocales,
    home: Scaffold(
      body: Center(
        child: SizedBox(width: size.width, height: size.height, child: child),
      ),
    ),
  ),
);

/// What the digit in board slot [slotName] of instance [instanceId] shows:
/// the lit segment letters (`.` appended for a lit decimal point), `dark`
/// (nothing lit), `unknown` (the error glyph) or `blank` (no signal).
String _shown(WidgetTester tester, String instanceId, String slotName) {
  final paints = tester.widgetList<CustomPaint>(
    find.descendant(
      of: find.byKey(ValueKey('boardSlot:$instanceId:$slotName')),
      matching: find.byType(CustomPaint),
    ),
  );
  final glyphs = [
    for (final p in paints)
      if (p.painter is SevenSegmentDigitPainter)
        (p.painter! as SevenSegmentDigitPainter).glyph,
  ];
  expect(glyphs, hasLength(1), reason: slotName);
  final g = glyphs.single;
  if (g.isError) return 'unknown';
  if (g.isBlank) return 'blank';
  final lit = [
    if (g.a) 'a',
    if (g.b) 'b',
    if (g.c) 'c',
    if (g.d) 'd',
    if (g.e) 'e',
    if (g.f) 'f',
    if (g.g) 'g',
  ].join();
  final dp = g.dpVisible && g.dp ? '.' : '';
  return lit.isEmpty && dp.isEmpty ? 'dark' : '$lit$dp';
}

const _one = 'bc';
const _two = 'abdeg';
const _three = 'abcdg';
const _four = 'bcfg';

// g..a, active low.
const _p1 = '1111001';
const _p2 = '0100100';
const _p3 = '0110000';
const _p4 = '0011001';

void main() {
  setUp(useBuiltinStageWidgets);
  tearDown(clearStageRegistries);

  final basysVars = {
    _anRef: _var('an', _anRef, 4),
    _segRef: _var('seg', _segRef, 7),
    _dpRef: _var('dp', _dpRef, 1),
  };
  const muxBindings = {
    'seg': StageSignalBinding(signalRef: _segRef),
    'dp': StageSignalBinding(signalRef: _dpRef),
    'an': StageSignalBinding(signalRef: _anRef),
  };

  group('Basys 3 multiplexed seg / dp / an', () {
    Future<void> pumpAt(WidgetTester tester, int cursor) async {
      // A fresh ProviderScope per cursor: an existing scope keeps its
      // container, and with it the first cursor override.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        _wrap(
          const Basys3StageRenderer(
            instance: StageInstance(
              id: 'b3',
              widgetId: Basys3StageWidget.widgetId,
              signalBindings: muxBindings,
            ),
          ),
          source: _scanSource([_p4, _p3, _p2, _p1], dpDigit: 2),
          variables: basysVars,
          cursor: cursor,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    List<String> shown(WidgetTester tester) => [
      for (var i = 0; i < 4; i++) _shown(tester, 'b3', 'digit$i'),
    ];

    for (final cursor in [1600, 2100, 2999]) {
      testWidgets('cursor $cursor: all four digits read 12.34', (
        tester,
      ) async {
        await pumpAt(tester, cursor);
        expect(shown(tester), [_four, _three, '$_two.', _one]);
      });
    }

    testWidgets('a stopped scan goes dark one scan period after each digit', (
      tester,
    ) async {
      // Stopped at 3000: digits 0 and 1 last lit until 2250 and 2500,
      // more than 1000 us before 3600; digits 2 and 3 until 2750 and 3000.
      await pumpAt(tester, 3600);
      expect(shown(tester), ['dark', 'dark', '$_two.', _one]);
      await pumpAt(tester, 4500);
      expect(shown(tester), ['dark', 'dark', 'dark', 'dark']);
    });

    testWidgets('X on an shows every digit as unknown', (tester) async {
      final source = _scanSource([_p4, _p3, _p2, _p1], dpDigit: 2)
        ..injectLoadedSignal(_anRef, const [
          SignalChange(time: 0, value: 'b1110'),
          SignalChange(time: 100, value: 'bxxxx'),
        ]);
      await tester.pumpWidget(
        _wrap(
          const Basys3StageRenderer(
            instance: StageInstance(
              id: 'b3',
              widgetId: Basys3StageWidget.widgetId,
              signalBindings: muxBindings,
            ),
          ),
          source: source,
          variables: basysVars,
          cursor: 150,
        ),
      );
      await tester.pumpAndSettle();
      expect(shown(tester), ['unknown', 'unknown', 'unknown', 'unknown']);
    });

    testWidgets('seg + an take precedence over a bound digit value', (
      tester,
    ) async {
      const valueRef = '9';
      final source = _scanSource([_p4, _p3, _p2, _p1], dpDigit: 2)
        ..injectLoadedSignal(valueRef, const [
          SignalChange(time: 0, value: 'b0111'),
        ]);
      await tester.pumpWidget(
        _wrap(
          const Basys3StageRenderer(
            instance: StageInstance(
              id: 'b3',
              widgetId: Basys3StageWidget.widgetId,
              signalBindings: {
                ...muxBindings,
                'digit0': StageSignalBinding(signalRef: valueRef),
              },
            ),
          ),
          source: source,
          variables: {...basysVars, valueRef: _var('count', valueRef, 4)},
          cursor: 2100,
        ),
      );
      await tester.pumpAndSettle();
      expect(_shown(tester, 'b3', 'digit0'), _four);
    });
  });

  group('Nexys A7 multiplexed seg / an over eight digits', () {
    testWidgets('each digit shows its own pattern', (tester) async {
      // Digits 0..7 scan 4 3 2 1 4 3 2 1; 250 us each, so one period is
      // 2000 us and every digit is within it at 5000.
      final vars = {
        _anRef: _var('an', _anRef, 8),
        _segRef: _var('seg', _segRef, 7),
        _dpRef: _var('dp', _dpRef, 1),
      };
      await tester.pumpWidget(
        _wrap(
          const NexysA7StageRenderer(
            instance: StageInstance(
              id: 'nx',
              widgetId: NexysA7StageWidget.widgetId,
              signalBindings: muxBindings,
            ),
          ),
          source: _scanSource([
            _p4,
            _p3,
            _p2,
            _p1,
            _p4,
            _p3,
            _p2,
            _p1,
          ], dpDigit: 6),
          variables: vars,
          cursor: 5000,
          size: const Size(900, 500),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        [for (var i = 0; i < 8; i++) _shown(tester, 'nx', 'digit$i')],
        [_four, _three, _two, _one, _four, _three, '$_two.', _one],
      );
    });
  });

  group('display pin help is localized', () {
    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale.fromSubtags(languageCode: 'zh', countryCode: 'CN'),
      Locale('ja'),
      Locale('ko'),
    ]) {
      testWidgets('in $locale', (tester) async {
        final l10n = await L10N.delegate.load(locale);
        final boards = [
          const Basys3StageWidget(),
          const NexysA7StageWidget(),
          const De10LiteStageWidget(),
        ];
        for (final board in boards) {
          for (final b in board.optionalSignals) {
            if (!{'seg', 'dp', 'an', 'digit0', 'hex0'}.contains(b.name)) {
              continue;
            }
            final text = resolveBindingDescription(b.description, l10n);
            expect(text, isNot(startsWith('__')), reason: '${b.name}');
            expect(text, isNot(contains('—')), reason: 'no em dash');
            if (b.name == 'digit0') expect(text, startsWith('AN[0]'));
            if (b.name == 'hex0') expect(text, startsWith('HEX0'));
          }
        }
      });
    }
  });

  group('DE10-Lite per-digit cathode buses', () {
    testWidgets('HEX0 and HEX1 bound as 8-bit active-low buses', (
      tester,
    ) async {
      // HEX1 = 0_0100100: "2" with the decimal point (bit 7) low, so lit.
      // HEX0 = 1_1111001: "1" with the decimal point off.
      final source = WellenProvider()
        ..injectHierarchy([])
        ..injectLoadedSignal('10', const [
          SignalChange(time: 0, value: 'b11111001'),
        ])
        ..injectLoadedSignal('11', const [
          SignalChange(time: 0, value: 'b00100100'),
        ]);
      await tester.pumpWidget(
        _wrap(
          const De10LiteStageRenderer(
            instance: StageInstance(
              id: 'de',
              widgetId: De10LiteStageWidget.widgetId,
              signalBindings: {
                'hex0': StageSignalBinding(signalRef: '10'),
                'hex1': StageSignalBinding(signalRef: '11'),
              },
            ),
          ),
          source: source,
          variables: {
            '10': _var('HEX0', '10', 8),
            '11': _var('HEX1', '11', 8),
          },
          cursor: 5,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_shown(tester, 'de', 'hex0'), _one);
      expect(_shown(tester, 'de', 'hex1'), '$_two.');
    });

    testWidgets('a 4-bit digit value still decodes on a HEX slot', (
      tester,
    ) async {
      final source = WellenProvider()
        ..injectHierarchy([])
        ..injectLoadedSignal('12', const [
          SignalChange(time: 0, value: 'b0011'),
        ]);
      await tester.pumpWidget(
        _wrap(
          const De10LiteStageRenderer(
            instance: StageInstance(
              id: 'de',
              widgetId: De10LiteStageWidget.widgetId,
              signalBindings: {
                'hex0': StageSignalBinding(signalRef: '12'),
              },
            ),
          ),
          source: source,
          variables: {'12': _var('count', '12', 4)},
          cursor: 5,
        ),
      );
      await tester.pumpAndSettle();
      expect(_shown(tester, 'de', 'hex0'), _three);
    });
  });
}
