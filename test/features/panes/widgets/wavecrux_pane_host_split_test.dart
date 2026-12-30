// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0
//
// LOCALE_SWEEP_EXEMPT: split geometry and persistence only; the locale sweep
// of this host is in wavecrux_pane_host_test.dart.

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/device_class.dart';
import 'package:wavecrux/domain/models/fold_state.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/panes/widgets/wavecrux_pane_host.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/panes/pane_container_manager.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/workspace/wavecrux_workspace_codec.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';
import 'package:wavecrux/shared/layouts/fold_state_provider.dart';

import '../../../helpers/in_memory_workspace_service.dart';
import '../../../helpers/product_telemetry_config.dart';

// WaveCrux's split row is crux_workspace's CruxResizablePaneRow. The ratio it
// used to keep in widget state is now the workspace's `splitFraction`; a
// workspace saved before that change has no such key and must restore as the
// even split the old row always started from.

/// A workspace document exactly as WaveCrux wrote it before the shared split
/// row: two panes, no `splitFraction`.
const _savedBefore = <String, Object?>{
  'version': 1,
  'tabs': [
    {
      'id': 't1',
      'displayName': 'a.vcd',
      'paneId': 'p1',
      'filePath': '/tmp/a.vcd',
    },
    {
      'id': 't2',
      'displayName': 'b.vcd',
      'paneId': 'p2',
      'filePath': '/tmp/b.vcd',
    },
  ],
  'panes': [
    {'id': 'p1'},
    {'id': 'p2'},
  ],
  'activePaneId': 'p1',
  'extras': <String, Object?>{},
};

class _SeededService extends InMemoryWorkspaceService {
  _SeededService(this._seed);

  final Workspace _seed;
  Workspace? lastSaved;

  @override
  Future<Workspace> load() async => lastSaved ?? _seed;

  @override
  Future<void> save(Workspace workspace) async {
    lastSaved = workspace;
  }
}

Workspace _decode(Map<String, Object?> json) =>
    Workspace.fromJson(json, const WaveCruxWorkspaceCodec());

ProviderContainer _container(_SeededService service) {
  final tcm = TabContainerManager();
  final pcm = PaneContainerManager();
  final container = ProviderContainer(
    overrides: [
      productTelemetryConfig,
      workspaceServiceProvider.overrideWithValue(service),
      workspaceProvider.overrideWith(
        () => WaveCruxWorkspaceNotifier(autoSaveDebounce: Duration.zero),
      ),
      deviceClassProvider.overrideWithValue(DeviceClass.desktop),
      tabContainerManagerProvider.overrideWithValue(tcm),
      paneContainerManagerProvider.overrideWithValue(pcm),
    ],
  );
  tcm.init(container);
  pcm.init(container);
  return container;
}

Future<void> _pump(WidgetTester tester, ProviderContainer container) async {
  await tester.binding.setSurfaceSize(const Size(1400, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await container.read(workspaceProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        home: Scaffold(
          body: WaveCruxPaneHost(
            tabContentBuilder: (context, tab) => const SizedBox.shrink(),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// The first pane's width: the left edge of the divider's hit area.
double _firstPaneWidth(WidgetTester tester) =>
    tester.getTopLeft(find.byKey(const ValueKey('paneSplitter'))).dx;

void main() {
  testWidgets('a workspace saved before the shared row restores the even '
      'split', (tester) async {
    final service = _SeededService(_decode(_savedBefore));
    final container = _container(service);
    addTearDown(container.dispose);

    expect(_decode(_savedBefore).splitFraction, isNull);
    await _pump(tester, container);

    // 1400 less the 12 dp hit area, halved: the old row's 0.5 start.
    expect(_firstPaneWidth(tester), (1400 - 12) / 2);
  });

  testWidgets('a stored ratio is restored, and a drag is saved', (
    tester,
  ) async {
    final service = _SeededService(
      _decode({..._savedBefore, 'splitFraction': 0.25}),
    );
    final container = _container(service);
    addTearDown(container.dispose);
    await _pump(tester, container);

    expect(_firstPaneWidth(tester), closeTo((1400 - 12) * 0.25, 0.01));

    await tester.drag(
      find.byKey(const ValueKey('paneSplitterBar')),
      const Offset(100, 0),
    );
    await tester.pumpAndSettle();

    final saved = service.lastSaved!;
    // The drag recogniser eats its touch slop, so a little under 100 dp.
    expect(
      saved.splitFraction,
      inInclusiveRange(
        (1388 * 0.25 + 70) / 1388,
        (1388 * 0.25 + 100) / 1388,
      ),
    );
    expect(
      saved.toJson(const WaveCruxWorkspaceCodec())['splitFraction'],
      saved.splitFraction,
    );
  });

  testWidgets('unsplitting forgets the ratio', (tester) async {
    final service = _SeededService(
      _decode({..._savedBefore, 'splitFraction': 0.25}),
    );
    final container = _container(service);
    addTearDown(container.dispose);
    await _pump(tester, container);

    await container.wavecruxWorkspace.closeTab(
      container.read(workspaceProvider).requireValue.tabs.last.id,
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('paneSplitter')), findsNothing);
    expect(
      container.read(workspaceProvider).requireValue.splitFraction,
      isNull,
    );
  });

  testWidgets('a book-posture hinge sets the panes and locks the divider', (
    tester,
  ) async {
    final service = _SeededService(
      _decode({..._savedBefore, 'splitFraction': 0.25}),
    );
    final container = _container(service);
    addTearDown(container.dispose);
    await _pump(tester, container);
    expect(_firstPaneWidth(tester), closeTo((1400 - 12) * 0.25, 0.01));

    container
        .read(foldStateProvider.notifier)
        .set(
          const FoldState(
            status: HingeStatus.partiallyOpen,
            crease: Rect.fromLTWH(600, 0, 40, 900),
          ),
        );
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();

    // Each pane on its own page, the crease band as the gap.
    expect(_firstPaneWidth(tester), 600);
    expect(
      tester.getSize(find.byKey(const ValueKey('paneSplitter'))).width,
      40,
    );

    // The divider cannot be dragged off the crease, and nothing is saved.
    await tester.drag(
      find.byKey(const ValueKey('paneSplitter')),
      const Offset(150, 0),
    );
    await tester.pumpAndSettle();
    expect(_firstPaneWidth(tester), 600);
    expect(service.lastSaved, isNull);
  });
}
