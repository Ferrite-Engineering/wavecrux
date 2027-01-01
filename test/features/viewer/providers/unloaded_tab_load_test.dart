// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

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
/// error lands in state, `openFile` does not throw).
class _RecordingSource extends WaveformSourceNotifier {
  _RecordingSource(this.opened, {this.fail = false});

  final List<String> opened;
  final bool fail;

  @override
  AsyncValue<WaveformDataSource?> build() =>
      const AsyncData<WaveformDataSource?>(null);

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    opened.add(path);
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
  }) {
    final tab = ProviderContainer(
      overrides: [
        tabIdProvider.overrideWithValue(TabId.generate()),
        workspaceServiceProvider.overrideWithValue(
          _SidecarWorkspaceService(sidecar),
        ),
        waveformSourceProvider.overrideWith(
          () => _RecordingSource(opened, fail: failOpen),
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
      expect(
        body('lib/app.dart', 'void _ensureTabLoaded('),
        contains('await loadUnloadedTab(container, filePath);'),
        reason:
            'a tab restored at launch without a sidecar must be offered the '
            'template, and one with a sidecar must restore it',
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
