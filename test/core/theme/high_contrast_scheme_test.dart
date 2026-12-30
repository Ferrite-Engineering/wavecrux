// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:math' as math;

import 'package:crux_material/crux_material.dart';
import 'package:crux_theme/crux_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/theme/wavecrux_colors.dart';
import 'package:wavecrux/core/theme/wavecrux_theme.dart';

// The oracle is WCAG 2.1, not the code under test: relative luminance
// L = 0.2126 R + 0.7152 G + 0.0722 B with each sRGB channel C (0..1)
// linearised as C / 12.92 when C <= 0.03928, else ((C + 0.055) / 1.055)^2.4;
// contrast ratio (L1 + 0.05) / (L2 + 0.05), L1 the lighter. Text needs 7:1
// (success criterion 1.4.6), a component boundary 3:1 (1.4.11).
double _channel(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _channel(c.r) + 0.7152 * _channel(c.g) + 0.0722 * _channel(c.b);

double _contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// WaveCrux's surfaces and error colour, laid over either earlier build.
ColorScheme _withWavecruxSurfaces(ColorScheme s, bool dark) => s.copyWith(
  surface: dark ? WavecruxColors.darkSurface : WavecruxColors.lightSurface,
  surfaceContainerHighest: dark
      ? WavecruxColors.darkSurfaceVariant
      : WavecruxColors.lightSurfaceVariant,
  error: WavecruxColors.xValue,
);

/// WaveCrux's high-contrast scheme before the shared builder: the standard
/// seed scheme with opaque borders.
ColorScheme _explicitBorderBuild(Brightness b) {
  final dark = b == Brightness.dark;
  return _withWavecruxSurfaces(
    ColorScheme.fromSeed(
      seedColor: WavecruxColors.signalGreen,
      brightness: b,
    ).copyWith(
      outline: dark ? const Color(0xFFFFFFFF) : const Color(0xFF000000),
      outlineVariant: dark ? const Color(0xFFCCCCCC) : const Color(0xFF333333),
    ),
    dark,
  );
}

/// The other build the products used: Material's maximum-contrast scheme.
ColorScheme _maxContrastBuild(Brightness b) => _withWavecruxSurfaces(
  ColorScheme.fromSeed(
    seedColor: WavecruxColors.signalGreen,
    brightness: b,
    contrastLevel: 1,
  ),
  b == Brightness.dark,
);

void main() {
  for (final brightness in Brightness.values) {
    final dark = brightness == Brightness.dark;
    group('WaveCrux high contrast, ${brightness.name}', () {
      final scheme = WavecruxTheme.colorScheme(brightness, highContrast: true);
      final before = [
        _explicitBorderBuild(brightness),
        _maxContrastBuild(brightness),
      ];

      void atLeast(
        String what,
        double level,
        (Color, Color) Function(ColorScheme) pair,
      ) {
        final (fg, bg) = pair(scheme);
        final ratio = _contrast(fg, bg);
        expect(ratio, greaterThanOrEqualTo(level), reason: what);
        for (final old in before) {
          final (ofg, obg) = pair(old);
          expect(
            ratio,
            greaterThanOrEqualTo(_contrast(ofg, obg)),
            reason: '$what against an earlier build',
          );
        }
      }

      test('is the shared high-contrast scheme for the signal-green seed', () {
        final shared = cruxHighContrastColorScheme(
          seedColor: WavecruxColors.signalGreen,
          brightness: brightness,
        );
        expect(scheme.primary, shared.primary);
        expect(scheme.onSurface, shared.onSurface);
        expect(scheme.outline, shared.outline);
        expect(scheme.outlineVariant, shared.outlineVariant);
      });

      test('keeps the WaveCrux surfaces and error colour', () {
        expect(
          scheme.surface,
          dark ? WavecruxColors.darkSurface : WavecruxColors.lightSurface,
        );
        expect(
          scheme.surfaceContainerHighest,
          dark
              ? WavecruxColors.darkSurfaceVariant
              : WavecruxColors.lightSurfaceVariant,
        );
        expect(scheme.error, WavecruxColors.xValue);
      });

      test('onSurface on surface: at least 7:1 and both earlier builds', () {
        atLeast('onSurface/surface', 7, (s) => (s.onSurface, s.surface));
      });

      test('onSurface on the panel header: at least 7:1 and both earlier '
          'builds', () {
        atLeast(
          'onSurface/surfaceContainerHighest',
          7,
          (s) => (s.onSurface, s.surfaceContainerHighest),
        );
      });

      test('primary and onPrimary: at least 7:1 and both earlier builds', () {
        atLeast('primary/onPrimary', 7, (s) => (s.primary, s.onPrimary));
      });

      test('outline on surface: at least 3:1 and both earlier builds', () {
        atLeast('outline/surface', 3, (s) => (s.outline, s.surface));
      });

      test('outlineVariant on surface: at least 3:1 and both earlier '
          'builds', () {
        atLeast(
          'outlineVariant/surface',
          3,
          (s) => (s.outlineVariant, s.surface),
        );
      });

      test('error and onError: at least both earlier builds', () {
        final (fg, bg) = (scheme.onError, scheme.error);
        for (final old in before) {
          expect(
            _contrast(fg, bg),
            greaterThanOrEqualTo(_contrast(old.onError, old.error)),
          );
        }
      });
    });
  }

  test('the standard scheme keeps the WaveCrux borders', () {
    expect(
      WavecruxTheme.colorScheme(Brightness.dark).outline,
      WavecruxColors.darkBorder,
    );
    expect(
      WavecruxTheme.colorScheme(Brightness.light).outlineVariant,
      WavecruxColors.lightBorderSubtle,
    );
  });
}
