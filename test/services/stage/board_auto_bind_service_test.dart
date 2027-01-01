// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/board_auto_bind_candidate.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/stage_widget_slot.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/stage/widgets/boards/basys3_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/boards/de10_lite_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/boards/nexys_a7_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/primitives/led_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/primitives/toggle_switch_stage_widget.dart';
import 'package:wavecrux/services/stage/board_auto_bind_service.dart';

const _service = BoardAutoBindService();

Variable _v(String name, {int? bitWidth = 1, String scopePath = 'top'}) {
  final ref = scopePath.isEmpty ? name : '$scopePath.$name';
  return Variable(
    name: name,
    varType: VarType.wire,
    direction: VarDirection.unknown,
    signalRef: ref,
    scopePath: scopePath,
    bitWidth: bitWidth,
  );
}

StageWidgetSlot _slot(String name, {String childWidgetId = 'led'}) =>
    StageWidgetSlot(
      name: name,
      childWidgetId: childWidgetId,
      x: 0,
      y: 0,
      width: 0.05,
      height: 0.05,
    );

Map<String, Variable> _signalsByPath(Iterable<Variable> vs) => {
  for (final v in vs) v.fullPath: v,
};

void main() {
  group('BoardAutoBindService — vector fan-out', () {
    test('binds 16 LEDs to a 16-bit leds vector', () {
      final slots = [for (var i = 0; i < 16; i++) _slot('led$i')];
      final variables = _signalsByPath([
        _v('leds', bitWidth: 16),
      ]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      // Every LED slot resolves to a per-bit binding into top.leds.
      for (var i = 0; i < 16; i++) {
        final c = result.candidates['led$i'];
        expect(c, isNotNull);
        expect(c!.confidence, BoardAutoBindConfidence.vectorFanOut);
        expect(c.binding?.signalRef, 'top.leds');
        expect(c.binding?.bitIndex, i);
        expect(c.familyPrefix, 'led');
      }
    });

    test('matches via known alias (led ↔ ld)', () {
      final slots = [for (var i = 0; i < 4; i++) _slot('led$i')];
      final variables = _signalsByPath([
        _v('ld', bitWidth: 4),
      ]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      for (var i = 0; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.vectorFanOut);
        expect(c.binding?.signalRef, 'top.ld');
        expect(c.binding?.bitIndex, i);
      }
    });

    test('a full-width vector only ending in an LED name binds no LED', () {
      // threshold[15:0] has the LED family's width, but it only ends in
      // the alias `ld`: it is not an LED output.
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([_v('threshold', bitWidth: 16)]),
      );
      for (var i = 0; i < 16; i++) {
        final c = result.candidates['led$i']!;
        expect(c.binding, isNull, reason: 'led$i');
        expect(c.confidence, BoardAutoBindConfidence.noMatch, reason: 'led$i');
      }
    });

    test('a narrower vector fans out over the low members only', () {
      final slots = [for (var i = 0; i < 16; i++) _slot('led$i')];
      final variables = _signalsByPath([
        _v('leds', bitWidth: 8),
      ]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      // leds[7:0] drives LED 0..7; LED 8..15 have no bit to show.
      for (var i = 0; i < 8; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.vectorFanOut);
        expect(c.binding?.signalRef, 'top.leds');
        expect(c.binding?.bitIndex, i);
        expect(c.familyPrefix, 'led');
      }
      for (var i = 8; i < 16; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.noMatch, reason: 'led$i');
        expect(c.binding, isNull, reason: 'led$i');
      }
    });
  });

  group('BoardAutoBindService — narrow vectors on one-bit families', () {
    // The edu pack stage-showcase-basys3 (fixtures/reference.vcd) drives
    // four LEDs and reads four switches: led[3:0] and sw[3:0], at the top
    // and again inside the design.
    final packSignals = _signalsByPath([
      _v('led', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('sw', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('btn', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('led', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('sw', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('btn', bitWidth: 4, scopePath: 'tb_basys3.dut'),
    ]);

    for (final prefix in ['led', 'sw']) {
      test('Basys 3: ${prefix}0..3 take tb_basys3.$prefix bits 0..3, '
          'the other twelve stay unbound', () {
        final result = _service.computeBindings(
          slots: const Basys3StageWidget().slots,
          availableSignals: packSignals,
        );
        for (var i = 0; i < 4; i++) {
          final c = result.candidates['$prefix$i']!;
          expect(c.confidence, BoardAutoBindConfidence.vectorFanOut);
          expect(c.binding?.signalRef, 'tb_basys3.$prefix');
          expect(c.binding?.bitIndex, i);
        }
        for (var i = 4; i < 16; i++) {
          final c = result.candidates['$prefix$i']!;
          expect(
            c.confidence,
            BoardAutoBindConfidence.noMatch,
            reason: '$prefix$i',
          );
          expect(c.binding, isNull, reason: '$prefix$i');
        }
      });
    }

    test('a narrow vector only ending in an LED name binds no LED', () {
      // `threshold` ends in the alias `ld` and `irq_enabled` in `led`, but
      // neither is an LED output: each LED stays unbound.
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          _v('threshold', bitWidth: 8),
          _v('irq_enabled', bitWidth: 8),
        ]),
      );
      for (var i = 0; i < 16; i++) {
        final c = result.candidates['led$i']!;
        expect(c.binding, isNull, reason: 'led$i');
        expect(c.confidence, BoardAutoBindConfidence.noMatch, reason: 'led$i');
      }
    });

    test('the pack led beside a wider suffix-only vector: led0..3 take '
        'tb_basys3.led', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          _v('led', bitWidth: 4, scopePath: 'tb_basys3'),
          _v('threshold', bitWidth: 8, scopePath: 'tb_basys3.dut'),
        ]),
      );
      for (var i = 0; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.vectorFanOut);
        expect(c.binding?.signalRef, 'tb_basys3.led', reason: 'led$i');
        expect(c.binding?.bitIndex, i, reason: 'led$i');
      }
      for (var i = 4; i < 16; i++) {
        final c = result.candidates['led$i']!;
        expect(c.binding, isNull, reason: 'led$i');
      }
    });

    test('the family name outranks a wider underscore-suffixed vector', () {
      // debug_led is a fair suffix match, but led is the LED port itself.
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          _v('debug_led', bitWidth: 8, scopePath: 'tb_basys3.dut'),
          _v('led', bitWidth: 4, scopePath: 'tb_basys3'),
        ]),
      );
      for (var i = 0; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.binding?.signalRef, 'tb_basys3.led', reason: 'led$i');
        expect(c.binding?.bitIndex, i, reason: 'led$i');
      }
      for (var i = 4; i < 16; i++) {
        expect(result.candidates['led$i']!.binding, isNull, reason: 'led$i');
      }
    });

    test('an underscore-suffixed narrow vector still fans out', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([_v('gpio_leds', bitWidth: 4)]),
      );
      for (var i = 0; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.vectorFanOut);
        expect(c.binding?.signalRef, 'top.gpio_leds', reason: 'led$i');
        expect(c.binding?.bitIndex, i, reason: 'led$i');
      }
    });

    test('equally named vectors: the shallower scope wins, whatever the '
        'handles and the order', () {
      // In the app a signalRef is an opaque handle (a wellen id, a VCD id
      // code), not the path: the deeper signal here has the shorter handle
      // and comes first.
      Variable opaque(String name, String scopePath, String ref) => Variable(
        name: name,
        varType: VarType.wire,
        direction: VarDirection.unknown,
        signalRef: ref,
        scopePath: scopePath,
        bitWidth: 4,
      );
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          opaque('led', 'tb_basys3.dut', '9'),
          opaque('led', 'tb_basys3', '12'),
        ]),
      );
      for (var i = 0; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.binding?.signalRef, '12', reason: 'led$i');
        expect(c.binding?.bitIndex, i, reason: 'led$i');
      }
    });

    test('equally named vectors at the same depth: the path that sorts '
        'first wins, whatever the order', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          _v('led', bitWidth: 4, scopePath: 'tb_b'),
          _v('led', bitWidth: 4, scopePath: 'tb_a'),
        ]),
      );
      expect(result.candidates['led0']!.binding?.signalRef, 'tb_a.led');
    });

    test('a single one-bit led drives led0 alone, not every LED', () {
      // Each of led0..led15 is one edit from `led`: without the one-bit
      // case the fuzzy tier bound all sixteen to it, and they lit together.
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([_v('led', scopePath: 'tb')]),
      );
      final c0 = result.candidates['led0']!;
      expect(c0.confidence, BoardAutoBindConfidence.vectorFanOut);
      expect(c0.binding?.signalRef, 'tb.led');
      expect(c0.binding?.bitIndex, isNull);
      for (var i = 1; i < 16; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.noMatch, reason: 'led$i');
        expect(c.binding, isNull, reason: 'led$i');
      }
    });

    test('a one-bit signal only ending in the family name is no family '
        'match', () {
      final slots = [for (var i = 0; i < 16; i++) _slot('led$i')];
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: _signalsByPath([_v('status_led')]),
      );
      for (var i = 0; i < 16; i++) {
        expect(result.candidates['led$i']!.binding, isNull, reason: 'led$i');
      }
    });

    test('a one-bit slot never takes a multi-bit signal without a bit', () {
      // lad5 is one edit from led5, but it is four bits wide: bound
      // without a bit index the LED would show only its bit 0.
      final slots = [for (var i = 0; i < 16; i++) _slot('led$i')];
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: _signalsByPath([_v('lad5', bitWidth: 4)]),
      );
      for (var i = 0; i < 16; i++) {
        expect(result.candidates['led$i']!.binding, isNull, reason: 'led$i');
      }
    });

    test('a one-bit slot still takes a one-bit near miss', () {
      final slots = [for (var i = 0; i < 16; i++) _slot('led$i')];
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: _signalsByPath([_v('lad5')]),
      );
      final c = result.candidates['led5']!;
      expect(c.confidence, BoardAutoBindConfidence.fuzzyMatch);
      expect(c.binding?.signalRef, 'top.lad5');
    });

    test('the one-bit child ids are the LED and switch widget ids', () {
      expect(
        BoardAutoBindService.oneBitChildWidgetIds,
        {LedStageWidget.widgetId, ToggleSwitchStageWidget.widgetId},
      );
    });

    test('digit slots are not one-bit: no narrow fan-out over them', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([_v('digit', bitWidth: 2)]),
      );
      for (var i = 0; i < 4; i++) {
        expect(
          result.candidates['digit$i']!.confidence,
          isNot(BoardAutoBindConfidence.vectorFanOut),
          reason: 'digit$i',
        );
      }
    });
  });

  group('BoardAutoBindService — per-bit match', () {
    test('falls back to per-bit when no vector signal exists', () {
      final slots = [for (var i = 0; i < 4; i++) _slot('led$i')];
      final variables = _signalsByPath([
        for (var i = 0; i < 4; i++) _v('led$i'),
      ]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      for (var i = 0; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.exactMatch);
        expect(c.binding?.signalRef, 'top.led$i');
        expect(c.binding?.bitIndex, isNull);
      }
    });

    // The rest of a partly covered family: the expected values are by
    // hand. led4 is one edit from led0 (and led10 two from led[1], led4
    // one from led14, two from ld0), so the fuzzy tier used to bind each
    // uncovered LED to another LED's signal, and it mirrored that LED.

    /// Asserts led0..led15 of [result]: each LED in [bound] takes the
    /// signal at `top.<name>`, every other LED stays unbound.
    void expectOnly(BoardAutoBindResult result, Map<int, String> bound) {
      for (var i = 0; i < 16; i++) {
        final c = result.candidates['led$i']!;
        final name = bound[i];
        if (name == null) {
          expect(c.binding, isNull, reason: 'led$i took ${c.matchReason}');
          expect(c.confidence, BoardAutoBindConfidence.noMatch);
        } else {
          expect(c.binding?.signalRef, 'top.$name', reason: 'led$i');
          expect(c.binding?.bitIndex, isNull, reason: 'led$i');
        }
      }
    }

    test('Basys 3 with one-bit led0..led3: those four bind their own '
        'signals, led4..led15 stay unbound', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 0; i < 4; i++) _v('led$i'),
        ]),
      );
      expectOnly(result, {for (var i = 0; i < 4; i++) i: 'led$i'});
      for (var i = 0; i < 4; i++) {
        expect(
          result.candidates['led$i']!.confidence,
          BoardAutoBindConfidence.exactMatch,
        );
      }
    });

    test('one-bit led_0..led_3 bind led0..led3 only', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 0; i < 4; i++) _v('led_$i'),
        ]),
      );
      expectOnly(result, {for (var i = 0; i < 4; i++) i: 'led_$i'});
    });

    test('one-bit led[0]..led[3] bind led0..led3 only', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 0; i < 4; i++) _v('led[$i]'),
        ]),
      );
      expectOnly(result, {for (var i = 0; i < 4; i++) i: 'led[$i]'});
    });

    test('one-bit sw[0]..sw[3] bind sw0..sw3 by the per-bit tier only', () {
      // sw[0] is two edits from sw0, beyond the one a three-letter name
      // tolerates: only the per-bit tier reads it as switch 0.
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 0; i < 4; i++) _v('sw[$i]'),
        ]),
      );
      for (var i = 0; i < 16; i++) {
        final c = result.candidates['sw$i']!;
        if (i < 4) {
          expect(c.confidence, BoardAutoBindConfidence.exactMatch);
          expect(c.binding?.signalRef, 'top.sw[$i]', reason: 'sw$i');
        } else {
          expect(c.binding, isNull, reason: 'sw$i took ${c.matchReason}');
        }
      }
    });

    test('a lone one-bit led14 drives led14, not led4 or led1', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([_v('led14')]),
      );
      expectOnly(result, {14: 'led14'});
    });

    test('an alias with another index is another LED: ld0..ld3 bind '
        'led0..led3 only', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 0; i < 4; i++) _v('ld$i'),
        ]),
      );
      expectOnly(result, {for (var i = 0; i < 4; i++) i: 'ld$i'});
    });

    test('a display family too: HEX1..HEX5 leave hex0 unbound', () {
      // hex0 is one edit from HEX1, a different display.
      final result = _service.computeBindings(
        slots: const De10LiteStageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 1; i < 6; i++) _v('HEX$i', bitWidth: 8),
        ]),
      );
      expect(result.candidates['hex0']!.binding, isNull);
      for (var i = 1; i < 6; i++) {
        expect(result.candidates['hex$i']!.binding?.signalRef, 'top.HEX$i');
      }
    });
  });

  group('BoardAutoBindService — single-slot match', () {
    test('matches a non-family slot directly', () {
      final slots = [_slot('btnC')];
      final variables = _signalsByPath([_v('btnC')]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      final c = result.candidates['btnC']!;
      expect(c.confidence, BoardAutoBindConfidence.exactMatch);
      expect(c.binding?.signalRef, 'top.btnC');
    });

    test('matches via alias (btn ↔ key)', () {
      final slots = [_slot('btn')];
      final variables = _signalsByPath([_v('key')]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      final c = result.candidates['btn']!;
      expect(c.confidence, BoardAutoBindConfidence.knownAlias);
      expect(c.binding?.signalRef, 'top.key');
    });

    test('returns noMatch when no plausible signal exists', () {
      final slots = [_slot('totally_unique_slot')];
      final variables = _signalsByPath([_v('clock')]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      final c = result.candidates['totally_unique_slot']!;
      expect(c.confidence, BoardAutoBindConfidence.noMatch);
      expect(c.binding, isNull);
    });
  });

  group('BoardAutoBindService — manual bindings preserved', () {
    test('passthrough manual binding stays intact', () {
      final slots = [for (var i = 0; i < 4; i++) _slot('led$i')];
      final variables = _signalsByPath([
        _v('leds', bitWidth: 4),
        _v('special'),
      ]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
        existingBindings: const {
          'led0': StageSignalBinding(signalRef: 'top.special'),
        },
      );
      // led0 stays manually bound to top.special.
      expect(
        result.candidates['led0']!.binding?.signalRef,
        'top.special',
      );
      expect(result.candidates['led0']!.matchReason, 'manually bound');
      // led1..led3 take the vector fan-out from top.leds.
      for (var i = 1; i < 4; i++) {
        final c = result.candidates['led$i']!;
        expect(c.confidence, BoardAutoBindConfidence.vectorFanOut);
        expect(c.binding?.signalRef, 'top.leds');
        expect(c.binding?.bitIndex, i);
      }
    });
  });

  group('BoardAutoBindService — seven-segment display pins', () {
    // The signal names and widths of the edu pack stage-showcase-basys3
    // (fixtures/reference.vcd): a Basys 3 design written against the
    // board's master XDC, so its display ports are seg[6:0] and an[3:0].
    final packSignals = _signalsByPath([
      _v('an', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('seg', bitWidth: 7, scopePath: 'tb_basys3'),
      _v('led', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('btn', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('clk', scopePath: 'tb_basys3'),
      _v('rst_n', scopePath: 'tb_basys3'),
      _v('sw', bitWidth: 4, scopePath: 'tb_basys3'),
      _v('an', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('btn', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('led', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('sw', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('any_rising_edge', scopePath: 'tb_basys3.dut'),
      _v('btn_prev', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('count', bitWidth: 4, scopePath: 'tb_basys3.dut'),
      _v('seg', bitWidth: 7, scopePath: 'tb_basys3.dut'),
      _v('mask', bitWidth: 4, scopePath: 'tb_basys3.press'),
    ]);

    test('Basys 3: seg and an bind to the pack ports, dp stays unbound', () {
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: packSignals,
      );
      final seg = result.candidates['seg']!;
      expect(seg.confidence, BoardAutoBindConfidence.exactMatch);
      expect(seg.binding?.signalRef, endsWith('.seg'));
      final an = result.candidates['an']!;
      expect(an.confidence, BoardAutoBindConfidence.exactMatch);
      expect(an.binding?.signalRef, endsWith('.an'));
      // No dp port in the design: nothing near-miss (an, sw) may stand in
      // for it.
      final dp = result.candidates['dp']!;
      expect(dp.confidence, BoardAutoBindConfidence.noMatch);
      expect(dp.binding, isNull);
    });

    test('Nexys A7: an[7:0], seg[6:0] and dp bind by name', () {
      final result = _service.computeBindings(
        slots: const NexysA7StageWidget().slots,
        availableSignals: _signalsByPath([
          _v('an', bitWidth: 8),
          _v('seg', bitWidth: 7),
          _v('dp'),
        ]),
      );
      expect(result.candidates['an']!.binding?.signalRef, 'top.an');
      expect(result.candidates['seg']!.binding?.signalRef, 'top.seg');
      expect(result.candidates['dp']!.binding?.signalRef, 'top.dp');
    });

    test('a display pin of the wrong width is not bound', () {
      // A 4-bit decoded digit called seg is not a cathode bus, and a
      // multi-bit dp is not a decimal point.
      final result = _service.computeBindings(
        slots: const Basys3StageWidget().slots,
        availableSignals: _signalsByPath([
          _v('seg', bitWidth: 4),
          _v('dp', bitWidth: 4),
        ]),
      );
      expect(result.candidates['seg']!.binding, isNull);
      expect(result.candidates['dp']!.binding, isNull);
    });

    test('a decoded seg value no longer fans out over the digit slots', () {
      final result = _service.computeBindings(
        slots: const NexysA7StageWidget().slots,
        availableSignals: _signalsByPath([_v('seg', bitWidth: 8)]),
      );
      for (var i = 0; i < 8; i++) {
        expect(
          result.candidates['digit$i']!.confidence,
          isNot(BoardAutoBindConfidence.vectorFanOut),
        );
      }
    });

    test('DE10-Lite: HEX0..HEX5 cathode buses bind to the HEX slots', () {
      final result = _service.computeBindings(
        slots: const De10LiteStageWidget().slots,
        availableSignals: _signalsByPath([
          for (var i = 0; i < 6; i++) _v('HEX$i', bitWidth: 8),
        ]),
      );
      for (var i = 0; i < 6; i++) {
        final c = result.candidates['hex$i']!;
        expect(c.confidence, BoardAutoBindConfidence.exactMatch);
        expect(c.binding?.signalRef, 'top.HEX$i');
      }
    });
  });
}
