// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The remote display path: tiles reduced to pixel columns under the straddle
// rule, the answers tiles give exactly, the tile cache's bounds, and the
// remote source drawing through an in-process server.
//
// Expected values come from outside the code under test: the local
// single-stage path (`decimateChanges` over every change, as the canvas draws
// a local file), the signal's own change list for values and transitions, and
// tiles built here from the protocol's definition of a tile (one
// `decimateChanges` pass per tile at the level's column width, a column
// complete when it kept every change it holds; an analog tile's pass also
// keeps each column's min and max by the lane's reading). The straddle
// rule's example is worked by hand.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/display_tiles.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/value_format/analog_magnitude.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';

import '../../helpers/fake_waveform_data_source.dart';

// ── the signal's own answers ─────────────────────────────────────────────────

int _firstAtOrAfter(List<SignalChange> c, int t) {
  var a = 0;
  var b = c.length;
  while (a < b) {
    final m = (a + b) >> 1;
    if (c[m].time < t) {
      a = m + 1;
    } else {
      b = m;
    }
  }
  return a;
}

int _firstAfter(List<SignalChange> c, int t) => _firstAtOrAfter(c, t + 1);

String? _valueAt(List<SignalChange> c, int t) {
  final i = _firstAfter(c, t) - 1;
  return i < 0 ? null : c[i].value;
}

SignalChange? _next(List<SignalChange> c, int t) {
  final i = _firstAfter(c, t);
  return i < c.length ? c[i] : null;
}

SignalChange? _prev(List<SignalChange> c, int t) {
  final i = _firstAtOrAfter(c, t) - 1;
  return i >= 0 ? c[i] : null;
}

List<SignalChange> _inRange(List<SignalChange> c, int start, int end) =>
    c.sublist(_firstAtOrAfter(c, start), _firstAtOrAfter(c, end));

// ── tiles from the protocol's definition ────────────────────────────────────

/// Tile [index] of [full] at [level]: each column of `2^level` ticks keeps
/// what `decimateChanges` keeps (with [magnitude], its min and max too),
/// complete when it kept every change.
TileBody _tile(
  List<SignalChange> full,
  int level,
  int index, {
  double Function(String value)? magnitude,
}) {
  final tpc = pow(2, level).toInt();
  final lo = index * kTileColumns * tpc;
  final hi = lo + kTileColumns * tpc;
  final inTile = _inRange(full, lo, hi);
  final picks = decimateChanges(
    inTile,
    ticksPerColumn: tpc.toDouble(),
    magnitude: magnitude,
  );
  final pickList = [for (var i = 0; i < picks.length; i++) picks[i]];
  final complete = Uint8List(kTileColumns ~/ 8);
  for (var col = 0; col < kTileColumns; col++) {
    final a = lo + col * tpc;
    final all = _firstAtOrAfter(inTile, a + tpc) - _firstAtOrAfter(inTile, a);
    final kept =
        _firstAtOrAfter(pickList, a + tpc) - _firstAtOrAfter(pickList, a);
    if (all == kept) complete[col ~/ 8] |= 1 << (col % 8);
  }
  final before = _firstAtOrAfter(full, lo) - 1;
  return TileBody(
    index: index,
    entry: before < 0 ? null : full[before].value,
    picks: pickList.isEmpty
        ? CompactChanges.empty
        : buildCompactFromList(pickList),
    complete: complete,
  );
}

TileLookup _lookup(
  List<SignalChange> full,
  int level, {
  double Function(String value)? magnitude,
}) {
  final cache = <int, TileBody>{};
  return (i) => cache[i] ??= _tile(full, level, i, magnitude: magnitude);
}

// ── what a lane shows, per pixel column ─────────────────────────────────────

class _Column {
  _Column(this.entry, this.entryPending);

  final String? entry;
  final bool entryPending;
  final List<SignalChange> changes = [];

  SignalChange get first => changes.first;
  SignalChange get last => changes.last;
  bool get distinct => changes.map((c) => c.value).toSet().length > 1;
  bool get hasX => changes.any((c) => c.value.toLowerCase().contains('x'));

  /// The smallest and largest finite reading of the column's changes.
  (double, double)? swing(double Function(String value) magnitude) {
    var lo = double.infinity;
    var hi = double.negativeInfinity;
    for (final c in changes) {
      final v = magnitude(c.value);
      if (!v.isFinite) continue;
      lo = min(lo, v);
      hi = max(hi, v);
    }
    return lo.isFinite ? (lo, hi) : null;
  }
}

/// The columns [changes] fill at [tpp] ticks per pixel from [origin], each
/// with the value that enters it (the one before it in the list, or
/// [initial] for the first).
Map<int, _Column> _columns(
  List<SignalChange> changes,
  String? initial,
  double tpp,
  double origin, {
  bool initialPending = false,
  Set<int> pendingEntry = const {},
}) {
  final out = <int, _Column>{};
  var entry = initial;
  var entryPending = initialPending;
  for (final c in changes) {
    final j = ((c.time - origin) / tpp).floor();
    final col = out[j] ??= _Column(
      entry,
      entryPending || pendingEntry.contains(j),
    );
    col.changes.add(c);
    entry = c.value;
    entryPending = false;
  }
  return out;
}

/// Where the two-stage path (tiles, then pixels) disagrees with the local
/// single-stage path at one viewport, beyond what the straddle rule allows.
List<String> _displayViolations(
  List<SignalChange> full, {
  required int start,
  required int end,
  required double tpp,
  required double origin,
  bool skipStraddle = false,
  bool trustEveryColumn = false,
  double Function(String value)? magnitude,
  bool skipAnalogWidening = false,
}) {
  final level = tileLevelFor(tpp);
  final lookup = _lookup(full, level, magnitude: magnitude);
  final reduction = reduceTiles(
    tileAt: lookup,
    level: level,
    start: start,
    end: end,
    ticksPerColumn: tpp,
    columnOrigin: origin,
    magnitude: magnitude,
    debugSkipStraddle: skipStraddle,
    debugTrustEveryColumn: trustEveryColumn,
    debugSkipAnalogWidening: skipAnalogWidening,
  )!;
  // The reduction covers whole tile columns; local draws the same range.
  final from = reduction.start;
  final to = reduction.end;
  final local = decimateChanges(
    _inRange(full, from, to),
    ticksPerColumn: tpp,
    columnOrigin: origin,
    magnitude: magnitude,
  );
  final before = _valueAt(full, from - 1);
  final remoteBefore = tileValueAt(
    tileAt: lookup,
    level: level,
    time: from - 1,
    debugTrustEveryColumn: trustEveryColumn,
  );
  final lc = _columns([for (final c in local) c], before, tpp, origin);
  final rc = _columns(
    [for (final c in reduction.changes) c],
    remoteBefore.value,
    tpp,
    origin,
    initialPending: !remoteBefore.known,
    pendingEntry: reduction.pendingEntry,
  );
  final problems = <String>[];
  final where = 'P=$tpp O=$origin [$start, $end) L$level';
  for (final j in {...lc.keys, ...rc.keys}) {
    final l = lc[j];
    final r = rc[j];
    if (reduction.tainted.contains(j)) {
      if (r == null || !r.distinct) {
        problems.add('$where column $j is tainted but not drawn busy');
        continue;
      }
      if (l != null && l.hasX && !r.hasX) {
        problems.add('$where column $j lost its x');
      }
      if (l != null && !r.entryPending && r.entry != l.entry) {
        problems.add('$where column $j enters ${r.entry}, local ${l.entry}');
      }
      if (magnitude != null && l != null) {
        // Never narrower than local: the curve shows every spike.
        final ls = l.swing(magnitude);
        final rs = r.swing(magnitude);
        if (ls != null && (rs == null || rs.$1 > ls.$1 || rs.$2 < ls.$2)) {
          problems.add('$where column $j swings $rs, local $ls');
        }
      }
      continue;
    }
    if (l == null || r == null) {
      problems.add('$where column $j: local ${l != null}, remote ${r != null}');
      continue;
    }
    if (l.first.time != r.first.time || l.first.value != r.first.value) {
      problems.add('$where column $j first ${r.first} vs ${l.first}');
    }
    if (l.last.time != r.last.time || l.last.value != r.last.value) {
      problems.add('$where column $j last ${r.last} vs ${l.last}');
    }
    if (l.distinct != r.distinct) {
      problems.add('$where column $j distinct ${r.distinct} vs ${l.distinct}');
    }
    if (l.hasX != r.hasX) {
      problems.add('$where column $j x ${r.hasX} vs ${l.hasX}');
    }
    if (magnitude != null) {
      final ls = l.swing(magnitude);
      final rs = r.swing(magnitude);
      if (ls != rs) problems.add('$where column $j swings $rs, local $ls');
    }
    if (r.entryPending || r.entry != l.entry) {
      problems.add(
        '$where column $j enters ${r.entry} (pending ${r.entryPending}), '
        'local ${l.entry}',
      );
    }
  }
  return problems;
}

/// Where a tile answer claimed exact disagrees with the signal, and how many
/// answers were claimed exact and unknown.
({List<String> problems, int known, int unknown}) _exactnessViolations(
  List<SignalChange> full,
  int level,
  Iterable<int> times, {
  bool trustEveryColumn = false,
}) {
  final lookup = _lookup(full, level);
  final endTime = full.isEmpty ? 0 : full.last.time;
  final lastTile = endTime ~/ (kTileColumns * pow(2, level).toInt());
  final problems = <String>[];
  var known = 0;
  var unknown = 0;
  for (final t in times) {
    final v = tileValueAt(
      tileAt: lookup,
      level: level,
      time: t,
      debugTrustEveryColumn: trustEveryColumn,
    );
    if (v.known) {
      known++;
      if (v.value != _valueAt(full, t)) {
        problems.add('L$level value at $t: ${v.value} vs ${_valueAt(full, t)}');
      }
    } else {
      unknown++;
    }
    for (final next in [true, false]) {
      final a = tileTransition(
        tileAt: lookup,
        level: level,
        time: t,
        next: next,
        lastTile: lastTile,
        debugTrustEveryColumn: trustEveryColumn,
      );
      if (!a.known) {
        unknown++;
        continue;
      }
      known++;
      final want = next ? _next(full, t) : _prev(full, t);
      if (a.value?.time != want?.time || a.value?.value != want?.value) {
        problems.add(
          'L$level ${next ? 'next' : 'prev'} at $t: ${a.value} vs $want',
        );
      }
    }
  }
  return (problems: problems, known: known, unknown: unknown);
}

// ── data ─────────────────────────────────────────────────────────────────────

/// The straddle rule's worked example: 8 ticks per tile column, tile column
/// [0, 8) holds 1 at 0, 0 at 1, 1 at 2, 0 at 5, 1 at 6 and keeps 0, 1 and 6.
const _handExample = [
  SignalChange(time: 0, value: '1'),
  SignalChange(time: 1, value: '0'),
  SignalChange(time: 2, value: '1'),
  SignalChange(time: 5, value: '0'),
  SignalChange(time: 6, value: '1'),
  SignalChange(time: 40, value: '0'),
];

const int _synthEnd = 400000;

/// Dense bursts, quiet runs and the odd `x`, from a fixed seed; [bus] gives
/// four-bit values instead of bits.
List<SignalChange> _synthetic(int seed, {bool bus = false}) {
  final rnd = Random(seed);
  final out = <SignalChange>[];
  var t = 0;
  String? last;
  while (true) {
    t += switch (rnd.nextInt(100)) {
      0 => rnd.nextInt(3000),
      < 30 => rnd.nextInt(40),
      _ => 1 + rnd.nextInt(3),
    };
    if (t > _synthEnd) break;
    final v = rnd.nextInt(30) == 0
        ? (bus ? '10x1' : 'x')
        : bus
        ? rnd.nextInt(16).toRadixString(2).padLeft(4, '0')
        : '${rnd.nextInt(2)}';
    if (v != last) out.add(SignalChange(time: t, value: v));
    last = v;
  }
  return out;
}

/// A real-valued trace from a fixed seed: smooth stretches, dense noise and
/// the odd spike, with now and then an unknown value.
List<SignalChange> _realTrace(int seed) {
  final rnd = Random(seed);
  final out = <SignalChange>[];
  var t = 0;
  var v = 0.0;
  while (true) {
    t += switch (rnd.nextInt(100)) {
      0 => rnd.nextInt(3000),
      < 30 => rnd.nextInt(40),
      _ => 1 + rnd.nextInt(3),
    };
    if (t > _synthEnd) break;
    v += (rnd.nextDouble() - 0.5) * 2;
    final spike = rnd.nextInt(200) == 0 ? (rnd.nextBool() ? 50.0 : -50.0) : 0;
    out.add(
      SignalChange(
        time: t,
        value: rnd.nextInt(150) == 0 ? 'x' : (v + spike).toStringAsFixed(3),
      ),
    );
  }
  return out;
}

const _signedBus = FormatMagnitude(
  bitWidth: 4,
  format: DisplayFormat.signedDecimal,
);

void main() {
  group('level of detail', () {
    test('the level is floor(log2(ticks per pixel)), at least 0', () {
      expect(tileLevelFor(0.25), 0);
      expect(tileLevelFor(1), 0);
      expect(tileLevelFor(1.99), 0);
      expect(tileLevelFor(2), 1);
      expect(tileLevelFor(3.9), 1);
      expect(tileLevelFor(4), 2);
      expect(tileLevelFor(1000), 9);
      expect(tileLevelFor(1024), 10);
      expect(ticksPerTileColumn(10), 1024);
    });
  });

  group('the straddle rule', () {
    test('the worked example: the cut columns draw busy, the entry is '
        'pending', () {
      // Pixel column [4, 12) at 8 ticks per pixel from origin 4. Local: it
      // enters at 1 and shows a glitch (0 at 5, 1 at 6).
      final lookup = _lookup(_handExample, 3);
      final r = reduceTiles(
        tileAt: lookup,
        level: 3,
        start: 0,
        end: 16,
        ticksPerColumn: 8,
        columnOrigin: 4,
      )!;
      expect(r.tainted, {-1, 0});
      expect(r.pendingEntry, {0});
      final inColumn0 = [
        for (final c in r.changes)
          if (c.time >= 4 && c.time < 12) c.value,
      ];
      expect(inColumn0.toSet(), {'0', '1'}, reason: 'drawn busy');
      expect(inColumn0.last, '1', reason: 'it leaves at its last pick');
      expect(
        _displayViolations(
          _handExample,
          start: 0,
          end: 16,
          tpp: 8,
          origin: 4,
        ),
        isEmpty,
      );
    });

    test('mutation proof: without the straddle rule the example is caught', () {
      // Rebuilt from the picks alone, column [4, 12) enters at 0 (from 1)
      // and shows a plain 0-to-1 edge: the glitch and the entry are lost.
      final problems = _displayViolations(
        _handExample,
        start: 0,
        end: 16,
        tpp: 8,
        origin: 4,
        skipStraddle: true,
      );
      expect(problems, isNotEmpty);
      expect(problems.join('\n'), contains('column 0'));
    });

    for (final (name, data) in [
      ('bits', _synthetic(1)),
      ('bus', _synthetic(2, bus: true)),
    ]) {
      test('$name: grid-aligned viewports equal local column for column', () {
        final rnd = Random(7);
        for (final k in [1, 2, 4, 6, 9]) {
          final tpp = pow(2, k).toDouble();
          for (var n = 0; n < 6; n++) {
            final origin = rnd.nextInt(_synthEnd ~/ tpp.toInt()) * tpp;
            final start = origin.toInt() + rnd.nextInt(50) * tpp.toInt();
            final end = start + (300 + rnd.nextInt(2000)) * tpp.toInt();
            final problems = _displayViolations(
              data,
              start: start,
              end: end,
              tpp: tpp,
              origin: origin,
            );
            expect(problems, isEmpty, reason: problems.take(5).join('\n'));
            // No pixel edge cuts a tile column, so nothing is tainted.
            final r = reduceTiles(
              tileAt: _lookup(data, k),
              level: k,
              start: start,
              end: end,
              ticksPerColumn: tpp,
              columnOrigin: origin,
            )!;
            expect(r.tainted, isEmpty);
          }
        }
      });

      test('$name: every viewport is exact where untainted and never '
          'cleaner where tainted', () {
        final rnd = Random(11);
        var tainted = 0;
        for (var n = 0; n < 60; n++) {
          final tpp = 1.5 + rnd.nextDouble() * 700;
          final origin = rnd.nextDouble() * _synthEnd - 20000;
          final start = rnd.nextInt(_synthEnd);
          final end = start + (200 + rnd.nextInt(2500)) * tpp.ceil();
          final problems = _displayViolations(
            data,
            start: start,
            end: end,
            tpp: tpp,
            origin: origin,
          );
          expect(problems, isEmpty, reason: problems.take(5).join('\n'));
          tainted += reduceTiles(
            tileAt: _lookup(data, tileLevelFor(tpp)),
            level: tileLevelFor(tpp),
            start: start,
            end: end,
            ticksPerColumn: tpp,
            columnOrigin: origin,
          )!.tainted.length;
        }
        expect(tainted, greaterThan(0), reason: 'the data must cut columns');
      });
    }

    test('mutation proof: dropping the rule fails the every-viewport '
        'property on dense data', () {
      final data = _synthetic(1);
      final rnd = Random(11);
      var caught = 0;
      for (var n = 0; n < 20; n++) {
        final tpp = 1.5 + rnd.nextDouble() * 700;
        final origin = rnd.nextDouble() * _synthEnd - 20000;
        final start = rnd.nextInt(_synthEnd);
        final end = start + (200 + rnd.nextInt(2500)) * tpp.ceil();
        if (_displayViolations(
          data,
          start: start,
          end: end,
          tpp: tpp,
          origin: origin,
          skipStraddle: true,
        ).isNotEmpty) {
          caught++;
        }
      }
      expect(caught, greaterThan(0));
    });
  });

  group('analog tiles', () {
    for (final (name, data, AnalogMagnitude m) in [
      ('real', _realTrace(31), const RealMagnitude()),
      ('signed bus', _synthetic(32, bus: true), _signedBus),
    ]) {
      test('$name: grid-aligned viewports equal local column for column, '
          'min and max included', () {
        final rnd = Random(17);
        for (final k in [1, 2, 4, 6, 9]) {
          final tpp = pow(2, k).toDouble();
          for (var n = 0; n < 6; n++) {
            final origin = rnd.nextInt(_synthEnd ~/ tpp.toInt()) * tpp;
            final start = origin.toInt() + rnd.nextInt(50) * tpp.toInt();
            final end = start + (300 + rnd.nextInt(2000)) * tpp.toInt();
            final problems = _displayViolations(
              data,
              start: start,
              end: end,
              tpp: tpp,
              origin: origin,
              magnitude: m.call,
            );
            expect(problems, isEmpty, reason: problems.take(5).join('\n'));
          }
        }
      });

      test('$name: every viewport swings exactly where untainted and never '
          'narrower where tainted', () {
        final rnd = Random(19);
        var tainted = 0;
        for (var n = 0; n < 60; n++) {
          final tpp = 1.5 + rnd.nextDouble() * 700;
          final origin = rnd.nextDouble() * _synthEnd - 20000;
          final start = rnd.nextInt(_synthEnd);
          final end = start + (200 + rnd.nextInt(2500)) * tpp.ceil();
          final problems = _displayViolations(
            data,
            start: start,
            end: end,
            tpp: tpp,
            origin: origin,
            magnitude: m.call,
          );
          expect(problems, isEmpty, reason: problems.take(5).join('\n'));
          tainted += reduceTiles(
            tileAt: _lookup(data, tileLevelFor(tpp), magnitude: m.call),
            level: tileLevelFor(tpp),
            start: start,
            end: end,
            ticksPerColumn: tpp,
            columnOrigin: origin,
            magnitude: m.call,
          )!.tainted.length;
        }
        expect(tainted, greaterThan(0), reason: 'the data must cut columns');
      });
    }

    test("mutation proof: a tainted column without the cut column's min and "
        'max swings narrower than local', () {
      final data = _realTrace(31);
      final rnd = Random(19);
      var caught = 0;
      for (var n = 0; n < 60; n++) {
        final tpp = 1.5 + rnd.nextDouble() * 700;
        final origin = rnd.nextDouble() * _synthEnd - 20000;
        final start = rnd.nextInt(_synthEnd);
        final end = start + (200 + rnd.nextInt(2500)) * tpp.ceil();
        if (_displayViolations(
          data,
          start: start,
          end: end,
          tpp: tpp,
          origin: origin,
          magnitude: realMagnitudeOf,
          skipAnalogWidening: true,
        ).any((p) => p.contains('swings'))) {
          caught++;
        }
      }
      expect(caught, greaterThan(0));
    });

    test('mutation proof: digital tiles under an analog lane lose its '
        'spikes', () {
      // Tiles built without the reading, reduced with it: the column min
      // and max are not among the picks.
      final data = _realTrace(31);
      const tpp = 64.0;
      final level = tileLevelFor(tpp);
      final reduction = reduceTiles(
        tileAt: _lookup(data, level),
        level: level,
        start: 0,
        end: 200000,
        ticksPerColumn: tpp,
        magnitude: realMagnitudeOf,
      )!;
      final local = decimateChanges(
        _inRange(data, reduction.start, reduction.end),
        ticksPerColumn: tpp,
        magnitude: realMagnitudeOf,
      );
      final lc = _columns([for (final c in local) c], null, tpp, 0);
      final rc = _columns([for (final c in reduction.changes) c], null, tpp, 0);
      var narrower = 0;
      for (final j in lc.keys) {
        if (lc[j]!.swing(realMagnitudeOf) != rc[j]?.swing(realMagnitudeOf)) {
          narrower++;
        }
      }
      expect(narrower, greaterThan(0));
    });
  });

  group('exact answers from tiles', () {
    for (final (name, data) in [
      ('bits', _synthetic(3)),
      ('bus', _synthetic(4, bus: true)),
      ('the worked example', _handExample),
    ]) {
      test('$name: every answer claimed exact is exact', () {
        final rnd = Random(5);
        final times = <int>{
          0,
          1,
          for (final c in data.take(400)) ...[c.time - 1, c.time, c.time + 1],
          for (var i = 0; i < 3000; i++) rnd.nextInt(_synthEnd + 10),
        };
        var unknown = 0;
        for (final level in [0, 2, 3, 5, 8, 11]) {
          final r = _exactnessViolations(data, level, times);
          expect(r.problems, isEmpty, reason: r.problems.take(5).join('\n'));
          expect(r.known, greaterThan(0));
          unknown += r.unknown;
        }
        expect(unknown, greaterThan(0), reason: 'some columns are incomplete');
      });
    }

    test('mutation proof: marking every column complete is caught', () {
      final data = _synthetic(3);
      final rnd = Random(5);
      final times = [for (var i = 0; i < 3000; i++) rnd.nextInt(_synthEnd)];
      var problems = 0;
      for (final level in [3, 5, 8]) {
        problems += _exactnessViolations(
          data,
          level,
          times,
          trustEveryColumn: true,
        ).problems.length;
      }
      expect(problems, greaterThan(0));
      // The same mutant hides cuts from the straddle rule.
      expect(
        _displayViolations(
          _handExample,
          start: 0,
          end: 16,
          tpp: 8,
          origin: 4,
          trustEveryColumn: true,
        ),
        isNotEmpty,
      );
    });
  });

  group('the tile cache', () {
    TileBody tileWith(int index, int changes) => _tile(
      [
        for (var i = 0; i < changes; i++)
          SignalChange(time: index * kTileColumns + i, value: '${i % 2}'),
      ],
      0,
      index,
    );

    test('stays under its budget, least recently used out first', () {
      final one = TileCache.sizeOf(tileWith(0, 200));
      final cache = TileCache(one * 3);
      for (var i = 0; i < 3; i++) {
        cache.put(TileKey('a', 0, i), tileWith(i, 200));
      }
      expect(cache.length, 3);
      cache
        ..get(const TileKey('a', 0, 0))
        ..put(const TileKey('a', 0, 3), tileWith(3, 200));
      expect(cache.bytes, lessThanOrEqualTo(one * 3));
      expect(cache.contains(const TileKey('a', 0, 1)), isFalse);
      expect(cache.contains(const TileKey('a', 0, 0)), isTrue);
      for (var i = 4; i < 40; i++) {
        cache.put(TileKey('b', 0, i), tileWith(i, 200));
        expect(cache.bytes, lessThanOrEqualTo(one * 3));
      }
    });

    test(
      'never evicts a pinned tile; a view over budget keeps only itself',
      () {
        final one = TileCache.sizeOf(tileWith(0, 200));
        final cache = TileCache(one * 2);
        final view = {for (var i = 0; i < 4; i++) TileKey('v', 0, i)};
        cache.pin(view);
        for (final k in view) {
          cache.put(k, tileWith(k.index, 200));
        }
        cache.put(const TileKey('old', 0, 9), tileWith(9, 200));
        for (final k in view) {
          expect(cache.contains(k), isTrue);
        }
        expect(cache.contains(const TileKey('old', 0, 9)), isFalse);
        cache.pin(const {});
        expect(cache.bytes, lessThanOrEqualTo(one * 2));
      },
    );
  });

  group('the remote source draws through tiles', () {
    final bits = _synthetic(21);
    final bus = _synthetic(22, bus: true);

    Future<(RemoteWaveformDataSource, InMemoryPair)> connect({
      int tileBudget = TileCache.kDesktopBudgetBytes,
    }) async {
      final fake = FakeWaveformDataSource(
        signals: {'1': bits, '2': bus},
        endTime: _synthEnd,
        scopes: const [
          Scope(
            name: 'top',
            type: ScopeType.module,
            path: 'top',
            variables: [
              Variable(
                name: 'bits',
                varType: VarType.wire,
                direction: VarDirection.implicit,
                signalRef: '1',
                scopePath: 'top',
                bitWidth: 1,
              ),
              Variable(
                name: 'bus',
                varType: VarType.reg,
                direction: VarDirection.output,
                signalRef: '2',
                scopePath: 'top',
                bitWidth: 4,
              ),
            ],
          ),
        ],
      );
      final pair = InMemoryPair();
      final server = BackendServer(
        transport: pair.server,
        openFile: (_) async => DataSourceFileReader(fake, format: 'TEST'),
        compression: const [RawDeflate()],
        chunks: 5,
      );
      unawaited(server.serve());
      final client = BackendClient(
        pair.client,
        compression: const [RawDeflate()],
      );
      await client.connect();
      final remote = RemoteWaveformDataSource(
        client,
        tileBudgetBytes: tileBudget,
      );
      await remote.openFile('/synthetic');
      return (remote, pair);
    }

    test('a window draws what the tiles reduce to, without loading a '
        'signal whole', () async {
      final (remote, pair) = await connect();
      final rnd = Random(3);
      for (var n = 0; n < 8; n++) {
        final tpp = 2 + rnd.nextDouble() * 300;
        final origin = rnd.nextDouble() * 100000;
        final start = rnd.nextInt(_synthEnd ~/ 2);
        final end = start + (1600 * tpp).ceil();
        final window = (
          start: start,
          end: end,
          ticksPerPixel: tpp,
          origin: origin,
        );
        if (n == 0) expect(remote.isDisplayReady('1', window), isFalse);
        await remote.ensureDisplay(['1', '2'], window);
        expect(remote.isDisplayReady('1', window), isTrue);
        for (final (ref, data) in [('1', bits), ('2', bus)]) {
          final level = tileLevelFor(tpp);
          final got = remote.displayChanges(
            ref,
            start,
            end + 1,
            ticksPerColumn: tpp,
            columnOrigin: origin,
          )!;
          final want = reduceTiles(
            tileAt: _lookup(data, level),
            level: level,
            start: start,
            end: end + 1,
            ticksPerColumn: tpp,
            columnOrigin: origin,
          )!.changes;
          expect(
            [for (final c in got) '${c.time}=${c.value}'],
            [for (final c in want) '${c.time}=${c.value}'],
            reason: '$ref P=$tpp',
          );
        }
      }
      expect(remote.isSignalLoaded('1'), isFalse);
      expect(remote.analysis.bytes, 0);
      await pair.client.close();
    });

    test("an analog lane draws its min and max from the server's tiles, "
        'chunked, without loading it whole', () async {
      final (remote, pair) = await connect();
      expect(remote.drawsAnalog, isTrue);
      final rnd = Random(5);
      for (var n = 0; n < 6; n++) {
        final tpp = 2 + rnd.nextDouble() * 300;
        final origin = rnd.nextDouble() * 100000;
        // Wide enough that the server reads it in chunks.
        final start = rnd.nextInt(_synthEnd ~/ 4);
        final end = start + (1600 * tpp).ceil();
        final window = (
          start: start,
          end: end,
          ticksPerPixel: tpp,
          origin: origin,
        );
        await remote.ensureDisplay(
          ['1', '2'],
          window,
          magnitudes: {'2': _signedBus},
        );
        expect(remote.isDisplayReady('2', window, magnitude: _signedBus), true);
        // The digital tiles of '2' were never asked for.
        expect(remote.isDisplayReady('2', window), isFalse);
        final level = tileLevelFor(tpp);
        final got = remote.displayChanges(
          '2',
          start,
          end + 1,
          ticksPerColumn: tpp,
          columnOrigin: origin,
          magnitude: _signedBus,
        )!;
        final want = reduceTiles(
          tileAt: _lookup(bus, level, magnitude: _signedBus.call),
          level: level,
          start: start,
          end: end + 1,
          ticksPerColumn: tpp,
          columnOrigin: origin,
          magnitude: _signedBus.call,
        )!.changes;
        expect(
          [for (final c in got) '${c.time}=${c.value}'],
          [for (final c in want) '${c.time}=${c.value}'],
          reason: 'P=$tpp',
        );
      }
      expect(remote.analysis.bytes, 0);
      await pair.client.close();
    });

    test(
      'display values are exact from tiles or pending, then exact',
      () async {
        final (remote, pair) = await connect();
        const window = (
          start: 0,
          end: 200000,
          ticksPerPixel: 125.0,
          origin: 0.0,
        );
        await remote.ensureDisplay(['1', '2'], window);
        final rnd = Random(9);
        var pending = 0;
        for (var i = 0; i < 300; i++) {
          final t = rnd.nextInt(200000);
          for (final (ref, data) in [('1', bits), ('2', bus)]) {
            var v = remote.displayValueAt(ref, t);
            if (v.pending) {
              pending++;
              await remote.displayUpdates.first;
              v = remote.displayValueAt(ref, t);
            }
            expect(v.pending, isFalse);
            expect(v.value, _valueAt(data, t), reason: '$ref at $t');
          }
        }
        expect(pending, greaterThan(0), reason: 'some columns are incomplete');
        await pair.client.close();
      },
    );

    test('transitions come from tiles where exact, else the server', () async {
      final (remote, pair) = await connect();
      const window = (start: 0, end: 399999, ticksPerPixel: 250.0, origin: 0.0);
      await remote.ensureDisplay(['1'], window);
      final rnd = Random(13);
      for (var i = 0; i < 200; i++) {
        final t = rnd.nextInt(_synthEnd);
        final n = await remote.transitionAsync('1', t, next: true);
        final p = await remote.transitionAsync('1', t, next: false);
        expect(
          '${n?.time}=${n?.value}',
          '${_next(bits, t)?.time}='
              '${_next(bits, t)?.value}',
        );
        expect(
          '${p?.time}=${p?.value}',
          '${_prev(bits, t)?.time}='
              '${_prev(bits, t)?.value}',
        );
      }
      await pair.client.close();
    });

    test('the tile cache bounds client memory across many views', () async {
      const budget = 256 * 1024;
      final (remote, pair) = await connect(tileBudget: budget);
      final rnd = Random(17);
      var peakView = 0;
      for (var n = 0; n < 30; n++) {
        final tpp = 1 + rnd.nextDouble() * 50;
        final start = rnd.nextInt(_synthEnd - 100000);
        final window = (
          start: start,
          end: start + (1600 * tpp).ceil(),
          ticksPerPixel: tpp,
          origin: 0.0,
        );
        await remote.ensureDisplay(['1', '2'], window);
        final (level, first, last) = (
          tileLevelFor(tpp),
          tileSpan(tileLevelFor(tpp), window.start, window.end).$1,
          tileSpan(tileLevelFor(tpp), window.start, window.end).$2,
        );
        var viewBytes = 0;
        for (final ref in ['1', '2']) {
          for (var i = first; i <= last; i++) {
            final t = remote.tileCache.get(TileKey(ref, level, i));
            expect(t, isNotNull, reason: 'the view is pinned');
            viewBytes += TileCache.sizeOf(t!);
          }
        }
        peakView = max(peakView, viewBytes);
        expect(
          remote.tileCache.bytes,
          lessThanOrEqualTo(max(budget, viewBytes)),
        );
      }
      expect(peakView, lessThan(budget), reason: 'views fit; the LRU evicts');
      await pair.client.close();
    });

    test('a view change stops the fetch the new view does not need', () async {
      final (remote, pair) = await connect();
      const far = (start: 300000, end: 399999, ticksPerPixel: 3.0, origin: 0.0);
      const near = (start: 0, end: 4000, ticksPerPixel: 3.0, origin: 0.0);
      final stale = remote.ensureDisplay(['1', '2'], far);
      await remote.ensureDisplay(['1', '2'], near);
      await stale;
      expect(remote.isDisplayReady('1', near), isTrue);
      expect(remote.isDisplayReady('1', far), isFalse);
      await pair.client.close();
    });
  });
}
