// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The hierarchy rewrite that puts an array element's own name back
// (`\mem[0]`, `cam_dphy_dat[0]`), on hand-built trees in the exact shapes
// wellen 0.25 builds (vcd.rs `parse_name`, hierarchy.rs
// `add_var_raw_name`): a synthetic vhdlArray scope named after the array
// holding variables named `[i]`, chains of them for more dimensions, and a
// bare `[i]` left under an array-typed scope. The real files are read in
// test/headless/array_element_names_cli_test.dart.

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/waveform/array_element_names.dart';

Variable _v(String name, String scopePath, String ref, {int width = 8}) =>
    Variable(
      name: name,
      varType: VarType.reg,
      direction: VarDirection.unknown,
      signalRef: ref,
      scopePath: scopePath,
      bitWidth: width,
    );

Scope _s(
  String name,
  String path, {
  ScopeType type = ScopeType.module,
  List<Scope> scopes = const [],
  List<Variable> vars = const [],
}) => Scope(
  name: name,
  type: type,
  path: path,
  childScopes: scopes,
  variables: vars,
);

List<String> _paths(List<Scope> roots) {
  final out = <String>[];
  void walk(Scope s) {
    out.addAll(s.variables.map((v) => v.fullPath));
    s.childScopes.forEach(walk);
  }

  roots.forEach(walk);
  return out;
}

void main() {
  group('fold', () {
    test(r'Icarus \mem[0]: the array scope folds into its parent', () {
      // esc.vcd of wavecrux#132: `$var reg 8 ! \mem[0] $end` in `top`.
      final roots = [
        _s(
          'top',
          'top',
          vars: [_v('memory', 'top', '1'), _v('clk', 'top', '2', width: 1)],
          scopes: [
            _s(
              r'\mem',
              r'top.\mem',
              type: ScopeType.vhdlArray,
              vars: [_v('[0]', r'top.\mem', '0')],
            ),
          ],
        ),
      ];
      final out = nameArrayElements(roots);
      expect(_paths(out), ['top.memory', 'top.clk', r'top.\mem[0]']);
      final top = out.single;
      expect(top.childScopes, isEmpty);
      final element = top.variables.last;
      expect(element.name, r'\mem[0]');
      expect(element.scopePath, 'top');
      expect(element.signalRef, '0');
      expect(element.bitWidth, 8);
      expect(element.varType, VarType.reg);
    });

    test('Verilator scope + element: the element keeps the scope', () {
      // wavecrux#139: scope `cam_dphy_dat`, var `cam_dphy_dat[0]` (2 bits).
      final roots = [
        _s(
          'top',
          'top',
          scopes: [
            _s(
              'cam_dphy_dat',
              'top.cam_dphy_dat',
              scopes: [
                _s(
                  'cam_dphy_dat',
                  'top.cam_dphy_dat.cam_dphy_dat',
                  type: ScopeType.vhdlArray,
                  vars: [
                    _v('[0]', 'top.cam_dphy_dat.cam_dphy_dat', '5', width: 2),
                    _v('[1]', 'top.cam_dphy_dat.cam_dphy_dat', '6', width: 2),
                  ],
                ),
              ],
            ),
          ],
        ),
      ];
      expect(_paths(nameArrayElements(roots)), [
        'top.cam_dphy_dat.cam_dphy_dat[0]',
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      ]);
    });

    test('a chain of array scopes folds whole', () {
      // `m[1][2]`: scopes `m` -> `[1]`, var `[2]`.
      final roots = [
        _s(
          'top',
          'top',
          scopes: [
            _s(
              'm',
              'top.m',
              type: ScopeType.vhdlArray,
              scopes: [
                for (final i in [0, 1])
                  _s(
                    '[$i]',
                    'top.m.[$i]',
                    type: ScopeType.vhdlArray,
                    vars: [
                      for (final j in [0, 1, 2])
                        _v('[$j]', 'top.m.[$i]', '$i$j'),
                    ],
                  ),
              ],
            ),
          ],
        ),
      ];
      final out = nameArrayElements(roots);
      expect(_paths(out), [
        'top.m[0][0]',
        'top.m[0][1]',
        'top.m[0][2]',
        'top.m[1][0]',
        'top.m[1][1]',
        'top.m[1][2]',
      ]);
      expect(out.single.variables.map((v) => v.signalRef), [
        '00',
        '01',
        '02',
        '10',
        '11',
        '12',
      ]);
    });

    test('an element declared before any scope folds into the root level', () {
      final roots = [
        _s(
          r'\mem',
          r'\mem',
          type: ScopeType.vhdlArray,
          vars: [_v('[0]', r'\mem', '0')],
        ),
        _s('top', 'top', vars: [_v('clk', 'top', '1', width: 1)]),
      ];
      final out = nameArrayElements(roots);
      expect(_paths(out), [r'\mem[0]', 'top.clk']);
      expect(out.first.path, isEmpty);
    });

    test('an array scope holding anything but elements stays', () {
      final roots = [
        _s(
          'top',
          'top',
          scopes: [
            _s(
              'm',
              'top.m',
              type: ScopeType.vhdlArray,
              vars: [_v('[0]', 'top.m', '0'), _v('', 'top.m', '1')],
            ),
          ],
        ),
      ];
      expect(_paths(nameArrayElements(roots)), ['top.m.[0]', 'top.m.']);
    });

    test('a fold that would give two rows one path is not made', () {
      // A variable already named `mem[0]` beside wellen's `mem` / `[0]`.
      final roots = [
        _s(
          'top',
          'top',
          vars: [_v('mem[0]', 'top', '9')],
          scopes: [
            _s(
              'mem',
              'top.mem',
              type: ScopeType.vhdlArray,
              vars: [_v('[0]', 'top.mem', '0')],
            ),
          ],
        ),
      ];
      expect(_paths(nameArrayElements(roots)), ['top.mem[0]', 'top.mem.[0]']);
    });

    test('a tree with no array element is returned as it was', () {
      final roots = [
        _s('top', 'top', vars: [_v('clk', 'top', '1', width: 1)]),
      ];
      expect(identical(nameArrayElements(roots), roots), isTrue);
    });
  });

  group('name in place', () {
    test('a bare [i] under an array-typed scope takes its name', () {
      // Verilator 5.052 FST: SvArray scope `cam_dphy_dat`, which wellen's
      // handle_verilator_array_element leaves holding `[0]`, `[1]`.
      final roots = [
        _s(
          'top',
          'top',
          scopes: [
            _s(
              'cam_dphy_dat',
              'top.cam_dphy_dat',
              vars: [
                _v('[0]', 'top.cam_dphy_dat', '1', width: 2),
                _v('[1]', 'top.cam_dphy_dat', '2', width: 2),
              ],
            ),
          ],
        ),
      ];
      expect(_paths(nameArrayElements(roots)), [
        'top.cam_dphy_dat.cam_dphy_dat[0]',
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      ]);
    });

    test('index-named parent scopes are part of the name', () {
      final roots = [
        _s(
          'top',
          'top',
          scopes: [
            _s(
              'm',
              'top.m',
              scopes: [
                _s(
                  '[0]',
                  'top.m.[0]',
                  vars: [_v('[1]', 'top.m.[0]', '1')],
                ),
              ],
            ),
          ],
        ),
      ];
      expect(_paths(nameArrayElements(roots)), ['top.m.[0].m[0][1]']);
    });
  });

  test('only VCD and FST are rewritten', () {
    expect(appliesToFormat('VCD'), isTrue);
    expect(appliesToFormat('FST'), isTrue);
    expect(appliesToFormat('GHW'), isFalse);
    expect(appliesToFormat('Unknown'), isFalse);
  });

  group('legacyArrayElementPathCandidates', () {
    test('a path without a split element has none', () {
      expect(legacyArrayElementPathCandidates('top.clk'), isEmpty);
      expect(legacyArrayElementPathCandidates(r'top.\mem[0]'), isEmpty);
    });

    test('the folded path comes first', () {
      expect(
        legacyArrayElementPathCandidates(r'top.\mem.[0]').first,
        r'top.\mem[0]',
      );
      expect(
        legacyArrayElementPathCandidates(
          'top.cam_dphy_dat.cam_dphy_dat.[0]',
        ).first,
        'top.cam_dphy_dat.cam_dphy_dat[0]',
      );
      expect(
        legacyArrayElementPathCandidates('top.m.[1].[2]').first,
        'top.m[1][2]',
      );
    });

    test('the in-place name follows', () {
      expect(legacyArrayElementPathCandidates('top.cam_dphy_dat.[0]'), [
        'top.cam_dphy_dat[0]',
        'top.cam_dphy_dat.cam_dphy_dat[0]',
      ]);
      expect(
        legacyArrayElementPathCandidates('top.m.[0].[1]'),
        ['top.m[0][1]', 'top.m.[0].m[0][1]'],
      );
    });
  });
}
