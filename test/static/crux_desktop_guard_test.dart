// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:io';

import 'package:crux_guards/crux_guards.dart';
import 'package:flutter_test/flutter_test.dart';

// The desktop layout is the Crux Desktop layer, not stock Material: dialogs
// open through `showCruxDialog` and are a `CruxDialog`, settings that apply at
// once are a `CruxSwitch`, options inside a form that applies on OK are
// checkboxes in a `CruxFormRow`, a row's actions are a `CruxOverflowMenu`
// ("⋯") plus a right-click menu, and transient feedback goes through the toast
// helpers. The scanner is crux_guards' `cruxAuditCruxDesktop`.
//
// A call site that renders only in the phone layout keeps the Material
// pattern behind `// crux-desktop: phone-only, <why>` on the line above its
// statement or member. `crux_desktop_allow_list.txt` holds the exact counts of
// sites that have not moved yet; it only shrinks.
//
// The stock leaf controls (buttons, icon buttons, fields, checkboxes,
// radios, chips, sliders, list tiles) joined the scan after every other
// pattern was already at zero. Only they may have entries: a site the owned
// control cannot carry yet, with its reason.

/// The patterns that were at zero before the stock leaf controls joined the
/// scan, and stay there: none of them may have an allow-list entry.
const _alwaysEmpty = <CruxDesktopPattern>{
  CruxDesktopPattern.showDialog,
  CruxDesktopPattern.alertDialog,
  CruxDesktopPattern.simpleDialog,
  CruxDesktopPattern.snackBar,
  CruxDesktopPattern.showSnackBar,
  CruxDesktopPattern.moreVert,
  CruxDesktopPattern.materialSwitch,
  CruxDesktopPattern.switchListTile,
  CruxDesktopPattern.switchAdaptive,
  CruxDesktopPattern.checkboxListTile,
  CruxDesktopPattern.segmentedButton,
  CruxDesktopPattern.dropdownButton,
  CruxDesktopPattern.dropdownButtonFormField,
};

void main() {
  test('no raw Material pattern the Crux Desktop layer replaces', () {
    final sources = [
      for (final f in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') && !f.path.endsWith('.g.dart'))
          CruxGuardSource(
            path: f.path.replaceAll(r'\', '/'),
            source: f.readAsStringSync(),
          ),
    ];
    final allowances = cruxParseDesktopAllowList(
      File('test/static/crux_desktop_allow_list.txt').readAsStringSync(),
    );

    // Every other pattern stays at zero: no entry for a dialog, snack bar,
    // switch, checkbox tile, overflow icon, segmented button or dropdown.
    expect(
      [
        for (final a in allowances)
          if (_alwaysEmpty.contains(a.pattern)) a.toString(),
      ],
      isEmpty,
      reason:
          'crux_desktop_allow_list.txt holds only stock leaf controls the '
          'owned controls cannot carry yet',
    );

    final result = cruxAuditCruxDesktop(
      sources: sources,
      allowances: allowances,
    );

    expect(result.filesScanned, greaterThan(100));
    expect(result.isClean, isTrue, reason: result.describe());
  });
}
