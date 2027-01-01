// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WellenProvider — WaveformDataSource backed by the wellen Rust library.
//
// All FFI calls run on a dedicated background isolate. After [openFile]
// completes, the full hierarchy and metadata are cached on the calling isolate.
// After [loadSignal] completes, all value changes for that signal are cached,
// enabling [valueAt], [changesInRange], [nextTransition], and [prevTransition]
// to execute synchronously without further inter-isolate round-trips.

import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/timescale_unit.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/native/bindings/wellen_ffi_bindings.g.dart';
import 'package:wavecrux/native/wellen_ffi_library_io.dart';
import 'package:wavecrux/services/waveform/array_element_names.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/wellen_isolate_orchestrator.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

part 'wellen_provider_hierarchy.dart';
part 'wellen_provider_stream.dart';

// ── Public implementation ──────────────────────────────────────────────────────

/// [WaveformDataSource] backed by the wellen Rust library via dart:ffi.
///
/// All native calls are dispatched to a long-lived background isolate so the
/// UI thread is never blocked. Hierarchy data and loaded-signal change lists
/// are copied back to the main isolate and cached locally, allowing the
/// synchronous query methods ([valueAt] etc.) to run without crossing the
/// isolate boundary at query time.
class WellenProvider
    implements
        WaveformDataSource,
        CompactChangesSource,
        BatchSignalSource,
        CancellableSignalSource {
  WellenProvider({Duration? openTimeout, IsolateSpawner? spawner})
    : _openTimeoutOverride = openTimeout,
      _spawner = spawner ?? defaultIsolateSpawner(_wellenWorkerEntry);

  // Watchdog for the open call. Some malformed VCD files cause the wellen
  // Rust library to spin indefinitely; killing and re-spawning the isolate
  // after the deadline lets the UI recover gracefully. The deadline is a
  // hang detector, not a speed expectation — it scales with file size (see
  // [scaledOpenTimeout]) so large-but-valid files (multi-hundred-MB VCDs,
  // million-variable gate-level FSTs) are never killed mid-parse. A fixed
  // 5 s deadline used to reject an 18 MB / 1.3M-variable netlist that loads
  // fine in ~1 s on a fast machine but slower elsewhere.
  @visibleForTesting
  static const defaultOpenTimeout = Duration(seconds: 30);

  /// Deadline cap — even a multi-GB file is declared hung after this.
  @visibleForTesting
  static const maxOpenTimeout = Duration(minutes: 10);

  /// Watchdog deadline for opening a file of [sizeBytes]:
  /// 30 s base + 1 s per MB, capped at [maxOpenTimeout].
  @visibleForTesting
  static Duration scaledOpenTimeout(int sizeBytes) {
    final scaled = defaultOpenTimeout.inSeconds + sizeBytes ~/ (1024 * 1024);
    final capped = scaled > maxOpenTimeout.inSeconds
        ? maxOpenTimeout.inSeconds
        : scaled;
    return Duration(seconds: capped);
  }

  /// Explicit constructor override — used by tests to force a short deadline.
  /// When null, the deadline is size-scaled per [scaledOpenTimeout].
  final Duration? _openTimeoutOverride;
  final IsolateSpawner _spawner;

  /// Size-scaled deadline for [path]. Falls back to [defaultOpenTimeout]
  /// when the size cannot be read (vanished file, permission error) — the
  /// open call itself will then surface the real I/O failure.
  Duration _sizeScaledTimeoutFor(String path) {
    int sizeBytes;
    try {
      sizeBytes = File(path).lengthSync();
    } on Object {
      return defaultOpenTimeout;
    }
    return scaledOpenTimeout(sizeBytes);
  }

  WellenIsolateOrchestrator? _orchestrator;

  // Cached on main isolate after [openFile].
  List<Scope> _rootScopes = const [];
  List<Variable> _allVariables = const [];
  int _endTime = 0;
  Timescale? _timescale;
  String? _date;
  String? _version;
  String _fileFormatCache = 'Unknown';

  // Cached on main isolate after [loadSignal]: signalRef (int) → compact
  // change-list backed by typed arrays. See [CompactChanges].
  final _loadedSignals = <int, CompactChanges>{};

  // ── Lifecycle ───────────────────────────────────────────────────────────────

  @override
  Future<void> openFile(String path) => _open(path, stream: false);

  /// Opens an FST file at [path] for windowed reads through wellen's stream
  /// path ([readWindow]), the way the remote backend's server reads a dump
  /// too large for the viewer path. The hierarchy and metadata are those
  /// [openFile] gives (the same worker code builds them); [endTime] is the
  /// header's end time. [loadSignal] and the value queries do not work on a
  /// file opened this way. Throws [WaveformOpenException] for any other
  /// format.
  Future<void> openStream(String path) => _open(path, stream: true);

  /// Reads [signalRefs] over `[start, end]` (both included) in one pass of a
  /// file opened with [openStream]: each ref's value before `start` and its
  /// changes inside the window, or only their count past [maxChanges]. One
  /// [WindowRead] per ref, in order. Throws a [StateError] with wellen's
  /// reason when the read fails.
  Future<List<WindowRead>> readWindow(
    List<String> signalRefs,
    int start,
    int end, {
    required int maxChanges,
  }) async {
    final refs = <int>[];
    for (final r in signalRefs) {
      final ref = int.tryParse(r);
      if (ref == null || ref < 0 || ref > _maxSignalRef) {
        throw ArgumentError('Invalid signalRef: "$r"');
      }
      refs.add(ref);
    }
    final orch = _orchestrator;
    if (orch == null || !orch.isRunning) {
      throw StateError('WellenProvider.readWindow called with no file open');
    }
    final result = await orch.send({
      'op': 'streamRead',
      'refs': refs,
      'start': start,
      'end': end,
      'cap': maxChanges,
    });
    if (!(result['ok'] as bool)) {
      throw StateError(result['error'] as String? ?? 'The read failed');
    }
    return [
      for (final r in (result['results'] as List).cast<Map<String, dynamic>>())
        WindowRead(
          before: r['before'] as String?,
          changes: _compactFromCopies(r),
          total: r['total'] as int,
          overCap: r['overCap'] as bool,
        ),
    ];
  }

  Future<void> _open(String path, {required bool stream}) async {
    // Loads queued against the previous file must not land in this one; a
    // running batch stops before its next native call.
    cancelPendingLoads();
    final orch = await _ensureOrchestrator();
    final timeout = _openTimeoutOverride ?? _sizeScaledTimeoutFor(path);
    final Map<String, dynamic> result;
    try {
      result = await orch.send(
        {'op': stream ? 'openStream' : 'open', 'path': path},
        timeout: timeout,
      );
    } on TimeoutException {
      // The open call is stuck.  The orchestrator has already killed the
      // isolate; clear our local caches and surface a clear error.
      _resetCachedState();
      throw TimeoutException(
        'Opening "$path" timed out after ${timeout.inSeconds}s. '
        'The file may be malformed or use a format not supported by wellen.',
      );
    }
    if (!(result['ok'] as bool)) {
      // The isolate forwards wellen's own reason in `error`; surface it as a
      // typed exception whose toString() is the bare reason (no "Exception:"
      // prefix) so the viewer's error UI shows it cleanly under the title.
      throw WaveformOpenException(
        result['error'] as String? ?? 'Failed to open file',
      );
    }
    _rootScopes = (result['rootScopes'] as List).cast<Scope>();
    _allVariables = _flattenVariables(_rootScopes);
    _endTime = result['endTime'] as int;
    _timescale = result['timescale'] as Timescale?;
    _date = result['date'] as String?;
    _version = result['version'] as String?;
    _fileFormatCache = result['fileFormat'] as String? ?? 'Unknown';
    _loadedSignals.clear();
  }

  @override
  void close() => unawaited(closeAndRelease());

  /// [close], returning a future that completes once the worker has
  /// released the native file handle (or was killed after
  /// [WellenIsolateOrchestrator.defaultShutdownTimeout] without answering).
  ///
  /// The provider is detached from its worker synchronously: cached state is
  /// cleared at once, every unfinished load completes with a
  /// [SignalLoadCancelledException], and a following [openFile] spawns a
  /// fresh worker, so callers that do not await this (the
  /// [WaveformDataSource.close] path, a closing tab) behave the same.
  ///
  /// An idle worker is asked to run `wellen_close` first and killed once it
  /// has. A worker busy with a request (a signal load inside one native
  /// call) cannot read the close message until that call returns, so it is
  /// killed at once instead: the kill lands as the call returns, and the
  /// worker's [ffi.NativeFinalizer] closes the handle as the isolate shuts
  /// down, freeing the waveform's memory.
  Future<void> closeAndRelease() {
    final orch = _orchestrator;
    _orchestrator = null;
    _resetCachedState();
    if (orch == null) return Future<void>.value();
    if (orch.hasInFlightRequests) {
      orch.dispose();
      return Future<void>.value();
    }
    return orch.disposeAfter(const {'op': 'close'});
  }

  // ── Hierarchy ───────────────────────────────────────────────────────────────

  @override
  List<Scope> get rootScopes => _rootScopes;

  @override
  List<Variable> findVariables(SignalFilter filter) {
    if (filter.matchesAll) return List.unmodifiable(_allVariables);
    return _allVariables.where(filter.matches).toList();
  }

  // ── Signal loading ─────────────────────────────────────────────────────────

  /// Loads [signalRef]. Calls that arrive while a load is queued or running
  /// join one batch: the worker loads the batch with a single native call
  /// (one pass over an FST file), then hands each signal's change list back
  /// in turn. A session's rows, Stage bindings and canvas lanes all ask at
  /// once, so they load together without the callers knowing about batches.
  @override
  Future<void> loadSignal(String signalRef) {
    final ref = int.tryParse(signalRef);
    // Refs are native u32s: anything outside that range would be truncated
    // on the way in and load a different signal under this ref's name.
    if (ref == null || ref < 0 || ref > _maxSignalRef) {
      return Future.error(ArgumentError('Invalid signalRef: "$signalRef"'));
    }
    if (_loadedSignals.containsKey(ref)) return Future<void>.value();

    // No file open yet — fail fast rather than spinning the worker up for a
    // request the worker will reject anyway.
    final orch = _orchestrator;
    if (orch == null || !orch.isRunning) {
      return Future.error(
        StateError(
          'WellenProvider.loadSignal called before openFile (no file is open)',
        ),
      );
    }
    final pending = _queuedLoads[ref] ?? _runningLoads[ref];
    if (pending != null) return pending.future;
    final completer = Completer<void>();
    if (_cancelledRunning.remove(ref)) {
      // Cancelled earlier in the batch that is running now and asked for
      // again before the batch reached it: the batch fetches it after all.
      _runningLoads[ref] = completer;
      return completer.future;
    }
    _queuedLoads[ref] = completer;
    _scheduleBatch();
    return completer.future;
  }

  /// Loads every ref in [signalRefs] together (see [loadSignal]). Every ref
  /// is attempted; the future completes with the first failure once all have
  /// settled, or normally.
  @override
  Future<void> loadSignals(Iterable<String> signalRefs) async {
    final loads = [
      for (final r in signalRefs)
        loadSignal(r).then<(Object, StackTrace)?>(
          (_) => null,
          onError: (Object e, StackTrace st) => (e, st),
        ),
    ];
    for (final failure in await Future.wait(loads)) {
      if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    }
  }

  /// Stops every load not yet finished: queued refs never reach the worker,
  /// and a running batch stops before its next native call (the signals it
  /// already handed back stay loaded). Each stopped load's future completes
  /// with a [SignalLoadCancelledException].
  void cancelPendingLoads() {
    _loadGeneration++;
    final stopped = [..._queuedLoads.values, ..._runningLoads.values];
    _queuedLoads.clear();
    _runningLoads.clear();
    _cancelledRunning.clear();
    for (final c in stopped) {
      if (!c.isCompleted) c.completeError(const SignalLoadCancelledException());
    }
  }

  /// Stops the unfinished loads of [signalRefs] and no others (a Stage
  /// widget's Cancel). A queued ref never reaches the worker. A ref in the
  /// running batch is already inside the batch's one native load call,
  /// which cannot be interrupted; the batch skips its fetch and unloads the
  /// native copy instead, so nothing of it stays in memory. Each stopped
  /// load completes with a [SignalLoadCancelledException].
  @override
  void cancelSignalLoads(Iterable<String> signalRefs) {
    final stopped = <Completer<void>>[];
    for (final signalRef in signalRefs) {
      final ref = int.tryParse(signalRef);
      if (ref == null) continue;
      final queued = _queuedLoads.remove(ref);
      if (queued != null) stopped.add(queued);
      final running = _runningLoads.remove(ref);
      if (running != null) {
        stopped.add(running);
        _cancelledRunning.add(ref);
      }
    }
    for (final c in stopped) {
      if (!c.isCompleted) c.completeError(const SignalLoadCancelledException());
    }
  }

  static const _maxSignalRef = 0xFFFFFFFF;

  /// Refs waiting for the next batch, and the refs of the batch running now.
  final _queuedLoads = <int, Completer<void>>{};
  final _runningLoads = <int, Completer<void>>{};

  /// Refs of the running batch whose loads [cancelSignalLoads] stopped: the
  /// batch unloads them instead of fetching them.
  final _cancelledRunning = <int>{};
  bool _batchScheduled = false;
  bool _batchRunning = false;

  /// Bumped by [cancelPendingLoads] (and so by open and close): a batch that
  /// sees a different value stops before its next native call.
  int _loadGeneration = 0;

  void _scheduleBatch() {
    if (_batchScheduled || _batchRunning) return;
    _batchScheduled = true;
    // An event, not a microtask: callers that each start their load from
    // their own zero-delay task (Stage bindings do) are already queued ahead
    // of this one, so they join the same batch.
    Timer.run(() => unawaited(_runBatches()));
  }

  Future<void> _runBatches() async {
    _batchScheduled = false;
    _batchRunning = true;
    try {
      while (_queuedLoads.isNotEmpty) {
        await _runOneBatch();
      }
    } finally {
      _batchRunning = false;
    }
  }

  Future<void> _runOneBatch() async {
    final generation = _loadGeneration;
    final batch = Map.of(_queuedLoads);
    _queuedLoads.clear();
    _runningLoads.addAll(batch);
    bool stillCurrent() => generation == _loadGeneration;
    void fail(int ref, Object error) {
      final c = _runningLoads.remove(ref);
      if (c != null && !c.isCompleted) c.completeError(error);
    }

    final refs = batch.keys.toList();
    final orch = _orchestrator;
    try {
      if (orch == null || !orch.isRunning) {
        throw StateError('WellenProvider: the file was closed during a load');
      }
      final loaded = await orch.send({'op': 'loadSignals', 'refs': refs});
      if (!stillCurrent()) return;
      if (!(loaded['ok'] as bool)) {
        throw Exception(loaded['error'] as String? ?? 'Failed to load signals');
      }
      final errors = (loaded['errors'] as Map).cast<int, String>();
      for (final ref in refs) {
        if (!stillCurrent()) return;
        if (_cancelledRunning.remove(ref)) {
          // Stopped while the native call ran: drop wellen's copy rather
          // than hand it back.
          if (!errors.containsKey(ref)) {
            await orch.send({'op': 'unloadSignal', 'ref': ref});
          }
          continue;
        }
        final error = errors[ref];
        if (error != null) {
          fail(ref, Exception(error));
          continue;
        }
        final fetched = await orch.send({'op': 'fetchSignal', 'ref': ref});
        // Adopt the worker's buffers first: a reply that a cancelled batch
        // drops is then freed by the typed lists' finalizers.
        final store = fetched['ok'] == true
            ? _compactFromNative(fetched)
            : null;
        if (!stillCurrent()) return;
        if (store == null) {
          fail(
            ref,
            Exception(
              fetched['error'] as String? ?? 'Failed to load signal $ref',
            ),
          );
          continue;
        }
        _loadedSignals[ref] = store;
        _runningLoads.remove(ref)?.complete();
      }
    } on Object catch (e) {
      if (!stillCurrent()) return;
      for (final ref in refs) {
        fail(ref, e);
      }
    } finally {
      if (stillCurrent()) _cancelledRunning.removeAll(refs);
    }
  }

  /// Native signal loads that reached wellen on the worker's handle (for an
  /// FST, one pass over the file each). For tests and diagnostics.
  @visibleForTesting
  Future<int> debugNativeLoadCallCount() async {
    final orch = _orchestrator;
    if (orch == null || !orch.isRunning) return 0;
    final result = await orch.send({'op': 'loadCallCount'});
    return result['count'] as int? ?? 0;
  }

  @override
  bool isSignalLoaded(String signalRef) {
    final ref = int.tryParse(signalRef);
    if (ref == null) return false;
    return _loadedSignals.containsKey(ref);
  }

  @override
  Future<void> unloadSignal(String signalRef) async {
    final ref = int.tryParse(signalRef);
    if (ref == null) return;
    if (!_loadedSignals.containsKey(ref)) return;
    // Remove from the Dart-side cache first so value queries stop returning
    // data immediately, even if the isolate round-trip takes a moment.
    _loadedSignals.remove(ref);
    final orch = _orchestrator;
    if (orch == null || !orch.isRunning) return;
    // Release the decompressed signal data on the native side.
    await orch.send({'op': 'unloadSignal', 'ref': ref});
  }

  // ── Value queries (synchronous — operate on cached data) ───────────────────

  @override
  String? valueAt(String signalRef, int time) {
    final changes = _changesFor(signalRef);
    if (changes == null || changes.isEmpty) return null;
    final idx = changes.upperBoundLE(time);
    return idx >= 0 ? changes.valueAt(idx) : null;
  }

  @override
  List<SignalChange> changesInRange(String signalRef, int start, int end) {
    final changes = _changesFor(signalRef);
    if (changes == null || changes.isEmpty) return const [];
    final startIdx = changes.lowerBoundGE(start);
    // lowerBoundGE(end) gives the first index whose time >= end; we want
    // changes strictly before end, so this same value is the exclusive
    // upper bound.
    final endIdx = changes.lowerBoundGE(end);
    return changes.sliceToList(startIdx, endIdx);
  }

  @override
  SignalChange? nextTransition(String signalRef, int afterTime) {
    final changes = _changesFor(signalRef);
    if (changes == null || changes.isEmpty) return null;
    final idx = changes.lowerBoundGT(afterTime);
    if (idx >= changes.length) return null;
    return SignalChange(
      time: changes.timeAt(idx),
      value: changes.valueAt(idx),
    );
  }

  @override
  SignalChange? prevTransition(String signalRef, int beforeTime) {
    final changes = _changesFor(signalRef);
    if (changes == null || changes.isEmpty) return null;
    // upperBoundLE returns the last change with time <= time; we need < .
    // Convert by subtracting 1 from beforeTime.
    final idx = changes.upperBoundLE(beforeTime - 1);
    if (idx < 0) return null;
    return SignalChange(
      time: changes.timeAt(idx),
      value: changes.valueAt(idx),
    );
  }

  // ── Metadata ────────────────────────────────────────────────────────────────

  @override
  int get startTime => 0;

  @override
  int get endTime => _endTime;

  @override
  Timescale? get timescale => _timescale;

  @override
  String? get date => _date;

  @override
  String? get version => _version;

  // ── Diagnostics (FFI-backend–specific) ────────────────────────────────────

  /// File format of the loaded waveform: "VCD", "FST", "GHW", or "Unknown".
  ///
  /// Synchronous — cached during [openFile]. Not part of [WaveformDataSource];
  /// callers check `source is WellenProvider` before accessing this.
  String get fileFormat => _fileFormatCache;

  /// Total value changes across all CURRENTLY LOADED signals.
  ///
  /// Computed lazily by summing the cached per-signal change-list lengths.
  /// Returns 0 when no file is open or no signals have been loaded yet —
  /// File Info handles the 0 case by displaying "not available" so the
  /// counter naturally fills in as the user populates the viewer.
  ///
  /// Earlier builds reported the file-wide count, computed by
  /// load+count+unloading every signal at open time. For a 1500-signal /
  /// 15M-transition file that cost ~400 ms of the open path on a fast Mac;
  /// the trade-off favors instant open + an evolving counter over a "true
  /// total" that costs the user 4× open latency.
  int get totalTransitions {
    if (_loadedSignals.isEmpty) return 0;
    var sum = 0;
    for (final changes in _loadedSignals.values) {
      sum += changes.length;
    }
    return sum;
  }

  /// Number of value changes for [signalRef].
  ///
  /// Uses the locally cached change list — no isolate round-trip. Returns 0
  /// if the signal has not been loaded yet.
  int signalTransitionCount(String signalRef) {
    final ref = int.tryParse(signalRef);
    if (ref == null) return 0;
    return _loadedSignals[ref]?.length ?? 0;
  }

  /// Approximate memory usage of the native wellen handle, in bytes.
  ///
  /// Delegates to the background isolate. Returns an estimate — see the C
  /// header for the formula. Returns 0 if no file is open.
  Future<int> memoryUsageBytes() async {
    final orch = _orchestrator;
    if (orch == null || !orch.isRunning) return 0;
    final result = await orch.send({'op': 'memoryUsage'});
    return result['bytes'] as int? ?? 0;
  }

  // ── Testing helpers ─────────────────────────────────────────────────────────

  /// Injects signal changes directly into the cache without FFI.
  ///
  /// Only for unit testing the synchronous query logic.
  @visibleForTesting
  void injectLoadedSignal(String signalRef, List<SignalChange> changes) {
    final ref = int.tryParse(signalRef);
    if (ref == null) return;
    _loadedSignals[ref] = buildCompactFromList(changes);
  }

  /// Injects a hierarchy directly without FFI.
  ///
  /// Only for unit testing [findVariables].
  @visibleForTesting
  void injectHierarchy(List<Scope> scopes) {
    _rootScopes = scopes;
    _allVariables = _flattenVariables(scopes);
  }

  /// The packed store behind [valueAt] and [changesInRange], so a
  /// column-bounded query can read it in place ([CompactChangesSource]).
  @override
  CompactChanges? compactChangesFor(String signalRef) => _changesFor(signalRef);

  // ── Private helpers ─────────────────────────────────────────────────────────

  CompactChanges? _changesFor(String signalRef) {
    final ref = int.tryParse(signalRef);
    if (ref == null) return null;
    return _loadedSignals[ref];
  }

  Future<WellenIsolateOrchestrator> _ensureOrchestrator() async {
    final existing = _orchestrator;
    if (existing != null && existing.isRunning) return existing;
    final orch = existing ?? WellenIsolateOrchestrator(spawner: _spawner);
    _orchestrator = orch;
    try {
      await orch.start();
    } on WellenIsolateInitException catch (e) {
      // Surface the same exception type WellenProvider has always thrown.
      throw Exception(e.message);
    }
    return orch;
  }

  void _resetCachedState() {
    cancelPendingLoads();
    _rootScopes = const [];
    _allVariables = const [];
    _loadedSignals.clear();
    _endTime = 0;
    _timescale = null;
    _date = null;
    _version = null;
    _fileFormatCache = 'Unknown';
  }
}

// ── Hierarchy flattening (main isolate) ───────────────────────────────────────

List<Variable> _flattenVariables(List<Scope> scopes) {
  final result = <Variable>[];
  void visit(Scope scope) {
    result.addAll(scope.variables);
    scope.childScopes.forEach(visit);
  }

  scopes.forEach(visit);
  return result;
}

// ── Worker isolate ─────────────────────────────────────────────────────────────
//
// Everything below runs exclusively in the background isolate. No Flutter
// imports are used here. The entry point must be a top-level function so
// Isolate.spawn can reference it.

/// The worker's open waveform, as the object its [ffi.NativeFinalizer] is
/// attached to.
final class _OpenHandle implements ffi.Finalizable {
  _OpenHandle(this.pointer);
  final ffi.Pointer<WellenHandle> pointer;
}

/// Calls `wellen_close` on the worker's open handle if the worker isolate
/// dies without closing it. A worker killed while it is inside a native call
/// (a tab closed during a long signal load) stops when the call returns and
/// never runs its `close` op; the VM runs the isolate's native finalizers as
/// it shuts down, so the waveform's memory is freed then instead of being
/// held until the app exits. Top-level, so it stays reachable for the
/// isolate's whole life.
ffi.NativeFinalizer? _workerHandleFinalizer;
_OpenHandle? _workerOpenHandle;

/// Background isolate entry point.
void _wellenWorkerEntry(SendPort mainPort) {
  final WellenFfi wffi;
  final ffi.NativeFinalizer finalizer;
  try {
    final lib = _openNativeLibrary();
    wffi = WellenFfi(lib);
    finalizer = ffi.NativeFinalizer(
      lib.lookup<ffi.NativeFinalizerFunction>('wellen_close'),
    );
  } on Object {
    // Cannot load library (ArgumentError from DynamicLibrary.open or similar).
    // Send null to signal failure; _ensureIsolate will completeError.
    mainPort.send(null);
    return;
  }
  _workerHandleFinalizer = finalizer;

  final receivePort = ReceivePort();
  mainPort.send(receivePort.sendPort);

  ffi.Pointer<WellenHandle>? handle;
  var currentEndTime = 0;

  void adoptHandle(ffi.Pointer<WellenHandle> opened) {
    handle = opened;
    final owner = _OpenHandle(opened);
    _workerHandleFinalizer?.attach(owner, opened.cast(), detach: owner);
    _workerOpenHandle = owner;
  }

  void closeHandle() {
    final h = handle;
    handle = null;
    final owner = _workerOpenHandle;
    _workerOpenHandle = null;
    if (owner != null) _workerHandleFinalizer?.detach(owner);
    if (h != null && h.address != 0) wffi.wellen_close(h);
  }

  receivePort.listen((dynamic raw) {
    final msg = raw as Map<String, dynamic>;
    final id = msg['id'] as int;
    final op = msg['op'] as String;

    try {
      switch (op) {
        case 'open':
        case 'openStream':
          closeHandle();

          final path = (msg['path'] as String).toNativeUtf8();
          final newHandle = op == 'open'
              ? wffi.wellen_open(path.cast<ffi.Char>())
              : wffi.wellen_open_stream(path.cast<ffi.Char>());
          malloc.free(path);

          if (newHandle.address == 0) {
            // Surface wellen's actual reason (e.g. a malformed-VCD message)
            // rather than a generic failure. The pointer is owned by the
            // native thread-local and valid until the next open — copy it,
            // do not free it. Empty means no detail was captured.
            final reason = wffi
                .wellen_last_open_error()
                .cast<Utf8>()
                .toDartString();
            mainPort.send({
              'id': id,
              'ok': false,
              'error': reason.isNotEmpty ? reason : 'Failed to open file',
            });
            break;
          }

          adoptHandle(newHandle);
          currentEndTime = wffi.wellen_time_end(handle!);

          final formatInt = wffi.wellen_file_format(handle!);
          final fileFormat = _formatIntToString(formatInt);
          // wellen splits a VCD or FST array element's name at its index
          // (`top.\mem.[0]`); give it back the name the dump uses.
          final built = _buildRootScopes(wffi, handle!);
          final rootScopes = appliesToFormat(fileFormat)
              ? nameArrayElements(built)
              : built;
          final timescale = _readTimescale(wffi, handle!);
          final date = _readCString(wffi.wellen_date(handle!));
          final version = _readCString(wffi.wellen_version(handle!));

          mainPort.send({
            'id': id,
            'ok': true,
            'rootScopes': rootScopes,
            'endTime': currentEndTime,
            'timescale': timescale,
            'date': date,
            'version': version,
            'fileFormat': fileFormat,
          });

        case 'loadSignals':
          // One native call for the whole batch: one pass over an FST.
          final h = handle;
          if (h == null || h.address == 0) {
            mainPort.send({'id': id, 'ok': false, 'error': 'No file open'});
            break;
          }
          final refs = (msg['refs'] as List).cast<int>();
          mainPort.send({
            'id': id,
            'ok': true,
            'errors': _loadSignals(wffi, h, refs),
          });

        case 'fetchSignal':
          final h = handle;
          if (h == null || h.address == 0) {
            mainPort.send({'id': id, 'ok': false, 'error': 'No file open'});
            break;
          }
          final ref = msg['ref'] as int;
          final payload = _fetchCompactChanges(wffi, h, ref, currentEndTime);
          // The main isolate answers every query from its own copy, so the
          // native one is dead weight from here on (70 MB for a session
          // with a few dense clocks). Asking for the signal again loads it
          // again.
          wffi.wellen_unload_signal(h, ref);
          mainPort.send({'id': id, 'ok': true, ...payload});

        case 'streamRead':
          final h = handle;
          if (h == null || h.address == 0) {
            mainPort.send({'id': id, 'ok': false, 'error': 'No file open'});
            break;
          }
          final refs = (msg['refs'] as List).cast<int>();
          final rc = using((arena) {
            final buf = arena<ffi.Uint32>(refs.isEmpty ? 1 : refs.length);
            for (var i = 0; i < refs.length; i++) {
              buf[i] = refs[i];
            }
            return wffi.wellen_stream_read(
              h,
              buf,
              refs.length,
              msg['start'] as int,
              msg['end'] as int,
              msg['cap'] as int,
            );
          });
          if (rc != 0) {
            mainPort.send({
              'id': id,
              'ok': false,
              'error': _readCString(wffi.wellen_last_error(h)) ?? 'read failed',
            });
            break;
          }
          final results = [
            for (var i = 0; i < refs.length; i++) _streamResult(wffi, h, i),
          ];
          wffi.wellen_stream_results_clear(h);
          mainPort.send({'id': id, 'ok': true, 'results': results});

        case 'loadCallCount':
          final h = handle;
          mainPort.send({
            'id': id,
            'count': h == null || h.address == 0
                ? 0
                : wffi.wellen_load_call_count(h),
          });

        case 'unloadSignal':
          final h = handle;
          if (h != null && h.address != 0) {
            wffi.wellen_unload_signal(h, msg['ref'] as int);
          }
          mainPort.send({'id': id, 'ok': true});

        case 'totalTransitions':
          final h = handle;
          if (h == null || h.address == 0) {
            mainPort.send({'id': id, 'count': 0});
            break;
          }
          mainPort.send({
            'id': id,
            'count': wffi.wellen_total_transition_count(h),
          });

        case 'memoryUsage':
          final h = handle;
          if (h == null || h.address == 0) {
            mainPort.send({'id': id, 'bytes': 0});
            break;
          }
          mainPort.send({
            'id': id,
            'bytes': wffi.wellen_memory_usage_bytes(h),
          });

        case 'close':
          closeHandle();
          mainPort.send({'id': id, 'ok': true});
          receivePort.close();

        default:
          mainPort.send({'id': id, 'ok': false, 'error': 'Unknown op: $op'});
      }
    } on Object catch (e) {
      mainPort.send({'id': id, 'ok': false, 'error': e.toString()});
    }
  });
}

// ── Native library loading ─────────────────────────────────────────────────────

/// Resolves and opens the wellen native library: the bundled library by bare
/// name in a built app, `native/wellen_ffi/target/{release,debug}/` under
/// `flutter test`, and the process image on iOS. The probe order lives in
/// `openWellenFfiLibrary` (`lib/native/wellen_ffi_library_io.dart`), shared
/// with the LXT/LXT2 converter, whose C ABI ships in the same library.
ffi.DynamicLibrary _openNativeLibrary() => openWellenFfiLibrary();

// ── Signal data fetching (worker) ─────────────────────────────────────────────

/// Loads [refs] with one native call and returns the refs that failed, with
/// wellen's reason. An invalid ref fails the whole native call with nothing
/// loaded, so on failure the refs are loaded one at a time to find the bad
/// one and still load the rest.
Map<int, String> _loadSignals(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
  List<int> refs,
) {
  final rc = using((arena) {
    final buf = arena<ffi.Uint32>(refs.isEmpty ? 1 : refs.length);
    for (var i = 0; i < refs.length; i++) {
      buf[i] = refs[i];
    }
    return wffi.wellen_load_signals(handle, buf, refs.length);
  });
  if (rc == 0) return const {};
  final errors = <int, String>{};
  for (final ref in refs) {
    if (wffi.wellen_load_signal(handle, ref) != 0) {
      errors[ref] =
          _readCString(wffi.wellen_last_error(handle)) ?? 'load failed';
    }
  }
  return errors;
}

/// Reads a loaded signal's change list in the compact layout [CompactChanges]
/// keeps, ready to send to the main isolate.
///
/// The native side sizes the list first
/// ([WellenFfi.wellen_signal_changes_shape]) and then writes it straight into
/// buffers of exactly that size ([WellenFfi.wellen_signal_changes_compact]):
/// times, the value text back to back and, only when the widths differ, an
/// `n + 1` offsets array whose last entry is the byte total. A signal whose
/// values all have one width (every bit vector) gets no offsets
/// ([CompactChanges.fixedWidth]). One walk to size and one to write, however
/// dense the signal.
///
/// The buffers are `malloc`ed and never copied: the reply carries their
/// addresses, and [_compactFromNative] on the main isolate (the same process)
/// adopts them as typed lists that free themselves when collected. A copy
/// into the message, even a [TransferableTypedData], would double a dense
/// clock's footprint while it is in flight. The `x` index is built here so
/// that scan stays off the UI isolate ([CompactChanges.xChangeIndex]).
///
/// Throws a [StateError] when the signal is not loaded on [handle], with the
/// buffers freed.
Map<String, Object> _fetchCompactChanges(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
  int signalRef,
  int endTime,
) {
  // Use endTime + 1 so we include any change at exactly endTime.
  final queryEnd = endTime == 0 ? 1 : endTime + 1;
  final (count, bytes, width) = using((arena) {
    final countOut = arena<ffi.Uint64>();
    final bytesOut = arena<ffi.Uint64>();
    final widthOut = arena<ffi.Int64>();
    final sized = wffi.wellen_signal_changes_shape(
      handle,
      signalRef,
      queryEnd,
      countOut,
      bytesOut,
      widthOut,
    );
    if (sized != 0) throw StateError('Signal $signalRef is not loaded');
    return (countOut.value, bytesOut.value, widthOut.value);
  });
  final times = malloc<ffi.Uint64>(count == 0 ? 1 : count);
  final offsets = width < 0 ? malloc<ffi.Uint32>(count + 1) : ffi.nullptr;
  final values = malloc<ffi.Uint8>(bytes == 0 ? 1 : bytes);
  try {
    final written = wffi.wellen_signal_changes_compact(
      handle,
      signalRef,
      queryEnd,
      times,
      offsets,
      values,
      count,
      bytes,
    );
    if (written != count) {
      throw StateError(
        'Reading signal $signalRef failed ($written of $count changes)',
      );
    }
    final xIndex = width < 0
        ? buildXChangeIndex(
            offsets.cast<ffi.Uint32>().asTypedList(count + 1),
            values.asTypedList(bytes),
          )
        : buildFixedWidthXChangeIndex(width, values.asTypedList(bytes));
    return {
      'count': count,
      'bytes': bytes,
      'times': times.address,
      'valueWidth': width,
      // 0 (the null pointer) for a fixed-width signal.
      'valueOffsets': offsets.address,
      'valueBuf': values.address,
      'xChangeIndex': xIndex,
    };
  } on Object {
    malloc
      ..free(times)
      ..free(values);
    if (width < 0) malloc.free(offsets);
    rethrow;
  }
}

/// The main-isolate side of [_fetchCompactChanges]: adopts the worker's
/// buffers (no copy) as typed lists that `free` them once collected. Called
/// as soon as the reply arrives, before anything can discard it, so a reply
/// nobody wants is still freed.
CompactChanges _compactFromNative(Map<String, dynamic> result) {
  final count = result['count'] as int;
  final bytes = result['bytes'] as int;
  final free = malloc.nativeFree;
  final times = ffi.Pointer<ffi.Uint64>.fromAddress(result['times'] as int);
  final values = ffi.Pointer<ffi.Uint8>.fromAddress(result['valueBuf'] as int);
  // An empty array has nothing to adopt: free its one-element placeholder.
  if (count == 0) malloc.free(times);
  if (bytes == 0) malloc.free(values);
  final timeList = count == 0
      ? Uint64List(0)
      : times.asTypedList(count, finalizer: free);
  final valueList = bytes == 0
      ? Uint8List(0)
      : values.asTypedList(bytes, finalizer: free);
  final xChangeIndex = result['xChangeIndex'] as Uint32List;
  final width = result['valueWidth'] as int;
  if (width >= 0) {
    return CompactChanges.fixedWidth(
      times: timeList,
      valueWidth: width,
      valueBuf: valueList,
      xChangeIndex: xChangeIndex,
    );
  }
  return CompactChanges(
    times: timeList,
    valueOffsets: ffi.Pointer<ffi.Uint32>.fromAddress(
      result['valueOffsets'] as int,
    ).asTypedList(count + 1, finalizer: free),
    valueBuf: valueList,
    xChangeIndex: xChangeIndex,
  );
}

String _formatIntToString(int fmt) => switch (fmt) {
  WELLEN_FORMAT_VCD => 'VCD',
  WELLEN_FORMAT_FST => 'FST',
  WELLEN_FORMAT_GHW => 'GHW',
  _ => 'Unknown',
};
