// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/unloaded_tab_load.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';

import '../../../helpers/in_memory_workspace_service.dart';
import '../../../support/fake_waveform_source.dart';

/// What the workspace answers for a tab's sidecar.
class _SidecarWorkspaceService extends InMemoryWorkspaceService {
  _SidecarWorkspaceService(this._answer);

  final Future<String?> Function() _answer;

  @override
  Future<String?> sidecarPathFor(
    String tabId, {
    String extension = '.wavecrux',
  }) => _answer();
}

/// Records the opens; [fail] makes them fail the way a bad file does (the
/// error lands in state, `openFile` does not throw). With [hold], an open
/// stays loading until it completes.
class _RecordingSource extends WaveformSourceNotifier {
  _RecordingSource(this.opened, {this.fail = false, this.hold});

  final List<String> opened;
  final bool fail;
  final Future<void>? hold;

  @override
  AsyncValue<WaveformDataSource?> build() =>
      const AsyncData<WaveformDataSource?>(null);

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    opened.add(path);
    final hold = this.hold;
    if (hold != null) {
      state = const AsyncLoading<WaveformDataSource?>();
      await hold;
    }
    state = fail
        ? AsyncError<WaveformDataSource?>(
            Exception('not a waveform'),
            StackTrace.empty,
          )
        : AsyncData<WaveformDataSource?>(FakeWaveformSource.reference());
  }
}

/// Records the sidecar restores. A restore makes the tab that session and
/// opens its waveform, as the real one does.
class _RecordingSession extends SessionNotifier {
  _RecordingSession(this.restored);

  final List<String> restored;

  @override
  String? build() => null;

  @override
  Future<void> loadFromPath(String filePath) async {
    restored.add(filePath);
    await ref.read(waveformSourceProvider.notifier).openFile('/work/dump.vcd');
    state = filePath;
  }
}

/// [loadUnloadedTab], which the deferred-load listener (a tab restored at
/// launch) and File > Open's dedupe of an already-active never-loaded tab both
/// load through: the tab's own sidecar when it has one, otherwise its file as
/// a new session that is offered the organization's session template.
void main() {
  late Directory temp;
  late OrgResourceRef house;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('unloaded-tab');
    final template = File(p.join(temp.path, 'house.wavecrux'))
      ..writeAsStringSync(
        jsonEncode(<String, Object?>{
          'version': 1,
          'panels': <String, Object?>{'valueColumn': false},
        }),
      );
    house = OrgResourceRef(
      resource: OrgShareResource.parse(template.path)!,
      locked: false,
    );
  });
  tearDown(() => temp.deleteSync(recursive: true));

  final opened = <String>[];
  final restored = <String>[];
  setUp(() {
    opened.clear();
    restored.clear();
  });

  ProviderContainer tabWith(
    Future<String?> Function() sidecar, {
    bool failOpen = false,
    Future<void>? holdOpen,
  }) {
    final tab = ProviderContainer(
      overrides: [
        tabIdProvider.overrideWithValue(TabId.generate()),
        workspaceServiceProvider.overrideWithValue(
          _SidecarWorkspaceService(sidecar),
        ),
        waveformSourceProvider.overrideWith(
          () => _RecordingSource(opened, fail: failOpen, hold: holdOpen),
        ),
        sessionProvider.overrideWith(() => _RecordingSession(restored)),
        orgSessionTemplateProvider.overrideWithValue(house),
      ],
    );
    addTearDown(tab.dispose);
    return tab;
  }

  bool templated(ProviderContainer tab) =>
      !tab.read(panelLayoutProvider).valueColumnVisible;

  test('a tab with no sidecar opens its file and gets the template', () async {
    final tab = tabWith(() async => null);
    await loadUnloadedTab(tab, '/work/dump.vcd');
    expect(opened, ['/work/dump.vcd']);
    expect(restored, isEmpty);
    expect(templated(tab), isTrue, reason: 'a new session gets the template');
    expect(tab.read(sessionProvider), isNull, reason: 'and stays unsaved');
  });

  test(
    'a tab with a sidecar is its saved session, never the template',
    () async {
      final sidecar = File(p.join(temp.path, 'tab.wavecrux'))
        ..writeAsStringSync('{}');
      final tab = tabWith(() async => sidecar.path);
      await loadUnloadedTab(tab, '/work/dump.vcd');
      expect(restored, [sidecar.path]);
      expect(opened, ['/work/dump.vcd'], reason: 'only the restore opened it');
      expect(templated(tab), isFalse);
    },
  );

  test('a sidecar path with no file behind it is a new session', () async {
    final tab = tabWith(
      () async => p.join(temp.path, 'never-written.wavecrux'),
    );
    await loadUnloadedTab(tab, '/work/dump.vcd');
    expect(restored, isEmpty);
    expect(templated(tab), isTrue);
  });

  test('a workspace that cannot name a sidecar is a new session', () async {
    final tab = tabWith(() async => throw const FileSystemException('no dir'));
    await loadUnloadedTab(tab, '/work/dump.vcd');
    expect(opened, ['/work/dump.vcd']);
    expect(templated(tab), isTrue);
  });

  test('a file that fails to open gets no template', () async {
    final tab = tabWith(() async => null, failOpen: true);
    await loadUnloadedTab(tab, '/work/notes.txt');
    expect(opened, ['/work/notes.txt']);
    expect(templated(tab), isFalse);
  });

  group("startDeferredTabLoad, the deferred-load listener's decision", () {
    test('a tab neither loaded nor loading is loaded through '
        'loadUnloadedTab', () async {
      final tab = tabWith(() async => null);
      final load = startDeferredTabLoad(tab, '/work/dump.vcd');
      expect(load, isNotNull);
      expect(await load, UnloadedTabLoad.newSession);
      expect(opened, ['/work/dump.vcd']);
      expect(templated(tab), isTrue);
    });

    test('a loaded tab is left alone', () async {
      final tab = tabWith(() async => null);
      await tab.read(waveformSourceProvider.notifier).openFile('/work/a.vcd');
      opened.clear();
      expect(startDeferredTabLoad(tab, '/work/dump.vcd'), isNull);
      expect(opened, isEmpty);
      expect(templated(tab), isFalse);
    });

    test('a tab that is loading is left to its own load', () async {
      final hold = Completer<void>();
      final tab = tabWith(() async => null, holdOpen: hold.future);
      final own = tab
          .read(waveformSourceProvider.notifier)
          .openFile('/work/a.vcd');
      expect(tab.read(waveformSourceProvider).isLoading, isTrue);
      expect(startDeferredTabLoad(tab, '/work/dump.vcd'), isNull);
      hold.complete();
      await own;
      expect(opened, ['/work/a.vcd']);
    });

    test('a tab that failed to load is loaded again', () async {
      final tab = tabWith(() async => null, failOpen: true);
      await tab.read(waveformSourceProvider.notifier).openFile('/work/a.vcd');
      opened.clear();
      final load = startDeferredTabLoad(tab, '/work/dump.vcd');
      expect(load, isNotNull);
      await load;
      expect(opened, ['/work/dump.vcd']);
    });
  });

  group('both loaders of a never-loaded tab go through it', () {
    // The deferred-load listener lives in `_WaveCruxAppState`, which no test
    // can pump without the whole application, and `_refreshFocusedExistingTab`
    // is private to the viewer. Their behaviour is the function above; what
    // is left to prove is that each still calls it, inside its own body, not
    // somewhere else in a file that also mentions it.
    String body(String file, String signature) {
      final source = File(file).readAsStringSync();
      final start = source.indexOf(signature);
      expect(start, isNot(-1), reason: '$signature is gone from $file');
      final end = source.indexOf('\n  }\n', start);
      expect(end, isNot(-1), reason: 'no end to $signature in $file');
      return source.substring(start, end);
    }

    test("app.dart's deferred-load listener", () {
      // startDeferredTabLoad holds the listener's decision (loaded or loading:
      // nothing; otherwise loadUnloadedTab), and the never-loaded tab harness
      // calls it too, so the link and cross-probe "loads once" tests run the
      // listener's real decision. This keeps the listener on it: a listener
      // that checked and loaded on its own again would leave those tests
      // green while the race came back.
      final listener = body('lib/app.dart', 'void _ensureTabLoaded(');
      expect(
        listener,
        contains('final load = startDeferredTabLoad(container, path);'),
        reason:
            'a tab restored at launch without a sidecar must be offered the '
            'template, and one with a sidecar must restore it, through the '
            'same decision the harness runs',
      );
      expect(listener, isNot(contains('loadUnloadedTab(')));
      expect(listener, isNot(contains('.openFile(')));
      expect(listener, isNot(contains('loadFromPath(')));
    });

    test('the never-loaded tab harness stands in for the listener with its '
        'decision', () {
      expect(
        body(
          'test/helpers/never_loaded_tab_harness.dart',
          'void listenAsDeferredLoad(',
        ),
        contains('startDeferredTabLoad(tab(next), path)'),
      );
    });

    test("File > Open's dedupe of an already-active never-loaded tab", () {
      expect(
        body(
          'lib/features/viewer/screens/viewer_screen_file_io.dart',
          'Future<void> _refreshFocusedExistingTab(',
        ),
        contains('await loadUnloadedTab(container, path);'),
      );
    });
  });
}
