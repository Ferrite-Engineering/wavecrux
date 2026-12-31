// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:crux_single_instance/crux_single_instance.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/app.dart';
import 'package:wavecrux/core/platform/linux_desktop_identity.dart';
import 'package:wavecrux/services/links/wavecrux_link.dart';
import 'package:wavecrux/services/platform/file_handoff.dart';
import 'package:wavecrux/services/platform/incoming_link_service.dart';
import 'package:wavecrux/services/platform/single_instance_handoff.dart';

const _link = 'wavecrux://open?file=a.vcd';

/// A claim in a private directory of its own, on the transport this host has.
/// The id is short because a Unix socket path must fit `sun_path`.
SingleInstance _instance(String directory) => SingleInstance(
  appId: 'wc.test',
  policy: waveCruxSingleInstancePolicy(),
  directory: directory,
  transport: Platform.isWindows
      ? SingleInstanceTransport.loopbackTcp
      : SingleInstanceTransport.unixSocket,
);

/// The claim as `bootstrap` makes it: links, files of the kinds File > Open
/// offers, and, given [files], files of those kinds only.
SingleInstance _appInstance(String directory, {List<String>? files}) =>
    SingleInstance(
      appId: 'wc.test',
      policy: waveCruxSingleInstancePolicy(),
      filePolicy: files == null
          ? waveCruxSingleInstanceFilePolicy()
          : SingleInstanceFilePolicy(extensions: files),
      directory: directory,
      transport: Platform.isWindows
          ? SingleInstanceTransport.loopbackTcp
          : SingleInstanceTransport.unixSocket,
    );

/// A running instance that takes everything a launch hands over, and what it
/// has been handed so far.
Future<(SingleInstancePrimary, List<SingleInstanceDelivery>)> _running(
  String dir, {
  List<String>? files,
}) async {
  final claim = await _appInstance(
    dir,
    files: files,
  ).claim(activateIfRunning: true);
  final primary = claim as SingleInstancePrimary;
  addTearDown(primary.close);
  final received = <SingleInstanceDelivery>[];
  final sub = primary.deliveries.listen(received.add);
  addTearDown(sub.cancel);
  return (primary, received);
}

/// Waits until [received] holds something, or a few seconds pass.
Future<void> _arrival(List<Object?> received) async {
  for (var i = 0; i < 100 && received.isEmpty; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory tmp;
  late String dir;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('wcsi');
    dir = '${tmp.path}${Platform.pathSeparator}d';
  });

  tearDown(() {
    IncomingLinkService.detachForwardedLinks();
    debugDefaultTargetPlatformOverride = null;
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // A socket still closing; the directory is in the system temp.
    }
  });

  test('the policy is the scheme and the length the parser enforces', () {
    final policy = waveCruxSingleInstancePolicy();
    expect(policy.schemes, {kWaveCruxLinkScheme});
    expect(policy.maxLinkBytes, kWaveCruxLinkMaxLength);
    expect(policy.accepts(_link), isTrue);
    expect(policy.accepts('https://example.com/'), isFalse);
  });

  test(
    'a delivered claim ends the launch: bootstrap reports it headless',
    () async {
      final running = await _instance(dir).claim() as SingleInstancePrimary;
      addTearDown(running.close);
      final received = <String>[];
      final sub = running.links.listen(received.add);
      addTearDown(sub.cancel);

      final ended = await bootstrap(
        args: const [_link],
        singleInstance: _instance(dir),
      );

      expect(
        ended,
        isTrue,
        reason: 'runWaveCrux exits on true, before a window',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(received, [_link]);
    },
  );

  test('runWaveCrux exits the process when the link was delivered', () async {
    final running = await _instance(dir).claim() as SingleInstancePrimary;
    addTearDown(running.close);
    final sub = running.links.listen((_) {});
    addTearDown(sub.cancel);

    int? exitedWith;
    await runWaveCrux(
      args: const [_link],
      singleInstance: _instance(dir),
      exitProcess: (code) async => exitedWith = code,
    );

    expect(exitedWith, 0);
  });

  test('a launch with no link is not delivered anywhere', () async {
    final running = await _instance(dir).claim() as SingleInstancePrimary;
    addTearDown(running.close);

    final claim = await claimSingleInstance(
      desktopApp: kWaveCruxLinuxDesktopApp,
      launchLinks: const [],
      singleInstance: _instance(dir),
    );

    expect(claim, isA<SingleInstanceStandalone>());
  });

  test('two links on one command line are not forwarded', () async {
    final running = await _instance(dir).claim() as SingleInstancePrimary;
    addTearDown(running.close);

    final claim = await claimSingleInstance(
      desktopApp: kWaveCruxLinuxDesktopApp,
      launchLinks: const [_link, _link],
      singleInstance: _instance(dir),
    );

    expect(claim, isA<SingleInstanceStandalone>());
  });

  test('macOS, the web and mobile make no claim', () async {
    // On a Windows or Linux host the real claim would take this machine's
    // lock, so only a host that opens links itself runs the check.
    if (handsLinksToRunningInstance) return;
    expect(
      await claimSingleInstance(
        desktopApp: kWaveCruxLinuxDesktopApp,
        launchLinks: const [_link],
      ),
      isNull,
    );
  });

  for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
    test(
      'a link forwarded to the primary reaches incomingLinks on $platform',
      () async {
        final claim = await _instance(dir).claim();
        expect(claim, isA<SingleInstancePrimary>());
        final primary = claim as SingleInstancePrimary;
        addTearDown(primary.close);

        debugDefaultTargetPlatformOverride = platform;
        IncomingLinkService.attachForwardedLinks(primary.links);
        final arrived = IncomingLinkService.incomingLinks.first;

        final second = await claimSingleInstance(
          desktopApp: kWaveCruxLinuxDesktopApp,
          launchLinks: const [_link],
          singleInstance: _instance(dir),
        );

        expect(second, isA<SingleInstanceDelivered>());
        expect(await arrived.timeout(const Duration(seconds: 5)), _link);
      },
    );
  }

  test('a link forwarded before anyone listens is held, not lost', () async {
    final primary = await _instance(dir).claim() as SingleInstancePrimary;
    addTearDown(primary.close);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    IncomingLinkService.attachForwardedLinks(primary.links);

    final delivered = await claimSingleInstance(
      desktopApp: kWaveCruxLinuxDesktopApp,
      launchLinks: const [_link],
      singleInstance: _instance(dir),
    );

    expect(delivered, isA<SingleInstanceDelivered>());
    expect(
      await IncomingLinkService.incomingLinks.first.timeout(
        const Duration(seconds: 5),
      ),
      _link,
    );
  });

  test('incomingLinks can be listened to again after the first listener '
      'goes, as a second mount of the app does', () async {
    final primary = await _instance(dir).claim() as SingleInstancePrimary;
    addTearDown(primary.close);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    IncomingLinkService.attachForwardedLinks(primary.links);

    // The first app's state listens and is disposed.
    final first = IncomingLinkService.incomingLinks.listen((_) {});
    await first.cancel();

    // The next app's state listens to the same stream: this threw "Stream
    // has already been listened to" while the claim's single-subscription
    // stream was handed out as it was.
    final arrived = IncomingLinkService.incomingLinks.first;
    final delivered = await claimSingleInstance(
      desktopApp: kWaveCruxLinuxDesktopApp,
      launchLinks: const [_link],
      singleInstance: _instance(dir),
    );

    expect(delivered, isA<SingleInstanceDelivered>());
    expect(await arrived.timeout(const Duration(seconds: 5)), _link);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('incomingLinks stays empty on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      IncomingLinkService.attachForwardedLinks(Stream.value(_link));
      expect(await IncomingLinkService.incomingLinks.toList(), isEmpty);
    });
  }

  test('an exit request, as a window close or a termination signal sends '
      'it, releases the running instance and lets the exit go ahead', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final primary = await _instance(dir).claim() as SingleInstancePrimary;
    addTearDown(primary.close);
    final listener = releaseSingleInstanceOnExit(primary);
    addTearDown(listener.dispose);
    final advert = File('$dir${Platform.pathSeparator}wc.test.json');
    expect(advert.existsSync(), isTrue);

    // What the engine sends Dart when it is asked to quit.
    final reply = Completer<Object?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          SystemChannels.platform.name,
          SystemChannels.platform.codec.encodeMethodCall(
            const MethodCall('System.requestAppExit'),
          ),
          (data) => reply.complete(
            data == null
                ? null
                : SystemChannels.platform.codec.decodeEnvelope(data),
          ),
        );

    expect(await reply.future, {'response': 'exit'});
    expect(advert.existsSync(), isFalse, reason: 'the advert left with it');
    if (!Platform.isWindows) {
      expect(
        FileSystemEntity.typeSync(
          '$dir${Platform.pathSeparator}wc.test.sock',
          followLinks: false,
        ),
        FileSystemEntityType.notFound,
        reason: 'the socket left with it',
      );
    }
    // The lock is free again: the next launch becomes the running instance.
    final next = await _instance(dir).claim();
    expect(next, isA<SingleInstancePrimary>());
    await (next as SingleInstancePrimary).close();
  });

  test('macOS reads the native channel, never the forwarded stream', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('com.wavecrux/incoming_link');
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    IncomingLinkService.attachForwardedLinks(Stream.value(_link));

    final seen = <String>[];
    final sub = IncomingLinkService.incomingLinks.listen(seen.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(calls, contains('listen'));
    expect(seen, isEmpty);
  });

  group('what a launch hands to the running instance', () {
    late String work;

    setUp(() {
      work = '${tmp.path}${Platform.pathSeparator}work';
      Directory(work).createSync();
    });

    String file(String name) {
      final path = '$work${Platform.pathSeparator}$name';
      File(path).writeAsStringSync('x');
      return path;
    }

    Future<SingleInstanceClaim?> launch(
      List<String> args, {
      List<String> links = const [],
    }) => claimSingleInstance(
      desktopApp: kWaveCruxLinuxDesktopApp,
      launchLinks: links,
      launchArgs: args,
      workingDirectory: work,
      singleInstance: _appInstance(dir),
    );

    test('files on the command line are handed over as files, a relative '
        "one made absolute against the launch's working directory", () async {
      final (_, received) = await _running(dir);
      final a = file('a.vcd');
      final b = file('b.wavecrux');

      final claim = await launch(['a.vcd', b]);

      expect(claim, isA<SingleInstanceDelivered>());
      await _arrival(received);
      expect(received, [
        SingleInstanceFiles([a, b]),
      ]);
    });

    test('a launch with nothing on its command line asks the running '
        'instance to come forward', () async {
      final (_, received) = await _running(dir);

      final claim = await launch(const []);

      expect(claim, isA<SingleInstanceDelivered>());
      await _arrival(received);
      expect(received, [const SingleInstanceActivate()]);
    });

    for (final (name, args, links) in [
      ('an option', const ['--no-restore'], const <String>[]),
      ('a port option', const ['--wcp-port', '0'], const <String>[]),
      ('two links', const <String>[], const [_link, _link]),
      ('a file of another kind', const ['notes.txt'], const <String>[]),
    ]) {
      test('a first launch with $name becomes the running instance and takes '
          "a later bare launch's request to come forward", () async {
        file('notes.txt');
        final first = await launch(args, links: links);
        expect(first, isA<SingleInstancePrimary>());
        final running = first! as SingleInstancePrimary;
        addTearDown(running.close);
        final received = <SingleInstanceDelivery>[];
        final sub = running.deliveries.listen(received.add);
        addTearDown(sub.cancel);

        final later = await launch(const []);

        expect(later, isA<SingleInstanceDelivered>());
        await _arrival(received);
        expect(received, [const SingleInstanceActivate()]);
      });
    }

    test('a link is handed over as a link', () async {
      final (_, received) = await _running(dir);

      final claim = await launch(const [], links: const [_link]);

      expect(claim, isA<SingleInstanceDelivered>());
      await _arrival(received);
      expect(received, [const SingleInstanceLink(_link)]);
    });

    test('two links are neither handed over nor swallowed as a request to '
        'come forward: the launch reports them itself', () async {
      final (_, received) = await _running(dir);

      final claim = await launch(const [], links: const [_link, _link]);

      expect(claim, isA<SingleInstanceStandalone>());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(received, isEmpty);
    });

    for (final args in [
      ['--no-restore'],
      ['--reset'],
      ['a.vcd', '--reset'],
      ['--session', 'b.wavecrux'],
      ['--wcp-port', '0'],
      ['--', 'a.vcd'],
    ]) {
      test('a command line with an option, $args, runs as its own instance, '
          'as it always has', () async {
        final (_, received) = await _running(dir);
        file('a.vcd');
        file('b.wavecrux');

        final claim = await launch(args);

        expect(claim, isA<SingleInstanceStandalone>());
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(received, isEmpty, reason: 'not files, and not come forward');
      });
    }

    test('a file of a kind File > Open does not offer runs as its own '
        'instance, which opens it and says what is wrong', () async {
      final (_, received) = await _running(dir);
      file('team.wavecrux-workspace');

      final claim = await launch(['team.wavecrux-workspace']);

      expect(claim, isA<SingleInstanceStandalone>());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(received, isEmpty);
    });

    test('a file that is not there runs as its own instance, which reports '
        'it', () async {
      final (_, received) = await _running(dir);

      final claim = await launch(['missing.vcd']);

      expect(claim, isA<SingleInstanceStandalone>());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(received, isEmpty);
    });

    test('a file the running instance refuses is opened by the launch '
        'itself', () async {
      // A running instance that takes FST only, as an older or narrower one
      // would: its answer decides, and the launch carries on with the file.
      final (_, received) = await _running(dir, files: const ['fst']);
      file('a.vcd');

      final claim = await launch(['a.vcd']);

      expect(claim, isA<SingleInstanceStandalone>());
      expect(
        (claim! as SingleInstanceStandalone).reason,
        SingleInstanceStandaloneReason.refused,
      );
      expect(received, isEmpty);
    });

    test('a launch with files that finds no running instance becomes it, and '
        'takes requests to come forward', () async {
      file('a.vcd');
      final claim = await launch(['a.vcd']);
      expect(claim, isA<SingleInstancePrimary>());
      final primary = claim! as SingleInstancePrimary;
      addTearDown(primary.close);
      final received = <SingleInstanceDelivery>[];
      final sub = primary.deliveries.listen(received.add);
      addTearDown(sub.cancel);

      expect(await launch(const []), isA<SingleInstanceDelivered>());
      await _arrival(received);
      expect(received, [const SingleInstanceActivate()]);
    });

    test('bootstrap ends a launch whose files were handed over', () async {
      final (_, received) = await _running(dir);
      final a = file('a.vcd');

      final ended = await bootstrap(
        args: [a],
        singleInstance: _appInstance(dir),
      );

      expect(
        ended,
        isTrue,
        reason: 'runWaveCrux exits on true, before a window',
      );
      await _arrival(received);
      expect(received, [
        SingleInstanceFiles([a]),
      ]);
    });

    // The decision alone, case by case: the expected answers are the rules
    // in waveCruxHandOver's documentation and issue #118's Direction, not the
    // code's output.
    group('waveCruxHandOver', () {
      WaveCruxHandOver decide(
        List<String> args, {
        List<String> links = const [],
        bool withPolicy = true,
      }) => waveCruxHandOver(
        launchLinks: links,
        launchArgs: args,
        workingDirectory: work,
        filePolicy: withPolicy ? waveCruxSingleInstanceFilePolicy() : null,
      );

      void expectNothing(WaveCruxHandOver h) {
        expect(h.link, isNull);
        expect(h.files, isNull);
        expect(h.activateIfRunning, isFalse);
        expect(
          h.acceptActivation,
          isTrue,
          reason: 'a launch that asks for nothing still takes a request',
        );
      }

      test('one link: the link, and the running instance comes forward', () {
        final h = decide(const [], links: const [_link]);
        expect(h.link, _link);
        expect(h.files, isNull);
        expect(h.activateIfRunning, isTrue);
      });

      test('two links: nothing', () {
        expectNothing(decide(const [], links: const [_link, _link]));
      });

      test('no arguments: come forward, nothing else', () {
        final h = decide(const []);
        expect(h.link, isNull);
        expect(h.files, isNull);
        expect(h.activateIfRunning, isTrue);
      });

      test('files: each made absolute, in order', () {
        final a = file('a.vcd');
        final b = file('b.fst');
        final h = decide(['a.vcd', b]);
        expect(h.link, isNull);
        expect(h.files, [a, b]);
        expect(h.activateIfRunning, isTrue);
      });

      test('an option anywhere: nothing', () {
        file('a.vcd');
        expectNothing(decide(['a.vcd', '--no-restore']));
        expectNothing(decide(['--no-restore', 'a.vcd']));
        expectNothing(decide(['-x']));
      });

      test('an argument that reads as an option is one, even when a file of '
          'that name exists: the command line ignores it, so the running '
          'instance must not open it', () {
        file('--odd.vcd');
        expectNothing(decide(['--odd.vcd']));
      });

      test('an empty argument: nothing', () {
        file('a.vcd');
        expectNothing(decide(['a.vcd', '']));
      });

      test('a file of another kind, or one not there: nothing', () {
        file('a.vcd');
        file('notes.txt');
        expectNothing(decide(['a.vcd', 'notes.txt']));
        expectNothing(decide(['a.vcd', 'gone.vcd']));
      });

      test('no file policy: nothing', () {
        file('a.vcd');
        expectNothing(decide(['a.vcd'], withPolicy: false));
      });

      test('links only (a debug build): the link and nothing else, and no '
          'coming forward either way', () {
        WaveCruxHandOver linksOnly(List<String> args, [List<String>? l]) =>
            waveCruxHandOver(
              launchLinks: l ?? const [],
              launchArgs: args,
              workingDirectory: work,
              filePolicy: waveCruxSingleInstanceFilePolicy(),
              linksOnly: true,
            );
        file('a.vcd');
        final link = linksOnly(const [], const [_link]);
        expect(link.link, _link);
        expect(link.activateIfRunning, isFalse);
        expect(link.acceptActivation, isFalse);
        for (final h in [
          linksOnly(const []),
          linksOnly(const ['a.vcd']),
        ]) {
          expect(h.link, isNull);
          expect(h.files, isNull);
          expect(h.activateIfRunning, isFalse);
          expect(h.acceptActivation, isFalse);
        }
      });
    });

    test('bootstrap hands the claim its command line, and the running '
        'instance passes links to the link inbox and files to the viewer', () {
      final app = File('lib/app.dart').readAsStringSync();
      expect(app, contains('launchArgs: argv,'));
      expect(
        app,
        contains('linksOnly: !kReleaseMode && singleInstance == null,'),
        reason: 'a development build must not vanish into an installed one',
      );
      expect(app, contains('ForwardedDeliveries('));
      expect(app, contains('IncomingLinkService.attachForwardedLinks('));
      expect(app, contains('HandedOverFiles.attach(forwarded.files)'));
      final io = File(
        'lib/features/viewer/screens/viewer_screen_file_io.dart',
      ).readAsStringSync();
      expect(io, contains('HandedOverFiles.batches.listen('));
      expect(io, contains('mounted ? await _openOrFocusFile(path) : null'));
    });

    test('the running instance takes the kinds File > Open offers', () {
      expect(
        waveCruxSingleInstanceFilePolicy().extensions,
        kOpenFileExtensions.toSet(),
      );
      final io = File(
        'lib/features/viewer/screens/viewer_screen_file_io.dart',
      ).readAsStringSync();
      expect(io, contains('allowedExtensions: kOpenFileExtensions'));
    });
  });
}
