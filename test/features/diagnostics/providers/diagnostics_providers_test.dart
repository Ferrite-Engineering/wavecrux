// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/features/diagnostics/providers/diagnostics_providers.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/services/settings/settings_service.dart';

class _MockSettingsService extends Mock implements WaveCruxSettingsService {}

_MockSettingsService _serviceWith(AppSettings settings) {
  final mock = _MockSettingsService();
  when(mock.load).thenAnswer((_) async => settings);
  when(() => mock.save(any())).thenAnswer((_) async {});
  return mock;
}

ProviderContainer _container({
  required bool forcedByBuildMode,
  required AppSettings settings,
  _MockSettingsService? service,
}) {
  final container = ProviderContainer(
    overrides: [
      diagnosticsForcedByBuildModeProvider.overrideWithValue(forcedByBuildMode),
      settingsServiceProvider.overrideWithValue(
        service ?? _serviceWith(settings),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  setUpAll(() => registerFallbackValue(const AppSettings()));

  group('diagnosticsEnabledProvider', () {
    test(
      'is on in debug and profile builds whatever the setting says',
      () async {
        final container = _container(
          forcedByBuildMode: true,
          settings: const AppSettings(),
        );
        await container.read(appSettingsProvider.future);
        expect(container.read(diagnosticsEnabledProvider), isTrue);
      },
    );

    test('release build: off by default', () async {
      final container = _container(
        forcedByBuildMode: false,
        settings: const AppSettings(),
      );
      await container.read(appSettingsProvider.future);
      expect(const AppSettings().diagnosticsEnabled, isFalse);
      expect(container.read(diagnosticsEnabledProvider), isFalse);
    });

    test('release build: off while the settings are still loading', () {
      final container = _container(
        forcedByBuildMode: false,
        settings: const AppSettings(),
      );
      expect(container.read(diagnosticsEnabledProvider), isFalse);
    });

    test('release build: follows the persisted setting', () async {
      final container = _container(
        forcedByBuildMode: false,
        settings: const AppSettings().copyWith(diagnosticsEnabled: true),
      );
      await container.read(appSettingsProvider.future);
      expect(container.read(diagnosticsEnabledProvider), isTrue);
    });

    test('release build: toggling persists and flips the provider', () async {
      final service = _serviceWith(const AppSettings());
      final container = _container(
        forcedByBuildMode: false,
        settings: const AppSettings(),
        service: service,
      );
      await container.read(appSettingsProvider.future);
      final seen = <bool>[];
      container.listen<bool>(
        diagnosticsEnabledProvider,
        (_, next) => seen.add(next),
      );

      await container
          .read(appSettingsProvider.notifier)
          .setDiagnosticsEnabled(enabled: true);
      expect(container.read(diagnosticsEnabledProvider), isTrue);
      verify(
        () => service.save(
          any(that: predicate<AppSettings>((s) => s.diagnosticsEnabled)),
        ),
      ).called(1);

      await container
          .read(appSettingsProvider.notifier)
          .setDiagnosticsEnabled(enabled: false);
      expect(container.read(diagnosticsEnabledProvider), isFalse);
      expect(seen, [true, false]);
    });
  });
}
