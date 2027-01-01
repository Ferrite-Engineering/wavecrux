// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// WaveCrux's answer to a CXP `request_signal_values` (CXP §9.13, §9.14):
/// the values named signals hold at one instant of an open trace.
///
/// The value of each signal is read by [valuesAtTimes], the reading behind
/// `wavecrux values --json`, so a peer is told what the command line prints
/// for the same signal and tick; this file only finds the signals (CXP
/// §9.13.2, `matchCxpSignalPaths`) and writes the bits in the radix the
/// signal is shown in (§9.14.1, `CxpSignalValue.fromBits`).
library;

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpSignalValuesResult;
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/wave_session/wave_queries.dart';

/// Why a request is declined when its time has a unit and the trace declares
/// no timescale (CXP §9.13: a unit is never guessed).
const String kCxpValuesNoTimescaleReason =
    'the time has a unit and the open trace declares no timescale';

/// Why a request is declined when its time is after the trace's last time
/// (CXP §9.14: not clamped, the trace states nothing about it).
const String kCxpValuesAfterEndReason =
    'the time is after the end of the open trace';

/// The element kinds whose value is read (CXP §9.13); any other kind is
/// answered `unavailable`.
const Set<KnownElementKind> _readableKinds = <KnownElementKind>{
  KnownElementKind.signal,
  KnownElementKind.net,
  KnownElementKind.port,
};

/// The radix CXP §9.14.1 registers for the display format a signal is shown
/// in, or null for a format CXP has no radix for (ASCII, floating and fixed
/// point, sign-magnitude, Gray code, a named enumeration).
String? cxpRadixForDisplayFormat(DisplayFormat format) => switch (format) {
  DisplayFormat.binary => CxpSignalRadix.binary,
  DisplayFormat.hexadecimal => CxpSignalRadix.hex,
  DisplayFormat.octal => CxpSignalRadix.octal,
  DisplayFormat.unsignedDecimal => CxpSignalRadix.unsigned,
  DisplayFormat.signedDecimal => CxpSignalRadix.signed,
  DisplayFormat.ascii ||
  DisplayFormat.ieee754Single ||
  DisplayFormat.ieee754Double ||
  DisplayFormat.fixedPointQ ||
  DisplayFormat.signedMagnitude ||
  DisplayFormat.grayCode ||
  DisplayFormat.namedEnum => null,
};

/// The radix a value goes out in (CXP §9.14.1): the one the signal is shown
/// in ([shown]), else the request's [hint] when it names a registered radix,
/// else hex, WaveCrux's default. A radix CXP does not register is never sent.
String cxpValueRadix({String? shown, String? hint}) {
  if (shown != null && CxpSignalRadix.registered.contains(shown)) return shown;
  if (hint != null && CxpSignalRadix.registered.contains(hint)) return hint;
  return CxpSignalRadix.hex;
}

/// The radix each signal on a tab's canvas is shown in, by signal reference,
/// from that tab's signal list: the first row of a signal wins when it is on
/// the canvas twice. A signal shown in a format CXP has no radix for is left
/// out, so it takes the request's hint.
Map<String, String> cxpShownRadixes(List<SignalEntry> entries) {
  final radixes = <String, String>{};
  void scan(List<SignalEntry> list) {
    for (final entry in list) {
      if (entry.kind == SignalEntryKind.signal) {
        final ref = entry.signalRef;
        final radix = cxpRadixForDisplayFormat(entry.format);
        if (ref != null && radix != null) radixes.putIfAbsent(ref, () => radix);
      } else if (entry.kind == SignalEntryKind.group) {
        scan(entry.children);
      }
    }
  }

  scan(entries);
  return radixes;
}

/// The opaque `trace_id` (CXP §9.12) of the trace at [filePath] open in the
/// tab [tabKey]: the same for as long as that file stays open in that tab,
/// and another as soon as the tab opens another file, so a requester holding
/// an old one is answered `honored: false` rather than read from the new
/// file. The path enters only as a 32-bit FNV-1a hash, never as text.
String cxpTraceIdFor(String tabKey, String filePath) {
  var hash = 0x811c9dc5;
  for (final unit in filePath.codeUnits) {
    hash ^= unit;
    // × 16777619 (2^24 + 403), split so that no intermediate leaves the
    // integers a web build holds exactly.
    hash = ((hash * 403) + ((hash << 24) & 0xffffffff)) & 0xffffffff;
  }
  return 'tab-$tabKey-${hash.toRadixString(16).padLeft(8, '0')}';
}

/// [tick] of a trace with [timescale] as a CXP time (CXP §9.3.3): with a
/// unit when the trace declares a timescale, as a tick count otherwise.
CxpTime cxpTimeOfTick(int tick, Timescale? timescale) {
  final exponent = timescale?.unit.exponent;
  final factor = timescale?.factor ?? 0;
  if (exponent == null || factor <= 0) return CxpTime.ticks(tick);
  return CxpTime.seconds(BigInt.from(tick) * BigInt.from(factor), exponent);
}

/// The tick a request's [time] names on a trace with [timescale] whose last
/// time is [endTime], or the reason the request is declined.
///
/// A tick count is ticks of this trace; a time with a unit is rounded to the
/// nearest tick, a half up (CXP §9.3.3). A unit on a trace with no timescale
/// and a time after [endTime] are declined, never guessed or clamped.
({int? tick, String? reason}) cxpValuesTick(
  CxpTime time, {
  required Timescale? timescale,
  required int endTime,
}) {
  final BigInt? ticks;
  if (time.isTicks) {
    ticks = time.mantissa;
  } else {
    final exponent = timescale?.unit.exponent;
    final factor = timescale?.factor ?? 0;
    ticks = exponent == null || factor <= 0
        ? null
        : time.toTicks(unitExponent: exponent, factor: factor);
  }
  if (ticks == null) return (tick: null, reason: kCxpValuesNoTimescaleReason);
  if (ticks > BigInt.from(endTime)) {
    return (tick: null, reason: kCxpValuesAfterEndReason);
  }
  return (tick: ticks.toInt(), reason: null);
}

/// Every signal of a trace by full path, built once per open file.
class _TraceNames {
  _TraceNames(List<Variable> variables) {
    final all = <String, List<Variable>>{};
    for (final v in variables) {
      all.putIfAbsent(v.fullPath, () => <Variable>[]).add(v);
    }
    for (final MapEntry(key: path, value: list) in all.entries) {
      holders[path] = distinctHolders(list);
    }
  }

  /// The variables holding each full path, in hierarchy order. A trace
  /// declared bit by bit (`$var wire 1 # q [3] $end`, a gate-level
  /// netlist's `\q_reg[3]`) gives every bit the name `q`, so one path can
  /// have several holders, told apart only by their declared index. Repeats
  /// of one wire (a scope opened twice) are one holder ([distinctHolders]).
  final Map<String, List<Variable>> holders = <String, List<Variable>>{};
}

/// The declared range a bit or part select of [variable] is read against
/// (CXP §9.13.2): the reader's, or `[width-1:0]` when the reader gives none.
/// Null when the variable has no width, or its range spans a number of bits
/// other than its width: the two cannot both be right, so no bit is read.
VarIndexRange? cxpSelectRange(Variable variable) {
  final width = variable.bitWidth;
  if (width == null || width < 1) return null;
  final range = variable.indexRange ?? VarIndexRange(width - 1, 0);
  return range.width == width ? range : null;
}

/// Where each bit of the select `[from:to]` sits in a value of [range]
/// written most significant bit first, index [from] first (CXP §9.13.2), or
/// null when an index of the select is outside the range.
List<int>? cxpSelectPositions(VarIndexRange range, int from, int to) {
  final first = range.positionOf(from);
  final last = range.positionOf(to);
  if (first == null || last == null) return null;
  final step = first <= last ? 1 : -1;
  return <int>[for (var p = first; p != last + step; p += step) p];
}

/// What a matched path reads: the variable and, for a select, the positions
/// of its bits; or the state it is answered with instead.
typedef _Plan = ({Variable? variable, List<int>? positions, String? state});

/// The plan for [match] against [names] (CXP §9.13.2).
///
/// A whole path is read when one variable holds it; one more variables hold
/// is `unavailable`. A select is read from the one holder whose declared
/// range holds every index of it. An index no holder's range holds makes
/// the path `unknown_path`; a select two holders could answer, one spanning
/// two holders, or a holder whose range cannot be trusted is `unavailable`.
_Plan _planFor(CxpSignalPathMatch match, _TraceNames names) {
  const unavailable = (
    variable: null,
    positions: null,
    state: CxpSignalState.unavailable,
  );
  final holders = names.holders[match.traceSignal]!;
  final from = match.selectFrom;
  final to = match.selectTo;
  if (from == null || to == null) {
    return holders.length == 1
        ? (variable: holders.single, positions: null, state: null)
        : unavailable;
  }
  final ranges = <VarIndexRange?>[for (final h in holders) cxpSelectRange(h)];
  final answering = <int>[
    for (var k = 0; k < holders.length; k++)
      if (ranges[k] != null && cxpSelectPositions(ranges[k]!, from, to) != null)
        k,
  ];
  if (answering.length == 1) {
    final k = answering.single;
    return (
      variable: holders[k],
      positions: cxpSelectPositions(ranges[k]!, from, to),
      state: null,
    );
  }
  if (answering.length > 1 || ranges.contains(null)) return unavailable;
  // Every holder's range is known and none holds the whole select: an index
  // no holder declares names no wire; otherwise the select spans holders.
  // Walked as intervals, so a select of a billion indices costs no more
  // than one of two.
  final spans = <(int, int)>[
    for (final r in ranges)
      (r!.msb < r.lsb ? r.msb : r.lsb, r.msb < r.lsb ? r.lsb : r.msb),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  final hi = from < to ? to : from;
  var next = from < to ? from : to;
  for (final (low, high) in spans) {
    if (next > hi) break;
    if (low > next) break;
    if (high >= next) next = high + 1;
  }
  return next <= hi
      ? (variable: null, positions: null, state: CxpSignalState.unknownPath)
      : unavailable;
}

/// Keyed on the source's hierarchy list, which a source replaces when it
/// opens another file, so the index never outlives the file it describes.
final Expando<_TraceNames> _namesCache = Expando<_TraceNames>(
  'cxpTraceNames',
);

_TraceNames _namesOf(WaveformDataSource source) {
  final key = source.rootScopes;
  return _namesCache[key] ??= _TraceNames(
    source.findVariables(const SignalFilter()),
  );
}

/// Answers [request] from the open trace [source], named [traceId].
///
/// Each element of kind `signal`, `net` or `port` is found under one root
/// (CXP §9.13.2), never by its last segment alone: `unknown_path` when the
/// trace has no such signal under that root, `ambiguous_path` when no root
/// could be chosen. A bit or part select is read against the vector's
/// declared range ([Variable.indexRange], `[width-1:0]` only when the reader
/// gives none), index `i` first; an index outside it is `unknown_path`.
/// When more than one variable holds a path (a trace declared bit by bit),
/// a select is read from the one whose declared range holds it, and the
/// whole path is `unavailable`. Any other kind and a signal that is not a
/// bit vector (a real, a string, an event) are `unavailable` too: no value
/// is stated that could name another wire. A found signal's value is
/// what [valuesAtTimes] reads at the instant, every bit `x` when nothing was
/// recorded by then, in the radix [shownRadix] says it is shown in, else
/// the request's `radix_hint`, else hex (§9.14.1). `x` and `z` bits are kept.
///
/// Declined, with a fixed reason that repeats nothing the request carried:
/// a time with a unit on a trace that declares no timescale, and a time
/// after the trace's end. Nothing here opens a file or changes what the user
/// sees; signals are loaded to be read, as `wavecrux values` loads them.
Future<CruxCxpSignalValuesResult> readCxpSignalValues({
  required RequestSignalValues request,
  required WaveformDataSource source,
  String? traceId,
  Map<String, String> shownRadix = const <String, String>{},
}) async {
  final at = cxpValuesTick(
    request.time,
    timescale: source.timescale,
    endTime: source.endTime,
  );
  final tick = at.tick;
  if (tick == null) return CruxCxpSignalValuesResult.declined(at.reason!);

  final names = _namesOf(source);
  // Only the kinds that are read take part in choosing the root: an element
  // of another kind is answered `unavailable` whatever its path names.
  final readIndex = <int>[];
  for (var i = 0; i < request.elements.length; i++) {
    if (_readableKinds.contains(request.elements[i].kind.known)) {
      readIndex.add(i);
    }
  }
  final matched = matchCxpSignalPaths(
    paths: <String>[for (final i in readIndex) request.elements[i].path],
    traceSignals: names.holders.keys,
    root: request.root,
  );

  // What each match reads: a select against its declared range, and only
  // from the one wire that range names (`_planFor`).
  final plans = <_Plan?>[
    for (final m in matched.matches)
      if (m.outcome == CxpSignalPathOutcome.matched)
        _planFor(m, names)
      else
        null,
  ];

  // Every matched signal loaded in one call: a source that reads a set
  // together (the FFI reader on an FST file) makes one pass for a request
  // of 256 wires instead of 256. A signal that fails to load is answered
  // `unavailable` below, on its own.
  try {
    await source.loadSignals(<String>{
      for (final plan in plans)
        if (plan?.variable case final variable?) variable.signalRef,
    });
  } on Object {
    // Each value is read on its own below; one bad signal spoils no other.
  }

  final values = List<CxpSignalValue>.generate(
    request.elements.length,
    (i) => CxpSignalValue.unread(
      path: request.elements[i].path,
      state: CxpSignalState.unavailable,
    ),
  );
  for (var k = 0; k < readIndex.length; k++) {
    final i = readIndex[k];
    final path = request.elements[i].path;
    final match = matched.matches[k];
    switch (match.outcome) {
      case CxpSignalPathOutcome.unknownPath:
        values[i] = CxpSignalValue.unread(
          path: path,
          state: CxpSignalState.unknownPath,
        );
      case CxpSignalPathOutcome.ambiguousPath:
        values[i] = CxpSignalValue.unread(
          path: path,
          state: CxpSignalState.ambiguousPath,
        );
      case CxpSignalPathOutcome.matched:
        final plan = plans[k]!;
        final variable = plan.variable;
        if (variable == null) {
          values[i] = CxpSignalValue.unread(path: path, state: plan.state!);
          continue;
        }
        try {
          values[i] = await _valueOf(
            source,
            variable,
            tick,
            path: path,
            positions: plan.positions,
            radix: cxpValueRadix(
              shown: shownRadix[variable.signalRef],
              hint: request.radixHint,
            ),
          );
        } on Object {
          // The signal would not load (the file was replaced under it, the
          // reader refused it): no value is stated for it.
          values[i] = CxpSignalValue.unread(
            path: path,
            state: CxpSignalState.unavailable,
          );
        }
    }
  }

  return CruxCxpSignalValuesResult.read(
    time: cxpTimeOfTick(tick, source.timescale),
    values: values,
    root: matched.root,
    traceId: traceId,
  );
}

/// The characters a recorded logic value is written in: four-state `01xz`
/// and the nine-state `hluw-` of VHDL's `std_logic`, either case.
const String _logicChars = '01xzhluw-XZHLUW';

/// The value [variable] holds at [tick], or, for a select, the bits at
/// [positions] of it (counted from the first character, the most
/// significant bit).
Future<CxpSignalValue> _valueOf(
  WaveformDataSource source,
  Variable variable,
  int tick, {
  required String path,
  required String radix,
  List<int>? positions,
}) async {
  CxpSignalValue unavailable() =>
      CxpSignalValue.unread(path: path, state: CxpSignalState.unavailable);
  final declaredWidth = variable.bitWidth;
  if (declaredWidth == null ||
      variable.isReal ||
      variable.varType == VarType.string ||
      variable.varType == VarType.event ||
      variable.varType == VarType.eventParameter) {
    return unavailable();
  }
  final raw = (await valuesAtTimes(source, variable, <int>[tick])).single;
  final String bits;
  if (raw == null) {
    // Nothing recorded by then: every bit x (CXP §9.14).
    bits = 'x' * declaredWidth;
  } else if (raw.isEmpty || !raw.split('').every(_logicChars.contains)) {
    return unavailable();
  } else {
    bits = raw;
  }
  if (positions == null) {
    return CxpSignalValue.fromBits(path: path, bits: bits, radix: radix);
  }
  // A select counts from the declared width: a value of another length
  // cannot say which character is which bit.
  if (bits.length != declaredWidth) return unavailable();
  return CxpSignalValue.fromBits(
    path: path,
    bits: <String>[for (final p in positions) bits[p]].join(),
    radix: radix,
  );
}
