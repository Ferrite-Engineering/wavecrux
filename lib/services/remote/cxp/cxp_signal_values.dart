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
    for (final v in variables) {
      byPath.putIfAbsent(v.fullPath, () => v);
    }
  }

  final Map<String, Variable> byPath = <String, Variable>{};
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
/// could be chosen. Any other kind, and a signal that is not a bit vector
/// (a real, a string, an event), is `unavailable`. A found signal's value is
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
    traceSignals: names.byPath.keys,
    root: request.root,
  );

  // Every matched signal loaded in one call: a source that reads a set
  // together (the FFI reader on an FST file) makes one pass for a request
  // of 256 wires instead of 256. A signal that fails to load is answered
  // `unavailable` below, on its own.
  try {
    await source.loadSignals(<String>{
      for (final m in matched.matches)
        if (m.outcome == CxpSignalPathOutcome.matched)
          names.byPath[m.traceSignal]!.signalRef,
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
        final variable = names.byPath[match.traceSignal]!;
        try {
          values[i] = await _valueOf(
            source,
            variable,
            tick,
            path: path,
            selectFrom: match.selectFrom,
            selectTo: match.selectTo,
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

Future<CxpSignalValue> _valueOf(
  WaveformDataSource source,
  Variable variable,
  int tick, {
  required String path,
  required String radix,
  int? selectFrom,
  int? selectTo,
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
  if (selectFrom == null || selectTo == null) {
    return CxpSignalValue.fromBits(path: path, bits: bits, radix: radix);
  }
  // A select is resolved against the vector's range. The reader gives no
  // declared range, so it is taken as [width-1:0], the most significant
  // bit first in [bits].
  final width = bits.length;
  if (selectFrom >= width || selectTo >= width) {
    return CxpSignalValue.unread(path: path, state: CxpSignalState.unknownPath);
  }
  final step = selectFrom >= selectTo ? -1 : 1;
  final selected = StringBuffer();
  for (var index = selectFrom; ; index += step) {
    selected.write(bits[width - 1 - index]);
    if (index == selectTo) break;
  }
  return CxpSignalValue.fromBits(
    path: path,
    bits: selected.toString(),
    radix: radix,
  );
}
