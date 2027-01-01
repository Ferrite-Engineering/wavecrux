// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_file_watcher/crux_file_watcher.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/viewer/providers/file_watcher_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';

/// A watcher service whose events the test emits; it watches nothing.
class _ScriptedWatcher extends FileWatcherService {
  final StreamController<FileWatchEvent> _events =
      StreamController<FileWatchEvent>.broadcast();

  void emit(FileWatchEvent event) => _events.add(event);

  @override
  Stream<FileWatchEvent> get events => _events.stream;

  @override
  void startWatching(String path) {}

  @override
  void stopWatching() {}

  @override
  void dispose() => unawaited(_events.close());
}

/// A source that "has" [path] open and can finish a reload on demand.
class _PathSource extends WaveformSourceNotifier {
  _PathSource(this._path);
  final String _path;

  @override
  AsyncValue<WaveformDataSource?> build() {
    currentFilePath = _path;
    return const AsyncData<WaveformDataSource?>(null);
  }

  void reload() {
    startReload();
    finishReload();
  }

  void startReload() => state = const AsyncLoading<WaveformDataSource?>();

  void finishReload() => state = const AsyncData<WaveformDataSource?>(null);
}

// ── State class tests ─────────────────────────────────────────────────────────

void main() {
  group('FileWatchIdle', () {
    test('equality: two instances are equal', () {
      expect(const FileWatchIdle(), const FileWatchIdle());
    });

    test('equality: not equal to FileWatchChanged', () {
      expect(const FileWatchIdle(), isNot(const FileWatchChanged()));
    });

    test('equality: not equal to FileWatchDeleted', () {
      expect(const FileWatchIdle(), isNot(const FileWatchDeleted()));
    });

    test('hashCode is consistent', () {
      expect(const FileWatchIdle().hashCode, const FileWatchIdle().hashCode);
    });

    test('hashCode differs from FileWatchChanged', () {
      expect(
        const FileWatchIdle().hashCode,
        isNot(const FileWatchChanged().hashCode),
      );
    });
  });

  group('FileWatchChanged', () {
    test('equality: two instances are equal', () {
      expect(const FileWatchChanged(), const FileWatchChanged());
    });

    test('equality: not equal to FileWatchIdle', () {
      expect(const FileWatchChanged(), isNot(const FileWatchIdle()));
    });

    test('equality: not equal to FileWatchDeleted', () {
      expect(const FileWatchChanged(), isNot(const FileWatchDeleted()));
    });

    test('hashCode is consistent', () {
      expect(
        const FileWatchChanged().hashCode,
        const FileWatchChanged().hashCode,
      );
    });
  });

  group('FileWatchDeleted', () {
    test('equality: two instances are equal', () {
      expect(const FileWatchDeleted(), const FileWatchDeleted());
    });

    test('equality: not equal to FileWatchIdle', () {
      expect(const FileWatchDeleted(), isNot(const FileWatchIdle()));
    });

    test('equality: not equal to FileWatchChanged', () {
      expect(const FileWatchDeleted(), isNot(const FileWatchChanged()));
    });

    test('hashCode is consistent', () {
      expect(
        const FileWatchDeleted().hashCode,
        const FileWatchDeleted().hashCode,
      );
    });
  });

  group('FileWatcherNotifier', () {
    test('initial state is FileWatchIdle', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final state = container.read(fileWatcherProvider);
      expect(state, isA<FileWatchIdle>());
    });

    test('dismiss() sets state to FileWatchIdle', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Read to initialize the notifier.
      container.read(fileWatcherProvider);
      container.read(fileWatcherProvider.notifier).dismiss();

      expect(container.read(fileWatcherProvider), isA<FileWatchIdle>());
    });

    test('dismiss() is idempotent', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(fileWatcherProvider);
      container.read(fileWatcherProvider.notifier)
        ..dismiss()
        ..dismiss();

      expect(container.read(fileWatcherProvider), isA<FileWatchIdle>());
    });

    test('a reload of the file returns a pending change to idle', () async {
      final service = _ScriptedWatcher();
      final previous = fileWatcherServiceFactory;
      fileWatcherServiceFactory = () => service;
      addTearDown(() => fileWatcherServiceFactory = previous);

      final container = ProviderContainer(
        overrides: [
          waveformSourceProvider.overrideWith(
            () => _PathSource('/tmp/dump.vcd'),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(fileWatcherProvider, (_, _) {});

      // The watcher ignores events for a settle window after it starts.
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      service.emit(FileWatchEvent.modified);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(fileWatcherProvider), isA<FileWatchChanged>());

      // The file is reloaded some way other than the banner.
      (container.read(waveformSourceProvider.notifier) as _PathSource).reload();
      await Future<void>.delayed(Duration.zero);

      expect(container.read(fileWatcherProvider), isA<FileWatchIdle>());
    });

    test(
      'a change that lands while the reload is loading survives it',
      () async {
        // The old watch stays live through the load, so a change made while the
        // file is being read (a simulator still writing) is newer than the data
        // the load returns. It must prompt again, not be erased at load end.
        final service = _ScriptedWatcher();
        final previous = fileWatcherServiceFactory;
        fileWatcherServiceFactory = () => service;
        addTearDown(() => fileWatcherServiceFactory = previous);

        final container = ProviderContainer(
          overrides: [
            waveformSourceProvider.overrideWith(
              () => _PathSource('/tmp/dump.vcd'),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.listen(fileWatcherProvider, (_, _) {});

        await Future<void>.delayed(const Duration(milliseconds: 2200));
        final source =
            container.read(waveformSourceProvider.notifier) as _PathSource
              ..startReload();
        await Future<void>.delayed(Duration.zero);
        service.emit(FileWatchEvent.modified);
        await Future<void>.delayed(Duration.zero);
        source.finishReload();
        await Future<void>.delayed(Duration.zero);

        expect(container.read(fileWatcherProvider), isA<FileWatchChanged>());
      },
    );

    test('state is sealed — exhaustive switch compiles', () {
      const FileWatchState state = FileWatchIdle();
      final label = switch (state) {
        FileWatchIdle() => 'idle',
        FileWatchChanged() => 'changed',
        FileWatchDeleted() => 'deleted',
      };
      expect(label, 'idle');
    });
  });
}
