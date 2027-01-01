// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_identity_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';

import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// The real waveform source, counting its opens. With [holdNextOpen] set, the
/// next open, once it has read the file, waits for it before it returns: a
/// reload whose parse is still running.
class _HeldCountingSource extends WaveformSourceNotifier {
  int opens = 0;

  /// Holds the next open; cleared when that open takes it.
  Completer<void>? holdNextOpen;

  /// Completes when an open reaches [holdNextOpen].
  Completer<void> reachedHold = Completer<void>();

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    opens++;
    await super.openFile(path, preserveDecoders: preserveDecoders);
    final hold = holdNextOpen;
    holdNextOpen = null;
    if (hold != null) {
      reachedHold.complete();
      await hold.future;
    }
  }
}

/// [SessionNotifier.reloadCurrentFile] joins a call made while a reload runs.
/// When the file changed again during that reload's parse, the joined call
/// came for the newer bytes, and the reload must read the file once more.
void main() {
  if (!requireWellenFfiLibrary('reload of a file that changes mid-parse')) {
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  late Directory dir;
  late String dump;
  late _HeldCountingSource source;
  late ProviderContainer c;

  // Every open starts an off-thread content hash that ends in a ref.read; let
  // the last one land while the container is alive.
  Future<void> settle() async {
    for (var i = 0; i < 100; i++) {
      if (c.read(waveformIdentityProvider) != null) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('wavecrux_reload_changed_');
    addTearDown(() => dir.deleteSync(recursive: true));
    // test/fixtures/vcd/scalar_basics.vcd: top.clk, top.rst, top.data, time 0
    // to 100.
    dump = p.join(dir.path, 'dump.vcd');
    File('test/fixtures/vcd/scalar_basics.vcd').copySync(dump);

    c =
        ProviderContainer(
            overrides: [
              productTelemetryConfig,
              waveformSourceProvider.overrideWith(
                () => source = _HeldCountingSource(),
              ),
            ],
          )
          ..listen(waveformSourceProvider, (_, _) {})
          ..listen(signalGroupsProvider, (_, _) {})
          ..listen(cursorStateProvider, (_, _) {})
          ..listen(panelLayoutProvider, (_, _) {})
          ..listen(timeMapperProvider, (_, _) {});
    addTearDown(c.dispose);

    await c.read(waveformSourceProvider.notifier).openFile(dump);
    await settle();
    final loaded = c.read(waveformSourceProvider).value!;
    c.read(signalGroupsProvider.notifier)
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
      ..reresolveSignalRefs(loaded);
    c.read(cursorStateProvider.notifier)
      ..placePrimary(20)
      ..placeSecondary(60);
    source.opens = 0;
  });

  List<String?> rows() => [
    for (final e in c.read(signalGroupsProvider).entries) e.signalPath,
  ];

  test('a reload joined after the file changed during its parse reads the '
      'file again, keeping the rows and cursors', () async {
    final notifier = c.read(sessionProvider.notifier);
    final hold = source.holdNextOpen = Completer<void>();
    final first = notifier.reloadCurrentFile();
    await source.reachedHold.future;

    // The simulator writes more of the dump while the reload parses the
    // older bytes, and the watcher's change raises a second reload.
    File(dump).writeAsStringSync('#110\n1!\n', mode: FileMode.append);
    final second = notifier.reloadCurrentFile();

    hold.complete();
    await Future.wait([first, second]);
    await settle();

    expect(source.opens, 2, reason: 'the joined call came for newer bytes');
    expect(
      c.read(waveformSourceProvider).value!.endTime,
      110,
      reason: 'the tab shows the file as it is now',
    );
    expect(rows(), ['top.clk', 'top.data']);
    expect(c.read(cursorStateProvider).primaryCursorTime, 20);
    expect(c.read(cursorStateProvider).secondaryCursorTime, 60);
  });

  test('a reload joined while an open of a partial file fails reads the '
      'finished file, keeping the rows and cursors', () async {
    final notifier = c.read(sessionProvider.notifier);
    final fixture = File('test/fixtures/vcd/scalar_basics.vcd');
    // The simulator has written only the start of the header when the
    // first reload reads the file, so that open fails.
    File(dump).writeAsStringSync('\$date\n');
    final hold = source.holdNextOpen = Completer<void>();
    final first = notifier.reloadCurrentFile();
    await source.reachedHold.future;
    expect(
      c.read(waveformSourceProvider).hasError,
      isTrue,
      reason: 'the partial file does not parse',
    );

    // The dump is finished during that parse, and the watcher's change
    // raises a second reload.
    File(dump).writeAsStringSync('${fixture.readAsStringSync()}#110\n1!\n');
    final second = notifier.reloadCurrentFile();

    hold.complete();
    await Future.wait([first, second]);
    await settle();

    expect(source.opens, 2, reason: 'the joined call came for newer bytes');
    expect(c.read(waveformSourceProvider).hasError, isFalse);
    expect(c.read(waveformSourceProvider).value!.endTime, 110);
    expect(c.read(waveformSourceProvider.notifier).currentFilePath, dump);
    expect(rows(), ['top.clk', 'top.data']);
    expect(c.read(cursorStateProvider).primaryCursorTime, 20);
    expect(c.read(cursorStateProvider).secondaryCursorTime, 60);
  });

  test('a reload joined while an open fails on a file that does not change '
      'reads it once', () async {
    final notifier = c.read(sessionProvider.notifier);
    File(dump).writeAsStringSync('\$date\n');
    final hold = source.holdNextOpen = Completer<void>();
    final first = notifier.reloadCurrentFile();
    await source.reachedHold.future;
    final second = notifier.reloadCurrentFile();

    hold.complete();
    await Future.wait([first, second]);

    expect(source.opens, 1, reason: 'a second read would fail the same way');
    expect(c.read(waveformSourceProvider).hasError, isTrue);
    expect(rows(), ['top.clk', 'top.data']);
    expect(c.read(cursorStateProvider).primaryCursorTime, 20);
    expect(c.read(cursorStateProvider).secondaryCursorTime, 60);
  });

  test('a failed reload nobody joined is not read again', () async {
    final notifier = c.read(sessionProvider.notifier);
    File(dump).writeAsStringSync('\$date\n');
    await notifier.reloadCurrentFile();

    expect(source.opens, 1);
    expect(c.read(waveformSourceProvider).hasError, isTrue);
  });

  test('two reloads for the same change still read the file once', () async {
    final notifier = c.read(sessionProvider.notifier);
    File(dump).writeAsStringSync('#110\n1!\n', mode: FileMode.append);
    final hold = source.holdNextOpen = Completer<void>();
    final first = notifier.reloadCurrentFile();
    await source.reachedHold.future;
    final second = notifier.reloadCurrentFile();

    hold.complete();
    await Future.wait([first, second]);
    await settle();

    expect(source.opens, 1);
    expect(c.read(waveformSourceProvider).value!.endTime, 110);
    expect(rows(), ['top.clk', 'top.data']);
    expect(c.read(cursorStateProvider).primaryCursorTime, 20);
    expect(c.read(cursorStateProvider).secondaryCursorTime, 60);
  });

  test('a file that changes during a reload nobody joined is left to the '
      'file watcher', () async {
    final notifier = c.read(sessionProvider.notifier);
    final hold = source.holdNextOpen = Completer<void>();
    final first = notifier.reloadCurrentFile();
    await source.reachedHold.future;
    File(dump).writeAsStringSync('#110\n1!\n', mode: FileMode.append);

    hold.complete();
    await first;
    await settle();

    expect(source.opens, 1);
    expect(
      c.read(waveformSourceProvider.notifier).isSourceFileReplacedOnDisk(),
      isTrue,
      reason: 'the change is still there for the watcher to report',
    );
  });
}
