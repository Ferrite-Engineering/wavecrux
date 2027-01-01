// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// The waveform queries the in-app assistant's tools, the `wavecrux` command
/// line and its MCP server answer, written once.
///
/// Flutter-free on purpose: the headless binary (`bin/wavecrux.dart`) is
/// compiled for the plain Dart VM, and `test/static/headless_cli_closure_test.dart`
/// fails when anything reachable from here imports Flutter. The in-app tools
/// (`lib/services/ai/tools/viewer_navigation_tools.dart`) read the loaded
/// source from their providers and call these functions; the command line
/// opens the file through `WellenProvider` and calls the same ones, so the
/// app, the command line and the server cannot give different answers.
library;

import 'package:meta/meta.dart';
import 'package:wavecrux/domain/enums/search_mode.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/signal_query/signal_search_service.dart';

/// Every variable of a hierarchy, by full path and by signal reference.
///
/// A signal argument may name either. The path wins: FST aliasing can map
/// one signal reference onto many rows. A path is not always one row,
/// though: wellen takes the index off a bit declared on its own, so a
/// gate-level dump's `q [3]` and `q [1]` are both `top.q`. Such a path is in
/// [ambiguous], not [byPath], and names no variable: reading one of its
/// holders for it would state another wire's value as its own. Repeats of
/// one wire under one path (a scope opened twice) are one holder
/// ([distinctHolders]).
///
/// Each holder of such a path is named instead by its path and declared
/// index, `top.q[3]` and `top.q[1]` ([nameOf]), in [byPath] beside every
/// path one variable holds, so the command line, its links and the app read
/// that bit by that name. A holder has no such name when it declares no
/// range, when another holder of the path declares the same one, or when a
/// variable's own path is already that text; it is then read by its signal
/// reference only.
@immutable
class WaveSignalIndex {
  /// Indexes every variable under [rootScopes], in hierarchy order.
  factory WaveSignalIndex(List<Scope> rootScopes) {
    final all = <Variable>[];
    void collect(List<Scope> scopes) {
      for (final scope in scopes) {
        all.addAll(scope.variables);
        collect(scope.childScopes);
      }
    }

    collect(rootScopes);
    return WaveSignalIndex.fromVariables(all);
  }

  /// Indexes [variables], in the order given: what a source's
  /// `findVariables` returns, for a caller that resolves against that list.
  factory WaveSignalIndex.fromVariables(Iterable<Variable> variables) {
    final holders = <String, List<Variable>>{};
    final byRef = <String, Variable>{};
    for (final variable in variables) {
      holders.putIfAbsent(variable.fullPath, () => <Variable>[]).add(variable);
      byRef[variable.signalRef] = variable;
    }
    final byPath = <String, Variable>{};
    final ambiguous = <String, List<Variable>>{};
    final qualified = <String, List<Variable>>{};
    for (final MapEntry(key: path, value: all) in holders.entries) {
      final list = distinctHolders(all);
      if (list.length == 1) {
        byPath[path] = list.single;
        continue;
      }
      ambiguous[path] = List<Variable>.unmodifiable(list);
      for (final v in list) {
        final range = v.indexRange;
        if (range == null) continue;
        qualified.putIfAbsent('$path${range.label}', () => <Variable>[]).add(v);
      }
    }
    for (final MapEntry(key: name, value: list) in qualified.entries) {
      // A variable whose own path is this text keeps it.
      if (holders.containsKey(name)) continue;
      if (list.length == 1) {
        byPath[name] = list.single;
      } else {
        ambiguous[name] = List<Variable>.unmodifiable(list);
      }
    }
    return WaveSignalIndex._(byPath, byRef, ambiguous);
  }

  const WaveSignalIndex._(this.byPath, this.byRef, this.ambiguous);

  /// Variables by name: by [Variable.fullPath] for every path exactly one
  /// variable holds, and by path and declared index ([nameOf]) for each
  /// holder of a path several hold.
  final Map<String, Variable> byPath;

  /// Variables by [Variable.signalRef].
  final Map<String, Variable> byRef;

  /// The names more than one variable holds, each with its holders in
  /// hierarchy order: a path several variables hold, and a path and
  /// declared index two of them declare alike.
  final Map<String, List<Variable>> ambiguous;

  /// The variable [signal] names, as a name in [byPath] or a signal
  /// reference, or null when it names none or is a name more than one
  /// variable holds.
  Variable? resolve(String signal) => ambiguous.containsKey(signal)
      ? null
      : resolveSignal(byPath, byRef, signal);

  /// The name [v] is read by: its path and declared index (`top.q[3]`) when
  /// it is one of several holders of its path and that name is its own in
  /// [byPath], else its [Variable.fullPath].
  ///
  /// Every body, link and message that names a signal names it by this, so
  /// a bit read by its signal reference is never printed as the path its
  /// neighbours share.
  String nameOf(Variable v) {
    final range = v.indexRange;
    if (range == null || !ambiguous.containsKey(v.fullPath)) return v.fullPath;
    final name = '${v.fullPath}${range.label}';
    final held = byPath[name];
    return held != null &&
            held.signalRef == v.signalRef &&
            held.indexRange == range &&
            held.fullPath == v.fullPath
        ? name
        : v.fullPath;
  }

  /// The `signal.not_found` message for [signal], which [resolve] found no
  /// variable for, in [file] (the loaded waveform when null): that it is
  /// ambiguous when more than one variable holds it, else that there is no
  /// such [noun].
  String notFoundMessage(
    String signal,
    String? file, {
    String noun = 'signal',
  }) {
    final where = file == null ? 'the loaded waveform' : '`$file`';
    final holders = ambiguous[signal];
    if (holders == null) return 'no $noun `$signal` in $where';
    final named = holders.map(
      (v) =>
          '`${v.fullPath}${v.indexRange?.label ?? ''}` '
          '(signal reference `${v.signalRef}`)',
    );
    return 'the $noun `$signal` is ambiguous in $where: ${holders.length} '
        'signals have that name, ${named.join(', ')}';
  }

  /// The fix for [notFoundMessage]: for an ambiguous [signal], to name one
  /// of its holders by its path and declared index where it has that name,
  /// else by its signal reference; for any other, [otherwise].
  String notFoundFix(String signal, {required String otherwise}) {
    final holders = ambiguous[signal];
    if (holders == null) return otherwise;
    final first = holders.first;
    final name = nameOf(first);
    if (name != signal && byPath[name] != null) {
      return 'name one of them by its path and declared index, such as '
          '`$name`, or by its signal reference, such as `${first.signalRef}`';
    }
    return 'name one of them by its signal reference, such as '
        '`${first.signalRef}`';
  }
}

/// The [holders] of one full path with each repeat of a wire dropped, the
/// first kept, in order.
///
/// A dump that opens a scope twice and declares the same identifier code in
/// both (overlapping `$dumpvars`) gives the reader two variables for one
/// wire: same signal reference, same declared range, same width. They are
/// one holder, so the path names that wire. Holders that differ in any of
/// the three are different wires, or a declaration that cannot be trusted,
/// and stay apart.
List<Variable> distinctHolders(Iterable<Variable> holders) {
  final seen = <(String, VarIndexRange?, int?)>{};
  return <Variable>[
    for (final v in holders)
      if (seen.add((v.signalRef, v.indexRange, v.bitWidth))) v,
  ];
}

/// The variable [signal] names in either map, the path-keyed one first.
Variable? resolveSignal(
  Map<String, Variable> byPath,
  Map<String, Variable> byRef,
  String signal,
) => byPath[signal] ?? byRef[signal];

/// The answer to "which signals match [query]": every match, and the first
/// [limit] of them, in hierarchy order.
@immutable
class SignalSearchAnswer {
  /// Searches every variable under [rootScopes] by leaf name, by hierarchical
  /// path, and by the scopes it sits under. Each match is named as [index]
  /// (built from [rootScopes] when not given) names it.
  factory SignalSearchAnswer.search({
    required List<Scope> rootScopes,
    required String query,
    required SearchMode mode,
    required int limit,
    WaveSignalIndex? index,
  }) {
    final matches = SignalSearchService.search(
      variables: SignalSearchService.flattenVariables(rootScopes),
      query: query,
      mode: mode,
      matchHierarchy: true,
    );
    return SignalSearchAnswer._(
      query,
      mode,
      matches,
      List<SearchResult>.unmodifiable(matches.take(limit)),
      index ?? WaveSignalIndex(rootScopes),
    );
  }

  const SignalSearchAnswer._(
    this.query,
    this.mode,
    this.matches,
    this.returned,
    this.index,
  );

  /// The names of the hierarchy searched.
  final WaveSignalIndex index;

  /// What was asked.
  final String query;

  /// How [query] was matched.
  final SearchMode mode;

  /// Every match.
  final List<SearchResult> matches;

  /// The matches returned.
  final List<SearchResult> returned;

  /// The answer as the assistant's `searchSignal` tool and the `search`
  /// command give it.
  Map<String, Object?> toJson() => <String, Object?>{
    'query': query,
    'mode': mode.name,
    'matchCount': matches.length,
    'returned': returned.length,
    'truncated': matches.length > returned.length,
    'signals': <Map<String, Object?>>[
      for (final r in returned)
        <String, Object?>{
          'signalRef': r.variable.signalRef,
          'path': index.nameOf(r.variable),
          'bitWidth': r.variable.bitWidth,
          'varType': r.variable.varType.name,
          'direction': r.variable.direction.name,
        },
    ],
  };
}

/// The answer to "what did [variable] do between [start] and [end]": its
/// value at [start] and every recorded change in the half-open window
/// `[start, end)`, the first [returned] of them.
@immutable
class TransitionsAnswer {
  const TransitionsAnswer._({
    required this.variable,
    required this.name,
    required this.start,
    required this.end,
    required this.valueAtStart,
    required this.changes,
    required this.returned,
  });

  /// The signal.
  final Variable variable;

  /// The name the answer gives [variable] ([WaveSignalIndex.nameOf]).
  final String name;

  /// The window's first tick.
  final int start;

  /// The window's end, a tick not included.
  final int end;

  /// The value at (or last recorded before) [start]; null when nothing was
  /// recorded by then.
  final String? valueAtStart;

  /// Every change in the window, in time order.
  final List<SignalChange> changes;

  /// The changes returned.
  final List<SignalChange> returned;

  /// Whether some changes were not returned.
  bool get truncated => changes.length > returned.length;

  /// Where to start the next window to continue a truncated answer: the tick
  /// after the last change returned, or [start] when none was. Null when
  /// nothing was left out.
  int? get nextFrom {
    if (!truncated) return null;
    return returned.isEmpty ? start : returned.last.time + 1;
  }

  /// Whether the limit fell among several changes at one tick, so that
  /// continuing from [nextFrom] skips the changes at that tick not returned.
  bool get splitsLastTick =>
      truncated &&
      returned.isNotEmpty &&
      changes[returned.length].time == returned.last.time;

  /// The answer as the assistant's `getTransitionsInWindow` tool gives it.
  Map<String, Object?> toJson() => <String, Object?>{
    'signal': name,
    'signalRef': variable.signalRef,
    'bitWidth': variable.bitWidth,
    'window': <String, Object?>{'start': start, 'end': end},
    'valueAtStart': valueAtStart,
    'transitionCount': changes.length,
    'returned': returned.length,
    'truncated': truncated,
    'transitions': <Map<String, Object?>>[
      for (final c in returned)
        <String, Object?>{'time': c.time, 'value': c.value},
    ],
  };

  /// The answer for a caller that pages: [toJson] and `next_from`, as the
  /// `transitions` command and WCP's `wavecrux.getTransitionsInWindow` give
  /// each signal.
  Map<String, Object?> toPagedJson() => <String, Object?>{
    ...toJson(),
    'next_from': nextFrom,
  };
}

/// Loads [variable] from [source] and answers what it did in `[start, end)`,
/// returning at most [limit] changes. [start] must not be after [end].
/// [name] is what the answer calls it ([WaveSignalIndex.nameOf]), its
/// [Variable.fullPath] when not given.
Future<TransitionsAnswer> transitionsInWindow(
  WaveformDataSource source,
  Variable variable, {
  required int start,
  required int end,
  required int limit,
  String? name,
}) async {
  if (start > end) {
    throw ArgumentError.value(start, 'start', 'is after end $end');
  }
  await source.loadSignal(variable.signalRef);
  final changes = source.changesInRange(variable.signalRef, start, end);
  return TransitionsAnswer._(
    variable: variable,
    name: name ?? variable.fullPath,
    start: start,
    end: end,
    valueAtStart: source.valueAt(variable.signalRef, start),
    changes: changes,
    returned: List<SignalChange>.unmodifiable(changes.take(limit)),
  );
}

/// Loads [variable] from [source] and reads what it holds at each of [times]:
/// the raw value of the change at or before each tick, as
/// [WaveformDataSource.valueAt] returns it, or null when nothing was recorded
/// by then.
///
/// The one reading of "the value at a time" behind `wavecrux values` (and its
/// MCP tool) and the CXP `request_signal_values` answer, so a peer is told
/// exactly what the command line prints for the same signal and tick.
Future<List<String?>> valuesAtTimes(
  WaveformDataSource source,
  Variable variable,
  List<int> times,
) async {
  await source.loadSignal(variable.signalRef);
  return <String?>[
    for (final t in times) source.valueAt(variable.signalRef, t),
  ];
}

/// The ticks in `[from, to)` at which [clock] rises: a recorded change to `1`
/// from any other value (`0`, `x`, `z`). The first value ever recorded is not
/// an edge, having no value before it. [clock] must be loaded.
List<int> risingEdges(
  WaveformDataSource source,
  Variable clock, {
  required int from,
  required int to,
}) {
  var previous = from > 0 ? source.valueAt(clock.signalRef, from - 1) : null;
  final edges = <int>[];
  for (final change in source.changesInRange(clock.signalRef, from, to)) {
    if (change.value == '1' && previous != null && previous != '1') {
      edges.add(change.time);
    }
    previous = change.value;
  }
  return edges;
}

// ── unknowns ────────────────────────────────────────────────────────────────

/// Says whether [value], recorded for [variable], is unknown.
typedef UnknownValueTest = bool Function(Variable variable, String value);

/// The characters a recorded logic value is written in: wellen's four-state
/// `01xz` and the nine-state `hluw-` of VHDL's `std_logic`, either case.
const String _logicChars = '01xzhluw-XZHLUW';

/// The ones that say a bit is unknown: `x` and `z`, and VHDL's `u`
/// (uninitialised) and `w` (weak unknown), which are what a VHDL design
/// shows where a Verilog one shows `x`.
const String _unknownChars = 'xzuwXZUW';

/// Whether [value], recorded for [variable], has an unknown bit: it is a
/// logic value (every character one of `01xzhluw-`) with at least one `x`,
/// `z`, `u` or `w` in it.
///
/// A real or string variable is never unknown by what it holds: a string may
/// spell `x`, and a real has no bits. Nor is a value that is not written in
/// logic characters (an enumeration literal's name), whatever letters it
/// has. A don't-care `-` is a value the design assigned, so known.
bool isUnknownValue(Variable variable, String value) {
  if (variable.isReal || variable.varType == VarType.string) return false;
  if (value.isEmpty) return false;
  var unknown = false;
  for (final unit in value.codeUnits) {
    final c = String.fromCharCode(unit);
    if (!_logicChars.contains(c)) return false;
    if (_unknownChars.contains(c)) unknown = true;
  }
  return unknown;
}

/// One signal [unknownsAt] lists: its value at the time asked, and the tick
/// it took that value.
@immutable
class UnknownSignal {
  /// [variable] holding [value] since [since].
  const UnknownSignal({
    required this.variable,
    required this.value,
    required this.since,
  });

  /// The signal under one of its names: an aliased signal has one
  /// [UnknownSignal] per name, each under its own scope.
  final Variable variable;

  /// Its value, in the form `values` gives it; `x` when nothing was recorded
  /// for it by then.
  final String value;

  /// The tick of the change that gave it [value]: the first of a run of
  /// records that all hold it. Null when nothing was recorded for it.
  final int? since;
}

/// The answer to "which signals are unknown at [time]": every match, and the
/// first of them in hierarchy order.
@immutable
class UnknownsAnswer {
  const UnknownsAnswer._(
    this.time,
    this.total,
    this.returned, {
    required this.scanned,
    required this.complete,
  });

  /// The tick asked about.
  final int time;

  /// How many names matched, before the limit (an aliased signal counts once
  /// per name). When the walk stopped early ([complete] false), how many
  /// matched among the signals read.
  final int total;

  /// How many signals (distinct signal references) were read, which is what
  /// the scan budget counts; never more than the names under the scopes.
  final int scanned;

  /// Whether every signal under the scopes was read. False when the walk
  /// stopped at its scan budget or was cancelled.
  final bool complete;

  /// The signals returned: scopes in hierarchy order, signals by path within
  /// a scope.
  final List<UnknownSignal> returned;

  /// Whether some matches were not returned, or some signals not read.
  bool get truncated => !complete || total > returned.length;
}

/// The scope whose path is [path] under [rootScopes], or null when there is
/// none.
Scope? findScope(List<Scope> rootScopes, String path) {
  for (final scope in rootScopes) {
    if (scope.path == path) return scope;
    if (path.startsWith('${scope.path}.')) {
      final found = findScope(scope.childScopes, path);
      if (found != null) return found;
    }
  }
  return null;
}

/// The tick at which [signalRef] took the value it holds at [time]: the
/// change at or before [time], moved back over earlier records of the same
/// value. Null when nothing was recorded by [time]. [signalRef] must be
/// loaded.
int? _since(WaveformDataSource source, String signalRef, int time) {
  // `time + 1` without a 64-bit literal, which dart2js cannot compile: at the
  // largest tick the sum wraps on the VM and stops growing on the web, and
  // either way the bound stays at [time].
  final next = time + 1;
  final last = source.prevTransition(signalRef, next > time ? next : time);
  if (last == null) return null;
  var change = last;
  while (true) {
    final before = source.prevTransition(signalRef, change.time);
    if (before == null || before.value != change.value) return change.time;
    change = before;
  }
}

/// Every signal under [scopes] (each with every scope below it) that is
/// unknown at [time], by [isUnknown]: any bit `x` or `z` (see
/// [isUnknownValue]), or nothing recorded for it by then. At most [limit]
/// are returned; [UnknownsAnswer.total] counts them all.
///
/// Scopes are walked in hierarchy order and signals sorted by path within
/// each; a signal with several names (aliases, which share a signal
/// reference) is listed under each of them, in its own scope, with the one
/// value and `since` they share, and [UnknownsAnswer.total] counts names.
/// Events are skipped: they carry no value to be unknown. Each signal is
/// loaded to be read once, and unloaded again unless it was loaded before.
///
/// The walk stops, with [UnknownsAnswer.complete] false, after [scanBudget]
/// signal references read (a second name of one costs nothing, so the budget
/// counts signals read while the list and total count names), or as soon as
/// [isCancelled] says so: every signal is a load from
/// the file, and an MCP server answers one call at a time, so a walk over a
/// whole SoC dump that nobody is waiting for any more blocks every call
/// after it.
Future<UnknownsAnswer> unknownsAt(
  WaveformDataSource source,
  List<Scope> scopes, {
  required int time,
  required int limit,
  UnknownValueTest isUnknown = isUnknownValue,
  int? scanBudget,
  bool Function()? isCancelled,
}) async {
  // What was read for each signal reference: its value at [time] (null when
  // nothing was recorded) and, once an alias needed it, the tick it took it.
  final read = <String, ({String? value, int? since, bool hasSince})>{};
  final matches = <UnknownSignal>[];
  // The budget counts signal references read (one load each), not names: a
  // second name of a signal already read costs nothing. The list and
  // [UnknownsAnswer.total] count names.
  var scanned = 0;
  var stopped = false;
  Future<void> walk(Scope scope) async {
    final variables = List<Variable>.of(scope.variables)
      ..sort((a, b) => a.fullPath.compareTo(b.fullPath));
    for (final v in variables) {
      if (v.varType == VarType.event || v.varType == VarType.eventParameter) {
        continue;
      }
      var cached = read[v.signalRef];
      if (cached == null) {
        if ((scanBudget != null && scanned >= scanBudget) ||
            (isCancelled?.call() ?? false)) {
          stopped = true;
          return;
        }
        scanned++;
        final wasLoaded = source.isSignalLoaded(v.signalRef);
        if (!wasLoaded) await source.loadSignal(v.signalRef);
        try {
          final value = source.valueAt(v.signalRef, time);
          final hasSince = value != null && isUnknown(v, value);
          cached = (
            value: value,
            since: hasSince ? _since(source, v.signalRef, time) : null,
            hasSince: hasSince,
          );
          read[v.signalRef] = cached;
        } finally {
          if (!wasLoaded) await source.unloadSignal(v.signalRef);
        }
      }
      final value = cached.value;
      if (value == null) {
        matches.add(UnknownSignal(variable: v, value: 'x', since: null));
      } else if (isUnknown(v, value)) {
        var since = cached.since;
        if (!cached.hasSince) {
          // An alias that is unknown where the name read first was not (a
          // variable type that differs between the names): read its since.
          final wasLoaded = source.isSignalLoaded(v.signalRef);
          if (!wasLoaded) await source.loadSignal(v.signalRef);
          try {
            since = _since(source, v.signalRef, time);
          } finally {
            if (!wasLoaded) await source.unloadSignal(v.signalRef);
          }
        }
        matches.add(UnknownSignal(variable: v, value: value, since: since));
      }
    }
    for (final child in scope.childScopes) {
      if (stopped) return;
      await walk(child);
    }
  }

  for (final scope in scopes) {
    if (stopped) break;
    await walk(scope);
  }
  return UnknownsAnswer._(
    time,
    matches.length,
    List<UnknownSignal>.unmodifiable(matches.take(limit)),
    scanned: scanned,
    complete: !stopped,
  );
}
