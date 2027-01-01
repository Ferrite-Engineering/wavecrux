// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

// LOCALE_SWEEP_EXEMPT: routing harness for a background tab whose file
// changed, brought to the front by an open of the same file in Auto mode.
// Real FFI parses under `runAsync`, bounded polls on tab and load state; the
// one rendered thing it checks is the Reload banner's key.

import 'dart:async';
import 'dart:io';

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_settings/crux_settings.dart';
import 'package:crux_single_instance/crux_single_instance.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/core/startup_reconcile_provider.dart';
import 'package:wavecrux/domain/enums/device_class.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/wavecrux_tab.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/file_watcher_provider.dart';
import 'package:wavecrux/features/viewer/providers/mobile_memory_guard_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/viewer/screens/viewer_screen.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/panes/pane_container_manager.dart';
import 'package:wavecrux/services/platform/file_handoff.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';

import '../../../helpers/cxp_test_overrides.dart';
import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// A background tab whose file was rewritten comes to the front because the
/// same file is opened again (here a second launch hands it over; Open With
/// and a share take the same `_openOrFocusFile` route). In Auto mode two
/// things then reload it: bringing it to the front (its watcher holds the
/// change), and the open's dedupe, which sees the file replaced on disk. They
/// meet in the real [SessionNotifier.reloadCurrentFile], and the tab must be
/// read once, with its rows and both cursors, and ask nothing.
void main() {
  if (!requireWellenFfiLibrary('a changed background tab opened again')) {
    return;
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  const fixture = 'test/fixtures/vcd/scalar_basics.vcd'; // top: clk/rst/data

  // Only Windows and Linux hand files over by process.
  final linux = TargetPlatformVariant.only(TargetPlatform.linux);

  late Directory scratch;
  late String vcdA;
  late String vcdB;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    scratch = Directory.systemTemp.createTempSync('wavecrux_bg_reload');
    vcdA = p.join(scratch.path, 'a.vcd');
    vcdB = p.join(scratch.path, 'b.vcd');
    File(fixture)
      ..copySync(vcdA)
      ..copySync(vcdB);
  });
  tearDown(() {
    HandedOverFiles.detach();
    scratch.deleteSync(recursive: true);
  });

  testWidgets(
    'Auto mode: a changed background tab that an open brings to the front is '
    'read once, keeping its rows and cursors, with no banner',
    variant: linux,
    (tester) async {
      await tester.runAsync(() async {
        final h = await _Harness.pump(tester);
        h.handOver([vcdA]);
        await _pumpUntil(
          tester,
          () => h.tabs.length == 1 && h.loadedIn(h.activeTabId),
          reason: 'the first hand-over should open the file',
        );
        final a = h.activeTabId;
        h.handOver([vcdB]);
        await _pumpUntil(
          tester,
          () => h.tabs.length == 2 && h.loadedIn(h.activeTabId),
          reason: 'the second file should open in a tab of its own',
        );
        expect(h.activeTabId, isNot(a), reason: 'the first tab is behind');
        expect(h.opens, [vcdA, vcdB]);
        h.opens.clear();

        // The first tab's view: two rows and both cursors.
        final tabA = h.tcm.containerFor(a);
        tabA.read(signalGroupsProvider.notifier)
          ..restoreFromSession(
            SignalGroup(
              entries: [
                SignalEntry.signal(
                  signalRef: 'stale',
                  signalPath: 'top.clk',
                  displayName: 'clk',
                ),
                SignalEntry.signal(
                  signalRef: 'stale',
                  signalPath: 'top.data',
                  displayName: 'data',
                ),
              ],
            ),
          )
          ..reresolveSignalRefs(tabA.read(waveformSourceProvider).value!);
        tabA.read(cursorStateProvider.notifier)
          ..placePrimary(20)
          ..placeSecondary(60);
        await _settle(tester);

        // The simulator rewrites the first tab's dump while it is behind, and
        // its watcher holds the change until the tab is in front.
        File(vcdA).writeAsStringSync('#110\n1!\n', mode: FileMode.append);
        (tabA.read(fileWatcherProvider.notifier) as _FakeWatcher).emit(
          const FileWatchChanged(),
        );
        await _settle(tester);
        expect(h.opens, isEmpty, reason: 'nothing while the tab is behind');

        // Each open of the file waits before it starts reading, as a
        // platform call ahead of the read does on macOS: the dedupe's check
        // then runs while the first reload has started and is not loading.
        final gate = h.gate = Completer<void>();
        h.handOver([vcdA]);
        await _pumpUntil(
          tester,
          () => h.activeTabId == a && h.opens.isNotEmpty,
          reason: 'the tab should come to the front and start its reload',
        );
        await _settle(tester);
        gate.complete();
        h.gate = null;
        await _pumpUntil(
          tester,
          () =>
              h.loadedIn(a) &&
              !tabA.read(waveformSourceProvider).isLoading &&
              tabA.read(waveformSourceProvider).value!.endTime == 110,
          reason: 'the tab should be read again',
        );
        await _settle(tester);

        expect(
          h.opens,
          [vcdA],
          reason: 'bringing it forward and the dedupe reload it once',
        );
        expect(h.rows(a), ['top.clk', 'top.data']);
        expect(tabA.read(cursorStateProvider).primaryCursorTime, 20);
        expect(tabA.read(cursorStateProvider).secondaryCursorTime, 60);
        expect(find.byKey(kCruxReloadPromptKey), findsNothing);
        expect(h.tabs, hasLength(2), reason: 'no second tab for the same file');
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

/// Lets anything still running finish before a test goes on.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump();
  }
}

/// A watcher that touches no file system: the test drives its state.
class _FakeWatcher extends FileWatcherNotifier {
  @override
  FileWatchState build() => const FileWatchIdle();

  // A method, not a setter: a test reads it as an action on the watcher.
  // ignore: use_setters_to_change_properties
  void emit(FileWatchState next) => state = next;
}

/// The real waveform source, recording every open in [opens]. While
/// [gate] returns a completer, an open waits for it before it starts.
class _CountingSource extends WaveformSourceNotifier {
  _CountingSource(this.opens, this.gate);

  final List<String> opens;
  final Completer<void>? Function() gate;

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    opens.add(path);
    await gate()?.future;
    await super.openFile(path, preserveDecoders: preserveDecoders);
  }
}

class _AutoSettings extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async =>
      const AppSettings().copyWith(autoReloadMode: AutoReloadMode.auto);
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

/// The viewer in Auto mode with the real session and waveform source per tab
/// (the source counting its opens) and a watcher the test drives, attached to
/// the files a later launch hands over, as `bootstrap` attaches the running
/// instance.
class _Harness {
  _Harness._() {
    tcm = TabContainerManager(
      extraTabOverrides: [
        sessionAutoSaveProvider.overrideWith(_InertSessionAutoSaveNotifier.new),
        fileWatcherProvider.overrideWith(_FakeWatcher.new),
        waveformSourceProvider.overrideWith(
          () => _CountingSource(opens, () => gate),
        ),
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
        appSettingsProvider.overrideWith(_AutoSettings.new),
      ],
    );
    tcm.init(container);
    pcm.init(container);
    container.read(startupReconcileProvider).complete();
    forwarded = ForwardedDeliveries(_deliveries.stream);
    HandedOverFiles.attach(forwarded.files);
  }

  static Future<_Harness> pump(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final h = _Harness._();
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
    // Auto mode is read from the settings when a change is handled.
    await h.container.read(appSettingsProvider.future);
    return h;
  }

  final StreamController<SingleInstanceDelivery> _deliveries =
      StreamController<SingleInstanceDelivery>();
  late final ForwardedDeliveries forwarded;
  late final TabContainerManager tcm;
  late final PaneContainerManager pcm;
  late final ProviderContainer container;

  /// Every path any tab's source opened, in order.
  final List<String> opens = <String>[];

  /// While set, every open waits for it before it starts.
  Completer<void>? gate;

  /// A later launch hands [paths] over, as the claim delivers them.
  void handOver(List<String> paths) =>
      _deliveries.add(SingleInstanceFiles(paths));

  List<WavecruxTab> get tabs => container.read(tabListProvider);

  TabId get activeTabId => container.read(activeTabIdProvider);

  bool loadedIn(TabId id) =>
      tcm.containerFor(id).read(waveformIsLoadedProvider);

  List<String?> rows(TabId id) => [
    for (final e in tcm.containerFor(id).read(signalGroupsProvider).entries)
      e.signalPath,
  ];

  void dispose() {
    unawaited(forwarded.close());
    unawaited(_deliveries.close());
    tcm.dispose();
    pcm.dispose();
    container.dispose();
  }
}
