// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/pattern_search_result.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';

/// The central abstraction over a loaded waveform file.
///
/// Two concrete implementations exist:
/// - `WellenProvider` — wraps the wellen Rust library via FFI (desktop/mobile).
/// - `WellenWasmProvider` — wraps the same wellen Rust library compiled to
///   WebAssembly via wasm-bindgen (Flutter Web).
///
/// All time values are in simulation **ticks**; the physical duration of a
/// tick is given by [timescale]. Callers convert ticks ↔ real time using the
/// [Timescale] from the loaded file.
abstract class WaveformDataSource {
  // ── lifecycle ──────────────────────────────────────────────────────────────

  /// Open and parse a waveform file at [path].
  ///
  /// The hierarchy is fully available after this completes. Signal data is
  /// **not** loaded; call [loadSignal] to bring individual signals into memory.
  ///
  /// Throws if the file cannot be read or its format is unrecognised.
  Future<void> openFile(String path);

  /// Release all resources associated with the currently loaded file.
  void close();

  // ── hierarchy ──────────────────────────────────────────────────────────────

  /// The top-level scopes in the design hierarchy.
  ///
  /// Each [Scope] contains its direct [Scope.childScopes] and [Scope.variables];
  /// traverse recursively to walk the full tree.
  List<Scope> get rootScopes;

  /// Return all variables in the hierarchy that satisfy [filter].
  ///
  /// Searches across every scope. Pass [SignalFilter] with all-null fields
  /// (or `SignalFilter()`) to return every variable.
  List<Variable> findVariables(SignalFilter filter);

  // ── signal data (lazy loading) ─────────────────────────────────────────────

  /// Load the waveform data for [signalRef] into memory so that value queries
  /// can be answered.
  ///
  /// [signalRef] is [Variable.signalRef] obtained from the hierarchy.
  /// Calling this on an already-loaded signal is a no-op.
  Future<void> loadSignal(String signalRef);

  /// Returns `true` if the waveform data for [signalRef] is currently in
  /// memory (i.e. [loadSignal] has been called and not yet unloaded).
  bool isSignalLoaded(String signalRef);

  /// Unloads waveform data for [signalRef] from memory.
  ///
  /// After calling this, [isSignalLoaded] returns `false` and value queries
  /// return `null` until [loadSignal] is called again.  Calling on an already-
  /// unloaded signal is a no-op.  Implementations that cannot release memory
  /// (e.g. the pure-Dart web parser where all data lives in a shared map) may
  /// treat this as a no-op.
  Future<void> unloadSignal(String signalRef) async {}

  // ── value queries ──────────────────────────────────────────────────────────

  /// The raw value of [signalRef] at (or immediately before) simulation tick
  /// [time], returned as a bit-string (e.g. `"0"`, `"1"`, `"10xz"`, `"3.14"`).
  ///
  /// Returns `null` if the signal has no recorded value at or before [time]
  /// (i.e. [time] is before the first recorded transition), or if the signal
  /// is not loaded.
  String? valueAt(String signalRef, int time);

  /// All value changes for [signalRef] in the half-open interval
  /// `[start, end)`, ordered by ascending time.
  ///
  /// Returns an empty list if the signal is not loaded or has no changes in
  /// the range.
  List<SignalChange> changesInRange(String signalRef, int start, int end);

  /// The first value change for [signalRef] that occurs **strictly after**
  /// [afterTime].
  ///
  /// Returns `null` if there is no later transition or the signal is not
  /// loaded.
  SignalChange? nextTransition(String signalRef, int afterTime);

  /// The last value change for [signalRef] that occurs **strictly before**
  /// [beforeTime].
  ///
  /// Returns `null` if there is no earlier transition or the signal is not
  /// loaded.
  SignalChange? prevTransition(String signalRef, int beforeTime);

  // ── metadata ───────────────────────────────────────────────────────────────

  /// The earliest time in the waveform (typically 0).
  int get startTime;

  /// The latest time recorded in the waveform.
  int get endTime;

  /// The simulation timescale, or `null` if the file does not declare one.
  Timescale? get timescale;

  /// The `$date` declaration from the file header, or `null` if absent.
  String? get date;

  /// The `$version` declaration from the file header, or `null` if absent.
  String? get version;
}

/// A [WaveformDataSource] that loads several signals together for less than
/// the cost of loading them one by one (the FFI provider reads an FST file
/// once for the whole set instead of once per signal).
///
/// Callers use the [WaveformDataSourceLoadSignals.loadSignals] extension,
/// which picks this up and otherwise falls back to one [loadSignal] call at a
/// time.
abstract interface class BatchSignalSource {
  /// Loads every ref in [signalRefs], with the semantics of
  /// [WaveformDataSourceLoadSignals.loadSignals].
  Future<void> loadSignals(Iterable<String> signalRefs);
}

/// Loading a set of signals through any [WaveformDataSource].
extension WaveformDataSourceLoadSignals on WaveformDataSource {
  /// Loads every signal in [signalRefs]. A ref that fails to load does not
  /// stop the others: every ref is attempted, and the returned future then
  /// completes with the first failure, or normally when all loaded. Refs
  /// already loaded cost nothing.
  ///
  /// A [BatchSignalSource] loads the set together; any other source loads one
  /// signal at a time with [loadSignal].
  Future<void> loadSignals(Iterable<String> signalRefs) async {
    if (this case final BatchSignalSource batch) {
      await batch.loadSignals(signalRefs);
      return;
    }
    Object? firstError;
    StackTrace? firstStack;
    for (final ref in signalRefs) {
      if (isSignalLoaded(ref)) continue;
      try {
        await loadSignal(ref);
      } on Object catch (e, st) {
        firstError ??= e;
        firstStack ??= st;
      }
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }
}

/// A [WaveformDataSource] whose loads run in the background and can be
/// stopped one signal at a time (the FFI provider's worker isolate).
///
/// Callers use the [WaveformDataSourceCancelLoads.cancelSignalLoads]
/// extension, which is a no-op for a source whose loads finish at once.
abstract interface class CancellableSignalSource {
  /// Stops the loads of [signalRefs] that have not finished. Each stopped
  /// load completes with a [SignalLoadCancelledException]; a signal already
  /// loaded stays loaded.
  void cancelSignalLoads(Iterable<String> signalRefs);
}

/// Stopping signal loads through any [WaveformDataSource].
extension WaveformDataSourceCancelLoads on WaveformDataSource {
  /// Stops the unfinished loads of [signalRefs] (see
  /// [CancellableSignalSource.cancelSignalLoads]). Does nothing for a source
  /// that is not a [CancellableSignalSource].
  void cancelSignalLoads(Iterable<String> signalRefs) {
    if (this case final CancellableSignalSource cancellable) {
      cancellable.cancelSignalLoads(signalRefs);
    }
  }
}

/// A [WaveformDataSource] that may drop a loaded signal to make room for
/// another (the remote backend's analysis budget). An analysis that reads
/// signals across several loads holds them while it runs, so a later load
/// never evicts one it still reads, and releases them after.
///
/// Callers use the [WaveformDataSourceHolds] extension, a no-op for a source
/// that keeps every loaded signal.
abstract interface class HoldableSignalSource {
  /// Keeps each of [signalRefs] loaded (once loaded) until a matching
  /// [releaseSignals]. Holds count: two holds need two releases.
  void holdSignals(Iterable<String> signalRefs);

  /// Undoes one [holdSignals] of each of [signalRefs].
  void releaseSignals(Iterable<String> signalRefs);
}

/// Holding signals through any [WaveformDataSource].
extension WaveformDataSourceHolds on WaveformDataSource {
  /// See [HoldableSignalSource.holdSignals]; a no-op for any other source.
  void holdSignals(Iterable<String> signalRefs) {
    if (this case final HoldableSignalSource holdable) {
      holdable.holdSignals(signalRefs);
    }
  }

  /// See [HoldableSignalSource.releaseSignals]; a no-op for any other source.
  void releaseSignals(Iterable<String> signalRefs) {
    if (this case final HoldableSignalSource holdable) {
      holdable.releaseSignals(signalRefs);
    }
  }
}

/// A [WaveformDataSource] whose data lives elsewhere (the remote backend):
/// the synchronous queries answer only for signals loaded whole (analysis
/// residency), and these asynchronous queries reach the rest without loading
/// a signal whole.
///
/// Optional, picked up with `is` like [BatchSignalSource], so no other source
/// or test fake changes.
abstract interface class RemoteQuerySource {
  /// The first change strictly after [time] ([next]) or the last one strictly
  /// before it, or null when there is none.
  Future<SignalChange?> transitionAsync(
    String signalRef,
    int time, {
    required bool next,
  });

  /// The values of [signalRefs] at [time] (null where a signal has none), in
  /// order.
  Future<List<String?>> valuesAtAsync(List<String> signalRefs, int time);

  /// A source holding exactly [signalRefs] over `[start, end]` with each
  /// one's value before [start]: its queries answer inside the window and
  /// return their not-loaded answers outside it. Throws
  /// [RemoteSignalTooLargeException] when a signal has more changes there
  /// than the analysis cap, and [RemoteAnalysisBudgetException] when the
  /// window as a whole is over the analysis budget (it lives outside the
  /// analysis set, so it answers to the same total).
  Future<WaveformDataSource> exactWindow(
    List<String> signalRefs,
    int start,
    int end,
  );
}

/// A [WaveformDataSource] whose data lives elsewhere and which can run a
/// pattern search where the data is (the remote backend's `search`), so no
/// signal is loaded whole to search it.
///
/// Optional, picked up with `is` like [RemoteQuerySource]; a caller falls
/// back to loading the signals and searching them locally when
/// [servesSearch] is false.
abstract interface class RemoteSearchSource {
  /// Whether the backend answers [searchAsync] (an older server does not).
  bool get servesSearch;

  /// Every region of `[start, end)` where [expression] holds, as
  /// `PatternSearchService.search` finds them over the same signals: the same
  /// matches, times and values. Throws [RemoteSearchLimitException] when
  /// there are more than the source returns, and the backend's failures
  /// otherwise; never a partial result.
  Future<PatternSearchResult> searchAsync(
    PatternExpression expression,
    int start,
    int end,
  );
}

/// A remote pattern search found more matches than one search returns: the
/// search says so instead of showing the first ones as if they were all.
class RemoteSearchLimitException implements Exception {
  const RemoteSearchLimitException({required this.limit});

  /// The most matches one search returns.
  final int limit;

  @override
  String toString() =>
      'The search found more than $limit matches; narrow the expression or '
      'the time range';
}

/// Next / previous transition navigation through any [WaveformDataSource].
extension WaveformDataSourceNavigation on WaveformDataSource {
  /// The change of [signalRef] strictly after ([forward]) or strictly before
  /// [time]: null when there is none.
  ///
  /// A loaded signal, or any local source, answers at once (a plain value, so
  /// the caller acts in the same frame). A remote lane that is drawn from
  /// tiles and not loaded whole ([RemoteQuerySource]) answers asynchronously,
  /// from the tiles when they know it, else from the server; the answer is
  /// then dropped (null) when [isStale] says the view it was asked for is
  /// gone (the tab or its file changed while the question was out).
  FutureOr<SignalChange?> transitionForNavigation(
    String signalRef,
    int time, {
    required bool forward,
    required bool Function() isStale,
  }) {
    if (isSignalLoaded(signalRef)) {
      return forward
          ? nextTransition(signalRef, time)
          : prevTransition(signalRef, time);
    }
    if (this case final RemoteQuerySource remote) {
      return remote
          .transitionAsync(signalRef, time, next: forward)
          .then((change) => isStale() ? null : change);
    }
    return forward
        ? nextTransition(signalRef, time)
        : prevTransition(signalRef, time);
  }
}

/// A remote signal has more changes than an analysis may load whole, or
/// more data than one reply of the remote backend carries ([overFrame]):
/// the analysis says so instead of running on part of the signal.
class RemoteSignalTooLargeException implements Exception {
  const RemoteSignalTooLargeException({
    required this.signalRef,
    required this.changes,
    required this.cap,
    this.overFrame = false,
  });

  final String signalRef;

  /// The changes the server counted (at most this many, for a signal
  /// concatenated from bits).
  final int changes;

  /// The most an analysis loads.
  final int cap;

  /// The changes are within [cap], but their data is larger than one frame
  /// of the remote backend's protocol (16 MiB): the reason is bytes, not
  /// the change count.
  final bool overFrame;

  @override
  String toString() => overFrame
      ? 'Signal $signalRef has $changes changes, more data than one reply '
            'of the remote backend carries'
      : 'Signal $signalRef has $changes changes, over the $cap an analysis '
            'loads';
}

/// Remote signals that do not fit the client's analysis budget together (or
/// one alone): the load fails instead of completing with a signal evicted,
/// so an analysis never runs on a signal that is not loaded.
class RemoteAnalysisBudgetException implements Exception {
  const RemoteAnalysisBudgetException({
    required this.signalRefs,
    required this.bytes,
    required this.budgetBytes,
  });

  /// The signals the load asked for together.
  final List<String> signalRefs;

  /// The bytes they need at once.
  final int bytes;

  /// The analysis budget.
  final int budgetBytes;

  @override
  String toString() =>
      'Signals ${signalRefs.join(', ')} need $bytes bytes, over the '
      '$budgetBytes an analysis holds';
}

/// Completes a signal load that was stopped before it finished: the source
/// opened another file or closed, or its pending loads were cancelled. The
/// signal is not loaded; asking again loads it.
class SignalLoadCancelledException implements Exception {
  const SignalLoadCancelledException();

  @override
  String toString() => 'Signal load cancelled';
}

/// Thrown by a [WaveformDataSource] when it fails to open a file.
///
/// [reason] is the underlying parser's own message — e.g. for a malformed
/// VCD, "expected an id for a value change". It is **not localized** (it
/// comes from the wellen engine in English); the viewer surfaces it
/// verbatim beneath a localized "couldn't load" title so the user can see
/// *why* the file was rejected. [toString] returns the bare reason (no
/// `Exception:` prefix) so an error UI that renders `error.toString()`
/// shows it cleanly.
class WaveformOpenException implements Exception {
  const WaveformOpenException(this.reason);

  /// The parser's human-readable reason for the open failure.
  final String reason;

  @override
  String toString() => reason;
}
