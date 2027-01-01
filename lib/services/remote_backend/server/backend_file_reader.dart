// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:typed_data';

import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

/// What the server reads a file through: its hierarchy and metadata, and
/// batched reads of exact data over a window.
abstract interface class BackendFileReader {
  /// `FST`, `VCD`, `GHW`, as the engine names it.
  String get format;
  List<Scope> get rootScopes;
  int get startTime;
  int get endTime;
  Timescale? get timescale;
  String? get date;
  String? get version;

  /// [refs] over `[start, end]` (both included), one [WindowRead] per ref in
  /// order; a ref with more than [maxChanges] changes in the window comes
  /// back over the cap.
  Future<List<WindowRead>> read(
    List<String> refs,
    int start,
    int end, {
    required int maxChanges,
  });

  Future<void> close();
}

/// A [BackendFileReader] over any open [WaveformDataSource]: the viewer path
/// the server keeps for VCD and GHW (a VCD has no index to window by), and
/// the in-memory sources the tests serve.
class DataSourceFileReader implements BackendFileReader {
  DataSourceFileReader(this.source, {required this.format});

  final WaveformDataSource source;

  @override
  final String format;

  @override
  List<Scope> get rootScopes => source.rootScopes;

  @override
  int get startTime => source.startTime;

  @override
  int get endTime => source.endTime;

  @override
  Timescale? get timescale => source.timescale;

  @override
  String? get date => source.date;

  @override
  String? get version => source.version;

  @override
  Future<List<WindowRead>> read(
    List<String> refs,
    int start,
    int end, {
    required int maxChanges,
  }) async {
    await source.loadSignals(refs);
    final out = <WindowRead>[];
    for (final ref in refs) {
      final compact = source is CompactChangesSource
          ? (source as CompactChangesSource).compactChangesFor(ref)
          : null;
      final String? before;
      final CompactChanges changes;
      if (compact != null) {
        final from = compact.lowerBoundGE(start);
        final to = compact.lowerBoundGT(end);
        before = from > 0 ? compact.valueAt(from - 1) : null;
        changes = _slice(compact, from, to);
      } else {
        before = source.prevTransition(ref, start)?.value;
        changes = buildCompactFromList(
          source.changesInRange(ref, start, end + 1),
        );
      }
      final total = changes.length;
      out.add(
        WindowRead(
          before: before,
          changes: total > maxChanges ? CompactChanges.empty : changes,
          total: total,
          overCap: total > maxChanges,
        ),
      );
    }
    return out;
  }

  @override
  Future<void> close() async => source.close();
}

/// Changes `[from, to)` of [c] as their own store.
CompactChanges _slice(CompactChanges c, int from, int to) {
  if (to <= from) return CompactChanges.empty;
  if (from == 0 && to == c.length) return c;
  final base = c.valueStart(from);
  final values = Uint8List.sublistView(c.valueBuf, base, c.valueEnd(to - 1));
  final times = c.times.sublist(from, to);
  if (c.valueOffsets == null) {
    return CompactChanges.fixedWidth(
      times: times,
      valueWidth: c.valueWidth,
      valueBuf: values,
    );
  }
  final offsets = Uint32List(to - from + 1);
  for (var i = from; i < to; i++) {
    offsets[i - from] = c.valueStart(i) - base;
  }
  offsets[to - from] = values.length;
  return CompactChanges(
    times: times,
    valueOffsets: offsets,
    valueBuf: values,
  );
}

/// Changes `[from, to)` of [c] as their own store (for the server's
/// residency and tiles).
CompactChanges sliceCompact(CompactChanges c, int from, int to) =>
    _slice(c, from, to);
