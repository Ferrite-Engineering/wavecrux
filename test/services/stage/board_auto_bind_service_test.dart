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

    test('does not fan out when widths mismatch', () {
      final slots = [for (var i = 0; i < 16; i++) _slot('led$i')];
      final variables = _signalsByPath([
        _v('leds', bitWidth: 8),
      ]);
      final result = _service.computeBindings(
        slots: slots,
        availableSignals: variables,
      );
      // No vector fan-out — falls through to per-slot tier which can't
      // find anything either.
      for (var i = 0; i < 16; i++) {
        expect(
          result.candidates['led$i']!.confidence,
          isNot(BoardAutoBindConfidence.vectorFanOut),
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
