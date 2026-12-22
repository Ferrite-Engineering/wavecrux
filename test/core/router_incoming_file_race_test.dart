// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A shared file reaches the mobile app twice: once from the native
// incoming-file plugin, which navigates to `/viewer?file=<sandbox copy>&req=n`,
// and once from the engine's own deep link, which pushes the raw `file://` URL
// as a route. These tests drive a real GoRouter and Router with the app's
// redirect and deliver the second one the way the engine does, over the
// `flutter/navigation` channel.
//
// When both arrive before the next frame, the router builds only the last
// location. Absorbing the deep link into a bare `/viewer` therefore replaced
// the `?file=` before the viewer saw it: the app came forward and opened
// nothing. Whether the two shared a frame depended on thread timing, so one
// share worked and the next did not.

import 'dart:io';

import 'package:crux_material/crux_material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:wavecrux/core/router.dart';

const _sandboxCopy =
    '/var/mobile/Containers/Data/Application/A/Documents/SharedImports/x.vcd';
const _rawUrl =
    'file:///private/var/mobile/Library/Mobile%20Documents/com~apple~CloudDocs/x.vcd';

/// A router shaped like the app's: `/viewer` shows the `file` it was given.
/// [holdCurrentLocation] wires the redirect the way [routerProvider] does;
/// false reproduces the old absorb into a bare `/viewer`.
GoRouter _router({
  required bool holdCurrentLocation,
  String initialLocation = '/viewer',
  TargetPlatform platform = TargetPlatform.iOS,
}) {
  GoRouter? router;
  return router = GoRouter(
    initialLocation: initialLocation,
    redirect: (context, state) => rootRedirect(
      state.uri,
      platform: platform,
      currentLocation: holdCurrentLocation
          ? currentRouterLocation(router)
          : null,
    ),
    routes: [
      GoRoute(
        path: '/viewer',
        builder: (context, state) =>
            Text('file=${state.uri.queryParameters['file']}'),
      ),
      GoRoute(
        path: '/settings',
        builder: (context, state) => const Text('settings'),
      ),
    ],
  );
}

/// What the engine does with a URL it opened: `pushRouteInformation`.
Future<void> _engineDeepLink(WidgetTester tester, String location) async {
  final message = const JSONMethodCodec().encodeMethodCall(
    MethodCall('pushRouteInformation', <String, Object?>{
      'location': location,
      'state': null,
    }),
  );
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    SystemChannels.navigation.name,
    message,
    (_) {},
  );
}

/// The plugin's delivery: what `_WaveCruxAppState._onIncomingFile` navigates to.
String _incoming(String path, int req) => Uri(
  path: '/viewer',
  queryParameters: {'file': path, 'req': '$req'},
).toString();

void main() {
  for (final platform in const [TargetPlatform.iOS, TargetPlatform.android]) {
    group('shared file on $platform', () {
      testWidgets('survives a deep link that lands in the same frame', (
        tester,
      ) async {
        final router = _router(holdCurrentLocation: true, platform: platform);
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(routerConfig: router));
        expect(find.text('file=null'), findsOneWidget);

        router.go(_incoming(_sandboxCopy, 1));
        await _engineDeepLink(tester, _rawUrl);
        await tester.pump();

        expect(find.text('file=$_sandboxCopy'), findsOneWidget);
      });

      testWidgets('survives a deep link that lands in the next frame', (
        tester,
      ) async {
        final router = _router(holdCurrentLocation: true, platform: platform);
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(routerConfig: router));

        router.go(_incoming(_sandboxCopy, 1));
        await tester.pump();
        await _engineDeepLink(tester, _rawUrl);
        await tester.pump();

        expect(find.text('file=$_sandboxCopy'), findsOneWidget);
      });

      testWidgets('a deep link before the delivery does not block it', (
        tester,
      ) async {
        final router = _router(holdCurrentLocation: true, platform: platform);
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(routerConfig: router));

        await _engineDeepLink(tester, _rawUrl);
        router.go(_incoming(_sandboxCopy, 1));
        await tester.pump();

        expect(find.text('file=$_sandboxCopy'), findsOneWidget);
      });

      testWidgets('a cold start keeps its initial file through the deep link', (
        tester,
      ) async {
        final router = _router(
          holdCurrentLocation: true,
          platform: platform,
          initialLocation: Uri(
            path: '/viewer',
            queryParameters: {'file': _sandboxCopy},
          ).toString(),
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(routerConfig: router));
        await _engineDeepLink(tester, _rawUrl);
        await tester.pump();

        expect(find.text('file=$_sandboxCopy'), findsOneWidget);
      });

      testWidgets('a second share of another file replaces the first', (
        tester,
      ) async {
        final router = _router(holdCurrentLocation: true, platform: platform);
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(routerConfig: router));

        router.go(_incoming(_sandboxCopy, 1));
        await _engineDeepLink(tester, _rawUrl);
        await tester.pump();
        const second = '/data/user/0/app/files/incoming/y.vcd';
        router.go(_incoming(second, 2));
        await _engineDeepLink(tester, 'file:///sdcard/Download/y.vcd');
        await tester.pump();

        expect(find.text('file=$second'), findsOneWidget);
      });
    });
  }

  // Why the redirect holds the current location: the old absorb, into a bare
  // `/viewer`, loses a delivery whose deep link shares its frame. If this ever
  // stops failing to show the file, go_router changed how it coalesces, and
  // the hold above may no longer be load-bearing.
  testWidgets('absorbing into a bare /viewer drops a same-frame delivery', (
    tester,
  ) async {
    final router = _router(holdCurrentLocation: false);
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));

    router.go(_incoming(_sandboxCopy, 1));
    await _engineDeepLink(tester, _rawUrl);
    await tester.pump();

    expect(find.text('file=null'), findsOneWidget);
    expect(find.text('file=$_sandboxCopy'), findsNothing);
  });

  group('currentRouterLocation', () {
    test('is null before there is a router', () {
      expect(currentRouterLocation(null), isNull);
    });

    testWidgets('is the location the router shows', (tester) async {
      final router = _router(holdCurrentLocation: true);
      addTearDown(router.dispose);
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      router.go('/settings');
      await tester.pump();
      expect(currentRouterLocation(router), '/settings');
    });
  });

  test('the mobile absorb falls back to /viewer with no current location', () {
    for (final location in const [null, '', '/']) {
      expect(
        fileUrlRedirect(
          Uri.parse(_rawUrl),
          platform: TargetPlatform.iOS,
          currentLocation: location,
        ),
        '/viewer',
      );
    }
  });

  test('desktop file URLs ignore the current location', () {
    debugResetFileUrlOpenSeq();
    addTearDown(debugResetFileUrlOpenSeq);
    final out = Uri.parse(
      fileUrlRedirect(
        Uri.parse('file:///Users/jane/x.vcd'),
        platform: TargetPlatform.macOS,
        currentLocation: '/settings',
      )!,
    );
    expect(out.queryParameters['file'], '/Users/jane/x.vcd');
  });

  // The other half of the fix, on iOS: the engine does not push the URL at
  // all. The redirect above still covers Android and a build without the key.
  test('the iOS Info.plist turns Flutter deep linking off', () {
    final text = File('ios/Runner/Info.plist').readAsStringSync();
    expect(
      RegExp(
        r'<key>FlutterDeepLinkingEnabled</key>\s*<false\s*/>',
      ).hasMatch(text),
      isTrue,
    );
  });
}
