// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:meta/meta.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/stems_entry.dart';
import 'package:wavecrux/domain/models/stems_file.dart';

/// How many of a stems file's paths name something in a waveform's hierarchy.
@immutable
class StemsHierarchyMatch {
  /// Creates a result.
  const StemsHierarchyMatch({
    required this.matched,
    required this.total,
    this.firstUnmatched,
  });

  /// Distinct stems paths found in the hierarchy.
  final int matched;

  /// Distinct stems paths checked.
  final int total;

  /// The first stems path, in file order, that is not in the hierarchy, or
  /// null when every path matched.
  final String? firstUnmatched;

  /// Whether every path matched.
  bool get allMatched => matched == total;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is StemsHierarchyMatch &&
          other.matched == matched &&
          other.total == total &&
          other.firstUnmatched == firstUnmatched);

  @override
  int get hashCode => Object.hash(matched, total, firstUnmatched);

  @override
  String toString() =>
      'StemsHierarchyMatch($matched of $total, first unmatched: '
      '$firstUnmatched)';
}

/// Checks each path in [stems] against the hierarchy under [roots].
///
/// **Exact, and by kind**: a `++ scope` path matches a scope whose
/// [Scope.path] is the same string, and a `++ var` path matches a variable
/// whose `Variable.fullPath` is the same string. That is the rule RTL
/// annotation resolves by (the editor host's value query looks a path up in
/// `signalVariablesByPathProvider`, a map keyed by `fullPath`), so the count
/// says how much of the file annotation can use. It is deliberately not
/// [StemsFile.lookup]'s case-folding, leaf-name fallback: a fallback hit is
/// the mismatch this check exists to surface, such as a simulator that dumps
/// the design under `tb.dut` while the sources elaborate it as `top`, or
/// Icarus's `$ivl_for_loop0` scopes.
///
/// A path that appears more than once (a cyclic instantiation records its
/// scope again) is counted once.
StemsHierarchyMatch matchStemsToHierarchy(StemsFile stems, List<Scope> roots) {
  final scopePaths = <String>{};
  final variablePaths = <String>{};
  void collect(List<Scope> scopes) {
    for (final scope in scopes) {
      scopePaths.add(scope.path);
      for (final variable in scope.variables) {
        variablePaths.add(variable.fullPath);
      }
      collect(scope.childScopes);
    }
  }

  collect(roots);

  final seen = <(StemsEntryKind, String)>{};
  var matched = 0;
  String? firstUnmatched;
  for (final entry in stems.entries) {
    if (!seen.add((entry.kind, entry.path))) continue;
    final found = switch (entry.kind) {
      StemsEntryKind.scope => scopePaths.contains(entry.path),
      StemsEntryKind.variable => variablePaths.contains(entry.path),
    };
    if (found) {
      matched++;
    } else {
      firstUnmatched ??= entry.path;
    }
  }
  return StemsHierarchyMatch(
    matched: matched,
    total: seen.length,
    firstUnmatched: firstUnmatched,
  );
}
