// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/stems_entry.dart';
import 'package:wavecrux/domain/models/stems_file.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/rtl_source/stems_hierarchy_match.dart';

Variable _var(String scope, String name) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.implicit,
  signalRef: '$scope.$name',
  scopePath: scope,
  bitWidth: 1,
);

StemsEntry _scope(String path) => StemsEntry(
  path: path,
  sourceFile: '/w/top.v',
  lineNumber: 1,
  kind: StemsEntryKind.scope,
);

StemsEntry _v(String path) => StemsEntry(
  path: path,
  sourceFile: '/w/top.v',
  lineNumber: 2,
  kind: StemsEntryKind.variable,
);

/// A testbench dump, built by hand:
///
/// ```text
/// tb                      scope
///   tb.clk                var
///   tb.dut                scope
///     tb.dut.clk          var
///     tb.dut.q            var
///     tb.dut.u_cpu        scope
///       tb.dut.u_cpu.acc  var
///     tb.dut.gen_valid    scope
///       tb.dut.gen_valid.K_slicing                 scope
///         tb.dut.gen_valid.K_slicing.$ivl_for_loop0   scope
///           tb.dut.gen_valid.K_slicing.$ivl_for_loop0.i  var
/// ```
///
/// The last branch is the shape Icarus Verilog dumps for a generate loop: it
/// adds a `$ivl_for_loop0` scope the RTL does not have.
const _loop = r'tb.dut.gen_valid.K_slicing.$ivl_for_loop0';
final List<Scope> _hierarchy = [
  Scope(
    name: 'tb',
    path: 'tb',
    type: ScopeType.module,
    variables: [_var('tb', 'clk')],
    childScopes: [
      Scope(
        name: 'dut',
        path: 'tb.dut',
        type: ScopeType.module,
        variables: [_var('tb.dut', 'clk'), _var('tb.dut', 'q')],
        childScopes: [
          Scope(
            name: 'u_cpu',
            path: 'tb.dut.u_cpu',
            type: ScopeType.module,
            variables: [_var('tb.dut.u_cpu', 'acc')],
          ),
          Scope(
            name: 'gen_valid',
            path: 'tb.dut.gen_valid',
            type: ScopeType.module,
            childScopes: [
              Scope(
                name: 'K_slicing',
                path: 'tb.dut.gen_valid.K_slicing',
                type: ScopeType.module,
                childScopes: [
                  Scope(
                    name: r'$ivl_for_loop0',
                    path: _loop,
                    type: ScopeType.module,
                    variables: [_var(_loop, 'i')],
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ],
  ),
];

void main() {
  test('counts exact, kind-matched paths, worked by hand', () {
    final stems = StemsFile(
      entries: [
        _scope('tb.dut'), //                       1 match
        _v('tb.dut.clk'), //                       2 match
        _v('tb.dut.q'), //                         3 match
        _v('tb.dut.cnt'), //                       4 no: not dumped
        _scope('tb.dut.u_cpu'), //                 5 match
        _v('tb.dut.u_cpu.acc'), //                 6 match
        _v('tb.dut.gen_valid.K_slicing.i'), //     7 no: Icarus scope in between
        _v('tb.dut.clk'), //                       repeat of 2, not counted
        _v('tb.dut.u_cpu'), //                     8 no: a scope, not a var
        _v('TB.DUT.CLK'), //                       9 no: case differs
      ],
    );
    // Nine distinct paths; 1, 2, 3, 5, 6 are in the hierarchy as the kind
    // the entry claims. The first that is not, in file order, is entry 4.
    expect(
      matchStemsToHierarchy(stems, _hierarchy),
      const StemsHierarchyMatch(
        matched: 5,
        total: 9,
        firstUnmatched: 'tb.dut.cnt',
      ),
    );
  });

  test('stems elaborated from the RTL top miss a testbench prefix', () {
    // The dialog elaborates from the design's own top, `dut_top`, while the
    // simulator dumped it under `tb.dut`: nothing matches, and the first path
    // named is the top scope itself, which is the actionable one.
    final stems = StemsFile(
      entries: [_scope('dut_top'), _v('dut_top.clk'), _v('dut_top.q')],
    );
    expect(
      matchStemsToHierarchy(stems, _hierarchy),
      const StemsHierarchyMatch(
        matched: 0,
        total: 3,
        firstUnmatched: 'dut_top',
      ),
    );
  });

  test('every path matching names no example', () {
    final stems = StemsFile(
      entries: [_scope('tb'), _v('tb.clk'), _scope(_loop), _v('$_loop.i')],
    );
    final match = matchStemsToHierarchy(stems, _hierarchy);
    expect(
      match,
      const StemsHierarchyMatch(matched: 4, total: 4),
    );
    expect(match.allMatched, isTrue);
  });

  test('an empty stems file or an empty hierarchy', () {
    expect(
      matchStemsToHierarchy(const StemsFile(), _hierarchy),
      const StemsHierarchyMatch(matched: 0, total: 0),
    );
    expect(
      matchStemsToHierarchy(StemsFile(entries: [_v('tb.clk')]), const []),
      const StemsHierarchyMatch(
        matched: 0,
        total: 1,
        firstUnmatched: 'tb.clk',
      ),
    );
  });
}
