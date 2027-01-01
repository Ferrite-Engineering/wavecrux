// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The decoder signal picker's highlighted row under high contrast. The row's
// text is the surface's (`onSurface`); the high-contrast scheme turns the
// container colours the other way (light on dark, dark on light), so the
// standard build's opaque secondary container under that text falls to about
// 2:1. The path and the width must read at 7:1 or better, and at least as
// well as in the standard build of the same brightness.
//
// LOCALE_SWEEP_EXEMPT: colour ratios only, the same in every locale; the
// picker's behaviour is decoder_signal_picker_test.dart's.

import 'package:crux_material/crux_material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/features/decoders/widgets/decoder_signal_picker_dialog.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

import '../../../helpers/wcag_contrast.dart';

const _path = 'tb.link.rx_data0';
const _width = '[8]';

Future<void> _pump(
  WidgetTester tester, {
  required Brightness brightness,
  required bool highContrast,
}) async {
  tester.view
    ..physicalSize = const Size(900, 700)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      localizationsDelegates: L10N.localizationsDelegates,
      supportedLocales: L10N.supportedLocales,
      home: withWavecruxContrast(
        const Scaffold(
          body: Center(
            child: DecoderSignalPickerDialog(
              title: 'Signal',
              hintText: 'Filter',
              emptyLabel: 'No signals',
              noneLabel: 'None',
              signals: [
                DecoderSignalChoice(path: _path, bitWidth: 8),
                DecoderSignalChoice(path: 'tb.link.rx_data1', bitWidth: 8),
              ],
            ),
          ),
        ),
        brightness: brightness,
        highContrast: highContrast,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

ColorScheme _scheme(WidgetTester tester) => Theme.of(
  tester.element(find.byType(DecoderSignalPickerDialog)),
).colorScheme;

Map<String, double> _ratios(WidgetTester tester) {
  final surface = _scheme(tester).surface;
  return {
    for (final text in [_path, _width])
      text: drawnTextContrast(tester, find.text(text).first, base: surface),
  };
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('highlighted row, ${brightness.name}: path and width at least '
        '7:1 under high contrast and at least the standard build', (
      tester,
    ) async {
      await _pump(tester, brightness: brightness, highContrast: false);
      final standard = _ratios(tester);

      await _pump(tester, brightness: brightness, highContrast: true);
      final high = _ratios(tester);

      for (final text in [_path, _width]) {
        expect(
          high[text],
          greaterThanOrEqualTo(7),
          reason: '"$text" under high contrast',
        );
        expect(
          high[text],
          greaterThanOrEqualTo(standard[text]!),
          reason: '"$text" under high contrast against the standard build',
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('highlighted row, ${brightness.name}: under high contrast a '
        '2 px ring in the text colour marks it, at least 3:1', (tester) async {
      await _pump(tester, brightness: brightness, highContrast: true);
      final scheme = _scheme(tester);
      final row = tester.widget<Material>(
        find.byKey(const ValueKey<String>('decoderSignalPickerHighlight')),
      );
      final side = (row.shape! as RoundedRectangleBorder).side;
      expect(side.width, 2);
      expect(side.color, scheme.onSurface);
      final behind = drawnBackground(
        tester,
        find.byKey(const ValueKey<String>('decoderSignalPickerHighlight')),
        base: scheme.surface,
      );
      expect(wcagContrast(side.color, behind), greaterThanOrEqualTo(3));
    });
  }
}
