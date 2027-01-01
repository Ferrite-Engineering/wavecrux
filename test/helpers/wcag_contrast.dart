// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:math' as math;

import 'package:crux_material/crux_material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/theme/wavecrux_theme.dart';

// The oracle is WCAG 2.1, not the code under test: relative luminance
// L = 0.2126 R + 0.7152 G + 0.0722 B with each sRGB channel C (0..1)
// linearised as C / 12.92 when C <= 0.03928, else ((C + 0.055) / 1.055)^2.4;
// contrast ratio (L1 + 0.05) / (L2 + 0.05), L1 the lighter. Text under a
// high-contrast theme needs 7:1 (success criterion 1.4.6), a component
// boundary 3:1 (1.4.11).

double _channel(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _channel(c.r) + 0.7152 * _channel(c.g) + 0.0722 * _channel(c.b);

/// The WCAG 2.1 contrast ratio of [a] and [b] (both opaque).
double wcagContrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// The four WaveCrux themes a widget is measured under: the standard and the
/// high-contrast build of each brightness.
ThemeData wavecruxThemeFor(
  Brightness brightness, {
  required bool highContrast,
}) => switch ((brightness, highContrast)) {
  (Brightness.light, false) => WavecruxTheme.light,
  (Brightness.dark, false) => WavecruxTheme.dark,
  (Brightness.light, true) => WavecruxTheme.highContrastLight,
  (Brightness.dark, true) => WavecruxTheme.highContrastDark,
};

/// Puts [child] under the WaveCrux theme for [brightness], with
/// `MediaQuery.highContrastOf` reporting [highContrast], as the app does when
/// the platform asks for more contrast.
Widget withWavecruxContrast(
  Widget child, {
  required Brightness brightness,
  required bool highContrast,
}) => Theme(
  data: wavecruxThemeFor(brightness, highContrast: highContrast),
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(highContrast: highContrast),
      child: child,
    ),
  ),
);

/// The colour the text or icon [finder] finds is drawn in, as laid out.
Color drawnTextColor(WidgetTester tester, Finder finder) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find
        .descendant(
          of: finder,
          matching: find.byType(RichText),
          matchRoot: true,
        )
        .first,
  );
  return paragraph.text.style!.color!;
}

/// The opaque colour behind the widget [finder] finds: every fill painted
/// under it (a `ColoredBox`, a background `DecoratedBox`, a `Material` that
/// is not transparent) between it and the enclosing `Scaffold`, composited
/// from the outside in over [base], the pane's surface.
Color drawnBackground(
  WidgetTester tester,
  Finder finder, {
  required Color base,
}) {
  final fills = <Color>[];
  tester.element(finder).visitAncestorElements((element) {
    final widget = element.widget;
    if (widget is Scaffold) return false;
    Color? fill;
    if (widget is ColoredBox) {
      fill = widget.color;
    } else if (widget is DecoratedBox &&
        widget.position == DecorationPosition.background) {
      final decoration = widget.decoration;
      if (decoration is BoxDecoration) fill = decoration.color;
    } else if (widget is Material) {
      fill = switch (widget.type) {
        MaterialType.transparency => null,
        MaterialType.canvas => widget.color ?? Theme.of(element).canvasColor,
        MaterialType.card => widget.color ?? Theme.of(element).cardColor,
        _ => widget.color,
      };
    }
    if (fill != null && fill.a > 0) fills.add(fill);
    // An opaque fill hides everything further out.
    return fill == null || fill.a < 1;
  });
  var color = base;
  for (final fill in fills.reversed) {
    color = Color.alphaBlend(fill, color);
  }
  return color;
}

/// The contrast of the text or icon [finder] finds against what is drawn
/// behind it, over [base].
double drawnTextContrast(
  WidgetTester tester,
  Finder finder, {
  required Color base,
}) => wcagContrast(
  drawnTextColor(tester, finder),
  drawnBackground(tester, finder, base: base),
);
