// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// LegacyArrayPaths: which saved paths move, and to what. The paths a 2.0
// session holds are wellen's split ones (`top.\mem.[0]`); the opened file
// decides whether each still exists (a GHW array, which keeps `.[`) or now
// has its element name.

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/session_state.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/session/legacy_array_paths.dart';

import '../../helpers/fake_waveform_data_source.dart';

Variable _v(String name, String scopePath, String ref) => Variable(
  name: name,
  varType: VarType.reg,
  direction: VarDirection.unknown,
  signalRef: ref,
  scopePath: scopePath,
  bitWidth: 8,
);

FakeWaveformDataSource _source(List<Variable> vars, List<Scope> scopes) =>
    FakeWaveformDataSource(
      scopes: [
        Scope(
          name: 'top',
          type: ScopeType.module,
          path: 'top',
          variables: vars,
          childScopes: scopes,
        ),
      ],
    );

void main() {
  test('a split path moves to the element the file has now', () {
    final source = _source([_v(r'\mem[0]', 'top', '3')], const []);
    final moved = LegacyArrayPaths.lookup(source, {
      r'top.\mem.[0]',
      'top.clk',
    });
    expect(moved.keys, [r'top.\mem.[0]']);
    expect(moved[r'top.\mem.[0]']!.fullPath, r'top.\mem[0]');
  });

  test('a path the file still has stays (a GHW array)', () {
    final source = _source(const [], [
      Scope(
        name: 'mem',
        type: ScopeType.vhdlArray,
        path: 'top.mem',
        variables: [_v('[0]', 'top.mem', '3')],
      ),
    ]);
    expect(LegacyArrayPaths.lookup(source, {'top.mem.[0]'}), isEmpty);
  });

  test('an element named in place under its array scope', () {
    final source = _source(const [], [
      Scope(
        name: 'cam_dphy_dat',
        type: ScopeType.module,
        path: 'top.cam_dphy_dat',
        variables: [_v('cam_dphy_dat[0]', 'top.cam_dphy_dat', '1')],
      ),
    ]);
    final moved = LegacyArrayPaths.lookup(source, {'top.cam_dphy_dat.[0]'});
    expect(
      moved['top.cam_dphy_dat.[0]']!.fullPath,
      'top.cam_dphy_dat.cam_dphy_dat[0]',
    );
  });

  test('a path that names nothing in either form stays to be reported', () {
    final source = _source([_v('clk', 'top', '1')], const []);
    expect(LegacyArrayPaths.lookup(source, {'top.gone.[0]'}), isEmpty);
  });

  test('a row keeps a name the user gave it, takes the element name '
      'otherwise', () {
    final source = _source([
      _v(r'\mem[0]', 'top', '3'),
      _v(r'\mem[1]', 'top', '4'),
    ], const []);
    final session = SessionState(
      signalGroup: SignalGroup(
        entries: [
          SignalEntry.signal(
            signalRef: '90',
            signalPath: r'top.\mem.[0]',
            displayName: '[0]',
          ),
          SignalEntry.signal(
            signalRef: '91',
            signalPath: r'top.\mem.[1]',
            displayName: 'word one',
          ),
        ],
      ),
    );
    final migrated = LegacyArrayPaths.migrateFor(session, source);
    final rows = migrated.signalGroup.entries;
    expect(rows.map((r) => r.signalPath), [r'top.\mem[0]', r'top.\mem[1]']);
    expect(rows.map((r) => r.displayName), [r'\mem[0]', 'word one']);
  });
}
