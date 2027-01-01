// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:collection';

import 'package:wavecrux/domain/enums/timescale_unit.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';

/// A [WaveformDataSource] over a remote backend: the dump stays on the
/// server; the client holds the hierarchy, the signals an analysis loaded
/// whole (analysis residency, capped per signal and in total) and, for the
/// display, tiles (a later build draws from them).
///
/// [isSignalLoaded] means analysis residency: every existing analysis keeps
/// working after [loadSignal], and the synchronous queries keep their
/// not-loaded answers for anything else, so nothing answers from partial
/// data by accident. [loadSignal] past the cap completes with
/// [RemoteSignalTooLargeException]; a load whose signals do not fit the
/// analysis budget together completes with [RemoteAnalysisBudgetException].
/// A load that completes normally leaves every signal it asked for loaded.
/// Nothing received is written to disk.
class RemoteWaveformDataSource
    implements
        WaveformDataSource,
        BatchSignalSource,
        CompactChangesSource,
        RemoteQuerySource {
  RemoteWaveformDataSource(
    this.client, {
    this.signalCap = kDefaultSignalCap,
    int analysisBudgetBytes = kDefaultAnalysisBudgetBytes,
    this.ownsClient = false,
  }) : analysis = AnalysisSet(analysisBudgetBytes);

  /// The most changes one signal may have to be loaded whole.
  static const int kDefaultSignalCap = 16 * 1024 * 1024;

  /// The analysis set's budget on desktop.
  static const int kDefaultAnalysisBudgetBytes = 512 * 1024 * 1024;

  /// The analysis set's budget in the webview, whose heap is the browser's.
  static const int kWebviewAnalysisBudgetBytes = 128 * 1024 * 1024;

  final BackendClient client;
  final int signalCap;

  /// Whether [close] also ends [client]'s connection: the webview opens one
  /// connection per file, so closing the file ends it (and the host stops
  /// the backend process).
  final bool ownsClient;

  /// The signals loaded whole.
  final AnalysisSet analysis;

  int? _file;
  List<Scope> _roots = const [];
  List<Variable> _vars = const [];
  int _start = 0;
  int _end = 0;
  Timescale? _timescale;
  String? _date;
  String? _version;
  String _format = '';
  final Map<String, Future<void>> _loading = {};

  /// The engine's name for the file's format (`FST`, `VCD`, `GHW`).
  String get format => _format;

  @override
  Future<void> openFile(String path) async {
    if (_file != null) _closeFile();
    final open = await client.request(BackendOp.open, {'path': path});
    final h = open.header;
    final file = h['file']! as int;
    _start = h['start'] as int? ?? 0;
    _end = h['end'] as int? ?? 0;
    _date = _nonEmpty(h['date']);
    _version = _nonEmpty(h['version']);
    _format = h['format'] as String? ?? '';
    final ts = h['timescale'];
    _timescale = ts is Map
        ? Timescale(
            factor: ts['factor'] as int,
            unit: TimescaleUnit.values.firstWhere(
              (u) => u.name == ts['unit'],
              orElse: () => TimescaleUnit.unknown,
            ),
          )
        : null;
    final hier = await client.request(BackendOp.hierarchy, {'file': file});
    _roots = decodeHierarchy(hier.body);
    _vars = _flatten(_roots);
    _file = file;
  }

  static String? _nonEmpty(Object? v) => v is String && v.isNotEmpty ? v : null;

  @override
  void close() {
    _closeFile();
    if (ownsClient && !client.isClosed) unawaited(client.close());
  }

  void _closeFile() {
    final file = _file;
    _file = null;
    analysis.clear();
    _roots = const [];
    _vars = const [];
    if (file != null && !client.isClosed) {
      unawaited(
        client
            .request(BackendOp.close, {'file': file})
            .then((_) {}, onError: (Object _) {}),
      );
    }
  }

  int get _fileId {
    final f = _file;
    if (f == null) throw StateError('No remote file is open');
    return f;
  }

  @override
  List<Scope> get rootScopes => _roots;

  @override
  List<Variable> findVariables(SignalFilter filter) => filter.matchesAll
      ? List.unmodifiable(_vars)
      : _vars.where(filter.matches).toList();

  @override
  Future<void> loadSignal(String signalRef) => loadSignals([signalRef]);

  @override
  Future<void> loadSignals(Iterable<String> signalRefs) async {
    final wanted = <String>[];
    final waits = <Future<void>>[];
    for (final r in signalRefs.toSet()) {
      if (analysis.contains(r)) continue;
      final pending = _loading[r];
      if (pending != null) {
        waits.add(pending);
      } else {
        wanted.add(r);
      }
    }
    if (wanted.isNotEmpty) {
      final batch = _fetchSignals(wanted);
      // Overlapping callers await the batch itself. The clean-up callback
      // has a block body: an arrow returning `_loading.remove(r)` would hand
      // whenComplete its own future to wait on, which never completes.
      for (final r in wanted) {
        _loading[r] = batch;
      }
      batch.whenComplete(() {
        _loading.removeWhere((_, pending) => identical(pending, batch));
      }).ignore();
      waits.add(batch);
    }
    Object? first;
    StackTrace? firstStack;
    for (final w in waits) {
      try {
        await w;
      } on Object catch (e, st) {
        first ??= e;
        firstStack ??= st;
      }
    }
    if (first != null) Error.throwWithStackTrace(first, firstStack!);
  }

  Future<void> _fetchSignals(List<String> refs) async {
    final reply = await client.request(BackendOp.signal, {
      'file': _fileId,
      'refs': refs,
      'max_changes': signalCap,
    });
    final bodies = unpackBodies(reply.body);
    RemoteSignalTooLargeException? tooLarge;
    final fitting = <String, CompactChanges>{};
    for (var i = 0; i < refs.length; i++) {
      final b = decodeChanges(bodies[i]);
      if (b.overCap) {
        tooLarge ??= RemoteSignalTooLargeException(
          signalRef: refs[i],
          changes: b.changeCount,
          cap: signalCap,
        );
        continue;
      }
      fitting[refs[i]] = b.changes;
    }
    // All of the batch or none of it: eviction never removes a signal this
    // load just put (RemoteAnalysisBudgetException instead).
    analysis.putAll(fitting);
    if (tooLarge != null) throw tooLarge;
  }

  @override
  bool isSignalLoaded(String signalRef) => analysis.contains(signalRef);

  @override
  Future<void> unloadSignal(String signalRef) async =>
      analysis.remove(signalRef);

  @override
  CompactChanges? compactChangesFor(String signalRef) =>
      analysis.get(signalRef);

  @override
  String? valueAt(String signalRef, int time) {
    final c = analysis.get(signalRef);
    if (c == null) return null;
    final i = c.upperBoundLE(time);
    return i < 0 ? null : c.valueAt(i);
  }

  @override
  List<SignalChange> changesInRange(String signalRef, int start, int end) {
    final c = analysis.get(signalRef);
    if (c == null) return const [];
    return c.sliceToList(c.lowerBoundGE(start), c.lowerBoundGE(end));
  }

  @override
  SignalChange? nextTransition(String signalRef, int afterTime) {
    final c = analysis.get(signalRef);
    if (c == null) return null;
    final i = c.lowerBoundGT(afterTime);
    return i < c.length
        ? SignalChange(time: c.timeAt(i), value: c.valueAt(i))
        : null;
  }

  @override
  SignalChange? prevTransition(String signalRef, int beforeTime) {
    final c = analysis.get(signalRef);
    if (c == null) return null;
    final i = c.lowerBoundGE(beforeTime) - 1;
    return i >= 0 ? SignalChange(time: c.timeAt(i), value: c.valueAt(i)) : null;
  }

  @override
  Future<SignalChange?> transitionAsync(
    String signalRef,
    int time, {
    required bool next,
  }) async {
    if (analysis.contains(signalRef)) {
      return next
          ? nextTransition(signalRef, time)
          : prevTransition(signalRef, time);
    }
    final reply = await client.request(BackendOp.transition, {
      'file': _fileId,
      'ref': signalRef,
      'time': time,
      'dir': next ? 'next' : 'prev',
    });
    final h = reply.header;
    if (h['found'] != true) return null;
    return SignalChange(time: h['time']! as int, value: h['value']! as String);
  }

  @override
  Future<List<String?>> valuesAtAsync(List<String> signalRefs, int time) async {
    final missing = [
      for (final r in signalRefs)
        if (!analysis.contains(r)) r,
    ];
    final fetched = <String, String?>{};
    if (missing.isNotEmpty) {
      final reply = await client.request(BackendOp.valuesAt, {
        'file': _fileId,
        'refs': missing,
        'time': time,
      });
      final values = (reply.header['values'] as List?) ?? const [];
      for (var i = 0; i < missing.length; i++) {
        fetched[missing[i]] = i < values.length ? values[i] as String? : null;
      }
    }
    String? valueOf(String r) =>
        analysis.contains(r) ? valueAt(r, time) : fetched[r];
    return signalRefs.map(valueOf).toList();
  }

  @override
  Future<WaveformDataSource> exactWindow(
    List<String> signalRefs,
    int start,
    int end,
  ) async {
    final reply = await client.request(BackendOp.window, {
      'file': _fileId,
      'refs': signalRefs,
      'start': start,
      'end': end,
      'max_changes': signalCap,
    });
    final bodies = unpackBodies(reply.body);
    final data = <String, ChangesBody>{};
    for (var i = 0; i < signalRefs.length; i++) {
      final b = decodeChanges(bodies[i]);
      if (b.overCap) {
        throw RemoteSignalTooLargeException(
          signalRef: signalRefs[i],
          changes: b.changeCount,
          cap: signalCap,
        );
      }
      data[signalRefs[i]] = b;
    }
    return WindowDataSource(
      start: start,
      end: end,
      data: data,
      rootScopes: _roots,
      variables: _vars,
      timescale: _timescale,
    );
  }

  /// Tiles of [signalRefs] at [level] (2^level ticks per column), as each
  /// reply part arrives: `(ref index, tile)`.
  Stream<(int, TileBody)> tiles(
    List<String> signalRefs,
    int level,
    List<int> tileIndexes,
  ) async* {
    final parts = client.requestParts(BackendOp.range, {
      'file': _fileId,
      'refs': signalRefs,
      'level': level,
      'tiles': tileIndexes,
    });
    await for (final part in parts) {
      for (final entry in unpackBodies(part.body)) {
        final r = ByteReader(entry);
        final k = r.varint();
        yield (k, decodeTile(r.bytes(entry.length - _varintLength(k))));
      }
    }
  }

  static int _varintLength(int v) {
    var n = 1;
    var rest = v;
    while (rest >= 0x80) {
      rest = rest ~/ 0x80;
      n++;
    }
    return n;
  }

  @override
  int get startTime => _start;

  @override
  int get endTime => _end;

  @override
  Timescale? get timescale => _timescale;

  @override
  String? get date => _date;

  @override
  String? get version => _version;
}

List<Variable> _flatten(List<Scope> scopes) {
  final out = <Variable>[];
  void visit(Scope s) {
    out.addAll(s.variables);
    s.childScopes.forEach(visit);
  }

  scopes.forEach(visit);
  return out;
}

/// The signals loaded whole, LRU by bytes under a budget. A signal an
/// analysis holds ([hold]) is never evicted, and a [putAll] never evicts a
/// signal of its own batch.
class AnalysisSet {
  AnalysisSet(this.budgetBytes);

  final int budgetBytes;
  final LinkedHashMap<String, CompactChanges> _held = LinkedHashMap();
  final Map<String, int> _holds = {};
  int _bytes = 0;

  int get bytes => _bytes;

  bool contains(String ref) => _held.containsKey(ref);

  CompactChanges? get(String ref) {
    final c = _held.remove(ref);
    if (c != null) _held[ref] = c;
    return c;
  }

  static int _size(CompactChanges c) => c.memoryBytes;

  /// Puts one signal; see [putAll].
  void put(String ref, CompactChanges c) => putAll({ref: c});

  /// Puts every signal of [batch] or none. Room is made by evicting the
  /// least recent signals outside the batch that nothing holds. Throws
  /// [RemoteAnalysisBudgetException], changing nothing, when the batch alone
  /// is over the budget or the room cannot be made without evicting a held
  /// signal.
  void putAll(Map<String, CompactChanges> batch) {
    if (batch.isEmpty) return;
    var incoming = 0;
    var replaced = 0;
    for (final MapEntry(:key, :value) in batch.entries) {
      incoming += _size(value);
      final old = _held[key];
      if (old != null) replaced += _size(old);
    }
    var room = budgetBytes - (_bytes - replaced);
    if (room < incoming) {
      var evictable = 0;
      for (final MapEntry(:key, :value) in _held.entries) {
        if (!batch.containsKey(key) && !_holds.containsKey(key)) {
          evictable += _size(value);
        }
      }
      if (incoming > budgetBytes || room + evictable < incoming) {
        throw RemoteAnalysisBudgetException(
          signalRefs: batch.keys.toList(),
          bytes: incoming,
          budgetBytes: budgetBytes,
        );
      }
      for (final ref in _held.keys.toList()) {
        if (room >= incoming) break;
        if (batch.containsKey(ref) || _holds.containsKey(ref)) continue;
        room += _size(_held[ref]!);
        remove(ref);
      }
    }
    for (final MapEntry(:key, :value) in batch.entries) {
      remove(key);
      _held[key] = value;
      _bytes += _size(value);
    }
  }

  void remove(String ref) {
    final c = _held.remove(ref);
    if (c != null) _bytes -= _size(c);
  }

  /// Keeps [ref] from eviction until [release].
  void hold(String ref) => _holds[ref] = (_holds[ref] ?? 0) + 1;

  void release(String ref) {
    final n = (_holds[ref] ?? 0) - 1;
    if (n <= 0) {
      _holds.remove(ref);
    } else {
      _holds[ref] = n;
    }
    _evict();
  }

  void clear() {
    _held.clear();
    _holds.clear();
    _bytes = 0;
  }

  void _evict() {
    if (_bytes <= budgetBytes) return;
    for (final ref in _held.keys.toList()) {
      if (_bytes <= budgetBytes) break;
      if (_holds.containsKey(ref)) continue;
      remove(ref);
    }
  }
}

/// Exact data of some signals over `[start, end]`: what [exactWindow]
/// returns. Its queries answer inside the window; outside it they give the
/// not-loaded answers (null, empty), never a guess.
class WindowDataSource implements WaveformDataSource, CompactChangesSource {
  WindowDataSource({
    required this.start,
    required this.end,
    required Map<String, ChangesBody> data,
    required List<Scope> rootScopes,
    required List<Variable> variables,
    required Timescale? timescale,
  }) : _data = data,
       _roots = rootScopes,
       _vars = variables,
       _timescale = timescale;

  final int start;
  final int end;
  final Map<String, ChangesBody> _data;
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
