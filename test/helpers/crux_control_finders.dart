// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:flutter_test/flutter_test.dart';

/// Finds the [CruxButton] named [label].
///
/// `find.text` does not see a [CruxButton] with an icon: its label is one text
/// run with the glyph inline, so the run's plain text is not [label] alone.
Finder findCruxButton(String label) => find.byWidgetPredicate(
  (widget) => widget is CruxButton && widget.label == label,
  description: 'CruxButton "$label"',
);

/// Finds the [CruxIconButton] whose tooltip is [tooltip].
Finder findCruxIconButton(String tooltip) => find.byWidgetPredicate(
  (widget) => widget is CruxIconButton && widget.tooltip == tooltip,
  description: 'CruxIconButton "$tooltip"',
);

/// Finds the [CruxChip] named [label].
Finder findCruxChip(String label) => find.byWidgetPredicate(
  (widget) => widget is CruxChip && widget.label == label,
  description: 'CruxChip "$label"',
);
