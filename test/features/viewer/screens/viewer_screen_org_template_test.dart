// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

// LOCALE_SWEEP_EXEMPT: routing harness for the organization session template
// on files opened while the app runs. Real FFI parses under `runAsync`,
// bounded polls on tab and load state; it reads provider state, never
// rendered strings.

import 'dart:convert';
import 'dart:io';

import 'package:crux_material/crux_material.dart';
import 'package:file_picker/file_picker.dart';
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
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/panes/pane_container_manager.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';

import '../../../helpers/cxp_test_overrides.dart';
import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// An organization's session template, applied to a file opened while the
/// app runs, end to end through the viewer: the open routes in
/// `viewer_screen_file_io.dart` (File > Open, the command line and its
/// dedupe), a real parse, and the seed.
///
/// The template turns the value column off and lists `top.clk`, which a
/// fresh tab never does on its own (the value column defaults on, the list
/// starts empty), so either one showing up is the template and nothing else.
void main() {
  if (!requireWellenFfiLibrary('organization session template on open')) {
    return;
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  const vcd = 'test/fixtures/vcd/scalar_basics.vcd'; // top: clk/rst/data

  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

  late Directory scratch;
  late String template;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    scratch = Directory.systemTemp.createTempSync('wavecrux_org_template');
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
  tearDown(() => scratch.deleteSync(recursive: true));

  testWidgets(
    'File > Open gives the new tab the template',
    variant: macOS,
    (tester) async {
      await tester.runAsync(() async {
        final h = await _Harness.pump(tester, template: template);
        await h.fileOpen(tester, vcd);
        await _pumpUntil(
          tester,
          () => h.seeded(h.activeTabId),
          reason: 'the template should land in the tab File > Open made',
        );
        await _settle(tester);
        expect(h.tabs.single.filePath, vcd);
        expect(h.rows(h.activeTabId), ['top.clk']);
        expect(h.panels(h.activeTabId).valueColumnVisible, isFalse);
        expect(
          h.session(h.activeTabId),
          isNull,
          reason: 'the tab stays unsaved: the template is not its session file',
        );
      });
    },
  );

  testWidgets(
    'a session opened with File > Open is the session, never the template',
    variant: macOS,
    (tester) async {
      await tester.runAsync(() async {
        final session = p.join(scratch.path, 'mine.wavecrux');
        File(session).writeAsStringSync(
          jsonEncode(<String, Object?>{
            'version': 1,
            'sourceFilePath': p.absolute(vcd),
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
        await h.fileOpen(tester, session);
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
    'a file that fails to open gets no template',
    variant: macOS,
    (tester) async {
      await tester.runAsync(() async {
        final notes = p.join(scratch.path, 'notes.txt');
        File(notes).writeAsStringSync('not a waveform\n');
        final h = await _Harness.pump(tester, template: template);
        await h.fileOpen(tester, notes);
        await _pumpUntil(
          tester,
          () =>
              h.tabs.length == 1 &&
              h.tcm
                  .containerFor(h.activeTabId)
                  .read(waveformSourceProvider)
                  .hasError,
          reason: 'the parse failure is shown in the tab',
        );
        await _settle(tester);
        expect(h.rows(h.activeTabId), isEmpty);
        expect(h.panels(h.activeTabId).valueColumnVisible, isTrue);
      });
    },
  );

  testWidgets(
    'the command line seeds its new tab, and opening the same file again '
    'focuses it without seeding over what the engineer changed',
    variant: macOS,
    (tester) async {
      await tester.runAsync(() async {
        final request = ValueNotifier<String>('1');
        addTearDown(request.dispose);
        final h = await _Harness.pump(
          tester,
          template: template,
          home: ValueListenableBuilder<String>(
            valueListenable: request,
            builder: (_, r, _) => ViewerScreen(filePath: vcd, openRequest: r),
          ),
        );
        await _pumpUntil(
          tester,
          () => h.tabs.length == 1 && h.seeded(h.activeTabId),
          reason: 'the command-line file should open with the template',
        );
        await _settle(tester);
        final tab = h.activeTabId;
        expect(h.rows(tab), ['top.clk']);

        // The engineer brings the value column back.
        h.tcm
            .containerFor(tab)
            .read(panelLayoutProvider.notifier)
            .setValueColumnVisible(visible: true);

        // The same file arrives again (Open With, a share): the dedupe
        // focuses the tab that has it.
        request.value = '2';
        await tester.pump();
        await _settle(tester);
        expect(h.tabs, hasLength(1), reason: 'the dedupe opens no second tab');
        expect(h.activeTabId, tab);
        expect(h.rows(tab), ['top.clk'], reason: 'no second copy of the row');
        expect(
          h.panels(tab).valueColumnVisible,
          isTrue,
          reason: 'the template is not replayed over the engineer’s change',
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

/// Lets anything still running after an open (a seed, if one were coming)
/// finish before a test asserts that it did not happen.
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

/// The viewer with a policy that names [template], the cold-start restore
/// settled, and File > Open answered by [_pickPath].
class _Harness {
  _Harness._(String template) {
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
        openFilePickerProvider.overrideWithValue(
          ({dialogTitle, type = FileType.any, allowedExtensions}) async {
            final path = _pickPath;
            if (path == null) return null;
            return FilePickerResult([
              PlatformFile(name: p.basename(path), size: 0, path: path),
            ]);
          },
        ),
      ],
    );
    tcm.init(container);
    pcm.init(container);
    container.read(startupReconcileProvider).complete();
  }

  static Future<_Harness> pump(
    WidgetTester tester, {
    required String template,
    Widget home = const ViewerScreen(),
  }) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final h = _Harness._(template);
    addTearDown(h.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: h.container,
        child: MaterialApp(
          localizationsDelegates: L10N.localizationsDelegates,
          supportedLocales: L10N.supportedLocales,
          home: home,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return h;
  }

  late final TabContainerManager tcm;
  late final PaneContainerManager pcm;
  late final ProviderContainer container;

  /// What the File > Open picker returns next.
  String? _pickPath;

  List<WavecruxTab> get tabs => container.read(tabListProvider);

  TabId get activeTabId => container.read(activeTabIdProvider);

  bool loadedIn(TabId id) =>
      tcm.containerFor(id).read(waveformIsLoadedProvider);

  /// The signal paths listed in [id], in order.
  List<String?> rows(TabId id) => [
    for (final e in tcm.containerFor(id).read(signalGroupsProvider).entries)
      e.signalPath,
  ];

  PanelLayoutState panels(TabId id) =>
      tcm.containerFor(id).read(panelLayoutProvider);

  /// Whether both halves of the template have landed in [id]. The restore
  /// lays the rows down before the panels, so polling on either alone can
  /// stop part way through it.
  bool seeded(TabId id) =>
      rows(id).isNotEmpty && !panels(id).valueColumnVisible;

  String? session(TabId id) => tcm.containerFor(id).read(sessionProvider);

  /// File > Open, from the empty canvas's Open File button, choosing [path].
  Future<void> fileOpen(WidgetTester tester, String path) async {
    _pickPath = path;
    await tester.tap(find.byKey(const Key('emptyCanvasOpenFileButton')));
    await tester.pump();
  }

  void dispose() {
    tcm.dispose();
    pcm.dispose();
    container.dispose();
  }
}
