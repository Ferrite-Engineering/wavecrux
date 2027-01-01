// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

// LOCALE_SWEEP_EXEMPT: routing harness for files a later launch hands to the
// running instance on Windows and Linux. Real FFI parses under `runAsync`,
// bounded polls on tab and load state; it reads provider state, never
// rendered strings.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crux_material/crux_material.dart';
import 'package:crux_single_instance/crux_single_instance.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/core/startup_reconcile_provider.dart';
import 'package:wavecrux/domain/enums/device_class.dart';
import 'package:wavecrux/domain/models/wavecrux_tab.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/mobile_memory_guard_provider.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/viewer/screens/viewer_screen.dart';
import 'package:wavecrux/features/workspace/providers/recent_lists.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/panes/pane_container_manager.dart';
import 'package:wavecrux/services/platform/file_handoff.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';

import '../../../helpers/cxp_test_overrides.dart';
import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// Files a later launch hands to the running instance, end to end below the
/// socket: the claim's deliveries → [ForwardedDeliveries] →
/// [HandedOverFiles] → the viewer's File > Open routes → tabs, recents, the
/// organization's session template, and the load error a bad file shows.
///
/// The template turns the value column off and lists `top.clk`, which a fresh
/// tab never does on its own, so either one showing up is the template.
void main() {
  if (!requireWellenFfiLibrary('files handed over by a second launch')) {
    return;
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  const fixture = 'test/fixtures/vcd/scalar_basics.vcd'; // top: clk/rst/data

  // Only Windows and Linux hand files over by process.
  final linux = TargetPlatformVariant.only(TargetPlatform.linux);

  late Directory scratch;
  late String template;
  late String vcdA;
  late String vcdB;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    scratch = Directory.systemTemp.createTempSync('wavecrux_handed_over');
    vcdA = p.join(scratch.path, 'a.vcd');
    vcdB = p.join(scratch.path, 'b.vcd');
    File(fixture)
      ..copySync(vcdA)
      ..copySync(vcdB);
    template = p.join(scratch.path, 'house.wavecrux');
    File(template).writeAsStringSync(
      jsonEncode(<String, Object?>{
        'version': 1,
        'panels': <String, Object?>{'valueColumn': false},
        'signals': <Object?>[
          <String, Object?>{
            'kind': 'signal',
            'ref': 'stale',
            'path': 'top.clk',
            'name': 'clk',
          },
        ],
      }),
    );
  });
  tearDown(() {
    HandedOverFiles.detach();
    scratch.deleteSync(recursive: true);
  });

  testWidgets(
    'files a second launch hands over open in new tabs, each offered the '
    'organization template, the first one active, both in Recent Files',
    variant: linux,
    (tester) async {
      await tester.runAsync(() async {
        final h = await _Harness.pump(tester, template: template);
        h.handOver([vcdA, vcdB]);
        await _pumpUntil(
          tester,
          () =>
              h.tabs.length == 2 &&
              h.tabs.every((t) => h.loadedIn(t.id) && h.seeded(t.id)),
          reason: 'both files should open, load and take the template',
        );
        await _settle(tester);
        expect(h.tabs.map((t) => t.filePath), [vcdA, vcdB]);
        expect(
          h.activeTabId,
          h.tabs.first.id,
          reason: 'the first file ends active, as on the command line',
        );
        expect(h.rows(h.tabs.last.id), ['top.clk']);
        expect(
          h.container.read(recentFiles.provider),
          containsAll(<String>[vcdA, vcdB]),
        );
      });
    },
  );

  testWidgets(
    'a file that is already open is focused, not opened a second time',
    variant: linux,
    (tester) async {
      await tester.runAsync(() async {
        final h = await _Harness.pump(tester, template: template);
        h.handOver([vcdA]);
        await _pumpUntil(
          tester,
          () => h.tabs.length == 1 && h.loadedIn(h.activeTabId),
          reason: 'the first hand-over should open the file',
        );
        h.handOver([vcdB]);
        await _pumpUntil(
          tester,
          () => h.tabs.length == 2 && h.loadedIn(h.activeTabId),
          reason: 'the second file should open in a tab of its own',
        );
        final first = h.tabs.first.id;

        h.handOver([vcdA]);
        await _pumpUntil(
          tester,
          () => h.activeTabId == first,
          reason: 'the tab that has the file should come to the front',
        );
        await _settle(tester);
        expect(h.tabs, hasLength(2), reason: 'no second tab for the same file');
      });
    },
  );

  testWidgets(
    'a session handed over opens as that session, never the template',
    variant: linux,
    (tester) async {
      await tester.runAsync(() async {
        final session = p.join(scratch.path, 'mine.wavecrux');
        File(session).writeAsStringSync(
          jsonEncode(<String, Object?>{
            'version': 1,
            'sourceFilePath': vcdA,
            'signals': <Object?>[
              <String, Object?>{
                'kind': 'signal',
                'ref': 'stale',
                'path': 'top.rst',
                'name': 'rst',
              },
            ],
          }),
        );
        final h = await _Harness.pump(tester, template: template);
        h.handOver([session]);
        await _pumpUntil(
          tester,
          () =>
              h.tabs.length == 1 &&
              h.loadedIn(h.activeTabId) &&
              h.session(h.activeTabId) != null,
          reason: 'the session should open in a tab',
        );
        await _settle(tester);
        expect(h.rows(h.activeTabId), ['top.rst']);
        expect(h.panels(h.activeTabId).valueColumnVisible, isTrue);
      });
    },
  );

  testWidgets(
    'a file that cannot be read opens into the load error File > Open '
    'shows, and the next file still opens',
    variant: linux,
    (tester) async {
      await tester.runAsync(() async {
        final broken = p.join(scratch.path, 'broken.vcd');
        File(broken).writeAsStringSync('this is not a VCD\n');
        final h = await _Harness.pump(tester, template: template);
        h.handOver([broken, vcdA]);
        await _pumpUntil(
          tester,
          () =>
              h.tabs.length == 2 &&
              h.source(h.tabs.first.id).hasError &&
              h.loadedIn(h.tabs.last.id),
          reason: 'the bad file shows its error and the good one opens',
        );
        await _settle(tester);
        expect(h.tabs.first.filePath, broken);
        expect(
          h.rows(h.tabs.first.id),
          isEmpty,
          reason: 'a file that failed to open gets no template',
        );
      });
    },
  );

  testWidgets(
    'files handed over while the startup restore runs wait for it',
    variant: linux,
    (tester) async {
      await tester.runAsync(() async {
        final h = await _Harness.pump(
          tester,
          template: template,
          restored: false,
        );
        h.handOver([vcdA]);
        await _settle(tester);
        expect(h.tabs, isEmpty, reason: 'nothing opens before the restore');

        h.container.read(startupReconcileProvider).complete();
        await _pumpUntil(
          tester,
          () => h.tabs.length == 1 && h.loadedIn(h.activeTabId),
          reason: 'the file opens once the restore has settled',
        );
      });
    },
  );
}

// ── helpers ───────────────────────────────────────────────────────────────────

/// Bounded condition-poll under `runAsync`: real async (FFI isolate parse)
/// makes progress between pumps; returns the moment [ready] is true.
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
}) async {
  for (var i = 0; i < 400; i++) {
    if (ready()) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump();
  }
  fail('timed out: $reason');
}

/// Lets anything still running after an open finish before a test asserts.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump();
  }
}

class _InMemoryWorkspaceService implements WorkspaceService {
  @override
  Future<Workspace> load() async {
    const pane = WorkspacePane(id: PaneId.primary);
    return Workspace(
      tabs: const [],
      panes: const [pane],
      activePaneId: pane.id,
    );
  }

  @override
  Future<void> save(Workspace workspace) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InertMemoryGuardNotifier extends MobileMemoryGuardNotifier {
  @override
  MemoryGuardState build() => const MemoryGuardState();
}

class _InertSessionAutoSaveNotifier extends SessionAutoSaveNotifier {
  @override
  void build() {}
}

/// The viewer with a policy that names [template], attached to the files a
/// later launch hands over, as `bootstrap` attaches the running instance.
class _Harness {
  _Harness._(String template, {required bool restored}) {
    tcm = TabContainerManager(
      extraTabOverrides: [
        sessionAutoSaveProvider.overrideWith(_InertSessionAutoSaveNotifier.new),
      ],
    );
    pcm = PaneContainerManager();
    container = ProviderContainer(
      overrides: [
        ...cxpTestOverrides,
        productTelemetryConfig,
        tabContainerManagerProvider.overrideWithValue(tcm),
        paneContainerManagerProvider.overrideWithValue(pcm),
        workspaceServiceProvider.overrideWithValue(_InMemoryWorkspaceService()),
        deviceClassProvider.overrideWithValue(DeviceClass.desktop),
        mobileMemoryGuardProvider.overrideWith(_InertMemoryGuardNotifier.new),
        orgSessionTemplateProvider.overrideWithValue(
          OrgResourceRef(
            resource: OrgShareResource.parse(template)!,
            locked: false,
          ),
        ),
      ],
    );
    tcm.init(container);
    pcm.init(container);
    if (restored) container.read(startupReconcileProvider).complete();
    forwarded = ForwardedDeliveries(_deliveries.stream);
    HandedOverFiles.attach(forwarded.files);
  }

  static Future<_Harness> pump(
    WidgetTester tester, {
    required String template,
    bool restored = true,
  }) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final h = _Harness._(template, restored: restored);
    addTearDown(h.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: h.container,
        child: const MaterialApp(
          localizationsDelegates: L10N.localizationsDelegates,
          supportedLocales: L10N.supportedLocales,
          home: ViewerScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return h;
  }

  final StreamController<SingleInstanceDelivery> _deliveries =
      StreamController<SingleInstanceDelivery>();
  late final ForwardedDeliveries forwarded;
  late final TabContainerManager tcm;
  late final PaneContainerManager pcm;
  late final ProviderContainer container;

  /// A later launch hands [paths] over, as the claim delivers them.
  void handOver(List<String> paths) =>
      _deliveries.add(SingleInstanceFiles(paths));

  List<WavecruxTab> get tabs => container.read(tabListProvider);

  TabId get activeTabId => container.read(activeTabIdProvider);

  bool loadedIn(TabId id) =>
      tcm.containerFor(id).read(waveformIsLoadedProvider);

  AsyncValue<Object?> source(TabId id) =>
      tcm.containerFor(id).read(waveformSourceProvider);

  List<String?> rows(TabId id) => [
    for (final e in tcm.containerFor(id).read(signalGroupsProvider).entries)
      e.signalPath,
  ];

  PanelLayoutState panels(TabId id) =>
      tcm.containerFor(id).read(panelLayoutProvider);

  /// Whether both halves of the template have landed in [id].
  bool seeded(TabId id) =>
      rows(id).isNotEmpty && !panels(id).valueColumnVisible;

  String? session(TabId id) => tcm.containerFor(id).read(sessionProvider);

  void dispose() {
    unawaited(forwarded.close());
    unawaited(_deliveries.close());
    tcm.dispose();
    pcm.dispose();
    container.dispose();
  }
}
