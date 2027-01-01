// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_a11y/crux_a11y_testing.dart';
import 'package:crux_ide_layout/crux_ide_layout.dart' show CruxButton;
import 'package:crux_material/crux_material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/stage/providers/stage_build_progress_provider.dart';
import 'package:wavecrux/features/stage/widgets/stage_instance_progress_overlay.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// A source whose loads finish when the test says, and which records the
/// loads a Cancel stopped.
class _ControlledSource extends Mock
    implements WaveformDataSource, CancellableSignalSource {
  _ControlledSource({Set<String> loaded = const {}}) : _loaded = {...loaded};

  final Set<String> _loaded;
  final Map<String, Completer<void>> _pending = {};
  final List<String> loadCalls = [];
  final List<String> cancelled = [];

  void finish(String ref) {
    _loaded.add(ref);
    _pending.remove(ref)?.complete();
  }

  @override
  bool isSignalLoaded(String signalRef) => _loaded.contains(signalRef);

  @override
  Future<void> loadSignal(String signalRef) {
    loadCalls.add(signalRef);
    return (_pending[signalRef] ??= Completer<void>()).future;
  }

  @override
  void cancelSignalLoads(Iterable<String> signalRefs) {
    for (final r in signalRefs) {
      final c = _pending.remove(r);
      if (c == null) continue;
      cancelled.add(r);
      c.completeError(const SignalLoadCancelledException());
    }
  }

  @override
  List<Scope> get rootScopes => const [];

  @override
  List<Variable> findVariables(SignalFilter filter) => const [];

  @override
  int get startTime => 0;

  @override
  int get endTime => 100;

  @override
  String? valueAt(String signalRef, int time) => '1';
}

class _FixedSourceNotifier extends WaveformSourceNotifier {
  _FixedSourceNotifier(this._source);
  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

const _instance = StageInstance(
  id: 'fb1',
  widgetId: 'framebuffer',
  signalBindings: {
    'pixelClk': StageSignalBinding(signalRef: 'clk'),
    'data': StageSignalBinding(signalRef: 'data'),
  },
);

Future<ProviderContainer> _pump(
  WidgetTester tester,
  WaveformDataSource source, {
  Locale locale = const Locale('en'),
}) async {
  final container = ProviderContainer(
    overrides: [
      waveformSourceProvider.overrideWith(() => _FixedSourceNotifier(source)),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        home: const Scaffold(
          body: SizedBox(
            width: 320,
            height: 200,
            child: Stack(
              children: [
                Positioned.fill(
                  child: StageInstanceProgressOverlay(
                    instance: _instance,
                    widgetName: 'Framebuffer',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
  return container;
}

/// Runs the zero-delay tasks the bound-signal snapshots start their loads
/// from, the load futures, and the frames they cause.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

void main() {
  group('signal loads', () {
    testWidgets('shows loaded of bound while a bound signal loads, then '
        'clears', (tester) async {
      final source = _ControlledSource(loaded: {'clk'});
      await _pump(tester, source);

      expect(find.text('Loading signals: 1 of 2'), findsOneWidget);
      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(bar.value, 0.5);
      expect(source.loadCalls, ['data']);

      source.finish('data');
      await _settle(tester);
      expect(find.byKey(const ValueKey('stageOverlay:loading')), findsNothing);
      expect(find.byType(CruxButton), findsNothing);
    });

    testWidgets('Cancel stops the pending loads and shows the cancelled '
        'state; Retry loads them again', (tester) async {
      final source = _ControlledSource(loaded: {'clk'});
      await _pump(tester, source);

      await tester.tap(find.widgetWithText(CruxButton, 'Cancel'));
      await _settle(tester);
      expect(source.cancelled, ['data']);
      expect(find.text('Signal loading canceled'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);

      await tester.tap(find.widgetWithText(CruxButton, 'Retry'));
      await _settle(tester);
      expect(source.loadCalls, ['data', 'data']);
      expect(find.text('Loading signals: 1 of 2'), findsOneWidget);

      source.finish('data');
      await _settle(tester);
      expect(find.byType(CruxButton), findsNothing);
    });

    testWidgets('Cancel is reached with Tab and pressed with Space', (
      tester,
    ) async {
      final source = _ControlledSource(loaded: {'clk'});
      await _pump(tester, source);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await _settle(tester);
      expect(source.cancelled, ['data']);
      expect(find.widgetWithText(CruxButton, 'Retry'), findsOneWidget);
    });

    testWidgets('each change of state is announced', (tester) async {
      final announcements = AnnouncementRecorder.attach(tester);
      final source = _ControlledSource(loaded: {'clk'});
      await _pump(tester, source);
      await tester.tap(find.widgetWithText(CruxButton, 'Cancel'));
      await _settle(tester);
      await tester.tap(find.widgetWithText(CruxButton, 'Retry'));
      await _settle(tester);
      source.finish('data');
      await _settle(tester);

      expect(announcements.messages, [
        'Framebuffer: loading signals',
        'Framebuffer: canceled',
        'Framebuffer: loading signals',
        'Framebuffer: ready',
      ]);
    });
  });

  group('locale sweep', () {
    for (final locale in const [
      Locale('en'),
      Locale('zh', 'CN'),
      Locale('zh'),
      Locale('ja'),
      Locale('ko'),
    ]) {
      testWidgets('loading and canceled states render in $locale', (
        tester,
      ) async {
        final source = _ControlledSource(loaded: {'clk'});
        await _pump(tester, source, locale: locale);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        await tester.tap(find.byType(CruxButton));
        await _settle(tester);
        expect(find.byType(CruxButton), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('state build', () {
    testWidgets('shows the build percentage; Cancel cancels the token; '
        'Retry asks the widget to build again', (tester) async {
      final source = _ControlledSource(loaded: {'clk', 'data'});
      final container = await _pump(tester, source);
      expect(find.byType(CruxButton), findsNothing);

      var retries = 0;
      final progress = container.read(
        stageBuildProgressProvider(_instance.id).notifier,
      );
      final token = progress.begin(total: 200, onRetry: () => retries++);
      progress.report(token, 50);
      await tester.pump();
      expect(find.text('Preparing the widget: 25%'), findsOneWidget);

      await tester.tap(find.widgetWithText(CruxButton, 'Cancel'));
      await tester.pump();
      expect(token.isCancelled, isTrue);
      expect(find.text('Widget preparation canceled'), findsOneWidget);
      // A cancelled build's late progress changes nothing.
      progress.report(token, 120);
      await tester.pump();
      expect(find.text('Widget preparation canceled'), findsOneWidget);

      await tester.tap(find.widgetWithText(CruxButton, 'Retry'));
      await tester.pump();
      expect(retries, 1);
      expect(find.byType(CruxButton), findsNothing);
    });
  });
}
