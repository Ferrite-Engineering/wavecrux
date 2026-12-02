// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/stage_widget_category.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/stage_signal_snapshot.dart';
import 'package:wavecrux/features/stage/widgets/boards/alhambra_ii_stage_widget.dart';
import 'package:wavecrux/services/stage/board_auto_bind_service.dart';
import 'package:wavecrux/services/waveform/wellen_provider.dart';

import '../../../../helpers/wellen_ffi_library_gate.dart';
import '_board_test_helpers.dart';

/// The CSU Night 2 demo trace, when the edacrux checkout sits beside this one.
const _demoVcd = String.fromEnvironment('ALHAMBRA_DEMO_VCD');

void main() {
  const board = AlhambraIIStageWidget();

  test('definition: 8 LEDs and 2 buttons, unique in-range slots', () {
    expect(board.id, 'alhambra_ii');
    expect(board.category, StageWidgetCategory.board);
    expect(board.slots, hasLength(10));
    final names = board.slots.map((s) => s.name).toSet();
    expect(names, {for (var i = 0; i < 8; i++) 'led$i', 'sw1', 'sw2'});
    for (final s in board.slots) {
      expect(s.x + s.width, lessThanOrEqualTo(1.001));
      expect(s.y + s.height, lessThanOrEqualTo(1.001));
    }
    final led0 = board.slots.firstWhere((s) => s.name == 'led0');
    final led7 = board.slots.firstWhere((s) => s.name == 'led7');
    expect(led0.x, greaterThan(led7.x), reason: 'LED7 left, LED0 right');
  });

  group('renderer', () {
    setUp(useBuiltinStageWidgets);
    tearDown(clearStageRegistries);

    for (final locale in ['en', 'zh', 'ja', 'ko']) {
      testWidgets('renders without exception in $locale', (tester) async {
        await tester.pumpWidget(
          wrapBoardWidget(
            const AlhambraIIStageRenderer(
              instance: StageInstance(id: 'a', widgetId: 'alhambra_ii'),
            ),
            locale: Locale(locale),
            size: const Size(600, 440),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('lit LEDs and a pressed button', (tester) async {
      const on = StageSignalSnapshot.value(rawValue: '1', bitWidth: 1);
      const off = StageSignalSnapshot.value(rawValue: '0', bitWidth: 1);
      await tester.pumpWidget(
        wrapBoardWidget(
          const AlhambraIIStageRenderer(
            instance: StageInstance(
              id: 'a',
              widgetId: 'alhambra_ii',
              signalBindings: {
                'led0': StageSignalBinding(signalRef: 'l0'),
                'led1': StageSignalBinding(signalRef: 'l1'),
                'led2': StageSignalBinding(signalRef: 'l2'),
                'led5': StageSignalBinding(signalRef: 'l5'),
                'sw1': StageSignalBinding(signalRef: 's1'),
                'sw2': StageSignalBinding(signalRef: 's2'),
              },
            ),
          ),
          snapshots: {
            'l0': on,
            'l1': off,
            'l2': on,
            'l5': on,
            's1': on,
            's2': off,
          },
          size: const Size(600, 440),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  if (_demoVcd.isEmpty || !File(_demoVcd).existsSync()) return;
  if (!requireWellenFfiLibrary('alhambra demo trace')) return;

  test('Auto-bind fills every slot from the demo trace', () async {
    final provider = WellenProvider();
    await provider.openFile(_demoVcd);
    final vars = {
      for (final v in provider.findVariables(const SignalFilter()))
        v.fullPath: v,
    };
    final result = const BoardAutoBindService().autoBind(
      widget: board,
      availableSignals: vars,
    );
    for (final e in result.candidates.entries) {
      // ignore: avoid_print
      print(
        '${e.key} <- ${e.value.binding?.signalRef} (${e.value.matchReason})',
      );
    }
    expect(
      {
        for (final e in result.candidates.entries)
          if (e.value.binding != null) e.key,
      },
      board.slots.map((s) => s.name).toSet(),
    );
    provider.close();
  });
}
