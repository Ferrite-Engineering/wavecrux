// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// How a `range` pass builds its tiles and the whole-file lists it keeps
// resident: read separately from the request handling, so a part of
// backend_server.dart (private access, no import of its own).

part of 'backend_server.dart';

/// Adds one chunk's exact data, `[a, b]` with the value before `a`, to the
/// tiles it overlaps: each tile's entry value, its picks and its complete
/// columns. With [magnitude] (an analog lane) each column also keeps its
/// smallest and largest value by it.
void _addChunk(
  Map<int, _TileBuilder> tiles,
  WindowRead r,
  int a,
  int b,
  int tpc,
  int tileTicks,
  AnalogMagnitude? magnitude,
) {
  final c = r.changes;
  for (final t in tiles.values) {
    if (t.start >= a && t.start <= b) {
      final i = c.lowerBoundGE(t.start);
      t.entry = i > 0 ? c.valueAt(i - 1) : r.before;
    }
  }
  if (c.isEmpty) return;
  final picks = decimateCompact(
    c,
    0,
    c.length,
    ticksPerColumn: tpc.toDouble(),
    magnitude: magnitude?.call,
  );
  // Complete columns: a column whose picks are all its changes.
  var i = 0;
  var p = 0;
  while (i < c.length) {
    final column = c.timeAt(i) ~/ tpc;
    var j = i;
    while (j < c.length && c.timeAt(j) ~/ tpc == column) {
      j++;
    }
    var q = p;
    while (q < picks.length && picks.timeAt(q) ~/ tpc == column) {
      q++;
    }
    final tile = tiles[column * tpc ~/ tileTicks];
    if (tile != null && q - p != j - i) tile.markIncomplete(column);
    i = j;
    p = q;
  }
  for (var k = 0; k < picks.length; k++) {
    final time = picks.timeAt(k);
    tiles[time ~/ tileTicks]?.add(time, picks.valueAt(k));
  }
}

CompactChanges _concat(List<CompactChanges> parts) {
  final n = parts.fold<int>(0, (s, c) => s + c.length);
  if (n == 0) return CompactChanges.empty;
  final times = Uint64List(n);
  final offsets = Uint32List(n + 1);
  final values = BytesBuilder(copy: false);
  var at = 0;
  var bytes = 0;
  for (final c in parts) {
    for (var i = 0; i < c.length; i++) {
      times[at] = c.times[i];
      offsets[at] = bytes + c.valueStart(i);
      at++;
    }
    final len = c.valueByteLength;
    values.add(Uint8List.sublistView(c.valueBuf, 0, len));
    bytes += len;
  }
  offsets[n] = bytes;
  final buf = values.takeBytes();
  return compactFromOffsets(times, offsets, buf);
}

class _TileBuilder {
  _TileBuilder(this.index, int tileTicks, this.tpc)
    : start = index * tileTicks,
      end = (index + 1) * tileTicks - 1;

  final int index;
  final int start;
  final int end;
  final int tpc;
  String? entry;
  bool sent = false;
  final List<int> _times = [];
  final List<String> _values = [];
  final Uint8List _complete = Uint8List(kTileColumns ~/ 8)
    ..fillRange(0, kTileColumns ~/ 8, 0xFF);

  void add(int time, String value) {
    _times.add(time);
    _values.add(value);
  }

  void markIncomplete(int column) {
    final c = column - start ~/ tpc;
    _complete[c ~/ 8] &= ~(1 << (c % 8)) & 0xFF;
  }

  TileBody build() {
    final n = _times.length;
    final offsets = Uint32List(n + 1);
    final values = BytesBuilder();
    for (var i = 0; i < n; i++) {
      offsets[i] = values.length;
      values.add(_values[i].codeUnits);
    }
    offsets[n] = values.length;
    return TileBody(
      index: index,
      entry: entry,
      picks: n == 0
          ? CompactChanges.empty
          : CompactChanges(
              times: List<int>.of(_times),
              valueOffsets: offsets,
              valueBuf: values.takeBytes(),
            ),
      complete: _complete,
    );
  }
}
