// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Remote equals local: the in-process server over an in-memory transport
// answers every query as the local `WellenProvider` does for the same file.
// Expected values come from the local provider (wellen's viewer path), never
// from the code under test.

import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/server/open_backend_file_io.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/signal_query/pattern_search_service.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

import '../../helpers/wellen_ffi_library_gate.dart';

const _fixtures = [
  'test/fixtures/fst/aliased_signals.fst',
  'test/fixtures/fst/analog_real.fst',
  'test/fixtures/fst/deep_hierarchy.fst',
  'test/fixtures/cxp_signal_values/declared_ranges.vcd',
  'test/fixtures/fst/direction_test.fst',
  'test/fixtures/fst/scalar_basics.fst',
  'test/fixtures/fst/transitions_glitch.fst',
  'test/fixtures/fst/vector_formats.fst',
  'test/fixtures/real_world/cocotb_matrix_multiplier.fst',
  'test/fixtures/real_world/picorv32_long_fst_extended.fst',
  'test/fixtures/real_world/verilator_tracing_example.fst',
  'test/fixtures/real_world/picorv32_ez_testbench.vcd',
  'test/fixtures/real_world/wavecrux_vhdl_types.ghw',
  'spec/fixtures/handshake.vcd',
];

/// A server and a connected client in this process.
Future<(RemoteWaveformDataSource, InMemoryPair, BackendServer)> _connect({
  int chunks = 4,
  int budget = BackendServer.kDefaultMemoryBudgetBytes,
}) async {
  final pair = InMemoryPair();
  final server = BackendServer(
    transport: pair.server,
    openFile: openBackendFile,
    compression: const [RawDeflate()],
    chunks: chunks,
    memoryBudgetBytes: budget,
  );
  unawaited(server.serve());
  final client = BackendClient(pair.client, compression: const [RawDeflate()]);
  await client.connect();
  return (RemoteWaveformDataSource(client), pair, server);
}

/// How many of [times] (ascending) fall in `[lo, hi)`.
int _countIn(List<int> times, int lo, int hi) =>
    _lower(times, hi) - _lower(times, lo);

int _lower(List<int> times, int t) {
  var a = 0;
  var b = times.length;
  while (a < b) {
    final m = (a + b) >> 1;
    if (times[m] < t) {
      a = m + 1;
    } else {
      b = m;
    }
  }
  return a;
}

String _dump(List<Scope> roots) {
  final b = StringBuffer();
  void visit(Scope s, int depth) {
    b.writeln('${' ' * depth}S ${s.name}|${s.type.name}|${s.path}');
    for (final v in s.variables) {
      b.writeln(
        '${' ' * depth} V ${v.name}|${v.varType.name}|${v.direction.name}|'
        '${v.bitWidth}|${v.signalRef}|${v.scopePath}|${v.indexRange?.label}',
      );
    }
    for (final c in s.childScopes) {
      visit(c, depth + 1);
    }
  }

  for (final s in roots) {
    visit(s, 0);
  }
  return b.toString();
}

List<String> _refs(WellenProvider local, {int max = 40}) {
  final refs = <String>{};
  for (final v in local.findVariables(const SignalFilter())) {
    refs.add(v.signalRef);
    if (refs.length >= max) break;
  }
  return refs.toList();
}

String _changes(List<SignalChange> c) =>
    c.map((x) => '${x.time}=${x.value}').join(' ');

void main() {
  if (!requireWellenFfiLibrary('remote equals local')) return;

  for (final path in _fixtures) {
    group(path, () {
      late WellenProvider local;
      setUp(() async {
        local = WellenProvider();
        await local.openFile(path);
      });
      tearDown(() => local.closeAndRelease());

      test('hierarchy, metadata and whole signals equal local', () async {
        final (remote, pair, _) = await _connect();
        await remote.openFile(path);
        expect(_dump(remote.rootScopes), _dump(local.rootScopes));
        expect(remote.endTime, local.endTime);
        expect(remote.timescale, local.timescale);
        expect(remote.date, local.date);
        expect(remote.version, local.version);
        final refs = _refs(local);
        await local.loadSignals(refs);
        await remote.loadSignals(refs);
        for (final r in refs) {
          expect(remote.isSignalLoaded(r), isTrue);
          expect(
            _changes(remote.changesInRange(r, 0, local.endTime + 1)),
            _changes(local.changesInRange(r, 0, local.endTime + 1)),
            reason: 'signal $r',
          );
        }
        await pair.client.close();
      });

      test('values, transitions and windows without whole signals', () async {
        final (remote, pair, _) = await _connect();
        await remote.openFile(path);
        final refs = _refs(local, max: 12);
        await local.loadSignals(refs);
        final end = local.endTime;
        final rnd = Random(path.hashCode);
        final times = <int>{
          0,
          end,
          end ~/ 2,
          if (end > 0) end - 1,
          if (end > 0)
            for (var i = 0; i < 6; i++) rnd.nextInt(end + 1),
          // Each signal's own change times, where off-by-one errors live.
          for (final r in refs.take(3))
            for (final c in local.changesInRange(r, 0, end + 1).take(3)) c.time,
        };
        for (final t in times) {
          final values = await remote.valuesAtAsync(refs, t);
          for (var i = 0; i < refs.length; i++) {
            expect(
              values[i],
              local.valueAt(refs[i], t),
              reason: '${refs[i]} at $t',
            );
          }
          for (final r in refs.take(4)) {
            final n = await remote.transitionAsync(r, t, next: true);
            final p = await remote.transitionAsync(r, t, next: false);
            final ln = local.nextTransition(r, t);
            final lp = local.prevTransition(r, t);
            expect(n?.time, ln?.time, reason: 'next $r after $t');
            expect(n?.value, ln?.value, reason: 'next $r after $t');
            expect(p?.time, lp?.time, reason: 'prev $r before $t');
            expect(p?.value, lp?.value, reason: 'prev $r before $t');
          }
        }
        expect(remote.analysis.bytes, 0, reason: 'no signal was loaded whole');
        final a = end ~/ 3;
        final b = 2 * end ~/ 3;
        final window = await remote.exactWindow(refs, a, b);
        for (final r in refs) {
          for (final t in [a, (a + b) ~/ 2, b]) {
            expect(window.valueAt(r, t), local.valueAt(r, t), reason: '$r $t');
          }
          expect(
            _changes(window.changesInRange(r, a, b + 1)),
            _changes(local.changesInRange(r, a, b + 1)),
          );
        }
        await pair.client.close();
      });

      test('search equals the local search, chunked and resident', () async {
        final (remote, pair, _) = await _connect(chunks: 5);
        await remote.openFile(path);
        final refs = _refs(local, max: 2);
        await local.loadSignals(refs);
        final expr = OrExpression(
          left: NotExpression(
            operand: SignalCondition(
              signalPath: refs.first,
              operator: ConditionOperator.eq,
              value: '0',
            ),
          ),
          right: SignalCondition(
            signalPath: refs.last,
            operator: ConditionOperator.bitAnd,
            value: '1',
          ),
        );
        const service = PatternSearchService();
        final end = local.endTime + 1;
        for (final (a, b) in [(0, end), (end ~/ 3, 2 * end ~/ 3 + 1)]) {
          expect(
            (await remote.searchAsync(expr, a, b)).matches,
            service.search(expr, local, a, b).matches,
            reason: 'chunked [$a, $b)',
          );
        }
        expect(remote.analysis.bytes, 0);
        // Loaded whole, the signals are resident on the server too.
        await remote.loadSignals(refs);
        expect(
          (await remote.searchAsync(expr, 0, end)).matches,
          service.search(expr, local, 0, end).matches,
          reason: 'resident',
        );
        await pair.client.close();
      });

      test('tiles equal one decimation pass over the whole signal', () async {
        final (remote, pair, _) = await _connect(chunks: 5);
        await remote.openFile(path);
        final refs = _refs(local, max: 6);
        await local.loadSignals(refs);
        final end = local.endTime;
        for (final level in [0, 3, 7]) {
          final tpc = 1 << level;
          final tileTicks = kTileColumns * tpc;
          final lastTile = end ~/ tileTicks;
          final indexes = [for (var i = 0; i <= lastTile && i < 4; i++) i];
          final got = <int, Map<int, TileBody>>{};
          await for (final (k, tile) in remote.tiles(refs, level, indexes)) {
            (got[k] ??= {})[tile.index] = tile;
          }
          for (var k = 0; k < refs.length; k++) {
            final full = local.changesInRange(refs[k], 0, end + 1);
            final picks = decimateChanges(full, ticksPerColumn: tpc.toDouble());
            final fullTimes = [for (final c in full) c.time];
            final pickTimes = [
              for (var j = 0; j < picks.length; j++) picks.timeAt(j),
            ];
            for (final i in indexes) {
              final tile = got[k]![i]!;
              final lo = i * tileTicks;
              final hi = lo + tileTicks;
              final expectedPicks = [
                for (final c in picks)
                  if (c.time >= lo && c.time < hi) '${c.time}=${c.value}',
              ];
              final actualPicks = [
                for (var j = 0; j < tile.picks.length; j++)
                  '${tile.picks.timeAt(j)}=${tile.picks.valueAt(j)}',
              ];
              expect(
                actualPicks,
                expectedPicks,
                reason: '${refs[k]} L$level T$i',
              );
              final entry = full.lastWhere(
                (c) => c.time < lo,
                orElse: () => const SignalChange(time: -1, value: ''),
              );
              expect(
                tile.entry,
                entry.time < 0 ? null : entry.value,
                reason: 'entry ${refs[k]} L$level T$i',
              );
              for (var col = 0; col < kTileColumns; col++) {
                final c0 = lo + col * tpc;
                expect(
                  tile.isComplete(col),
                  _countIn(fullTimes, c0, c0 + tpc) ==
                      _countIn(pickTimes, c0, c0 + tpc),
                  reason: 'complete ${refs[k]} L$level T$i C$col',
                );
              }
            }
          }
        }
        await pair.client.close();
      });
    });
  }
}
