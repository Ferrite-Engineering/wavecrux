// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The timeline-overlay host in WaveformViewCenter: a layer whose
// `isVisible` is false reserves no height and is not mounted, a visible
// layer's height is added above the canvas and the signal names, layers
// stack by ascending priority, and a layer that becomes visible is mounted
// on the next frame. Forced Linux: the host sits under MaterialApp's
// Overlay, which these tests lay out as the desktop does.

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/viewer/widgets/signal_list_panel.dart';
import 'package:wavecrux/features/viewer/widgets/time_ruler_widget.dart';
import 'package:wavecrux/features/viewer/widgets/waveform_canvas.dart';
import 'package:wavecrux/features/viewer/widgets/waveform_view_center.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/plugins/extra_timeline_overlays_provider.dart';
import 'package:wavecrux/plugins/timeline_overlay_layer.dart';

class _MockSource extends Mock implements WaveformDataSource {}

class _LoadedSourceNotifier extends WaveformSourceNotifier {
  _LoadedSourceNotifier(this._source);
  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

/// Whether the probe layer has something to show.
class _ProbeFlag extends Notifier<bool> {
  @override
  bool build() => false;

  void show() => state = true;

  void hide() => state = false;
}

final _probeVisibleProvider = NotifierProvider<_ProbeFlag, bool>(
  _ProbeFlag.new,
);

bool _alwaysHidden(WidgetRef ref) => false;

bool _probe(WidgetRef ref) => ref.watch(_probeVisibleProvider);

/// A strip of exactly [height] keyed `layer-<id>`, visible per [visible]
/// (the default `isVisible` when null).
class _StubLayer extends TimelineOverlayLayer {
  const _StubLayer(this.id, this.priority, this.height, {this.visible});

  @override
  final String id;
  @override
  final int priority;
  @override
  final double height;
  final bool Function(WidgetRef ref)? visible;

  @override
  bool isVisible(WidgetRef ref) {
    final v = visible;
    return v == null ? super.isVisible(ref) : v(ref);
  }

  @override
  Widget build(BuildContext context) =>
      SizedBox(key: Key('layer-$id'), height: height);
}

Variable _v(String name) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.unknown,
  signalRef: 'ref_$name',
  scopePath: 'top',
);

_MockSource _source() {
  final source = _MockSource();
  when(() => source.startTime).thenReturn(0);
  when(() => source.endTime).thenReturn(1000);
  when(() => source.timescale).thenReturn(null);
  when(() => source.rootScopes).thenReturn([
    Scope(
      name: 'top',
      path: 'top',
      type: ScopeType.module,
      variables: [_v('clk')],
    ),
  ]);
  when(() => source.findVariables(any())).thenReturn([_v('clk')]);
  when(() => source.isSignalLoaded(any())).thenReturn(false);
  when(() => source.loadSignal(any())).thenAnswer((_) async {});
  when(() => source.changesInRange(any(), any(), any())).thenReturn([]);
  return source;
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  List<TimelineOverlayLayer> layers, {
  bool withSignals = true,
}) async {
  final container = ProviderContainer(
    overrides: <Override>[
      extraTimelineOverlaysProvider.overrideWithValue(layers),
      if (withSignals)
        waveformSourceProvider.overrideWith(
          () => _LoadedSourceNotifier(_source()),
        ),
    ],
  );
  addTearDown(container.dispose);
  if (withSignals) {
    container.read(signalGroupsProvider.notifier).addSignal(_v('clk'));
  }
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        home: Scaffold(body: WaveformViewCenter(onCompareWith: () {})),
      ),
    ),
  );
  await tester.pump();
  return container;
}

double _top(WidgetTester tester, Finder finder) =>
    tester.getTopLeft(finder).dy -
    tester.getTopLeft(find.byType(WaveformViewCenter)).dy;

final _linux = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  setUpAll(() => registerFallbackValue(const SignalFilter()));

  group('timeline overlay host', () {
    testWidgets(
      'a hidden layer reserves no height and is not mounted',
      (tester) async {
        await _pump(tester, const [
          _StubLayer('hidden', 150, 12, visible: _alwaysHidden),
        ]);
        expect(find.byKey(const Key('layer-hidden')), findsNothing);
        // The cocotb strip renders nothing without a log, so the names and
        // the canvas start right below the ruler.
        expect(_top(tester, find.byType(SignalListPanel)), timeRulerHeight);
        expect(_top(tester, find.byType(WaveformCanvas)), timeRulerHeight);
        expect(tester.takeException(), isNull);
      },
      variant: _linux,
    );

    testWidgets(
      'visible layers add their heights and stack by ascending priority',
      (tester) async {
        await _pump(tester, const [
          _StubLayer('late', 300, 10),
          _StubLayer('hidden', 150, 12, visible: _alwaysHidden),
          _StubLayer('early', 50, 6),
        ]);
        expect(find.byKey(const Key('layer-hidden')), findsNothing);
        // Mounted twice: in the canvas column, and invisibly in the names
        // column to reserve the same height there.
        expect(find.byKey(const Key('layer-early')), findsNWidgets(2));
        expect(find.byKey(const Key('layer-late')), findsNWidgets(2));
        final early = find.byKey(const Key('layer-early')).last;
        final late = find.byKey(const Key('layer-late')).last;
        expect(_top(tester, early), timeRulerHeight);
        expect(_top(tester, late), timeRulerHeight + 6);
        expect(_top(tester, find.byType(WaveformCanvas)), timeRulerHeight + 16);
        expect(
          _top(tester, find.byType(SignalListPanel)),
          timeRulerHeight + 16,
        );
        expect(tester.takeException(), isNull);
      },
      variant: _linux,
    );

    testWidgets(
      'a layer that becomes visible is mounted and its height reserved',
      (tester) async {
        final c = await _pump(tester, const [
          _StubLayer('probe', 150, 12, visible: _probe),
        ]);
        expect(find.byKey(const Key('layer-probe')), findsNothing);
        expect(_top(tester, find.byType(WaveformCanvas)), timeRulerHeight);

        c.read(_probeVisibleProvider.notifier).show();
        await tester.pump();
        expect(find.byKey(const Key('layer-probe')), findsNWidgets(2));
        expect(_top(tester, find.byType(WaveformCanvas)), timeRulerHeight + 12);
        expect(
          _top(tester, find.byType(SignalListPanel)),
          timeRulerHeight + 12,
        );

        c.read(_probeVisibleProvider.notifier).hide();
        await tester.pump();
        expect(find.byKey(const Key('layer-probe')), findsNothing);
        expect(_top(tester, find.byType(WaveformCanvas)), timeRulerHeight);
        expect(tester.takeException(), isNull);
      },
      variant: _linux,
    );

    testWidgets(
      'without a file: a hidden layer is not mounted, a visible one is',
      (tester) async {
        await _pump(tester, withSignals: false, const [
          _StubLayer('hidden', 150, 12, visible: _alwaysHidden),
          _StubLayer('shown', 200, 10),
        ]);
        expect(find.byKey(const Key('layer-hidden')), findsNothing);
        expect(find.byKey(const Key('layer-shown')), findsOneWidget);
        expect(
          _top(tester, find.byKey(const Key('layer-shown'))),
          // Below the pattern-search toolbar and the ruler.
          tester.getBottomLeft(find.byType(TimeRulerWidget)).dy -
              tester.getTopLeft(find.byType(WaveformViewCenter)).dy,
        );
        expect(tester.takeException(), isNull);
      },
      variant: _linux,
    );
  });
}
