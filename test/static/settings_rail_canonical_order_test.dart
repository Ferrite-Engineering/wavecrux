// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_settings_ui/crux_settings_ui.dart';
import 'package:crux_telemetry/crux_telemetry.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/settings/screens/settings_screen.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/settings/settings_service.dart';

/// Asserts the Settings screen's rendered category rail follows
/// `CruxSettingsCategoryId.canonicalOrder` (`package:crux_settings_ui`).
///
/// ## Why this exists
///
/// Every product in the suite presents its Settings rail in one shared
/// order, so a user moving between them finds General first, then
/// Appearance, then the product's own defaults, and so on down to Keyboard
/// Shortcuts. `CruxSettingsCategoryId` gives each category a stable,
/// non-localized id precisely so that order can be asserted rather than
/// merely written down, and its own doc comment says each product asserts
/// it against [CruxSettingsCategoryId.canonicalOrder]. WaveCrux did not:
/// `settings_screen.dart` builds its list in the canonical order, but
/// nothing failed if someone reordered it.
///
/// Categories contributed through `extraSettingsCategoriesProvider` (the
/// Pro overlay's extension seam) always follow these and are asserted by
/// the overlay's own tests, not here. This test covers the open-core rail
/// only.
///
/// ## What this checks, precisely
///
/// This builds the real [SettingsScreen] (not a hand-copied list) and reads
/// the actual [CruxSettingsMasterDetail.categories] it hands to the shared
/// shell — so a future reordering in `settings_screen.dart` is caught
/// whether or not anyone remembers this test exists. Every rendered id is
/// checked, none filtered out first: an id outside
/// [CruxSettingsCategoryId.canonicalOrder] fails unless it is a Pro
/// `pro.*` extra, a `pro.*` extra fails unless it follows every canonical
/// id, and the canonical ids must form a strictly-increasing-index
/// subsequence of the canonical order. This tolerates gaps (WaveCrux skips
/// `detectors`) without tolerating a swap, a duplicate, or a stray
/// category. The open-core rail is then compared to its exact expected list,
/// so a dropped or added category fails too.
///
/// The harness turns on both conditional desktop categories (Privacy through
/// `telemetryConsentUiVisibleProvider`, AI through
/// `aiExperimentalBuildFlagProvider`), and `flutter_test`'s default target
/// platform is Android, so the mobile-only Orientation category renders too.
/// Every canonical id WaveCrux implements is therefore on the rail here.
class _MockSettingsService extends Mock implements WaveCruxSettingsService {}

/// WaveCrux's open-core rail with every conditional category shown, in
/// canonical order.
const _openCoreRail = <String>[
  CruxSettingsCategoryId.general,
  CruxSettingsCategoryId.appearance,
  CruxSettingsCategoryId.privacy,
  CruxSettingsCategoryId.productDefaults,
  CruxSettingsCategoryId.fileHandling,
  CruxSettingsCategoryId.orientation,
  CruxSettingsCategoryId.editors,
  CruxSettingsCategoryId.remoteControl,
  CruxSettingsCategoryId.cxp,
  CruxSettingsCategoryId.extensions,
  CruxSettingsCategoryId.shortcuts,
  CruxSettingsCategoryId.ai,
];

/// Every way [rendered] departs from the canonical rail: an id that is
/// neither canonical nor a `pro.*` extra, a `pro.*` extra ahead of a
/// canonical id, and a canonical id that does not come after the one before
/// it (a swap or a duplicate).
List<String> railOrderViolations(List<String> rendered) {
  const canonical = CruxSettingsCategoryId.canonicalOrder;
  final violations = <String>[];
  var lastIndex = -1;
  String? firstExtra;
  for (final id in rendered) {
    if (id.startsWith('pro.')) {
      firstExtra ??= id;
      continue;
    }
    final index = canonical.indexOf(id);
    if (index < 0) {
      violations.add('$id is not in the canonical order');
      continue;
    }
    if (firstExtra != null) {
      violations.add('$id comes after the Pro extra $firstExtra');
    }
    if (index <= lastIndex) {
      violations.add(
        '$id (canonical index $index) does not come after the '
        'previous rendered category (canonical index $lastIndex)',
      );
    }
    lastIndex = index;
  }
  return violations;
}

void main() {
  group('railOrderViolations', () {
    test('accepts a canonical subsequence followed by Pro extras', () {
      expect(railOrderViolations([..._openCoreRail, 'pro.license']), isEmpty);
    });

    test('flags a category outside the canonical order', () {
      expect(
        railOrderViolations([
          CruxSettingsCategoryId.general,
          'stray',
          CruxSettingsCategoryId.shortcuts,
        ]),
        hasLength(1),
      );
    });

    test('flags a Pro extra ahead of a canonical category', () {
      expect(
        railOrderViolations([
          CruxSettingsCategoryId.general,
          'pro.license',
          CruxSettingsCategoryId.shortcuts,
        ]),
        hasLength(1),
      );
    });

    test('flags a swap and a duplicate', () {
      expect(
        railOrderViolations([
          CruxSettingsCategoryId.appearance,
          CruxSettingsCategoryId.general,
        ]),
        hasLength(1),
      );
      expect(
        railOrderViolations([
          CruxSettingsCategoryId.general,
          CruxSettingsCategoryId.general,
        ]),
        hasLength(1),
      );
    });
  });

  setUpAll(() {
    registerFallbackValue(const AppSettings());
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
    'Settings rail is exactly the open-core rail, in '
    'CruxSettingsCategoryId.canonicalOrder',
    (tester) async {
      final mock = _MockSettingsService();
      when(mock.load).thenAnswer((_) async => const AppSettings());
      when(() => mock.save(any())).thenAnswer((_) async {});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            settingsServiceProvider.overrideWithValue(mock),
            telemetryConsentUiVisibleProvider.overrideWithValue(true),
            aiExperimentalBuildFlagProvider.overrideWithValue(true),
          ],
          child: const MaterialApp(
            localizationsDelegates: L10N.localizationsDelegates,
            supportedLocales: L10N.supportedLocales,
            home: SettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final masterDetail = tester.widget<CruxSettingsMasterDetail>(
        find.byType(CruxSettingsMasterDetail),
      );
      final renderedIds = masterDetail.categories
          .map((c) => c.id)
          .toList(growable: false);

      expect(
        railOrderViolations(renderedIds),
        isEmpty,
        reason:
            'Settings rail rendered order: $renderedIds\n'
            'CruxSettingsCategoryId.canonicalOrder: '
            '${CruxSettingsCategoryId.canonicalOrder}',
      );
      expect(
        renderedIds,
        _openCoreRail,
        reason:
            "WaveCrux's open-core rail changed; update "
            '_openCoreRail only if the change is intended.',
      );
    },
  );
}
