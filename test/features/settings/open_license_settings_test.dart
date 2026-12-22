// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_settings_ui/crux_settings_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/core/router.dart' show rootNavigatorKey;
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/features/settings/open_license_settings.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/settings/screens/settings_screen.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/settings/settings_service.dart';

import '../../helpers/cxp_test_overrides.dart';

class _MockSettingsService extends Mock implements WaveCruxSettingsService {}

void main() {
  setUpAll(() => registerFallbackValue(const AppSettings()));
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('openLicenseSettings', () {
    testWidgets('is a no-op while no root navigator is mounted', (
      tester,
    ) async {
      expect(rootNavigatorKey.currentContext, isNull);
      openLicenseSettings();
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('opens Settings at the License category', (tester) async {
      final service = _MockSettingsService();
      when(service.load).thenAnswer((_) async => const AppSettings());
      when(() => service.save(any())).thenAnswer((_) async {});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...cxpTestOverrides,
            settingsServiceProvider.overrideWithValue(service),
          ],
          child: MaterialApp(
            navigatorKey: rootNavigatorKey,
            localizationsDelegates: L10N.localizationsDelegates,
            supportedLocales: const [Locale('en')],
            home: const Scaffold(body: SizedBox.shrink()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      openLicenseSettings();
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<CruxSettingsInitialCategory>(
              find.byType(CruxSettingsInitialCategory),
            )
            .id,
        kCruxLicenseCategoryId,
      );
      expect(tester.takeException(), isNull);
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

    // The licence-expiry strip sits above the root navigator, so an open
    // Settings dialog's barrier does not cover it: its Settings action can run
    // while Settings is already up. The guard inside openAdaptive is what keeps
    // a second Settings surface from stacking on the first.
    //
    // MUTATION: removing the ModalGuard.run wrapper from
    // SettingsScreen.openAdaptive makes this find two Settings surfaces.
    testWidgets('does not stack a second Settings on an open one', (
      tester,
    ) async {
      final service = _MockSettingsService();
      when(service.load).thenAnswer((_) async => const AppSettings());
      when(() => service.save(any())).thenAnswer((_) async {});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...cxpTestOverrides,
            settingsServiceProvider.overrideWithValue(service),
          ],
          child: MaterialApp(
            navigatorKey: rootNavigatorKey,
            localizationsDelegates: L10N.localizationsDelegates,
            supportedLocales: const [Locale('en')],
            home: const Scaffold(body: SizedBox.shrink()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Settings opened the way the shortcut and the menu open it.
      unawaited(SettingsScreen.openAdaptive(rootNavigatorKey.currentContext!));
      await tester.pumpAndSettle();
      expect(find.byType(CruxSettingsMasterDetail), findsOneWidget);

      // Then the strip's Settings action.
      openLicenseSettings();
      await tester.pumpAndSettle();

      expect(find.byType(CruxSettingsMasterDetail), findsOneWidget);
      // The second call was a no-op: the open Settings is the first one,
      // which was given no initial category.
      expect(find.byType(CruxSettingsInitialCategory), findsNothing);
      expect(tester.takeException(), isNull);
    }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));
  });
}
