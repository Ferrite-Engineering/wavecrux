// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// `wavecrux info` lists scopes breadth-first at every depth, at most
// `kInfoScopeLimit`, and says `truncated` whenever any scope is left out.
// Expected values are worked by hand from the VCD text each test writes.

@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/headless/wave_commands.dart';
import 'package:wavecrux/headless/wavecrux_cli.dart';

Future<(int, String)> _run(List<String> argv) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await WaveCruxCli(
    telemetry: () => null,
  ).run(argv, out: out, err: err);
  return (code, out.toString());
}

/// The issue's `deep.vcd`, verbatim.
const String _deepVcd = r'''
$timescale 1ns $end
$scope module top $end
$var wire 1 # clk $end
$scope module u $end
$var wire 1 $ a $end
$scope module v $end
$var wire 1 % b $end
$upscope $end
$upscope $end
$upscope $end
$enddefinitions $end
#0
0#
0$
0%
#10
1#
''';

/// A VCD whose scopes are given as nested `(name, children)` records, one
/// wire per scope.
String _vcd(List<_N> roots) {
  final b = StringBuffer(r'$timescale 1ns $end')..writeln();
  var id = 0;
  final ids = <String>[];
  void emit(_N n) {
    b.writeln('\$scope module ${n.name} \$end');
    final v = 'v${id++}';
    ids.add(v);
    b.writeln('\$var wire 1 $v w \$end');
    n.children.forEach(emit);
    b.writeln(r'$upscope $end');
  }

  roots.forEach(emit);
  b
    ..writeln(r'$enddefinitions $end')
    ..writeln('#0');
  for (final v in ids) {
    b.writeln('0$v');
  }
  return b.toString();
}

class _N {
  const _N(this.name, [this.children = const <_N>[]]);
  final String name;
  final List<_N> children;
}

void main() {
  late Directory dir;

  setUpAll(() => dir = Directory.systemTemp.createTempSync('info_scopes'));
  tearDownAll(() => dir.deleteSync(recursive: true));

  Future<Map<String, Object?>> info(String name, String vcd) async {
    final path = p.join(dir.path, name);
    File(path).writeAsStringSync(vcd);
    final (code, out) = await _run(<String>['info', path, '--json']);
    expect(code, 0);
    final doc = jsonDecode(out) as Map<String, Object?>;
    return doc['body']! as Map<String, Object?>;
  }

  List<String> paths(Map<String, Object?> doc) => <String>[
    for (final s in (doc['scopes']! as List<Object?>))
      (s! as Map<String, Object?>)['path']! as String,
  ];

  test('the limit is 50', () => expect(kInfoScopeLimit, 50));

  test('deep.vcd lists all three scopes and is not truncated', () async {
    final doc = await info('deep.vcd', _deepVcd);
    expect(doc['scope_count'], 3);
    expect(paths(doc), <String>['top', 'top.u', 'top.u.v']);
    expect(doc['truncated'], false);
  });

  test('60 scopes list 50 and say truncated', () async {
    // top plus 59 children c00..c58: 60 scopes. Breadth-first, the list is
    // top, c00 .. c48 (1 + 49 = 50).
    final doc = await info(
      'wide60.vcd',
      _vcd(<_N>[
        _N('top', <_N>[
          for (var i = 0; i < 59; i++) _N('c${i.toString().padLeft(2, '0')}'),
        ]),
      ]),
    );
    expect(doc['scope_count'], 60);
    final listed = paths(doc);
    expect(listed, hasLength(50));
    expect(listed.first, 'top');
    expect(listed.last, 'top.c48');
    expect(doc['truncated'], true);
  });

  test('exactly 50 scopes is not truncated', () async {
    final doc = await info(
      'wide50.vcd',
      _vcd(<_N>[
        _N('top', <_N>[for (var i = 0; i < 49; i++) _N('c$i')]),
      ]),
    );
    expect(doc['scope_count'], 50);
    expect(paths(doc), hasLength(50));
    expect(doc['truncated'], false);
  });

  test('scopes come level by level, hierarchy order within a level', () async {
    // top: a (a1 (a11)), b, c;  top2: x.
    // Depth-first would give top, top.a, top.a.a1 ...; breadth-first gives
    // level 0: top, top2; level 1: top.a, top.b, top.c, top2.x;
    // level 2: top.a.a1; level 3: top.a.a1.a11.
    final doc = await info(
      'levels.vcd',
      _vcd(const <_N>[
        _N('top', <_N>[
          _N('a', <_N>[
            _N('a1', <_N>[_N('a11')]),
          ]),
          _N('b'),
          _N('c'),
        ]),
        _N('top2', <_N>[_N('x')]),
      ]),
    );
    expect(paths(doc), <String>[
      'top',
      'top2',
      'top.a',
      'top.b',
      'top.c',
      'top2.x',
      'top.a.a1',
      'top.a.a1.a11',
    ]);
    expect(doc['scope_count'], 8);
    expect(doc['truncated'], false);
  });

  test('the text form says how many scopes were left out', () async {
    final path = p.join(dir.path, 'text60.vcd');
    File(path).writeAsStringSync(
      _vcd(<_N>[
        _N('top', <_N>[for (var i = 0; i < 59; i++) _N('c$i')]),
      ]),
    );
    final (code, out) = await _run(<String>['info', path]);
    expect(code, 0);
    final lines = out.trimRight().split('\n');
    expect(lines.last, '  ... 10 more scopes not listed');
    expect(lines, contains('60 signals in 60 scopes'));
  });

  test('the text form of a complete list has no left-out line', () async {
    final path = p.join(dir.path, 'textdeep.vcd');
    File(path).writeAsStringSync(_deepVcd);
    final (_, out) = await _run(<String>['info', path]);
    expect(out, isNot(contains('not listed')));
    expect(out, contains('  top.u.v (1 signals)'));
  });
}
