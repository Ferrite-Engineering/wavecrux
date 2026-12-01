// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Technical values (signal names, values, times, paths) are drawn in one face,
// JetBrains Mono as crux_theme bundles it (kCruxMonoFontFamily, with
// kCruxMonoFontFamilyFallback). A bare 'monospace' request draws whatever the
// platform maps it to, and a request for the family by its plain name finds
// no font at all, because only the package-qualified family is bundled.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

String _code(String source) => source
    .split('\n')
    .map((line) {
      final comment = line.indexOf('//');
      return comment < 0 ? line : line.substring(0, comment);
    })
    .join('\n');

void main() {
  test('no widget asks for a monospace face by a literal name', () {
    final pattern = RegExp(
      "fontFamily:[^,)]*'(monospace|JetBrainsMono)'"
      "|fontFamilyFallback:[^)]*'(FiraCode|Courier New)'",
    );
    final findings = <String>[];
    var scanned = 0;
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      if (file.path.endsWith('.g.dart')) continue;
      scanned++;
      final rel = p.posix.joinAll(p.split(file.path));
      final lines = _code(file.readAsStringSync()).split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (pattern.hasMatch(lines[i])) {
          findings.add('$rel:${i + 1}: use kCruxMonoFontFamily');
        }
      }
    }
    expect(scanned, greaterThan(500));
    expect(findings, isEmpty, reason: findings.join('\n'));
  });
}
