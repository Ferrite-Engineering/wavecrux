// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Static guard: `lib/` does not spell tier names in its own switch.
///
/// The fixed English tier names (`Open Core`, `EDU`, `Pro`, `Enterprise`)
/// for machine-facing text come from `LicenseTier.englishName` in
/// `crux_license`; user-facing text takes the localized strings. A local
/// `LicenseTier.x => '<name>'` arm is a second copy that drifts from both.
void main() {
  test('findTierNameArms flags a switch arm that returns a literal', () {
    expect(findTierNameArms("  LicenseTier.pro => 'Pro',"), [1]);
    expect(
      findTierNameArms("a;\n  LicenseTier.pro || LicenseTier.edu => 'Pro',"),
      [2],
    );
    expect(findTierNameArms('  LicenseTier.pro => l10n.tierPro,'), isEmpty);
    expect(findTierNameArms("  LicenseTier.openCore => '',"), isEmpty);
    expect(findTierNameArms("// LicenseTier.pro => 'Pro'"), isEmpty);
  });

  test('no file under lib/ spells a tier name in a switch arm', () {
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.contains('${Platform.pathSeparator}l10n')) continue;
      for (final line in findTierNameArms(entity.readAsStringSync())) {
        offenders.add('${entity.path}:$line');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'Use LicenseTier.englishName (crux_license) for machine-facing '
          'text, or the localized strings for UI. Offenders:\n'
          '  ${offenders.join('\n  ')}',
    );
  });
}

/// The 1-based lines in [source] where a `LicenseTier` switch arm returns a
/// non-empty string literal, comments excluded.
List<int> findTierNameArms(String source) {
  final lines = source.split('\n');
  final arm = RegExp(r'''LicenseTier\.\w+[^=]*=>\s*(['"])(?!\1)''');
  return [
    for (var i = 0; i < lines.length; i++)
      if (!lines[i].trimLeft().startsWith('//') && arm.hasMatch(lines[i]))
        i + 1,
  ];
}
