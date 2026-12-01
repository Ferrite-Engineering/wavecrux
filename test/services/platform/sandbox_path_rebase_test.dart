// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Recent Files on iOS after the app container moves. iOS can give an app a
// new container (`…/Data/Application/<UUID>/`) on an update or a reinstall;
// a trace the app had copied into its own Documents moves with it, but the
// absolute path Recent Files stored still names the old container, so the
// entry read as missing and was dropped when opened. The expected paths
// below are written out by hand from the container layout Apple documents
// (`<container>/Documents/Inbox/…` for a file opened from another app).

@TestOn('vm')
library;

import 'dart:io';

import 'package:crux_workspace/crux_workspace.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/features/workspace/providers/recent_lists.dart';
import 'package:wavecrux/services/platform/sandbox_path_rebase.dart';

const _old = '0A1B2C3D-1111-4222-8333-444455556666';
const _new = '9F8E7D6C-AAAA-4BBB-8CCC-DDDDEEEEFFFF';

const _device = '/private/var/mobile/Containers/Data/Application';
const _simulator =
    '/Users/dev/Library/Developer/CoreSimulator/Devices/'
    'C0FFEE00-1234-4567-89AB-CDEF01234567/data/Containers/Data/Application';

class _MemoryStore implements CruxRecentStore {
  _MemoryStore(this.entries);

  List<String> entries;
  final List<List<String>> saves = [];

  @override
  Future<List<String>> load() async => List<String>.of(entries);

  @override
  Future<void> save(List<String> entries) async {
    saves.add(List<String>.of(entries));
    this.entries = List<String>.of(entries);
  }
}

void main() {
  group('rebaseSandboxPath', () {
    test('moves a device path from the old container to the new one', () {
      expect(
        rebaseSandboxPath(
          '$_device/$_old/Documents/Inbox/trace.vcd',
          '$_device/$_new/Documents',
        ),
        '$_device/$_new/Documents/Inbox/trace.vcd',
      );
    });

    test('moves a simulator path, and a SharedImports copy', () {
      expect(
        rebaseSandboxPath(
          '$_simulator/$_old/Documents/SharedImports/bench.fst',
          '$_simulator/$_new/Documents',
        ),
        '$_simulator/$_new/Documents/SharedImports/bench.fst',
      );
    });

    test('keeps the rest of the path, spaces and nested folders included', () {
      expect(
        rebaseSandboxPath(
          '$_device/$_old/Documents/Inbox/run 2/dump-1.vcd',
          '$_device/$_new/Documents/',
        ),
        '$_device/$_new/Documents/Inbox/run 2/dump-1.vcd',
      );
    });

    test('reads the same container id in another case as the same '
        'container', () {
      expect(
        rebaseSandboxPath(
          '$_device/${_old.toLowerCase()}/Documents/a.vcd',
          '$_device/$_old/Documents',
        ),
        isNull,
      );
    });

    test('returns null for a path already in the current container', () {
      expect(
        rebaseSandboxPath(
          '$_device/$_new/Documents/Inbox/trace.vcd',
          '$_device/$_new/Documents',
        ),
        isNull,
      );
    });

    test('returns null for a path in the container outside Documents', () {
      expect(
        rebaseSandboxPath(
          '$_device/$_old/tmp/com.example-Inbox/trace.vcd',
          '$_device/$_new/Documents',
        ),
        isNull,
      );
      expect(
        rebaseSandboxPath(
          '$_device/$_old/Library/Caches/trace.vcd',
          '$_device/$_new/Documents',
        ),
        isNull,
      );
    });

    test('returns null for the Documents folder itself', () {
      expect(
        rebaseSandboxPath(
          '$_device/$_old/Documents',
          '$_device/$_new/Documents',
        ),
        isNull,
      );
      expect(
        rebaseSandboxPath(
          '$_device/$_old/Documents/',
          '$_device/$_new/Documents',
        ),
        isNull,
      );
    });

    test('returns null for paths that are not in an iOS container', () {
      const current = '$_device/$_new/Documents';
      for (final path in [
        r'C:\Users\dev\Documents\trace.vcd',
        '/Users/dev/Documents/trace.vcd',
        '/Users/dev/Library/Containers/com.example.app/Data/Documents/t.vcd',
        '/home/dev/Documents/trace.vcd',
        '/data/user/0/com.example.app/files/incoming/trace.vcd',
        '/private/var/mobile/Library/Mobile Documents/iCloud~x/t.vcd',
        '$_device/not-a-uuid/Documents/trace.vcd',
        '',
      ]) {
        expect(rebaseSandboxPath(path, current), isNull, reason: path);
      }
    });

    test('returns null when the current folder is not a container Documents '
        'folder', () {
      const stored = '$_device/$_old/Documents/Inbox/trace.vcd';
      expect(rebaseSandboxPath(stored, '/Users/dev/Documents'), isNull);
      expect(rebaseSandboxPath(stored, '$_device/$_new/Library'), isNull);
      expect(
        rebaseSandboxPath(stored, '$_device/$_new/Documents/Inbox'),
        isNull,
      );
    });
  });

  group('recentFilesDocumentsDir', () {
    test('Recent Files reads its list through the rebasing store', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(
        container.read(recentFiles.storeProvider),
        isA<SandboxRebasingRecentStore>(),
      );
    });

    test('asks for a folder on iOS only', () async {
      Future<String> documents() async => '/docs';
      expect(
        await recentFilesDocumentsDir(
          platform: TargetPlatform.iOS,
          isWeb: false,
          documents: documents,
        )(),
        '/docs',
      );
      for (final platform in [
        TargetPlatform.android,
        TargetPlatform.macOS,
        TargetPlatform.windows,
        TargetPlatform.linux,
      ]) {
        expect(
          await recentFilesDocumentsDir(
            platform: platform,
            isWeb: false,
            documents: documents,
          )(),
          isNull,
          reason: platform.name,
        );
      }
      expect(
        await recentFilesDocumentsDir(
          platform: TargetPlatform.iOS,
          isWeb: true,
          documents: documents,
        )(),
        isNull,
      );
    });
  });

  group('Recent Files after the container moves', () {
    final skip = Platform.isWindows
        ? 'iOS container paths are POSIX paths'
        : false;

    late Directory root;
    late String oldDocuments;
    late String newDocuments;

    setUp(() {
      // Removing an entry also drops its bookmark, from the preferences.
      SharedPreferences.setMockInitialValues({});
      root = Directory.systemTemp.createTempSync('sandbox_rebase_');
      addTearDown(() => root.deleteSync(recursive: true));
      final containers = p.join(root.path, 'Containers', 'Data', 'Application');
      oldDocuments = p.join(containers, _old, 'Documents');
      newDocuments = p.join(containers, _new, 'Documents');
      // After the move only the new container exists, with the copy iOS
      // made of a file opened from another app.
      File(p.join(newDocuments, 'Inbox', 'trace.vcd')).createSync(
        recursive: true,
      );
    });

    /// What the user sees: Recent Files read on iOS after the move, then its
    /// first entry opened the way the welcome screen's list opens one (an
    /// entry whose file is not there does not open and is dropped).
    Future<
      ({
        List<String> listed,
        CruxRecentOpenResult opened,
        List<String> after,
        List<String> stored,
      })
    >
    openFirstAfterMove(
      List<String> stored, {
      String? Function(String, String) rebase = rebaseSandboxPath,
    }) async {
      final inner = _MemoryStore(stored);
      final container = ProviderContainer(
        overrides: [
          recentFiles.storeProvider.overrideWithValue(
            SandboxRebasingRecentStore(
              inner,
              documentsDir: recentFilesDocumentsDir(
                platform: TargetPlatform.iOS,
                isWeb: false,
                documents: () async => newDocuments,
              ),
              rebase: rebase,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(recentFiles.provider.notifier);
      await notifier.restored;
      final listed = container.read(recentFiles.provider);
      final opened = await notifier.open(
        listed.first,
        (path) async => cruxRecentEntryExists(path),
      );
      // Let the list's own save land.
      await Future<void>.delayed(Duration.zero);
      return (
        listed: listed,
        opened: opened,
        after: container.read(recentFiles.provider),
        stored: inner.entries,
      );
    }

    void expectMovedAndOpened(
      ({
        List<String> listed,
        CruxRecentOpenResult opened,
        List<String> after,
        List<String> stored,
      })
      outcome,
      String moved,
    ) {
      expect(outcome.listed.first, moved);
      expect(outcome.opened, CruxRecentOpenResult.opened);
      expect(outcome.after.first, moved);
      expect(outcome.stored.first, moved);
    }

    test('an imported trace opens from its new container and the list is '
        'rewritten, not dropped', () async {
      final elsewhere = p.join(root.path, 'elsewhere', 'bench.fst');
      File(elsewhere).createSync(recursive: true);
      final gone = p.join(oldDocuments, 'Inbox', 'deleted.vcd');
      final outcome = await openFirstAfterMove([
        p.join(oldDocuments, 'Inbox', 'trace.vcd'),
        elsewhere,
        gone,
      ]);
      final moved = p.join(newDocuments, 'Inbox', 'trace.vcd');
      expectMovedAndOpened(outcome, moved);
      // A file outside the container keeps its path (and its bookmark); a
      // copy that is gone from the new container too is left for the list
      // to grey.
      expect(outcome.after, [moved, elsewhere, gone]);
      expect(outcome.stored, [moved, elsewhere, gone]);
    }, skip: skip);

    test('a moved entry that meets the same file opened since is listed '
        'once', () async {
      final moved = p.join(newDocuments, 'Inbox', 'trace.vcd');
      final outcome = await openFirstAfterMove([
        moved,
        p.join(oldDocuments, 'Inbox', 'trace.vcd'),
      ]);
      expect(outcome.listed, [moved]);
    }, skip: skip);

    test('a list with nothing to move is read and left as stored', () async {
      final here = p.join(newDocuments, 'Inbox', 'trace.vcd');
      final inner = _MemoryStore([here]);
      final store = SandboxRebasingRecentStore(
        inner,
        documentsDir: () async => newDocuments,
      );
      expect(await store.load(), [here]);
      expect(inner.saves, isEmpty);
    }, skip: skip);

    test('off iOS the list is read unchanged', () async {
      final stale = p.join(oldDocuments, 'Inbox', 'trace.vcd');
      final inner = _MemoryStore([stale]);
      final store = SandboxRebasingRecentStore(
        inner,
        documentsDir: recentFilesDocumentsDir(
          platform: TargetPlatform.android,
          isWeb: false,
          documents: () async => newDocuments,
        ),
      );
      expect(await store.load(), [stale]);
      expect(inner.saves, isEmpty);
    }, skip: skip);

    test('mutation proof: without the rebase the oracle fails, the entry '
        'is dropped', () async {
      final outcome = await openFirstAfterMove([
        p.join(oldDocuments, 'Inbox', 'trace.vcd'),
      ], rebase: (_, _) => null);
      expect(outcome.opened, CruxRecentOpenResult.removed);
      expect(outcome.after, isEmpty);
      expect(
        () => expectMovedAndOpened(
          outcome,
          p.join(newDocuments, 'Inbox', 'trace.vcd'),
        ),
        throwsA(isA<TestFailure>()),
      );
    }, skip: skip);
  });
}
