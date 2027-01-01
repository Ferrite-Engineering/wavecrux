// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// What the client draws from the server's tiles (spec
// `spec/remote-backend/protocol.md`, the `range` operation): the level a zoom
// asks for, the reduction of tile picks to pixel columns under the straddle
// rule, the answers a tile gives exactly, and the bounded cache the tiles
// live in.
//
// A tile column keeps what `decimateChanges` keeps (its first and last
// change, a glitch as two distinct values, its first `x`) and says whether it
// kept every change (complete). A pixel column made of whole tile columns
// shows exactly what the local single-stage path shows. A pixel edge that
// cuts an incomplete tile column whose kept changes lie on both sides of it
// may hide a dropped change on either side: both pixel columns it separates
// are then tainted. A tainted column draws the busy mark, takes the cut
// column's `x`, and the one to the right of the cut has a pending entry
// value. So a remote lane can draw busier than local, never cleaner.
//
// An analog lane's tile columns also keep their smallest and largest value by
// the lane's reading (`range`'s `magnitude`), and the pixel columns take the
// min and max of those: whole tile columns give the local swing exactly. A
// tainted analog column also takes the cut column's min and max, so its swing
// is never narrower than local's.

import 'dart:collection';

import 'package:meta/meta.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';

/// The highest tile level the server accepts.
const int kMaxTileLevel = 62;

/// Ticks per tile column at [level]: 2^level, by multiplication so the web
/// build (32-bit shifts) computes the same value.
int ticksPerTileColumn(int level) {
  var v = 1;
  for (var i = 0; i < level; i++) {
    v *= 2;
  }
  return v;
}

/// The level a lane drawing [ticksPerPixel] asks for: the largest `k` with
/// `2^k <= ticksPerPixel`, so a tile column is at most a pixel wide and one
/// zoom inside a factor of two reuses the same tiles. 0 below two ticks per
/// pixel.
int tileLevelFor(double ticksPerPixel) {
  if (!ticksPerPixel.isFinite || ticksPerPixel < 2) return 0;
  var k = 0;
  var v = 2.0;
  while (v <= ticksPerPixel && k < kMaxTileLevel) {
    k++;
    v *= 2;
  }
  return k;
}

/// The tile indexes that hold ticks `[start, end]` at [level].
(int, int) tileSpan(int level, int start, int end) {
  final tileTicks = kTileColumns * ticksPerTileColumn(level);
  final s = start < 0 ? 0 : start;
  final e = end < s ? s : end;
  return (s ~/ tileTicks, e ~/ tileTicks);
}

/// Finds one tile of the lane being reduced, or null when it has not arrived.
typedef TileLookup = TileBody? Function(int index);

/// A lane's tiles reduced to one pixel grid.
class TileReduction {
  const TileReduction(
    this.changes,
    this.tainted,
    this.pendingEntry, {
    required this.start,
    required this.end,
  });

  /// What the painters draw: the second-stage picks, with a tainted column's
  /// busy mark and `x` carried by changes placed before its first pick.
  final DisplayChanges changes;

  /// Pixel columns (counted from the column origin) the straddle rule taints.
  final Set<int> tainted;

  /// The tainted columns whose entry value is not known from the tiles.
  final Set<int> pendingEntry;

  /// The ticks `[start, end)` [changes] covers: the asked range widened to
  /// whole tile columns, so its own ends never cut one.
  final int start;
  final int end;
}

/// Reduces the tiles of one lane at [level] to what a lane drawing
/// [ticksPerColumn] ticks per pixel column from [columnOrigin] shows over
/// `[start, end)`, or null when a tile it needs has not arrived. The range
/// is widened to whole tile columns ([TileReduction.start],
/// [TileReduction.end]): a lane's changes may begin before the viewport.
///
/// With [magnitude] (an analog lane, whose tiles were built with the same
/// reading) each pixel column also keeps its min and max, and a tainted one
/// takes the cut tile column's min and max as well.
///
/// Decision code: [debugSkipStraddle], [debugTrustEveryColumn] and
/// [debugSkipAnalogWidening] are the broken variants the tests run to prove
/// the oracle catches them.
TileReduction? reduceTiles({
  required TileLookup tileAt,
  required int level,
  required int start,
  required int end,
  required double ticksPerColumn,
  double columnOrigin = 0,
  double Function(String value)? magnitude,
  @visibleForTesting bool debugSkipStraddle = false,
  @visibleForTesting bool debugTrustEveryColumn = false,
  @visibleForTesting bool debugSkipAnalogWidening = false,
}) {
  if (end <= start) {
    return TileReduction(
      DisplayChanges.empty,
      const {},
      const {},
      start: start,
      end: end,
    );
  }
  final tpc = ticksPerTileColumn(level);
  final from = (start < 0 ? 0 : start) ~/ tpc * tpc;
  final to = ((end - 1) ~/ tpc + 1) * tpc;
  final (firstTile, lastTile) = tileSpan(level, from, to - 1);
  final tiles = <int, TileBody>{};
  for (var i = firstTile; i <= lastTile; i++) {
    final t = tileAt(i);
    if (t == null) return null;
    tiles[i] = t;
  }
  final picks = <SignalChange>[];
  for (var i = firstTile; i <= lastTile; i++) {
    final p = tiles[i]!.picks;
    for (var k = p.lowerBoundGE(from); k < p.length; k++) {
      final t = p.timeAt(k);
      if (t >= to) break;
      picks.add(SignalChange(time: t, value: p.valueAt(k)));
    }
  }
  final tpp = ticksPerColumn;
  final origin = columnOrigin;
  if (!(tpp > 0) || !tpp.isFinite) {
    return TileReduction(
      DisplayChanges.of(picks),
      const {},
      const {},
      start: from,
      end: to,
    );
  }
  final stage2 = decimateChanges(
    picks,
    ticksPerColumn: tpp,
    columnOrigin: origin,
    magnitude: magnitude,
  );
  int columnOf(int t) => ((t - origin) / tpp).floor();

  // The straddle rule. A tile column one tick wide holds changes at one time
  // only, so no pixel edge can split it.
  final tainted = <int>{};
  final pendingEntry = <int>{};
  final cutValues = <int, List<String>>{};
  if (!debugSkipStraddle && tpc > 1) {
    final firstColumn = columnOf(from);
    final lastColumn = columnOf(to - 1);
    for (var j = firstColumn + 1; j <= lastColumn; j++) {
      // The first tick the column assignment puts in column j, the same
      // arithmetic `decimateChanges` uses, nudged past rounding.
      var e = (origin + j * tpp).ceil();
      while (columnOf(e - 1) >= j) {
        e--;
      }
      while (columnOf(e) < j) {
        e++;
      }
      if (e <= from || e >= to || e % tpc == 0) continue;
      final c = e ~/ tpc;
      final tile = tiles[c ~/ kTileColumns];
      if (tile == null) continue;
      if (debugTrustEveryColumn || tile.isComplete(c % kTileColumns)) {
        continue;
      }
      final p = tile.picks;
      final lo = p.lowerBoundGE(c * tpc);
      final hi = p.lowerBoundGE((c + 1) * tpc);
      // Kept changes on both sides of the edge: a dropped one may lie on
      // either, so both columns are tainted.
      if (hi - lo < 2 || !(p.timeAt(lo) < e && e <= p.timeAt(hi - 1))) {
        continue;
      }
      final values = [for (var k = lo; k < hi; k++) p.valueAt(k)];
      final left = columnOf(e - 1);
      tainted
        ..add(left)
        ..add(j);
      pendingEntry.add(j);
      (cutValues[left] ??= []).addAll(values);
      (cutValues[j] ??= []).addAll(values);
    }
  }
  if (tainted.isEmpty) {
    return TileReduction(stage2, tainted, pendingEntry, start: from, end: to);
  }

  final out = <SignalChange>[];
  var i = 0;
  while (i < stage2.length) {
    final column = columnOf(stage2.timeAt(i));
    var j = i;
    while (j < stage2.length && columnOf(stage2.timeAt(j)) == column) {
      j++;
    }
    if (tainted.contains(column)) {
      out.addAll(
        _busyMark(
          stage2,
          i,
          j,
          cutValues[column] ?? const <String>[],
          debugSkipAnalogWidening ? null : magnitude,
        ),
      );
    }
    for (var k = i; k < j; k++) {
      out.add(stage2[k]);
    }
    i = j;
  }
  return TileReduction(
    DisplayChanges.fromList(out),
    tainted,
    pendingEntry,
    start: from,
    end: to,
  );
}

/// The changes placed before a tainted column's first pick `[i, j)` of
/// [stage2] so the painters draw it busy: the cut column's `x` when the
/// column shows none, then a value different from the column's first, so
/// the column holds two distinct values (the mark a glitch draws). With
/// [magnitude], also the cut column's smallest and largest value, which may
/// lie on this column's side of the cut. Its last change stays the column's
/// own last pick.
List<SignalChange> _busyMark(
  DisplayChanges stage2,
  int i,
  int j,
  List<String> cutValues,
  double Function(String value)? magnitude,
) {
  final t = stage2.timeAt(i);
  final first = stage2.valueAt(i);
  final added = <SignalChange>[];
  var anyX = false;
  for (var k = i; k < j; k++) {
    if (_hasX(stage2.valueAt(k))) anyX = true;
  }
  if (!anyX) {
    for (final v in cutValues) {
      if (_hasX(v)) {
        added.add(SignalChange(time: t, value: v));
        break;
      }
    }
  }
  var distinct = added.isNotEmpty && added.last.value != first;
  for (var k = i + 1; k < j && !distinct; k++) {
    if (stage2.valueAt(k) != stage2.valueAt(k - 1)) distinct = true;
  }
  if (!distinct) {
    for (final v in cutValues) {
      if (v != first) {
        added.add(SignalChange(time: t, value: v));
        break;
      }
    }
  }
  if (magnitude != null) {
    String? lo;
    String? hi;
    var loV = double.infinity;
    var hiV = double.negativeInfinity;
    for (final v in cutValues) {
      final m = magnitude(v);
      if (!m.isFinite) continue;
      if (m < loV) {
        loV = m;
        lo = v;
      }
      if (m > hiV) {
        hiV = m;
        hi = v;
      }
    }
    if (lo != null) added.add(SignalChange(time: t, value: lo));
    if (hi != null && hi != lo) added.add(SignalChange(time: t, value: hi));
  }
  return added;
}

bool _hasX(String value) {
  for (var i = 0; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    if (c == 0x78 || c == 0x58) return true;
  }
  return false;
}

/// An answer the tiles give, or none: [known] false means only the server
/// knows.
class TileAnswer<T> {
  const TileAnswer.known(this.value) : known = true;
  const TileAnswer.unknown() : value = null, known = false;

  final bool known;
  final T? value;
}

/// The range of [tile]'s picks in absolute tile column [c].
(int, int) _columnPicks(TileBody tile, int c, int tpc) {
  final p = tile.picks;
  return (p.lowerBoundGE(c * tpc), p.lowerBoundGE((c + 1) * tpc));
}

/// The value in effect at [time] from the tiles at [level]: exact when
/// [time]'s column is complete, when no kept change of that column lies at or
/// before [time] (nothing was dropped before a column's first change), or
/// when the one that does is the column's last (nothing was dropped after
/// it). Otherwise unknown. A known null means no value at [time].
TileAnswer<String> tileValueAt({
  required TileLookup tileAt,
  required int level,
  required int time,
  @visibleForTesting bool debugTrustEveryColumn = false,
}) {
  if (time < 0) return const TileAnswer.known(null);
  final tpc = ticksPerTileColumn(level);
  final c = time ~/ tpc;
  final tile = tileAt(c ~/ kTileColumns);
  if (tile == null) return const TileAnswer.unknown();
  final p = tile.picks;
  final idx = p.upperBoundLE(time);
  if (idx >= 0 && p.timeAt(idx) >= c * tpc) {
    final complete = debugTrustEveryColumn || tile.isComplete(c % kTileColumns);
    final (_, hi) = _columnPicks(tile, c, tpc);
    if (complete || idx == hi - 1) return TileAnswer.known(p.valueAt(idx));
    return const TileAnswer.unknown();
  }
  // No kept change of [time]'s column at or before it: the value is the
  // last kept change before the column (every column keeps its last), or
  // the tile's entry.
  return TileAnswer.known(idx >= 0 ? p.valueAt(idx) : tile.entry);
}

/// The first change strictly after [time] ([next]) or the last strictly
/// before it, from the tiles at [level], walking into neighbouring tiles
/// (no further than [lastTile] forward). Unknown when the column the answer
/// depends on is incomplete with kept changes on both sides of [time], or a
/// tile it needs has not arrived. A known null means there is none.
TileAnswer<SignalChange> tileTransition({
  required TileLookup tileAt,
  required int level,
  required int time,
  required bool next,
  required int lastTile,
  @visibleForTesting bool debugTrustEveryColumn = false,
}) {
  final tpc = ticksPerTileColumn(level);
  // The last tick that may hold the answer's predecessor: `time` for next
  // (changes after it), `time - 1` for prev (changes up to it).
  final u = next ? time : time - 1;
  if (u < 0) {
    if (!next) return const TileAnswer.known(null);
  }
  final c = (u < 0 ? 0 : u) ~/ tpc;
  var index = c ~/ kTileColumns;
  final tile = tileAt(index);
  if (tile == null) return const TileAnswer.unknown();
  final p = tile.picks;
  if (u >= 0 && !(debugTrustEveryColumn || tile.isComplete(c % kTileColumns))) {
    final (lo, hi) = _columnPicks(tile, c, tpc);
    if (hi - lo >= 2 && p.timeAt(lo) <= u && u < p.timeAt(hi - 1)) {
      return const TileAnswer.unknown();
    }
  }
  if (next) {
    var k = p.lowerBoundGT(time);
    var t = tile;
    while (k >= t.picks.length) {
      index++;
      if (index > lastTile) return const TileAnswer.known(null);
      final n = tileAt(index);
      if (n == null) return const TileAnswer.unknown();
      t = n;
      k = 0;
    }
    return TileAnswer.known(
      SignalChange(time: t.picks.timeAt(k), value: t.picks.valueAt(k)),
    );
  }
  var k = u < 0 ? -1 : p.upperBoundLE(u);
  var t = tile;
  while (k < 0) {
    index--;
    if (index < 0) return const TileAnswer.known(null);
    final n = tileAt(index);
    if (n == null) return const TileAnswer.unknown();
    t = n;
    k = t.picks.length - 1;
  }
  return TileAnswer.known(
    SignalChange(time: t.picks.timeAt(k), value: t.picks.valueAt(k)),
  );
}

/// One tile of one signal at one level.
@immutable
class TileKey {
  const TileKey(this.signalRef, this.level, this.index, [this.variant = '']);

  final String signalRef;
  final int level;
  final int index;

  /// The analog reading the tile's columns keep their min and max by
  /// (`AnalogMagnitude.key`), or empty for a digital tile.
  final String variant;

  @override
  bool operator ==(Object other) =>
      other is TileKey &&
      other.index == index &&
      other.level == level &&
      other.signalRef == signalRef &&
      other.variant == variant;

  @override
  int get hashCode => Object.hash(signalRef, level, index, variant);

  @override
  String toString() => variant.isEmpty
      ? 'TileKey($signalRef, L$level, T$index)'
      : 'TileKey($signalRef, L$level, T$index, $variant)';
}

/// The client's tiles, least recently used out first once their bytes pass
/// [budgetBytes]. The tiles the current view draws are pinned ([pin]) and
/// never evicted while pinned, so a view whose tiles alone exceed the budget
/// still draws (the cache then holds that view and nothing else). Memory
/// only: nothing is written to disk.
class TileCache {
  TileCache(this.budgetBytes);

  /// The desktop budget.
  static const int kDesktopBudgetBytes = 64 * 1024 * 1024;

  /// The webview budget, whose heap is the browser's.
  static const int kWebviewBudgetBytes = 32 * 1024 * 1024;

  final int budgetBytes;
  final LinkedHashMap<TileKey, TileBody> _tiles = LinkedHashMap();
  Set<TileKey> _pinned = const {};
  int _bytes = 0;

  /// The bytes the cached tiles take.
  int get bytes => _bytes;

  /// How many tiles are cached.
  int get length => _tiles.length;

  bool contains(TileKey key) => _tiles.containsKey(key);

  /// The tile at [key], marked as just used, or null.
  TileBody? get(TileKey key) {
    final t = _tiles.remove(key);
    if (t != null) _tiles[key] = t;
    return t;
  }

  /// Adds [tile], then evicts unpinned tiles, least recent first, until the
  /// cache fits its budget.
  void put(TileKey key, TileBody tile) {
    final old = _tiles.remove(key);
    if (old != null) _bytes -= sizeOf(old);
    _tiles[key] = tile;
    _bytes += sizeOf(tile);
    _evict();
  }

  /// Replaces the pinned set: the tiles the current view draws.
  void pin(Set<TileKey> keys) {
    _pinned = keys;
    _evict();
  }

  void clear() {
    _tiles.clear();
    _pinned = const {};
    _bytes = 0;
  }

  void _evict() {
    if (_bytes <= budgetBytes) return;
    for (final key in _tiles.keys.toList()) {
      if (_bytes <= budgetBytes) break;
      if (_pinned.contains(key)) continue;
      _bytes -= sizeOf(_tiles.remove(key)!);
    }
  }

  /// What [tile] costs: its picks, its bitmap, its entry value and a fixed
  /// overhead for the objects around them.
  static int sizeOf(TileBody tile) =>
      tile.picks.memoryBytes +
      tile.complete.length +
      (tile.entry?.length ?? 0) +
      64;
}
