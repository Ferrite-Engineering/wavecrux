// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// Array elements keep the name the dump gives them.
///
/// wellen reads a VCD or FST variable whose name ends in an index that does
/// not match its width (`\mem[0]`, 8 bits wide) as an array element and splits
/// the name: a synthetic [ScopeType.vhdlArray] scope named `\mem` holding a
/// variable named `[0]`, so the element's path reads `top.\mem.[0]`. Verilator
/// writes an unpacked array to FST as a scope holding one variable per
/// element, which wellen splits the same way, or (with an array-typed scope)
/// leaves as a bare `[0]` under the scope.
///
/// GTKWave, the dump text and every simulator call the element `\mem[0]` or
/// `cam_dphy_dat[0]`, so [nameArrayElements] puts that name back:
///
/// 1. **Fold.** A [ScopeType.vhdlArray] scope whose variables are all named
///    `[...]`, and whose child scopes are all such scopes, is replaced in its
///    parent by its elements, each named after the whole chain:
///    `top.\mem.[0]` becomes `top.\mem[0]`, `top.m.[1].[2]` becomes
///    `top.m[1][2]`.
/// 2. **Name.** A variable named `[...]` left in any other scope, a
///    [ScopeType.svArray] one among them, is renamed after that scope, and
///    after each enclosing scope while the scope's own name is an index:
///    `[0]` under `cam_dphy_dat` becomes `cam_dphy_dat[0]`, `[1]` under
///    `m.[0]` becomes `m[0][1]`. The scope stays, as it does in the dump.
///
/// A fold that would give two variables of one scope the same name is not
/// made; the scope stays as wellen built it. Signal references, widths and
/// types are untouched. GHW is never rewritten: there a VHDL array is a real
/// level of the design, which GHDL itself names `mem.[0]`, so only VCD and
/// FST are passed through ([appliesToFormat]).
///
/// Flutter-free: the headless command line builds its hierarchy through the
/// same provider.
library;

import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/variable.dart';

/// Whether [nameArrayElements] rewrites a hierarchy read from a file of
/// [fileFormat] (the provider's `fileFormat` string: `VCD`, `FST`, `GHW`).
bool appliesToFormat(String fileFormat) =>
    fileFormat == 'VCD' || fileFormat == 'FST';

/// [roots] with every array element named as the dump names it; see the
/// library comment. Returns [roots] itself when nothing changes.
List<Scope> nameArrayElements(List<Scope> roots) {
  var changed = false;
  final out = <Scope>[];
  // An element declared before any `$scope` (`\mem[0]` at the top level)
  // gives a root array scope; it folds into the unnamed root-level scope.
  final rootElements = <Variable>[];
  for (final root in roots) {
    if (root.path.isNotEmpty && _foldable(root)) {
      rootElements.addAll(_elements(root, root.name, ''));
      changed = true;
      continue;
    }
    final rebuilt = _rebuild(root, const []);
    if (!identical(rebuilt, root)) changed = true;
    out.add(rebuilt);
  }
  if (!changed) return roots;
  if (rootElements.isEmpty) return out;

  final levelIndex = out.indexWhere((s) => s.path.isEmpty);
  final level = levelIndex < 0
      ? const Scope(name: '', type: ScopeType.module, path: '')
      : out[levelIndex];
  final merged = [...level.variables, ...rootElements];
  final seen = <String>{};
  if (!merged.every((v) => seen.add(v.name))) {
    // Two rows would share a path; keep wellen's shape for the root.
    return [for (final root in roots) _rebuild(root, const [])];
  }
  final newLevel = level.copyWith(variables: merged);
  if (levelIndex < 0) return [newLevel, ...out];
  return [...out]..[levelIndex] = newLevel;
}

bool _isIndexName(String name) => name.startsWith('[');

/// [scope] rebuilt bottom-up. [ancestors] are the names of the scopes above
/// it, outermost first.
Scope _rebuild(Scope scope, List<String> ancestors) {
  final names = [...ancestors, scope.name];
  var changed = false;

  // Children first, so a fold below has already happened when this scope
  // decides about its own variables.
  final keptScopes = <Scope>[];
  final folded = <Variable>[];
  for (final child in scope.childScopes) {
    final elements = _foldable(child)
        ? _elements(child, child.name, scope.path)
        : null;
    if (elements != null) {
      folded.addAll(elements);
      changed = true;
      continue;
    }
    final rebuilt = _rebuild(child, names);
    if (!identical(rebuilt, child)) changed = true;
    keptScopes.add(rebuilt);
  }

  // A `[...]` variable left in a scope that is not a synthetic array scope
  // takes the array's name from the scope (and its index-named parents). The
  // unnamed root-level scope names no array.
  var variables = scope.variables;
  if (scope.type != ScopeType.vhdlArray &&
      scope.path.isNotEmpty &&
      variables.any((v) => _isIndexName(v.name))) {
    final base = _arrayBase(names);
    variables = [
      for (final v in variables)
        if (_isIndexName(v.name)) v.copyWith(name: '$base${v.name}') else v,
    ];
    changed = true;
  }

  if (folded.isNotEmpty) variables = [...variables, ...folded];
  if (!changed) return scope;

  // Never let two rows of one scope share a path: one would shadow the other
  // in every by-path lookup. Keep wellen's own shape instead.
  final seen = <String>{};
  for (final v in variables) {
    if (!seen.add(v.name)) return _withRebuiltChildrenOnly(scope, ancestors);
  }

  return scope.copyWith(childScopes: keptScopes, variables: variables);
}

/// [scope] with only its child scopes rebuilt (no fold into it, no renaming
/// of its own variables): the fallback when renaming would collide.
Scope _withRebuiltChildrenOnly(Scope scope, List<String> ancestors) {
  final names = [...ancestors, scope.name];
  return scope.copyWith(
    childScopes: [for (final c in scope.childScopes) _rebuild(c, names)],
  );
}

/// The array name a `[...]` variable in the scope named by the last of
/// [names] continues: that scope's name, preceded by each enclosing scope's
/// while the inner name is itself an index (`m`, `[0]` gives `m[0]`).
String _arrayBase(List<String> names) {
  var start = names.length - 1;
  while (start > 0 && _isIndexName(names[start])) {
    start--;
  }
  return names.sublist(start).join();
}

/// Whether [scope] is a synthetic array scope that folds whole into its
/// parent: a [ScopeType.vhdlArray] holding only `[...]` variables and
/// index-named array scopes that fold in turn, and at least one of either.
bool _foldable(Scope scope) {
  if (scope.type != ScopeType.vhdlArray) return false;
  if (scope.variables.isEmpty && scope.childScopes.isEmpty) return false;
  for (final v in scope.variables) {
    if (!_isIndexName(v.name)) return false;
  }
  for (final c in scope.childScopes) {
    if (!_isIndexName(c.name) || !_foldable(c)) return false;
  }
  return true;
}

/// The elements of a foldable [scope], named [prefix] plus their indices and
/// placed in the scope at [scopePath].
List<Variable> _elements(Scope scope, String prefix, String scopePath) => [
  for (final v in scope.variables)
    v.copyWith(name: '$prefix${v.name}', scopePath: scopePath),
  for (final c in scope.childScopes)
    ..._elements(c, '$prefix${c.name}', scopePath),
];

/// The paths a session written before array elements were named may hold
/// for one element, newest naming first, or none when [path] has no `.[`.
///
/// `top.\mem.[0]` and `top.cam_dphy_dat.cam_dphy_dat.[0]` fold
/// (`top.\mem[0]`); `top.cam_dphy_dat.[0]` and `top.m.[0].[1]` may instead
/// have been named in place (`top.cam_dphy_dat.cam_dphy_dat[0]`,
/// `top.m.[0].m[0][1]`). A caller tries each against the opened file, and
/// only when [path] itself names nothing there.
List<String> legacyArrayElementPathCandidates(String path) {
  final firstSplit = path.indexOf('.[');
  if (firstSplit < 0) return const [];
  final folded = path.replaceAll('.[', '[');

  final segments = path.split('.');
  final leaf = segments.last;
  final candidates = <String>[folded];
  if (_isIndexName(leaf) && segments.length >= 2) {
    final scopeSegments = segments.sublist(0, segments.length - 1);
    final named = [
      ...scopeSegments,
      '${_arrayBase(scopeSegments)}$leaf',
    ].join('.');
    if (named != folded) candidates.add(named);
  }
  return candidates;
}
