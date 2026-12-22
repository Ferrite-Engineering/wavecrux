// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Static guard: a skipped test carries its reason in the skip string.
///
/// `skip: true` prints only "Skip" in the test output, so the reason a test
/// is parked lives in a comment nobody reads from a CI log. `skip: '<why>'`
/// prints the reason next to the test name on every run, which is the only
/// place a reader of the CI output sees it. `testWidgets` accepts only a bool,
/// so a skipped widget test sits in a `group` that carries the reason.
///
/// Scans `test/` and `integration_test/`; comments are exempt so a comment
/// may still name the anti-pattern.
void main() {
  group('findBareSkips', () {
    test('flags skip: true', () {
      expect(findBareSkips("test('x', () {}, skip: true);"), [1]);
    });

    test('flags skip:true without a space and on a later line', () {
      expect(findBareSkips('a;\nb(\n  skip:true,\n);'), [3]);
    });

    test('accepts a reason string and a computed gate', () {
      expect(findBareSkips("test('x', () {}, skip: 'needs a GPU');"), isEmpty);
      expect(
        findBareSkips("test('x', () {}, skip: !Platform.isLinux);"),
        isEmpty,
      );
      expect(findBareSkips("test('x', () {}, skip: _skipReason);"), isEmpty);
      expect(findBareSkips("test('x', () {}, skip: false);"), isEmpty);
    });

    test('ignores comments', () {
      expect(findBareSkips('// skip: true\n/* skip: true */'), isEmpty);
    });
  });

  test('every skipped test names its reason in the skip string', () {
    final offenders = <String>[];
    for (final root in const ['test', 'integration_test']) {
      final dir = Directory(root);
      if (!dir.existsSync()) continue;
      for (final entity in dir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        if (entity.path.endsWith('skip_reason_guard_test.dart')) continue;
        for (final line in findBareSkips(entity.readAsStringSync())) {
          offenders.add('${entity.path}:$line');
        }
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          "Replace `skip: true` with `skip: '<why it is skipped>'` so the "
          'reason shows in the test output. `testWidgets` takes only a bool, '
          "so wrap it in a `group(..., skip: '<why>')`. Offenders:\n"
          '  ${offenders.join('\n  ')}',
    );
  });
}

/// The 1-based lines in [source] where a `skip:` argument is the literal
/// `true`, comments excluded. A computed gate (`skip: !kIsWeb`) is left alone:
/// its condition is the reason, and it reads as one in the source.
List<int> findBareSkips(String source) {
  final code = _blankComments(source);
  final re = RegExp(r'\bskip\s*:\s*true\b');
  return [for (final m in re.allMatches(code)) _lineOf(code, m.start)];
}

String _blankComments(String source) {
  String blank(Match m) => m.group(0)!.replaceAll(RegExp(r'[^\n]'), ' ');
  return source
      .replaceAllMapped(RegExp(r'/\*[\s\S]*?\*/'), blank)
      .replaceAllMapped(RegExp(r'//[^\n]*'), blank);
}

int _lineOf(String text, int offset) =>
    '\n'.allMatches(text.substring(0, offset)).length + 1;
