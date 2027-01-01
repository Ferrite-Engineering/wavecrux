// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:io';

import 'package:crux_guards/crux_guards.dart';
import 'package:flutter_test/flutter_test.dart';

// No translucent accent-container fill in `lib/` outside a high-contrast
// branch. The high-contrast scheme turns `primaryContainer`,
// `secondaryContainer`, `tertiaryContainer` and `errorContainer` the other
// way (light on dark, dark on light), so one of them laid over the surface at
// part alpha lands mid-tone and no text reads on it. The scanner is
// crux_guards' `cruxAuditTranslucentContainerFills`; a site whose
// `MediaQuery.highContrastOf` branch draws the cue another way carries
// `// crux-hc: guarded, <where>`.
//
// What the scan cannot see (an opaque container under mismatched text, a
// colour passed through a variable first) the widgets' own high-contrast
// tests measure: test/features/decoders/widgets/transaction_table_high_contrast_test.dart
// and test/features/decoders/widgets/decoder_signal_picker_high_contrast_test.dart.

void main() {
  test('no translucent accent-container fill in lib/ outside a '
      'high-contrast branch', () {
    final sources = [
      for (final f in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') &&
            !f.path.endsWith('.g.dart') &&
            !f.path.endsWith('.freezed.dart'))
          CruxGuardSource(
            path: f.path.replaceAll(r'\', '/'),
            source: f.readAsStringSync(),
          ),
    ];

    final result = cruxAuditTranslucentContainerFills(sources: sources);

    expect(result.filesScanned, greaterThan(100));
    expect(result.isClean, isTrue, reason: result.describe());
    // Four sites, each marked: the transaction table's selected and error
    // tints (its high-contrast branch returns before them), a custom stage
    // widget's load-failure tint and the cocotb test-start tint (both
    // untinted under high contrast). Exact, so the scan is never vacuous and
    // a new marked site is a reviewed change here.
    expect(result.matchesSeen, 4);
  });
}
