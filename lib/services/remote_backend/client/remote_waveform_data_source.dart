// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:wavecrux/domain/enums/timescale_unit.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/pattern_match.dart';
import 'package:wavecrux/domain/models/pattern_search_result.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/time_range.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/display_tiles.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/protocol/search_codec.dart';
import 'package:wavecrux/services/value_format/analog_magnitude.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/window_data_source.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

/// A [WaveformDataSource] over a remote backend: the dump stays on the
/// server; the client holds the hierarchy, the signals an analysis loaded
/// whole (analysis residency, capped per signal and in total) and, for the
/// display, tiles in a bounded cache ([DisplayWindowSource]).
///
/// [isSignalLoaded] means analysis residency: every existing analysis keeps
/// working after [loadSignal], and the synchronous queries keep their
/// not-loaded answers for anything else, so nothing answers from partial
/// data by accident. [loadSignal] past the cap completes with
/// [RemoteSignalTooLargeException]; a load whose signals do not fit the
/// analysis budget together completes with [RemoteAnalysisBudgetException].
/// A load that completes normally leaves every signal it asked for loaded.
/// The display draws from tiles without loading a signal whole. Nothing
/// received is written to disk.
class RemoteWaveformDataSource
    implements
        WaveformDataSource,
        BatchSignalSource,
        HoldableSignalSource,
        CompactChangesSource,
        RemoteQuerySource,
        RemoteSearchSource,
        DisplayWindowSource {
  RemoteWaveformDataSource(
    this.client, {
    this.signalCap = kDefaultSignalCap,
    int analysisBudgetBytes = kDefaultAnalysisBudgetBytes,
    int tileBudgetBytes = TileCache.kDesktopBudgetBytes,
    this.ownsClient = false,
    this.searchMatchLimit = kSearchMatchLimit,
  }) : analysis = AnalysisSet(analysisBudgetBytes),
       tileCache = TileCache(tileBudgetBytes);

  /// The most changes one signal may have to be loaded whole.
  static const int kDefaultSignalCap = 16 * 1024 * 1024;

  /// The analysis set's budget on desktop.
  static const int kDefaultAnalysisBudgetBytes = 512 * 1024 * 1024;

  /// The analysis set's budget in the webview, whose heap is the browser's.
  static const int kWebviewAnalysisBudgetBytes = 128 * 1024 * 1024;

  /// The most matches one remote pattern search returns.
  static const int kSearchMatchLimit = 1 << 20;

  final BackendClient client;
  final int signalCap;

  /// The most matches [searchAsync] returns; more fail the search.
  final int searchMatchLimit;

  /// Whether [close] also ends [client]'s connection: the webview opens one
  /// connection per file, so closing the file ends it (and the host stops
  /// the backend process).
  final bool ownsClient;

  /// The signals loaded whole.
  final AnalysisSet analysis;

  /// The display's tiles.
  final TileCache tileCache;

  /// Values asked of the server for display, kept for a while.
  static const int _kValueCacheEntries = 4096;

  int _displayLevel = 0;

  /// The analog reading each ref was last shown with ([TileKey.variant]),
  /// empty or absent for a digital lane.
  Map<String, String> _variants = const {};
  final Map<TileKey, _TileFetch> _inflight = {};
  final Set<_TileFetch> _fetches = {};
  final StreamController<void> _updates = StreamController<void>.broadcast();
  bool _updateScheduled = false;
  final LinkedHashMap<(String, int), String?> _values = LinkedHashMap();
  final Map<int, Set<String>> _valueQueue = {};
  final Set<(String, int)> _valuesInFlight = {};

  /// Tiles whose `range` failed, until a later [ensureDisplay] asks again.
  final Set<TileKey> _failedTiles = {};

  /// Values whose `values_at` failed, until the next [ensureDisplay].
  final Set<(String, int)> _failedValues = {};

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
    if (!_updates.isClosed) unawaited(_updates.close());
    if (ownsClient && !client.isClosed) unawaited(client.close());
  }

  void _closeFile() {
    final file = _file;
    _file = null;
    analysis.clear();
    for (final f in _fetches.toList()) {
      f.cancel();
    }
    tileCache.clear();
    _values.clear();
    _valueQueue.clear();
    _valuesInFlight.clear();
    _failedTiles.clear();
    _failedValues.clear();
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
    final bodies = await _changesBodies(BackendOp.signal, refs, {
      'file': _fileId,
      'max_changes': signalCap,
    });
    RemoteSignalTooLargeException? tooLarge;
    final fitting = <String, CompactChanges>{};
    for (var i = 0; i < refs.length; i++) {
      final b = decodeChanges(bodies[i]);
      if (b.overCap) {
        tooLarge ??= RemoteSignalTooLargeException(
          signalRef: refs[i],
          changes: b.changeCount,
          cap: signalCap,
          overFrame: b.overFrame,
        );
        continue;
      }
      fitting[refs[i]] = b.changes;
    }
    // All of the batch or none of it: eviction never removes a signal this
    // load just put (RemoteAnalysisBudgetException instead). A batch the
    // server answered in smaller requests is still put once, here.
    analysis.putAll(fitting);
    if (tooLarge != null) throw tooLarge;
  }

  /// The §6.2 bodies of [refs] from `signal` or `window` ([op], with
  /// [fields]), one per ref in order. A server answers `too_large` when the
  /// bodies fit one frame each but not together: the refs are asked for
  /// again in halves. (A ref too large for a frame alone comes back over the
  /// cap, flagged; a server that still answers `too_large` for one ref gets
  /// [RemoteSignalTooLargeException].)
  Future<List<Uint8List>> _changesBodies(
    String op,
    List<String> refs,
    Map<String, Object?> fields,
  ) async {
    try {
      final reply = await client.request(op, {...fields, 'refs': refs});
      return unpackBodies(reply.body);
    } on BackendRequestException catch (e) {
      if (e.code != BackendErrorCode.tooLarge) rethrow;
      if (refs.length == 1) {
        throw RemoteSignalTooLargeException(
          signalRef: refs.single,
          changes: e.changes ?? 0,
          cap: signalCap,
          overFrame: e.changes == null,
        );
      }
      final half = refs.length ~/ 2;
      return [
        ...await _changesBodies(op, refs.sublist(0, half), fields),
        ...await _changesBodies(op, refs.sublist(half), fields),
      ];
    }
  }

  @override
  bool isSignalLoaded(String signalRef) => analysis.contains(signalRef);

  @override
  void holdSignals(Iterable<String> signalRefs) =>
      signalRefs.forEach(analysis.hold);

  @override
  void releaseSignals(Iterable<String> signalRefs) =>
      signalRefs.forEach(analysis.release);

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
    final fromTiles = tileTransitionAt(signalRef, time, next: next);
    if (fromTiles.known) return fromTiles.value;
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
    final bodies = await _changesBodies(BackendOp.window, signalRefs, {
      'file': _fileId,
      'start': start,
      'end': end,
      'max_changes': signalCap,
    });
    // The window lives outside the analysis set, so it answers to the same
    // budget in total: the encoded bodies first (cheap, and in practice
    // smaller than what they decode to: packed times are 8 bytes a change),
    // then each body as it is decoded, so no more than one signal past the
    // budget is ever decoded.
    final budget = analysis.budgetBytes;
    RemoteAnalysisBudgetException overBudget(int bytes) =>
        RemoteAnalysisBudgetException(
          signalRefs: List.of(signalRefs),
          bytes: bytes,
          budgetBytes: budget,
        );
    var encoded = 0;
    for (final b in bodies) {
      encoded += b.length;
    }
    if (encoded > budget) throw overBudget(encoded);
    final data = <String, WindowRead>{};
    var decoded = 0;
    for (var i = 0; i < signalRefs.length; i++) {
      final b = decodeChanges(bodies[i]);
      if (b.overCap) {
        throw RemoteSignalTooLargeException(
          signalRef: signalRefs[i],
          changes: b.changeCount,
          cap: signalCap,
          overFrame: b.overFrame,
        );
      }
      decoded += b.changes.memoryBytes;
      if (decoded > budget) throw overBudget(decoded);
      data[signalRefs[i]] = WindowRead(
        before: b.before,
        changes: b.changes,
        total: b.changeCount,
        overCap: false,
      );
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

  @override
  bool get servesSearch => client.supports(BackendOp.search);

  @override
  Future<PatternSearchResult> searchAsync(
    PatternExpression expression,
    int start,
    int end,
  ) async {
    final refs = expression.signalPaths.toList();
    final matches = <PatternMatch>[];
    var complete = false;
    await for (final part in client.requestParts(BackendOp.search, {
      'file': _fileId,
      'refs': refs,
      'expr': encodePatternExpression(expression),
      'start': start,
      'end': end,
      'dir': 'next',
      'limit': searchMatchLimit,
    })) {
      matches.addAll(decodeMatches(part.body, refs));
      if (!part.more) complete = part.header['complete'] == true;
    }
    // More matches than one search returns: fail, never the first ones as
    // if they were all.
    if (!complete) throw RemoteSearchLimitException(limit: searchMatchLimit);
    return PatternSearchResult(
      matches: matches,
      expression: expression,
      searchRange: TimeRange(start: start, end: end),
    );
  }

  /// Tiles of [signalRefs] at [level] (2^level ticks per column), as each
  /// reply part arrives: `(ref index, tile)`. [magnitudes], parallel to
  /// [signalRefs], names the analog lanes' readings (null for a digital
  /// lane); only a server of protocol 1.1 or later reads it ([drawsAnalog]).
  Stream<(int, TileBody)> tiles(
    List<String> signalRefs,
    int level,
    List<int> tileIndexes, {
    List<AnalogMagnitude?>? magnitudes,
  }) async* {
    final parts = client.requestParts(BackendOp.range, {
      'file': _fileId,
      'refs': signalRefs,
      'level': level,
      'tiles': tileIndexes,
      if (magnitudes != null && magnitudes.any((m) => m != null))
        'magnitude': [for (final m in magnitudes) m?.toWire()],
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

  // ── display ───────────────────────────────────────────────────────────────

  /// The tile level of the last window [ensureDisplay] fetched for.
  int get displayLevel => _displayLevel;

  @override
  Stream<void> get displayUpdates => _updates.stream;

  /// The last tile index holding a tick of the file at [level].
  int _lastTile(int level) => tileSpan(level, 0, _end).$2;

  /// The tiles [window] needs at its level, clamped to the file.
  (int level, int first, int last) _span(DisplayWindow window) {
    final level = tileLevelFor(window.ticksPerPixel);
    final lastTile = _lastTile(level);
    var (first, last) = tileSpan(level, window.start, window.end);
    if (last > lastTile) last = lastTile;
    if (first > last) first = last;
    return (level, first, last);
  }

  /// Whether the server builds an analog lane's min and max (protocol 1.1
  /// or later); an older one gets no `magnitude` and the viewer loads analog
  /// lanes whole.
  @override
  bool get drawsAnalog => (client.hello?.minor ?? 0) >= 1;

  String _variantOf(String signalRef) => _variants[signalRef] ?? '';

  @override
  Future<void> ensureDisplay(
    List<String> signalRefs,
    DisplayWindow window, {
    Map<String, AnalogMagnitude> magnitudes = const {},
  }) async {
    if (_file == null) return;
    final (level, first, last) = _span(window);
    _displayLevel = level;
    // A view change asks again for the values that failed; the tiles that
    // failed are asked again below, as missing.
    _failedValues.clear();
    final refs = signalRefs.toSet();
    final analog = drawsAnalog ? magnitudes : const <String, AnalogMagnitude>{};
    _variants = {
      for (final r in refs)
        if (analog[r] != null) r: analog[r]!.key,
    };
    final needed = <TileKey>{
      for (final r in refs)
        for (var i = first; i <= last; i++) TileKey(r, level, i, _variantOf(r)),
    };
    tileCache.pin(needed);
    // A view change stops the fetches the new view does not need.
    for (final f in _fetches.toList()) {
      if (!f.keys.any(needed.contains)) f.cancel();
    }
    final waits = <Future<void>>{};
    final groups = <String, (List<int>, List<String>)>{};
    for (final r in refs) {
      if (analysis.contains(r)) continue;
      final missing = <int>[];
      for (var i = first; i <= last; i++) {
        final key = TileKey(r, level, i, _variantOf(r));
        if (tileCache.contains(key)) continue;
        final f = _inflight[key];
        if (f != null) {
          waits.add(f.done.future);
        } else {
          missing.add(i);
        }
      }
      if (missing.isEmpty) continue;
      (groups[missing.join(',')] ??= (missing, <String>[])).$2.add(r);
    }
    // One `range` per set of refs missing the same tiles (usually one).
    for (final (indexes, groupRefs) in groups.values) {
      waits.add(
        _fetchTiles(groupRefs, level, indexes, [
          for (final r in groupRefs) analog[r],
        ]),
      );
    }
    await Future.wait(waits);
  }

  Future<void> _fetchTiles(
    List<String> refs,
    int level,
    List<int> indexes,
    List<AnalogMagnitude?> magnitudes,
  ) {
    final variants = [for (final m in magnitudes) m?.key ?? ''];
    final fetch = _TileFetch({
      for (var k = 0; k < refs.length; k++)
        for (final i in indexes) TileKey(refs[k], level, i, variants[k]),
    }, this);
    _failedTiles.removeAll(fetch.keys);
    for (final k in fetch.keys) {
      _inflight[k] = fetch;
    }
    _fetches.add(fetch);
    fetch.sub = tiles(refs, level, indexes, magnitudes: magnitudes).listen(
      (entry) {
        final (k, tile) = entry;
        if (k >= refs.length) return;
        final key = TileKey(refs[k], level, tile.index, variants[k]);
        if (identical(_inflight[key], fetch)) _inflight.remove(key);
        tileCache.put(key, tile);
        _scheduleUpdate();
      },
      // A failed `range` is said, never left as a blank lane that looks
      // loaded: the tiles that did not arrive are recorded (displayFailed),
      // the viewer hears of it through displayUpdates, and the next
      // ensureDisplay asks for them again.
      onError: (Object _) {
        for (final k in fetch.keys) {
          if (!tileCache.contains(k)) _failedTiles.add(k);
        }
        fetch.finish();
        _scheduleUpdate();
      },
      onDone: fetch.finish,
      cancelOnError: true,
    );
    return fetch.done.future;
  }

  void _scheduleUpdate() {
    if (_updateScheduled) return;
    _updateScheduled = true;
    scheduleMicrotask(() {
      _updateScheduled = false;
      if (!_updates.isClosed) _updates.add(null);
    });
  }

  TileBody? _tile(
    String signalRef,
    int level,
    int index, [
    String variant = '',
  ]) => tileCache.get(TileKey(signalRef, level, index, variant));

  @override
  bool isDisplayReady(
    String signalRef,
    DisplayWindow window, {
    AnalogMagnitude? magnitude,
  }) {
    if (analysis.contains(signalRef)) return true;
    final (level, first, last) = _span(window);
    final variant = magnitude?.key ?? '';
    for (var i = first; i <= last; i++) {
      if (!tileCache.contains(TileKey(signalRef, level, i, variant))) {
        return false;
      }
    }
    return true;
  }

  @override
  bool displayFailed(
    String signalRef,
    DisplayWindow window, {
    AnalogMagnitude? magnitude,
  }) {
    if (_failedTiles.isEmpty || analysis.contains(signalRef)) return false;
    final (level, first, last) = _span(window);
    final variant = magnitude?.key ?? '';
    for (var i = first; i <= last; i++) {
      if (_failedTiles.contains(TileKey(signalRef, level, i, variant))) {
        return true;
      }
    }
    return false;
  }

  @override
  DisplayChanges? displayChanges(
    String signalRef,
    int start,
    int end, {
    required double ticksPerColumn,
    double columnOrigin = 0,
    AnalogMagnitude? magnitude,
  }) {
    final whole = analysis.get(signalRef);
    if (whole != null) {
      return decimateCompact(
        whole,
        whole.lowerBoundGE(start),
        whole.lowerBoundGE(end),
        ticksPerColumn: ticksPerColumn,
        columnOrigin: columnOrigin,
        magnitude: magnitude?.call,
      );
    }
    final level = tileLevelFor(ticksPerColumn);
    final last = end > _end + 1 ? _end + 1 : end;
    final variant = magnitude?.key ?? '';
    return reduceTiles(
      tileAt: (i) => _tile(signalRef, level, i, variant),
      level: level,
      start: start,
      end: last,
      ticksPerColumn: ticksPerColumn,
      columnOrigin: columnOrigin,
      magnitude: magnitude?.call,
    )?.changes;
  }

  @override
  DisplayValue displayValueAt(String signalRef, int time) {
    if (analysis.contains(signalRef)) {
      return DisplayValue(valueAt(signalRef, time));
    }
    final level = _displayLevel;
    final variant = _variantOf(signalRef);
    final fromTiles = tileValueAt(
      tileAt: (i) => _tile(signalRef, level, i, variant),
      level: level,
      time: time,
    );
    if (fromTiles.known) return DisplayValue(fromTiles.value);
    final key = (signalRef, time);
    if (_values.containsKey(key)) {
      final v = _values.remove(key);
      _values[key] = v;
      return DisplayValue(v);
    }
    // Asked and failed: no value to show (never an ellipsis that waits
    // forever) until the next view change asks again.
    if (_failedValues.contains(key)) return const DisplayValue(null);
    _queueValue(signalRef, time);
    return const DisplayValue.pending();
  }

  /// The change after (or before) [time] when the display's tiles know it.
  TileAnswer<SignalChange> tileTransitionAt(
    String signalRef,
    int time, {
    required bool next,
  }) {
    if (_file == null) return const TileAnswer.unknown();
    final level = _displayLevel;
    final variant = _variantOf(signalRef);
    return tileTransition(
      tileAt: (i) => _tile(signalRef, level, i, variant),
      level: level,
      time: time,
      next: next,
      lastTile: _lastTile(level),
    );
  }

  void _queueValue(String signalRef, int time) {
    final key = (signalRef, time);
    if (_file == null || _valuesInFlight.contains(key)) return;
    _valuesInFlight.add(key);
    final first = _valueQueue.isEmpty;
    (_valueQueue[time] ??= <String>{}).add(signalRef);
    if (first) scheduleMicrotask(_flushValues);
  }

  /// One `values_at` per time asked since the last flush.
  void _flushValues() {
    final queued = Map.of(_valueQueue);
    _valueQueue.clear();
    final file = _file;
    if (file == null) return;
    for (final MapEntry(key: time, value: refSet) in queued.entries) {
      final refs = refSet.toList();
      client
          .request(BackendOp.valuesAt, {
            'file': file,
            'refs': refs,
            'time': time,
          })
          .then(
            (reply) {
              if (_file != file) return;
              final values = (reply.header['values'] as List?) ?? const [];
              for (var i = 0; i < refs.length; i++) {
                final key = (refs[i], time);
                _valuesInFlight.remove(key);
                _values[key] = i < values.length ? values[i] as String? : null;
              }
              while (_values.length > _kValueCacheEntries) {
                _values.remove(_values.keys.first);
              }
              _scheduleUpdate();
            },
            onError: (Object _) {
              if (_file != file) return;
              for (final r in refs) {
                _valuesInFlight.remove((r, time));
                _failedValues.add((r, time));
              }
              // The value column stops waiting: it redraws without the
              // ellipsis.
              _scheduleUpdate();
            },
          )
          .ignore();
    }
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

/// One `range` request in flight for the display.
class _TileFetch {
  _TileFetch(this.keys, this.owner);

  final Set<TileKey> keys;
  final RemoteWaveformDataSource owner;
  final Completer<void> done = Completer<void>();
  StreamSubscription<(int, TileBody)>? sub;

  /// Stops the request (the client sends `cancel`).
  void cancel() {
    unawaited(sub?.cancel());
    finish();
  }

  void finish() {
    for (final k in keys) {
      if (identical(owner._inflight[k], this)) owner._inflight.remove(k);
    }
    owner._fetches.remove(this);
    if (!done.isCompleted) done.complete();
  }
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
