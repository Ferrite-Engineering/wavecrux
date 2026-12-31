// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:crux_single_instance/crux_single_instance.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/platform/linux_desktop_identity.dart';
import 'package:wavecrux/services/platform/file_handoff.dart';
import 'package:wavecrux/services/platform/single_instance_handoff.dart';

const _link = 'wavecrux://open?file=a.vcd';

/// A stand-in for the viewer's workspace: what each open was asked for, in
/// order, and the tab it answers.
class _FakeWorkspace {
  final List<String> calls = <String>[];
  final List<int> activated = <int>[];

  /// Paths whose open throws, as a dialog or a parser that fails might.
  final Set<String> throwing = <String>{};

  /// Paths whose open the user declines (no tab).
  final Set<String> declined = <String>{};

  int _nextTab = 1;

  Future<int?> _open(String kind, String path) async {
    calls.add('$kind $path');
    if (throwing.contains(path)) throw StateError('cannot open $path');
    if (declined.contains(path)) return null;
    return _nextTab++;
  }

  Future<void> open(
    List<String> paths, {
    List<(String, Object)>? failures,
  }) => openHandedOverFiles<int>(
    paths,
    openSavedView: (path) => _open('session', path),
    openWaveform: (path) => _open('waveform', path),
    activate: activated.add,
    onFailure: failures == null ? null : (p, e) => failures.add((p, e)),
  );
}

void main() {
  tearDown(() {
    HandedOverFiles.detach();
    debugDefaultTargetPlatformOverride = null;
  });

  group('openHandedOverFiles', () {
    test(
      'a session and a share bundle open as saved views, waveforms and '
      'manifests through the waveform open, in the order handed over',
      () async {
        final ws = _FakeWorkspace();
        await ws.open([
          '/w/a.vcd',
          '/w/b.WaveCrux',
          '/w/c.wavecruxpack',
          '/w/d.crux-project',
          '/w/e.fst',
        ]);
        expect(ws.calls, [
          'waveform /w/a.vcd',
          'session /w/b.WaveCrux',
          'session /w/c.wavecruxpack',
          'waveform /w/d.crux-project',
          'waveform /w/e.fst',
        ]);
      },
    );

    test("several files: the first one's tab ends active, as on the "
        'command line', () async {
      final ws = _FakeWorkspace();
      await ws.open(['/w/a.vcd', '/w/b.vcd']);
      expect(ws.activated, [1]);
    });

    test('one file: its own open activates it; nothing more', () async {
      final ws = _FakeWorkspace();
      await ws.open(['/w/a.vcd']);
      expect(ws.calls, ['waveform /w/a.vcd']);
      expect(ws.activated, isEmpty);
    });

    test('a file whose open fails is reported, and the rest still open; the '
        'first that opened ends active', () async {
      final ws = _FakeWorkspace()..throwing.add('/w/a.vcd');
      final failures = <(String, Object)>[];
      await ws.open(['/w/a.vcd', '/w/b.vcd', '/w/c.vcd'], failures: failures);
      expect(ws.calls, [
        'waveform /w/a.vcd',
        'waveform /w/b.vcd',
        'waveform /w/c.vcd',
      ]);
      expect(failures.map((f) => f.$1), ['/w/a.vcd']);
      expect(ws.activated, [1]);
    });

    test('a declined file opens no tab, and the next one is first', () async {
      final ws = _FakeWorkspace()..declined.add('/w/a.fsdb');
      await ws.open(['/w/a.fsdb', '/w/b.vcd']);
      expect(ws.activated, [1]);
    });

    test('nothing opened: nothing is activated', () async {
      final ws = _FakeWorkspace()..declined.addAll(['/w/a.fsdb', '/w/b.fsdb']);
      await ws.open(['/w/a.fsdb', '/w/b.fsdb']);
      expect(ws.activated, isEmpty);
    });
  });

  test('opensAsSavedView: a session and a pack, in any case; nothing else', () {
    expect(opensAsSavedView('/w/x.wavecrux'), isTrue);
    expect(opensAsSavedView('/w/x.WAVECRUX'), isTrue);
    expect(opensAsSavedView('/w/x.wavecruxpack'), isTrue);
    expect(opensAsSavedView('/w/x.vcd'), isFalse);
    expect(opensAsSavedView('/w/x.crux-project'), isFalse);
    expect(opensAsSavedView('/w/x.wavecrux-workspace'), isFalse);
  });

  group('ForwardedDeliveries', () {
    test('splits links and files, raises the window for every delivery, and '
        'holds both until listened to', () async {
      final source = StreamController<SingleInstanceDelivery>();
      var raised = 0;
      final forwarded = ForwardedDeliveries(
        source.stream,
        onDelivery: () => raised++,
      );
      addTearDown(forwarded.close);

      source
        ..add(const SingleInstanceLink(_link))
        ..add(SingleInstanceFiles(const ['/w/a.vcd', '/w/b.vcd']))
        ..add(const SingleInstanceActivate());
      await Future<void>.delayed(Duration.zero);

      expect(raised, 3, reason: 'each delivery, activate included');
      expect(await forwarded.links.first, _link);
      expect(await forwarded.files.first, ['/w/a.vcd', '/w/b.vcd']);
    });

    test('a later listener picks up what arrived after the last one left, '
        'as a second mount of the app does', () async {
      final source = StreamController<SingleInstanceDelivery>();
      final forwarded = ForwardedDeliveries(source.stream);
      addTearDown(forwarded.close);

      final first = forwarded.files.listen((_) {});
      await first.cancel();
      source.add(SingleInstanceFiles(const ['/w/c.vcd']));
      await Future<void>.delayed(Duration.zero);

      expect(await forwarded.files.first, ['/w/c.vcd']);
    });
  });

  group('HandedOverFiles', () {
    for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
      test('batches are the attached files on $platform', () async {
        debugDefaultTargetPlatformOverride = platform;
        HandedOverFiles.attach(
          Stream.value(['/w/a.vcd']),
        );
        expect(await HandedOverFiles.batches.toList(), [
          ['/w/a.vcd'],
        ]);
      });
    }

    for (final platform in [
      TargetPlatform.macOS,
      TargetPlatform.android,
      TargetPlatform.iOS,
    ]) {
      test('batches stay empty on $platform', () async {
        debugDefaultTargetPlatformOverride = platform;
        HandedOverFiles.attach(Stream.value(['/w/a.vcd']));
        expect(await HandedOverFiles.batches.toList(), isEmpty);
      });
    }

    test("files a second launch hands over reach the viewer's stream, end "
        'to end over the real claim', () async {
      final tmp = Directory.systemTemp.createTempSync('wcfh');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } on FileSystemException {
          // A socket still closing; the directory is in the system temp.
        }
      });
      final dir = '${tmp.path}${Platform.pathSeparator}d';
      final dump = '${tmp.path}${Platform.pathSeparator}a.vcd';
      File(dump).writeAsStringSync(r'$enddefinitions $end');
      SingleInstance instance() => SingleInstance(
        appId: 'wc.test',
        policy: waveCruxSingleInstancePolicy(),
        filePolicy: waveCruxSingleInstanceFilePolicy(),
        directory: dir,
        transport: Platform.isWindows
            ? SingleInstanceTransport.loopbackTcp
            : SingleInstanceTransport.unixSocket,
      );

      final primary =
          await instance().claim(activateIfRunning: true)
              as SingleInstancePrimary;
      addTearDown(primary.close);
      var raised = 0;
      final forwarded = ForwardedDeliveries(
        primary.deliveries,
        onDelivery: () => raised++,
      );
      addTearDown(forwarded.close);
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      HandedOverFiles.attach(forwarded.files);

      final second = await claimSingleInstance(
        desktopApp: kWaveCruxLinuxDesktopApp,
        launchLinks: const [],
        launchArgs: [dump],
        singleInstance: instance(),
      );

      expect(second, isA<SingleInstanceDelivered>());
      expect(
        await HandedOverFiles.batches.first.timeout(const Duration(seconds: 5)),
        [dump],
      );
      expect(raised, 1);
    });
  });
}
