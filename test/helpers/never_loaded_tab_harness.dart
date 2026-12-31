// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/unloaded_tab_load.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/waveform/streaming_vcd_service.dart';

import 'in_memory_workspace_service.dart';
import 'product_telemetry_config.dart';

/// A workspace that keeps a sidecar for the tabs a test names, as the real
/// one does for a tab whose session was saved beside the workspace.
class SidecarWorkspaceService extends InMemoryWorkspaceService {
  /// Sidecar paths by tab id.
  final Map<String, String> sidecars = <String, String>{};

  /// The tab ids asked about, in order: one per load that got under way.
  final List<String> asked = <String>[];

  /// While set, every answer waits for it: a load that has started and has
  /// not got far, held there for as long as the test needs.
  Completer<void>? hold;

  @override
  Future<String?> sidecarPathFor(
    String tabId, {
    String extension = '.wavecrux',
  }) async {
    asked.add(tabId);
    await hold?.future;
    return sidecars[tabId];
  }
}

/// A per-tab source that opens a real VCD with the production streaming
/// reader and records every open in [opens]. Like the real notifier, an open
/// first clears the tab's rows and cursors and goes to loading, so two opens
/// that overlap behave as they do in the app: the later one empties what the
/// earlier one restored.
class CountingVcdSourceNotifier extends WaveformSourceNotifier {
  /// Creates a notifier that appends to [opens] and waits on [gate].
  CountingVcdSourceNotifier(this.opens, this.gate);

  /// Every path opened, in order, across every tab.
  final List<String> opens;

  /// Holds opens in their loading state while the test needs them there.
  final OpenGate gate;

  @override
  AsyncValue<WaveformDataSource?> build() =>
      const AsyncData<WaveformDataSource?>(null);

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    opens.add(path);
    currentFilePath = path;
    ref.read(signalGroupsProvider.notifier).clear();
    ref.read(cursorStateProvider.notifier).clearAll();
    state = const AsyncLoading<WaveformDataSource?>();
    await gate.hold?.future;
    final source = StreamingVcdService();
    await source.openFile(path);
    await source.streamEndedFuture;
    addTearDown(source.close);
    state = AsyncData<WaveformDataSource?>(source);
  }
}

/// While [hold] is set, every [CountingVcdSourceNotifier.openFile] waits for
/// it after going to loading: an open that is under way and not finished.
class OpenGate {
  /// The open's hold, or null to let opens run.
  Completer<void>? hold;
}

/// The real workspace and tab container manager, a VCD reader that counts its
/// opens, and a workspace that can keep sidecars: what a link or a cross-probe
/// meets when it focuses a tab restored at launch that was never loaded.
class NeverLoadedTabHarness {
  NeverLoadedTabHarness._(
    this.root,
    this.tcm,
    this.workspace,
    this.dir,
    this.opens,
    this.openGate,
  );

  /// Builds the harness. With [orgTemplate], the organization publishes the
  /// session template [writeOrgTemplate] writes.
  static Future<NeverLoadedTabHarness> create({
    bool orgTemplate = false,
    List<Override> extra = const [],
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final dir = Directory(
      Directory.systemTemp
          .createTempSync('never_loaded_tab_')
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final template = orgTemplate ? writeOrgTemplate(dir) : null;
    final opens = <String>[];
    final gate = OpenGate();
    final workspace = SidecarWorkspaceService();
    final tcm = TabContainerManager(
      extraTabOverrides: [
        waveformSourceProvider.overrideWith(
          () => CountingVcdSourceNotifier(opens, gate),
        ),
      ],
    );
    final root = ProviderContainer(
      overrides: [
        productTelemetryConfig,
        workspaceServiceProvider.overrideWithValue(workspace),
        workspaceProvider.overrideWith(
          () => WaveCruxWorkspaceNotifier(autoSaveDebounce: Duration.zero),
        ),
        tabContainerManagerProvider.overrideWithValue(tcm),
        if (template != null)
          orgSessionTemplateProvider.overrideWithValue(
            OrgResourceRef(
              resource: OrgShareResource.parse(template)!,
              locked: false,
            ),
          ),
        ...extra,
      ],
    );
    tcm.init(root);
    addTearDown(() {
      tcm.dispose();
      root.dispose();
    });
    await root.read(workspaceProvider.future);
    return NeverLoadedTabHarness._(root, tcm, workspace, dir, opens, gate);
  }

  /// The app's root container.
  final ProviderContainer root;

  /// The tab container manager.
  final TabContainerManager tcm;

  /// The workspace service, whose [SidecarWorkspaceService.sidecars] a test
  /// fills.
  final SidecarWorkspaceService workspace;

  /// A folder of the test's own, removed afterwards.
  final Directory dir;

  /// Every path the tabs' sources opened, in order.
  final List<String> opens;

  /// Holds the tabs' opens in their loading state; see [OpenGate].
  final OpenGate openGate;

  /// The tab's own container.
  ProviderContainer tab(TabId id) => tcm.containerFor(id);

  /// The active tab's id.
  TabId get activeId => root.read(activeTabIdProvider);

  /// How many tabs are open.
  int get tabCount => root.read(tabListProvider).length;

  /// A copy of the VCD fixture at [name] in [dir]: 1 ns timescale, `top.clk`,
  /// `top.rst` and `top.data`, time 0 to 100.
  String copyFixture(String name) {
    final path = p.join(dir.path, name);
    File(
      p.join(
        Directory.current.path,
        'test',
        'fixtures',
        'vcd',
        'scalar_basics.vcd',
      ),
    ).copySync(path);
    return path;
  }

  /// Adds a tab for [path] the way the launch restore does: in the workspace,
  /// never loaded. It becomes the active tab.
  Future<TabId> addUnloadedTab(String path) =>
      root.wavecruxWorkspace.openFile(path);

  /// Adds a tab for [path] and loads it, as File > Open does. It becomes the
  /// active tab.
  Future<TabId> addLoadedTab(String path) async {
    final id = await root.wavecruxWorkspace.openFile(path);
    await tab(id).read(waveformSourceProvider.notifier).openFile(path);
    return id;
  }

  /// Writes a saved session for [id] beside the workspace: [source] with the
  /// one row [signal] and the primary cursor at [cursor].
  String writeSidecar(
    TabId id, {
    required String source,
    required String signal,
    required int cursor,
  }) {
    final path = p.join(dir.path, '${id.value}.wavecrux');
    File(path).writeAsStringSync(
      jsonEncode(<String, Object?>{
        'version': 2,
        'sourceFilePath': source,
        'signals': <Object?>[
          <String, Object?>{
            'kind': 'signal',
            'ref': 'stale',
            'path': signal,
            'name': signal.split('.').last,
          },
        ],
        'cursor': <String, Object?>{'primary': cursor, 'secondary': null},
      }),
    );
    workspace.sidecars[id.value] = path;
    return path;
  }

  /// Does what `app.dart`'s deferred-load listener does for the tabs restored
  /// at launch, [restored]: when one becomes active and its source is neither
  /// loaded nor loading, it starts [loadUnloadedTab] on it and does not wait.
  /// Install it after the tabs exist, as the app does.
  void listenAsDeferredLoad(Map<TabId, String> restored) {
    final sub = root.listen<TabId>(activeTabIdProvider, (_, next) {
      final path = restored[next];
      if (path == null) return;
      final container = tab(next);
      final source = container.read(waveformSourceProvider);
      if (source.isLoading || source.value != null) return;
      unawaited(
        loadUnloadedTab(
          container,
          path,
        ).then<void>((_) {}, onError: (Object _) {}),
      );
    });
    addTearDown(sub.close);
  }

  /// The hierarchical names of the rows [id] shows, in order.
  List<String?> shown(TabId id) => [
    for (final e in tab(id).read(signalGroupsProvider).entries) e.signalPath,
  ];

  /// The primary cursor of [id].
  int? cursor(TabId id) => tab(id).read(cursorStateProvider).primaryCursorTime;
}

/// Writes the organization's session template into [dir]: the one row
/// `top.clk` and the value column off. A tab never gets either on its own,
/// so either one showing is the template.
String writeOrgTemplate(Directory dir) {
  final path = p.join(dir.path, 'house.wavecrux');
  File(path).writeAsStringSync(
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
  return path;
}
