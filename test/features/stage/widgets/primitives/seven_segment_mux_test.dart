// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Multiplexed seven-segment decoding (seg / dp / an) against a hand-authored
// trace of a Basys 3 style display scanning "12.34" at 1 kHz:
// test/fixtures/stage/boards/basys3/basys3_mux_scan_1234.vcd.
//
// Where the expected values come from (none from the decoder):
//
// * Pin names and polarity: the Digilent Basys 3 master XDC names the
//   display `seg[0]`..`seg[6]` (cathodes CA..CG), `dp` and `an[0]`..`an[3]`;
//   the Basys 3 Reference Manual, section "Seven-Segment Display", describes
//   a common-anode display whose anodes and cathodes are all driven low to
//   light a segment, with AN0 the rightmost digit, refreshed by scanning one
//   anode at a time.
// * Segment patterns: the same section's figure of illuminated digit
//   patterns, read with the standard lettering (a top, b upper right,
//   c lower right, d bottom, e lower left, f upper left, g middle):
//     1 = b c          2 = a b d e g
//     3 = a b c d g    4 = b c f g
// * Timing: each digit's anode is low for 250 us of every 1000 us. A digit
//   stays lit until one scan period (its own refresh period, 1000 us) after
//   its anode last went high; the per-cursor expectations below are derived
//   from the fixture's change times by hand in the comments.

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/features/stage/widgets/primitives/seven_segment_mux.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/wellen_provider.dart';

import '../../../../helpers/wellen_ffi_library_gate.dart';

const _fixture = 'test/fixtures/stage/boards/basys3/basys3_mux_scan_1234.vcd';

/// Segments lit for each digit, from the reference manual's figure.
const Map<String, Set<String>> _segmentsOf = {
  '1': {'b', 'c'},
  '2': {'a', 'b', 'd', 'e', 'g'},
  '3': {'a', 'b', 'c', 'd', 'g'},
  '4': {'b', 'c', 'f', 'g'},
};

const _letters = ['a', 'b', 'c', 'd', 'e', 'f', 'g'];

/// What one digit should show: a character from [_segmentsOf] (with a
/// trailing `.` when the decimal point is lit), `dark` or `unknown`.
typedef _Expect = String;

/// The expectations, per cursor, for digits 0..3 (digit 0 rightmost).
const Map<int, List<_Expect>> _oracle = {
  // First scan. Digit 2's anode is low now (500..750). Digit 0 was lit
  // 0..250 and digit 1 250..500; neither has a previous interval, so the
  // period is the anode width times the interval length, 4 x 250 = 1000,
  // and both ended less than that before 600. Digit 3 has not been lit yet.
  600: ['4', '3', '2.', 'dark'],
  // Second scan, digit 2 running (1500..1750); 0, 1 and 3 last lit at
  // 1000..1250, 1250..1500 and 750..1000, each within 1000 us.
  1600: ['4', '3', '2.', '1'],
  // Third scan, digit 0 running (2000..2250).
  2100: ['4', '3', '2.', '1'],
  // Last tick of the last scan, digit 3 running.
  2999: ['4', '3', '2.', '1'],
  // The scan stopped at 3000 (an = 1111). Digit 0 ended 2250 (1350 ago)
  // and digit 1 ended 2500 (1100 ago): dark. Digit 2 ended 2750 (850 ago)
  // and digit 3 ended 3000 (600 ago): still lit.
  3600: ['dark', 'dark', '2.', '1'],
  // 1500 us after the last anode went high: everything dark.
  4500: ['dark', 'dark', 'dark', 'dark'],
  // an is X from 5000.
  5200: ['unknown', 'unknown', 'unknown', 'unknown'],
};

/// The digit as the test reads it: active-low cathodes, so a segment is lit
/// when its bit is 0.
_Expect _describe(MuxDigit d) {
  switch (d.state) {
    case MuxDigitState.dark:
      return 'dark';
    case MuxDigitState.unknown:
      return 'unknown';
    case MuxDigitState.noValue:
      return 'no value';
    case MuxDigitState.lit:
      final lit = {
        for (var bit = 0; bit < 7; bit++)
          if ((d.cathodes >> bit) & 1 == 0) _letters[bit],
      };
      final ch = _segmentsOf.entries
          .where(
            (e) => e.value.length == lit.length && e.value.containsAll(lit),
          )
          .map((e) => e.key)
          .firstOrNull;
      return '${ch ?? lit.join()}${d.dpOn ?? false ? '.' : ''}';
  }
}

class _Pins {
  _Pins(this.an, this.seg, this.dp);
  final MuxPinSource an;
  final MuxPinSource seg;
  final MuxPinSource dp;
}

/// Every mismatch between the decoder and [_oracle], as readable lines.
List<String> _mismatches(
  _Pins pins, {
  int Function(int digit)? anodeBitForDigit,
}) {
  final out = <String>[];
  for (final entry in _oracle.entries) {
    for (var digit = 0; digit < 4; digit++) {
      final got = _describe(
        resolveMultiplexedDigit(
          anodes: pins.an,
          cathodes: pins.seg,
          decimalPoint: pins.dp,
          digit: digit,
          cursor: entry.key,
          anodeBitForDigit: anodeBitForDigit,
        ),
      );
      final want = entry.value[digit];
      if (got != want) {
        out.add('t=${entry.key} digit $digit: got $got, want $want');
      }
    }
  }
  return out;
}

void main() {
  group('normalizeVectorBits', () {
    test('strips the b prefix and left-pads as VCD does', () {
      expect(normalizeVectorBits('b1110', 4), '1110');
      expect(normalizeVectorBits('110', 4), '0110');
      expect(normalizeVectorBits('x1', 4), 'xxx1');
      expect(normalizeVectorBits('Z', 3), 'zzz');
      expect(normalizeVectorBits('101101', 4), '1101');
    });

    test('MuxPinSource reads a slice, bits past the MSB as x', () {
      final pin = MuxPinSource(
        history: CompactSignalHistory(CompactChanges.empty),
        signalWidth: 8,
        lsb: 4,
        width: 4,
      );
      expect(pin.bitsOf('b10100000'), '1010');
      final over = MuxPinSource(
        history: CompactSignalHistory(CompactChanges.empty),
        signalWidth: 4,
        lsb: 2,
        width: 4,
      );
      expect(over.bitsOf('b1100'), 'xx11');
    });
  });

  group('resolveMultiplexedDigit, in-memory edge cases', () {
    MuxPinSource pin(List<SignalChange> changes, int width) => MuxPinSource(
      history: CompactSignalHistory(buildCompactFromList(changes)),
      signalWidth: width,
    );

    test('an anode stuck on one digit keeps that digit lit', () {
      // The edu-pack reference trace holds an = 1110 for the whole run.
      final an = pin(const [SignalChange(time: 0, value: 'b1110')], 4);
      final seg = pin(const [
        SignalChange(time: 0, value: 'b1000000'),
        SignalChange(time: 300, value: 'b1111001'),
      ], 7);
      final at100 = resolveMultiplexedDigit(
        anodes: an,
        cathodes: seg,
        digit: 0,
        cursor: 100,
      );
      expect(at100, const MuxDigit.lit(cathodes: 0x40));
      final at400 = resolveMultiplexedDigit(
        anodes: an,
        cathodes: seg,
        digit: 0,
        cursor: 400,
      );
      expect(at400, const MuxDigit.lit(cathodes: 0x79));
      for (var d = 1; d < 4; d++) {
        expect(
          resolveMultiplexedDigit(
            anodes: an,
            cathodes: seg,
            digit: d,
            cursor: 400,
          ).state,
          MuxDigitState.dark,
        );
      }
    });

    test('two anodes active at once light neither digit', () {
      final an = pin(const [SignalChange(time: 0, value: 'b1100')], 4);
      final seg = pin(const [SignalChange(time: 0, value: 'b0000000')], 7);
      for (var d = 0; d < 4; d++) {
        expect(
          resolveMultiplexedDigit(
            anodes: an,
            cathodes: seg,
            digit: d,
            cursor: 10,
          ).state,
          MuxDigitState.dark,
        );
      }
    });

    test('X on seg inside the interval is unknown', () {
      final an = pin(const [SignalChange(time: 0, value: 'b1110')], 4);
      final seg = pin(const [SignalChange(time: 0, value: 'b10x0000')], 7);
      expect(
        resolveMultiplexedDigit(
          anodes: an,
          cathodes: seg,
          digit: 0,
          cursor: 10,
        ).state,
        MuxDigitState.unknown,
      );
    });

    test('a digit beyond the anode width is dark', () {
      final an = pin(const [SignalChange(time: 0, value: 'b10')], 2);
      final seg = pin(const [SignalChange(time: 0, value: 'b0000000')], 7);
      expect(
        resolveMultiplexedDigit(
          anodes: an,
          cathodes: seg,
          digit: 3,
          cursor: 10,
        ).state,
        MuxDigitState.dark,
      );
    });

    test('before the first anode value there is no value', () {
      final an = pin(const [SignalChange(time: 50, value: 'b1110')], 4);
      final seg = pin(const [SignalChange(time: 0, value: 'b0000000')], 7);
      expect(
        resolveMultiplexedDigit(
          anodes: an,
          cathodes: seg,
          digit: 0,
          cursor: 10,
        ).state,
        MuxDigitState.noValue,
      );
    });

    test('a pattern is sampled before the tick the anode moves on', () {
      // seg and an change on the same tick: the pattern at that tick
      // belongs to the next digit, never to the one that just ended.
      final an = pin(const [
        SignalChange(time: 0, value: 'b1110'),
        SignalChange(time: 10, value: 'b1101'),
      ], 4);
      final seg = pin(const [
        SignalChange(time: 0, value: 'b0011001'),
        SignalChange(time: 10, value: 'b0110000'),
      ], 7);
      expect(
        resolveMultiplexedDigit(
          anodes: an,
          cathodes: seg,
          digit: 0,
          cursor: 15,
        ),
        const MuxDigit.lit(cathodes: 0x19),
      );
    });
  });

  if (!requireWellenFfiLibrary('multiplexed seven-segment fixture')) return;

  group('resolveMultiplexedDigit on the 1 kHz "12.34" scan', () {
    late WellenProvider provider;
    late _Pins compactPins;
    late _Pins sourcePins;

    setUp(() async {
      provider = WellenProvider();
      await provider.openFile(_fixture);
      final vars = {
        for (final v in provider.findVariables(const SignalFilter()))
          v.fullPath: v,
      };
      final an = vars['top.an']!;
      final seg = vars['top.seg']!;
      final dp = vars['top.dp']!;
      for (final v in [an, seg, dp]) {
        await provider.loadSignal(v.signalRef);
      }
      MuxPinSource compact(String ref, int width) => MuxPinSource(
        history: signalHistoryFor(provider, ref) as CompactSignalHistory,
        signalWidth: width,
      );
      MuxPinSource viaSource(String ref, int width) => MuxPinSource(
        history: DataSourceSignalHistory(provider, ref),
        signalWidth: width,
      );
      expect(an.bitWidth, 4);
      expect(seg.bitWidth, 7);
      compactPins = _Pins(
        compact(an.signalRef, 4),
        compact(seg.signalRef, 7),
        compact(dp.signalRef, 1),
      );
      sourcePins = _Pins(
        viaSource(an.signalRef, 4),
        viaSource(seg.signalRef, 7),
        viaSource(dp.signalRef, 1),
      );
    });
    tearDown(() => provider.close());

    test('every digit matches the manual at every sampled cursor', () {
      expect(_mismatches(compactPins), isEmpty);
    });

    test('the transition-query path gives the same answers', () {
      expect(_mismatches(sourcePins), isEmpty);
    });

    test('signalHistoryFor uses the packed changes of a wellen source', () {
      final ref = provider
          .findVariables(const SignalFilter())
          .firstWhere((v) => v.fullPath == 'top.an')
          .signalRef;
      expect(signalHistoryFor(provider, ref), isA<CompactSignalHistory>());
    });

    test('mutation: a decoder reading the neighbouring anode fails the '
        'oracle', () {
      // Off by one: digit i reads an[i+1].
      expect(
        _mismatches(compactPins, anodeBitForDigit: (d) => (d + 1) % 4),
        isNotEmpty,
      );
      // Reversed: digit 0 taken as the leftmost anode.
      expect(
        _mismatches(compactPins, anodeBitForDigit: (d) => 3 - d),
        isNotEmpty,
      );
    });
  });
}
