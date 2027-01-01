// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The app's cocotb log parser over the shared log corpus. The VS Code
// extension's terminal links read the same file (crux-vscode,
// packages/wavecrux/test/links/cocotb-corpus.test.ts), so the two surfaces
// read a log the same way. The expected values are worked out by hand from
// each line, never from a parser.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/services/cocotb/cocotb_log_parser.dart';

void main() {
  const parser = CocotbLogParser();
  final corpus =
      jsonDecode(
            File('test/fixtures/cocotb/shared_corpus.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final cases = (corpus['cases'] as List<dynamic>).cast<Map<String, dynamic>>();

  test('the corpus has cases', () => expect(cases, isNotEmpty));

  for (final c in cases) {
    test(c['name'] as String, () {
      final entries = parser.parse(c['line'] as String, 'sim.log').entries;
      final expected = c['entry'] as Map<String, dynamic>?;
      if (expected == null) {
        expect(entries, isEmpty);
        return;
      }
      final entry = entries.single;
      expect(entry.simTimeString, expected['time']);
      expect(entry.simTimeTicks, expected['ticks']);
      expect(entry.severity.name, expected['severity']);
      expect(entry.loggerName, expected['logger']);
      for (final name in (c['names'] as List<dynamic>).cast<String>()) {
        expect(entry.message, contains(name));
      }
    });
  }
}
