// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

/// Exact data of some signals over `[start, end]`, each with its value just
/// before [start]: what the remote source's `exactWindow` returns, and what
/// the server runs a search over, one chunk at a time. Its queries answer
/// inside the window; outside it they give the not-loaded answers (null,
/// empty), never a guess.
class WindowDataSource implements WaveformDataSource, CompactChangesSource {
  WindowDataSource({
    required this.start,
    required this.end,
    required Map<String, WindowRead> data,
    List<Scope> rootScopes = const [],
    List<Variable> variables = const [],
    Timescale? timescale,
  }) : _data = data,
       _roots = rootScopes,
       _vars = variables,
       _timescale = timescale;

  final int start;
  final int end;
  final Map<String, WindowRead> _data;
  final List<Scope> _roots;
  final List<Variable> _vars;
  final Timescale? _timescale;

  @override
  Future<void> openFile(String path) async =>
      throw UnsupportedError('a window is not opened');

  @override
  void close() {}

  @override
  List<Scope> get rootScopes => _roots;

  @override
  List<Variable> findVariables(SignalFilter filter) =>
      _vars.where(filter.matches).toList();

  @override
  Future<void> loadSignal(String signalRef) async {}

  @override
  bool isSignalLoaded(String signalRef) => _data.containsKey(signalRef);

  @override
  Future<void> unloadSignal(String signalRef) async {}

  @override
  CompactChanges? compactChangesFor(String signalRef) =>
      _data[signalRef]?.changes;

  @override
  String? valueAt(String signalRef, int time) {
    final d = _data[signalRef];
    if (d == null || time < start || time > end) return null;
    final i = d.changes.upperBoundLE(time);
    return i < 0 ? d.before : d.changes.valueAt(i);
  }

  @override
  List<SignalChange> changesInRange(String signalRef, int from, int to) {
    final c = _data[signalRef]?.changes;
    if (c == null) return const [];
    return c.sliceToList(c.lowerBoundGE(from), c.lowerBoundGE(to));
  }

  @override
  SignalChange? nextTransition(String signalRef, int afterTime) {
    final c = _data[signalRef]?.changes;
    if (c == null || afterTime < start - 1) return null;
    final i = c.lowerBoundGT(afterTime);
    return i < c.length
        ? SignalChange(time: c.timeAt(i), value: c.valueAt(i))
        : null;
  }

  @override
  SignalChange? prevTransition(String signalRef, int beforeTime) {
    final c = _data[signalRef]?.changes;
    if (c == null || beforeTime > end + 1) return null;
    final i = c.lowerBoundGE(beforeTime) - 1;
    return i >= 0 ? SignalChange(time: c.timeAt(i), value: c.valueAt(i)) : null;
  }

  @override
  int get startTime => start;

  @override
  int get endTime => end;

  @override
  Timescale? get timescale => _timescale;

  @override
  String? get date => null;

  @override
  String? get version => null;
}
