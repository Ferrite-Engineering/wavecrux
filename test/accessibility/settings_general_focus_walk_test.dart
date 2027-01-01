// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// What a keyboard and screen reader user meets in Settings > General in a
// release build, where the Enable diagnostics switch is shown.
//
// The transcript under `goldens/` is what the focus walk records, as text and
// so independent of the renderer. The walk pins the order the four products
// share (restore tabs, update check, Enable diagnostics) followed by
// WaveCrux's own log verbosity. Rewrite it with
// `flutter test --update-goldens test/accessibility/settings_general_focus_walk_test.dart`
// and read the diff before committing it.

import 'package:crux_a11y/crux_a11y_testing.dart';
import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/features/diagnostics/providers/diagnostics_providers.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/settings/screens/settings_screen.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/settings/settings_service.dart';

class _MockSettingsService extends Mock implements WaveCruxSettingsService {}

void main() {
  const goldens = 'test/accessibility/goldens';

  setUpAll(() => registerFallbackValue(const AppSettings()));
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('General is walked in the shared order with Enable diagnostics', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final service = _MockSettingsService();
    when(service.load).thenAnswer((_) async => const AppSettings());
    when(() => service.save(any())).thenAnswer((_) async {});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsServiceProvider.overrideWithValue(service),
          // The release path, where the switch is shown.
          diagnosticsForcedByBuildModeProvider.overrideWithValue(false),
        ],
        child: const MaterialApp(
          localizationsDelegates: L10N.localizationsDelegates,
          supportedLocales: L10N.supportedLocales,
          home: SettingsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final row = find.text('General').first;
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('Enable diagnostics'), findsOneWidget);

    final walk = await walkFocus(tester);
    expectCleanFocusWalk(walk, context: 'Settings > General');
    final lines = walk.stops.map((s) => s.line).toList();
    int at(String label) => lines.indexWhere((l) => l.contains(label));
    final restore = at('Restore');
    final update = at('update');
    final diagnostics = at('Enable diagnostics');
    final verbosity = at('Log');
    expect(
      [restore, update, diagnostics, verbosity],
      everyElement(isNonNegative),
      reason: 'each General control is a Tab stop:\n${lines.join('\n')}',
    );
    expect(restore, lessThan(update));
    expect(update, lessThan(diagnostics));
    expect(diagnostics, lessThan(verbosity));
    expectFocusWalkGolden(walk, '$goldens/settings_general.txt');
    handle.dispose();
  });
}
