// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Multiplexed seven-segment display decoding for the board widgets.
//
// A board such as the Digilent Basys 3 drives its four digits from one
// shared cathode bus (`seg[6:0]`, plus `dp`) and one anode enable per digit
// (`an[3:0]`), all active low. The design scans the anodes, typically at
// about 1 kHz, so at any one simulation instant at most one digit is lit. A
// person sees all of them because the LEDs persist; a cursor instant in a
// waveform does not. This file gives each digit that persistence, from the
// signal history alone:
//
//   digit i shows the cathode pattern seen during the most recent interval
//   in which an[i] alone was active, at or before the cursor, provided that
//   interval ended within one scan period of the cursor; otherwise it is
//   dark.
//
// The scan period is digit i's own refresh period, measured from the anode
// signal: the start of that interval minus the start of the previous one in
// which an[i] alone was active. With no previous interval in reach it is the
// anode width times the interval's length (a scan that gives each digit an
// equal share). There is no fixed default window: a window in ticks would
// mean different things in different timescales.
//
// X or Z on the anodes makes a digit unknown only when it could hide the
// digit's own anode being active alone (its own bit X/Z, or its own bit
// active and another bit X/Z with none active) and that X/Z state ended
// within one scan period of the cursor, measured from the anode states
// between it and the cursor. So the X a simulator dumps before reset, or X
// on another digit's anode bit, leaves a digit that is not enabled dark.
//
// The search walks back from the cursor one change at a time, each step a
// binary search on the loaded change list, and gives up (dark) after
// [kMuxMaxWalk] changes, so a frame costs O(log n) whatever the trace length.
// It never shows another digit's pattern: a pattern is only ever sampled
// inside an interval in which this digit's anode alone was active.

import 'package:meta/meta.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';

/// Most anode or cathode changes one digit lookup walks back over before it
/// gives up and reports the digit dark. A regular scan of eight digits with
/// a blanking gap between digits changes the anodes 16 times per period, so
/// the limit covers several periods.
const int kMuxMaxWalk = 64;

/// Read access to one loaded signal's value changes, by time.
abstract interface class SignalChangeHistory {
  /// The last change at or before [time], or null when there is none.
  SignalChange? atOrBefore(int time);

  /// The last change strictly before [time], or null when there is none.
  SignalChange? before(int time);
}

/// [SignalChangeHistory] over a packed change list: each query is one
/// binary search on its sorted times.
final class CompactSignalHistory implements SignalChangeHistory {
  CompactSignalHistory(this.changes);

  final CompactChanges changes;

  @override
  SignalChange? atOrBefore(int time) => _at(changes.upperBoundLE(time));

  @override
  SignalChange? before(int time) => _at(changes.upperBoundLE(time - 1));

  SignalChange? _at(int i) => i < 0
      ? null
      : SignalChange(time: changes.timeAt(i), value: changes.valueAt(i));
}

/// [SignalChangeHistory] for a source that does not expose its packed
/// changes, through [WaveformDataSource.prevTransition].
final class DataSourceSignalHistory implements SignalChangeHistory {
  DataSourceSignalHistory(this.source, this.signalRef);

  final WaveformDataSource source;
  final String signalRef;

  @override
  SignalChange? atOrBefore(int time) =>
      source.prevTransition(signalRef, time + 1);

  @override
  SignalChange? before(int time) => source.prevTransition(signalRef, time);
}

/// The history of [signalRef] in [source]: the packed change list when the
/// source exposes it ([CompactChangesSource]), else the source's own
/// transition queries.
SignalChangeHistory signalHistoryFor(
  WaveformDataSource source,
  String signalRef,
) {
  final Object self = source;
  if (self is CompactChangesSource) {
    final compact = self.compactChangesFor(signalRef);
    if (compact != null) return CompactSignalHistory(compact);
  }
  return DataSourceSignalHistory(source, signalRef);
}

/// One pin of a multiplexed display: a signal's history and the bits of it
/// the pin uses.
@immutable
class MuxPinSource {
  const MuxPinSource({
    required this.history,
    required this.signalWidth,
    this.lsb = 0,
    int? width,
  }) : width = width ?? signalWidth;

  final SignalChangeHistory history;

  /// Declared width of the whole signal.
  final int signalWidth;

  /// Lowest bit of the signal the pin uses.
  final int lsb;

  /// Number of bits the pin uses, from [lsb] up.
  final int width;

  /// The pin's bits from a raw value, MSB first, lower-cased, exactly
  /// [width] characters (bits past the signal's MSB read as `x`).
  String bitsOf(String raw) {
    final all = normalizeVectorBits(raw, signalWidth);
    final out = StringBuffer();
    for (var i = width - 1; i >= 0; i--) {
      final pos = signalWidth - 1 - (lsb + i);
      out.write(pos < 0 || pos >= all.length ? 'x' : all[pos]);
    }
    return out.toString();
  }
}

/// [raw] (a VCD-style bit string, optionally `b`-prefixed) as exactly
/// [width] lower-case characters, MSB first. A shorter value is left-padded
/// as VCD does: with `x` or `z` when that is its leftmost bit, else `0`.
String normalizeVectorBits(String raw, int width) {
  var bits = raw.toLowerCase();
  if (bits.startsWith('b')) bits = bits.substring(1);
  if (bits.length > width) return bits.substring(bits.length - width);
  if (bits.length < width) {
    final pad = bits.isEmpty
        ? '0'
        : (bits[0] == 'x' || bits[0] == 'z' ? bits[0] : '0');
    bits = pad * (width - bits.length) + bits;
  }
  return bits;
}

/// What one digit of a multiplexed display shows at the cursor.
enum MuxDigitState {
  /// The digit is lit with [MuxDigit.cathodes].
  lit,

  /// The digit is not lit: its anode was not active alone recently enough.
  dark,

  /// An anode or cathode value the digit depends on is X or Z.
  unknown,

  /// A signal the digit depends on has no value yet at the time sampled.
  noValue,
}

/// The decoded state of one digit; see [resolveMultiplexedDigit].
@immutable
class MuxDigit {
  const MuxDigit.dark() : this._(MuxDigitState.dark);

  const MuxDigit.unknown() : this._(MuxDigitState.unknown);

  const MuxDigit.noValue() : this._(MuxDigitState.noValue);

  const MuxDigit.lit({required int cathodes, bool? dpOn})
    : this._(MuxDigitState.lit, cathodes: cathodes, dpOn: dpOn);

  const MuxDigit._(this.state, {this.cathodes = 0, this.dpOn});

  final MuxDigitState state;

  /// The cathode pin's bits as sampled, bit 0 = segment a, before any
  /// polarity is applied. Zero unless [state] is [MuxDigitState.lit].
  final int cathodes;

  /// The separate decimal-point pin, polarity applied (true = on), or null
  /// when no decimal-point pin was given.
  final bool? dpOn;

  @override
  bool operator ==(Object other) =>
      other is MuxDigit &&
      other.state == state &&
      other.cathodes == cathodes &&
      other.dpOn == dpOn;

  @override
  int get hashCode => Object.hash(state, cathodes, dpOn);

  @override
  String toString() => 'MuxDigit($state, cathodes: $cathodes, dp: $dpOn)';
}

enum _Anodes { alone, other, unknown }

/// Decodes digit [digit] of a multiplexed display at [cursor].
///
/// [anodes] carries one enable per digit (bit i = digit i), [cathodes] the
/// shared segment bus (bit 0 = segment a), [decimalPoint] the optional
/// shared decimal point. [activeLow] applies to the anodes and the decimal
/// point; the cathode polarity is the caller's to apply to
/// [MuxDigit.cathodes].
///
/// [anodeBitForDigit] exists only for the mutation test, which runs the
/// oracle against a decoder that reads the wrong anode bit.
MuxDigit resolveMultiplexedDigit({
  required MuxPinSource anodes,
  required MuxPinSource cathodes,
  required int digit,
  required int cursor,
  MuxPinSource? decimalPoint,
  bool activeLow = true,
  @visibleForTesting int Function(int digit)? anodeBitForDigit,
}) {
  final width = anodes.width;
  final bit = anodeBitForDigit == null ? digit : anodeBitForDigit(digit);
  if (bit < 0 || bit >= width) return const MuxDigit.dark();
  final activeChar = activeLow ? '0' : '1';
  final inactiveChar = activeLow ? '1' : '0';

  // Whether this digit's anode is the only active one. A digit whose own
  // bit is known inactive is `other` whatever the rest hold; X or Z makes
  // it `unknown` only when it decides the answer: on its own bit, or on
  // another bit while its own is active and no other bit is.
  _Anodes classify(String raw) {
    final bits = anodes.bitsOf(raw);
    final own = bits[width - 1 - bit];
    if (own == inactiveChar) return _Anodes.other;
    if (own != activeChar) return _Anodes.unknown;
    var otherUnknown = false;
    for (var j = 0; j < width; j++) {
      if (j == bit) continue;
      final c = bits[width - 1 - j];
      if (c == activeChar) return _Anodes.other;
      if (c != inactiveChar) otherUnknown = true;
    }
    return otherUnknown ? _Anodes.unknown : _Anodes.alone;
  }

  final history = anodes.history;
  final atCursor = history.atOrBefore(cursor);
  if (atCursor == null) return const MuxDigit.noValue();

  // Walk back from the cursor to the most recent change after which this
  // digit's anode alone was active. Every change crossed on the way lies
  // between that interval and the cursor. An undecidable (X/Z) state among
  // them could hide this digit's anode being active alone: the digit is
  // unknown if that state ended within one scan period of the cursor, else
  // dark (any interval before it ended even earlier).
  final timing = _ScanTiming(width, activeChar, anodes.bitsOf);
  var current = atCursor;
  int? intervalEnd; // null: the interval is still running at the cursor
  var steps = 0;
  while (true) {
    final cls = classify(current.value);
    if (cls == _Anodes.alone) break;
    if (cls == _Anodes.unknown) {
      if (intervalEnd == null) return const MuxDigit.unknown();
      final period = timing.periodBefore(current.time, intervalEnd);
      return cursor - intervalEnd > period
          ? const MuxDigit.dark()
          : const MuxDigit.unknown();
    }
    timing.cross(current, intervalEnd);
    if (++steps > kMuxMaxWalk) return const MuxDigit.dark();
    final previous = history.before(current.time);
    if (previous == null) return const MuxDigit.dark();
    intervalEnd = current.time;
    current = previous;
  }

  // The interval may span several changes that all leave the digit alone
  // (a repeated value); its start is the earliest of them.
  var start = current.time;
  var earlier = history.before(start);
  while (earlier != null &&
      classify(earlier.value) == _Anodes.alone &&
      ++steps <= kMuxMaxWalk) {
    start = earlier.time;
    earlier = history.before(start);
  }

  if (intervalEnd != null) {
    final period =
        _refreshPeriod(earlier, history, classify, start) ??
        width * (intervalEnd - start);
    if (cursor - intervalEnd > period) return const MuxDigit.dark();
  }

  // Sample inside the interval: at the cursor while it runs, else at its
  // last tick (a change at intervalEnd belongs to the next interval).
  final sampleAt = intervalEnd == null ? cursor : intervalEnd - 1;
  final seg = cathodes.history.atOrBefore(sampleAt);
  if (seg == null) return const MuxDigit.noValue();
  final segBits = cathodes.bitsOf(seg.value);
  final segValue = _parseBinary(segBits);
  if (segValue == null) return const MuxDigit.unknown();

  bool? dpOn;
  if (decimalPoint != null) {
    final dp = decimalPoint.history.atOrBefore(sampleAt);
    if (dp == null) return const MuxDigit.noValue();
    final dpBits = decimalPoint.bitsOf(dp.value);
    if (_parseBinary(dpBits) == null) return const MuxDigit.unknown();
    dpOn = dpBits[dpBits.length - 1] == activeChar;
  }
  return MuxDigit.lit(cathodes: segValue, dpOn: dpOn);
}

/// Scan timing measured from the anode states crossed while walking back
/// from the cursor, to decide whether an X/Z state ended within one scan
/// period. Consecutive changes to the same value count as one state.
class _ScanTiming {
  _ScanTiming(this.width, this.activeChar, this.bitsOf);

  final int width;
  final String activeChar;
  final String Function(String raw) bitsOf;

  /// Per anode value with an anode active, the start of its latest state
  /// seen so far (walking back, the one later in time).
  final Map<String, int> _laterStart = {};
  int? _longestRepeat;
  int _longestInterval = 0;

  // The state being merged.
  String? _value;
  int _start = 0;
  int? _end; // null: still running at the cursor

  /// Crosses [change], whose state ends at [end] (null at the cursor).
  void cross(SignalChange change, int? end) {
    final value = bitsOf(change.value);
    if (value == _value) {
      _start = change.time;
      return;
    }
    _close();
    _value = value;
    _start = change.time;
    _end = end;
  }

  void _close() {
    final value = _value;
    if (value == null) return;
    final end = _end;
    if (end != null && end - _start > _longestInterval) {
      _longestInterval = end - _start;
    }
    if (value.contains(activeChar)) {
      final later = _laterStart[value];
      if (later != null) {
        final gap = later - _start;
        final longest = _longestRepeat;
        if (longest == null || gap > longest) _longestRepeat = gap;
      }
      _laterStart[value] = _start;
    }
    _value = null;
  }

  /// The scan period for an X/Z state from [xStart] to [xEnd] that lies
  /// before every state crossed: the longest gap between two states with
  /// the same enabled anode (a regular scan repeats each digit's value once
  /// per period); before any value has repeated, an upper bound of two
  /// intervals per digit (a slot and a blanking gap) of the longest
  /// complete interval crossed, the X/Z state's own included. A state still
  /// running at the cursor is not complete and does not count.
  int periodBefore(int xStart, int xEnd) {
    _close();
    final repeat = _longestRepeat;
    if (repeat != null) return repeat;
    final own = xEnd - xStart;
    final longest = own > _longestInterval ? own : _longestInterval;
    return 2 * width * longest;
  }
}

/// The digit's refresh period: [start] minus the start of the previous
/// interval in which its anode alone was active, searching back from [from]
/// (the change just before [start]); null when no such interval is within
/// [kMuxMaxWalk] changes.
int? _refreshPeriod(
  SignalChange? from,
  SignalChangeHistory history,
  _Anodes Function(String raw) classify,
  int start,
) {
  var change = from;
  var steps = 0;
  while (change != null && steps++ < kMuxMaxWalk) {
    if (classify(change.value) == _Anodes.alone) {
      var previousStart = change.time;
      var earlier = history.before(previousStart);
      while (earlier != null &&
          classify(earlier.value) == _Anodes.alone &&
          steps++ < kMuxMaxWalk) {
        previousStart = earlier.time;
        earlier = history.before(previousStart);
      }
      return start - previousStart;
    }
    change = history.before(change.time);
  }
  return null;
}

/// [bits] (MSB first) as an unsigned integer, or null when any bit is not
/// 0 or 1. Seven-segment buses are at most a few bits wide.
int? _parseBinary(String bits) {
  var value = 0;
  for (var i = 0; i < bits.length; i++) {
    final c = bits.codeUnitAt(i);
    if (c == 0x30) {
      value <<= 1;
    } else if (c == 0x31) {
      value = (value << 1) | 1;
    } else {
      return null;
    }
  }
  return value;
}
