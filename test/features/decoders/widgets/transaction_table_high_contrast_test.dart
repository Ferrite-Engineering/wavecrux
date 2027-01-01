// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The transaction table's rows under high contrast. The shared high-contrast
// scheme turns the container colours the other way from the standard one
// (light on dark, dark on light), so the standard row tints (the primary
// container at 45 % for the selected row, the error container at 35 % for an
// error row, the primary colour at 24 % over either for the keyboard's row)
// dropped the row text below 7:1 there: on dark, a selected row from 11.1:1
// to 6.1:1, a selected keyboard row from 6.3:1 to 3.7:1.
//
// LOCALE_SWEEP_EXEMPT: colours only; transaction_table_body_test.dart sweeps
// the same table across en, zh-CN, ja and ko.

import 'dart:math' as math;

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/theme/wavecrux_colors.dart';
import 'package:wavecrux/core/theme/wavecrux_theme.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/features/decoders/providers/transaction_table_provider.dart';
import 'package:wavecrux/features/decoders/widgets/transaction_table_body.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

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

/// WaveCrux's high-contrast scheme before the shared builder: the standard
/// signal-green seed scheme with opaque borders under the WaveCrux surfaces.
ColorScheme _explicitBorderBuild(Brightness b) {
  final dark = b == Brightness.dark;
  return ColorScheme.fromSeed(
    seedColor: WavecruxColors.signalGreen,
    brightness: b,
  ).copyWith(
    outline: dark ? const Color(0xFFFFFFFF) : const Color(0xFF000000),
    outlineVariant: dark ? const Color(0xFFCCCCCC) : const Color(0xFF333333),
    surface: dark ? WavecruxColors.darkSurface : WavecruxColors.lightSurface,
    surfaceContainerHighest: dark
        ? WavecruxColors.darkSurfaceVariant
        : WavecruxColors.lightSurfaceVariant,
    error: WavecruxColors.xValue,
  );
}

/// The row that build drew, restated here from the table as it was: body text
/// (Material 3 paints it in `onSurface`) on the primary container at 45 %
/// (selected) or the error container at 35 % (error), with the primary colour
/// at 24 % over that for the keyboard's row.
double _oldRatio(
  ColorScheme s, {
  required bool selected,
  required bool current,
  required bool error,
}) {
  final base = selected
      ? s.primaryContainer.withValues(alpha: 0.45)
      : error
      ? s.errorContainer.withValues(alpha: 0.35)
      : null;
  final under = Color.alphaBlend(base ?? s.surface, s.surface);
  final fill = current
      ? Color.alphaBlend(s.primary.withValues(alpha: 0.24), under)
      : under;
  return _contrast(s.onSurface, fill);
}

const _cases = <(String, bool, bool, bool)>[
  // (name, selected, current, error)
  ('selected', true, false, false),
  ('selected and the keyboard row', true, true, false),
  ('the keyboard row', false, true, false),
  ('an error row', false, false, true),
  ('an error row under the keyboard', false, true, true),
  ('a selected error row under the keyboard', true, true, true),
];

TableTransaction _row(int index, {bool isError = false}) => TableTransaction(
  rowIndex: index,
  decoderInstanceId: 'd1',
  decoderDisplayName: 'APB #1',
  transaction: DecodedTransaction(
    startTime: index * 10,
    endTime: index * 10 + 5,
    label: 'R 0x$index',
    isError: isError,
  ),
);

void main() {
  for (final brightness in Brightness.values) {
    final scheme = WavecruxTheme.colorScheme(brightness, highContrast: true);
    final before = _explicitBorderBuild(brightness);

    group('transaction rows under high contrast, ${brightness.name}', () {
      for (final (name, selected, current, error) in _cases) {
        test('$name: text at least 7:1 and at least the earlier build', () {
          final paint = transactionRowPaint(
            scheme,
            highContrast: true,
            selected: selected,
            current: current,
            error: error,
          );
          final fill = Color.alphaBlend(
            paint.fill ?? scheme.surface,
            scheme.surface,
          );
          final text = paint.text ?? scheme.onSurface;
          final ratio = _contrast(text, fill);
          expect(ratio, greaterThanOrEqualTo(7));
          expect(
            ratio,
            greaterThanOrEqualTo(
              _oldRatio(
                before,
                selected: selected,
                current: current,
                error: error,
              ),
            ),
          );
          if (current) {
            expect(paint.ring, isNotNull, reason: 'the keyboard row is ringed');
            expect(_contrast(paint.ring!, fill), greaterThanOrEqualTo(3));
          }
        });
      }

      test('the selected row stands apart from a plain row', () {
        final selected = transactionRowPaint(
          scheme,
          highContrast: true,
          selected: true,
          current: false,
          error: false,
        );
        expect(
          _contrast(selected.fill!, scheme.surface),
          greaterThanOrEqualTo(3),
        );
      });
    });

    testWidgets('the table paints the selected row inverted and an error row '
        'untinted under high contrast, ${brightness.name}', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(highContrast: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      tester.view
        ..physicalSize = const Size(900, 400)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final rows = [_row(1), _row(2, isError: true), _row(3)];
      final theme = ThemeData(colorScheme: scheme);
      final horizontal = ScrollController();
      addTearDown(horizontal.dispose);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: theme,
            darkTheme: theme,
            highContrastTheme: theme,
            highContrastDarkTheme: theme,
            localizationsDelegates: L10N.localizationsDelegates,
            supportedLocales: L10N.supportedLocales,
            home: Scaffold(
              body: TransactionTableBody(
                rows: rows,
                fieldKeys: const [],
                filter: const TransactionTableFilter(),
                selectedRow: (rows.first.transaction, 'd1'),
                horizontalScrollController: horizontal,
                onSort: (_, {required ascending}) {},
                onRowTap: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      BoxDecoration rowDecoration(String number) =>
          tester
                  .widget<DecoratedBox>(
                    find
                        .ancestor(
                          of: find.text(number),
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;

      expect(rowDecoration('1').color, scheme.onSurface);
      expect(
        tester.widget<Text>(find.text('R 0x1')).style!.color,
        scheme.surface,
      );
      // The error row keeps the surface; its text is the surface text.
      expect(rowDecoration('2').color, isNull);
      expect(
        tester.widget<Text>(find.text('R 0x2')).style!.color,
        scheme.onSurface,
      );
    });
  }
}
