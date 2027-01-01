// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The suite's source-changed prompt (the Reload banner) must go away when the
// change it announces is settled some other way: the file is deleted, it is
// reloaded from somewhere other than the banner, its tab closes, or another
// tab takes focus (the banner's Reload acts on the *active* tab). The watcher
// is faked, so no file system event is involved and no GUI is needed.

import 'dart:async';

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_settings/crux_settings.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/file_watcher_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/screens/viewer_screen.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/panes/pane_container_manager.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../../../helpers/product_telemetry_config.dart';

/// A watcher that touches no file system: the test drives its state.
class _FakeWatcher extends FileWatcherNotifier {
  @override
  FileWatchState build() => const FileWatchIdle();

  // A method, not a setter: a test reads it as an action on the watcher.
  // ignore: use_setters_to_change_properties
  void emit(FileWatchState next) => state = next;
}

/// Counts the reloads the screen asks the session for.
int _reloads = 0;

/// The auto-reload mode the test app's settings serve.
AutoReloadMode _mode = AutoReloadMode.prompt;

class _CountingSession extends SessionNotifier {
  @override
  Future<void> reloadCurrentFile() async => _reloads++;
}

class _ModeSettings extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async =>
      const AppSettings().copyWith(autoReloadMode: _mode);
}

class _InertSessionAutoSaveNotifier extends SessionAutoSaveNotifier {
  @override
  void build() {}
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

class _Scope extends StatefulWidget {
  const _Scope({required this.child});
  final Widget child;

  @override
  State<_Scope> createState() => _ScopeState();
}

class _ScopeState extends State<_Scope> {
  late final TabContainerManager _tcm;
  late final PaneContainerManager _pcm;
  late final ProviderContainer container;

  @override
  void initState() {
    super.initState();
    _tcm = TabContainerManager(
      extraTabOverrides: <Override>[
        fileWatcherProvider.overrideWith(_FakeWatcher.new),
        sessionAutoSaveProvider.overrideWith(_InertSessionAutoSaveNotifier.new),
        sessionProvider.overrideWith(_CountingSession.new),
      ],
    );
    _pcm = PaneContainerManager();
    container = ProviderContainer(
      overrides: [
        productTelemetryConfig,
        tabContainerManagerProvider.overrideWithValue(_tcm),
        paneContainerManagerProvider.overrideWithValue(_pcm),
        workspaceServiceProvider.overrideWithValue(_InMemoryWorkspaceService()),
        appSettingsProvider.overrideWith(_ModeSettings.new),
      ],
    );
    _tcm.init(container);
    _pcm.init(container);
    unawaited(container.wavecruxWorkspace.newTab(displayName: 'First'));
  }

  @override
  void dispose() {
    _tcm.dispose();
    _pcm.dispose();
    container.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      UncontrolledProviderScope(container: container, child: widget.child);
}

Widget _app({Locale? locale}) => _Scope(
  child: MaterialApp(
    localizationsDelegates: L10N.localizationsDelegates,
    supportedLocales: L10N.supportedLocales,
    locale: locale,
    home: const ViewerScreen(),
  ),
);

const _sweep = <Locale>[
  Locale('en'),
  Locale('zh', 'CN'),
  Locale('ja'),
  Locale('ko'),
];

ProviderContainer _root(WidgetTester tester) => ProviderScope.containerOf(
  tester.element(find.byType(ViewerScreen)),
  listen: false,
);

_FakeWatcher _watcherOf(WidgetTester tester, TabId id) =>
    _root(tester)
            .read(tabContainerManagerProvider)
            .containerFor(id)
            .read(fileWatcherProvider.notifier)
        as _FakeWatcher;

/// Opens a second tab (which becomes active) and returns (first, second).
Future<(TabId, TabId)> _twoTabs(WidgetTester tester) async {
  final root = _root(tester);
  final first = root.read(activeTabIdProvider);
  await root.wavecruxWorkspace.newTab(displayName: 'Second');
  await tester.pumpAndSettle();
  final second = root.read(activeTabIdProvider);
  expect(second, isNot(first));
  return (first, second);
}

final Finder _banner = find.byKey(kCruxReloadPromptKey);

void main() {
  setUp(() {
    _reloads = 0;
    _mode = AutoReloadMode.prompt;
  });

  group('the Reload banner locale sweep', () {
    for (final locale in _sweep) {
      testWidgets('reads its message from the l10n in $locale', (tester) async {
        await tester.pumpWidget(_app(locale: locale));
        await tester.pumpAndSettle();
        final id = _root(tester).read(activeTabIdProvider);

        _watcherOf(tester, id).emit(const FileWatchChanged());
        await tester.pump();

        final l10n = L10N.of(tester.element(find.byType(ViewerScreen)));
        expect(
          find.descendant(
            of: _banner,
            matching: find.text(l10n.fileWatcherFileChanged),
          ),
          findsOneWidget,
        );
        expect(find.text(l10n.fileWatcherReload), findsOneWidget);
        expect(find.text(l10n.fileWatcherIgnore), findsOneWidget);
      });
    }
  });

  group('the Reload banner', () {
    testWidgets("shows when the active tab's file changes", (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final id = _root(tester).read(activeTabIdProvider);

      _watcherOf(tester, id).emit(const FileWatchChanged());
      await tester.pump();

      expect(_banner, findsOneWidget);
    });

    testWidgets('goes away when the file is deleted', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final id = _root(tester).read(activeTabIdProvider);
      final watcher = _watcherOf(tester, id)..emit(const FileWatchChanged());
      await tester.pump();
      expect(_banner, findsOneWidget);

      watcher.emit(const FileWatchDeleted());
      await tester.pumpAndSettle();

      expect(_banner, findsNothing);
    });

    testWidgets('goes away when the file is reloaded without it', (
      tester,
    ) async {
      // A reload from the menu, a WCP `reload`, a session restore or a new
      // open of the same path all end with the watcher restarted on the new
      // load, which returns it to idle.
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final id = _root(tester).read(activeTabIdProvider);
      final watcher = _watcherOf(tester, id)..emit(const FileWatchChanged());
      await tester.pump();
      expect(_banner, findsOneWidget);

      watcher.dismiss();
      await tester.pumpAndSettle();

      expect(_banner, findsNothing);
    });

    testWidgets('goes away when its tab closes', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final (_, second) = await _twoTabs(tester);
      _watcherOf(tester, second).emit(const FileWatchChanged());
      await tester.pump();
      expect(_banner, findsOneWidget);

      await _root(tester).wavecruxWorkspace.closeTab(second);
      await tester.pumpAndSettle();

      expect(_banner, findsNothing);
    });

    testWidgets('stays when a different tab closes', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final (first, second) = await _twoTabs(tester);
      _watcherOf(tester, second).emit(const FileWatchChanged());
      await tester.pump();
      expect(_banner, findsOneWidget);

      await _root(tester).wavecruxWorkspace.closeTab(first);
      await tester.pumpAndSettle();

      expect(_banner, findsOneWidget);
    });

    testWidgets('moves with focus: gone on another tab, back on return', (
      tester,
    ) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final (first, second) = await _twoTabs(tester);
      _watcherOf(tester, second).emit(const FileWatchChanged());
      await tester.pump();
      expect(_banner, findsOneWidget);

      _root(tester).read(activeTabIdProvider.notifier).activate(first);
      await tester.pumpAndSettle();
      // Reload would now act on the first tab, so the banner must not stay.
      expect(_banner, findsNothing);

      _root(tester).read(activeTabIdProvider.notifier).activate(second);
      await tester.pumpAndSettle();
      // The second tab's file still changed on disk: it asks again.
      expect(_banner, findsOneWidget);
    });

    testWidgets('Auto mode: bringing a changed tab forward reloads it once, '
        'with no banner', (tester) async {
      // A change in a background tab waits for the tab to come to the front.
      // In Auto mode it is then reloaded, as a change in the front tab is. An
      // open path that focuses the same tab and reloads it too joins this
      // reload (SessionNotifier.reloadCurrentFile). This test counts the
      // screen's calls only; viewer_screen_background_reload_dedupe_test
      // drives the real session and source through the dedupe open path.
      _mode = AutoReloadMode.auto;
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final (first, second) = await _twoTabs(tester);
      _watcherOf(tester, first).emit(const FileWatchChanged());
      await tester.pump();
      expect(_reloads, 0, reason: 'nothing while the tab is behind');

      _root(tester).read(activeTabIdProvider.notifier).activate(first);
      await tester.pumpAndSettle();

      expect(_reloads, 1);
      expect(_banner, findsNothing);

      // Settled: going away and coming back does not reload it again.
      _root(tester).read(activeTabIdProvider.notifier).activate(second);
      await tester.pumpAndSettle();
      _root(tester).read(activeTabIdProvider.notifier).activate(first);
      await tester.pumpAndSettle();
      expect(_reloads, 1);
    });

    testWidgets('Off mode: bringing a changed tab forward neither reloads nor '
        'asks', (tester) async {
      _mode = AutoReloadMode.off;
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final (first, _) = await _twoTabs(tester);
      _watcherOf(tester, first).emit(const FileWatchChanged());
      await tester.pump();

      _root(tester).read(activeTabIdProvider.notifier).activate(first);
      await tester.pumpAndSettle();

      expect(_reloads, 0);
      expect(_banner, findsNothing);
    });
  });

  group('a file deleted while its tab was in the background', () {
    for (final mode in AutoReloadMode.values) {
      testWidgets('is said once, when the tab comes to the front '
          '(${mode.name} mode)', (tester) async {
        _mode = mode;
        await tester.pumpWidget(_app());
        await tester.pumpAndSettle();
        final (first, second) = await _twoTabs(tester);
        final deleted = L10N
            .of(
              tester.element(find.byType(ViewerScreen)),
            )
            .fileWatcherFileDeleted;
        _watcherOf(tester, first).emit(const FileWatchDeleted());
        await tester.pumpAndSettle();
        expect(
          find.text(deleted),
          findsNothing,
          reason: 'nothing while the tab is behind',
        );

        _root(tester).read(activeTabIdProvider.notifier).activate(first);
        await tester.pumpAndSettle();
        expect(find.text(deleted), findsOneWidget);
        expect(_reloads, 0);
        expect(_banner, findsNothing);

        // Let the notice go, then visit the tab again: it is not said twice.
        await tester.pump(const Duration(seconds: 30));
        await tester.pumpAndSettle();
        expect(find.text(deleted), findsNothing);
        _root(tester).read(activeTabIdProvider.notifier).activate(second);
        await tester.pumpAndSettle();
        _root(tester).read(activeTabIdProvider.notifier).activate(first);
        await tester.pumpAndSettle();
        expect(find.text(deleted), findsNothing);
      });
    }
  });
}
