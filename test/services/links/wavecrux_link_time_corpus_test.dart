// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/services/links/wavecrux_link.dart';

/// The corpus every implementation of the time grammar reads: CXP §9.3.3,
/// which is this link's `t`. It lives in crux-shared beside `CxpTime`, and
/// the VS Code WaveCrux extension reads it too, so the three parsers are held
/// to one set of cases. Its expected values come from the specification,
/// never from a parser; a case this file fails is a bug in the link parser.
const String _corpusPath =
    'crux-shared/packages/edacrux_cxp/test/fixtures/cxp-time/corpus.json';

/// A link that names a file and carries [t], percent-encoded.
String _link(String t) =>
    'wavecrux://open?file=%2Ftmp%2Fdump.vcd&t=${Uri.encodeComponent(t)}';

void main() {
  final file = File(_corpusPath);
  // The submodule is part of every checkout this test runs in (CI checks
  // submodules out, and the package resolves crux-shared through it), so a
  // missing corpus is a failure, never a skip.
  test('the shared corpus is present', () {
    expect(file.existsSync(), isTrue, reason: '$_corpusPath is missing');
  });
  if (!file.existsSync()) return;

  final corpus = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final unitExponents = (corpus['unitExponents']! as Map<String, Object?>)
      .cast<String, int>();
  final accepted = (corpus['accepted']! as List<Object?>)
      .cast<Map<String, Object?>>();
  final rejected = (corpus['rejected']! as List<Object?>)
      .cast<Map<String, Object?>>();
  final sameInstant = (corpus['sameInstant']! as List<Object?>)
      .map((g) => (g! as List<Object?>).cast<String>())
      .toList();

  test('the bound is the corpus bound', () {
    expect(kWaveCruxLinkMaxTimeLength, corpus['maxLength']);
    expect(accepted, isNotEmpty);
    expect(rejected, isNotEmpty);
  });

  group('accepted', () {
    for (final c in accepted) {
      final input = c['input']! as String;
      final value = c['value']! as String;
      final unit = c['unit']! as String;
      test('${jsonEncode(input)} is $value $unit', () {
        final time = parseWaveCruxLinkTime(input);
        expect(time, isNotNull);
        if (unit == 'ticks') {
          expect(time!.isTicks, isTrue);
          expect(time.mantissa, BigInt.parse(value));
        } else {
          expect(time!.isTicks, isFalse);
          expect(
            _normalise(time.mantissa, time.exponent),
            _decimal(value, unitExponents[unit]!),
          );
        }
        // And in a whole link, percent-encoded.
        final result = parseWaveCruxLink(_link(input));
        expect(result, isA<WaveCruxLinkParsed>());
        expect((result as WaveCruxLinkParsed).link.time, time);
      });
    }
  });

  group('rejected', () {
    for (final c in rejected) {
      final input = c['input']! as String;
      test('${jsonEncode(input)} (${c['reason']})', () {
        expect(parseWaveCruxLinkTime(input), isNull);
        // A whole link carrying it is refused, whichever check refuses it
        // first (a NUL is a forbidden character before it is a bad time).
        expect(parseWaveCruxLink(_link(input)), isA<WaveCruxLinkRejected>());
      });
    }
  });

  group('the same instant', () {
    for (final group in sameInstant) {
      test(group.map(jsonEncode).join(' = '), () {
        final times = [
          for (final input in group) parseWaveCruxLinkTime(input)!,
        ];
        final first = _normalise(times.first.mantissa, times.first.exponent);
        for (final time in times.skip(1)) {
          expect(_normalise(time.mantissa, time.exponent), first);
        }
      });
    }
  });
}

/// [mantissa] × 10^[exponent], with trailing zeros moved into the exponent and
/// zero written (0, 0), so two spellings of one instant compare equal.
(BigInt, int) _normalise(BigInt mantissa, int exponent) {
  if (mantissa == BigInt.zero) return (BigInt.zero, 0);
  final ten = BigInt.from(10);
  var m = mantissa;
  var e = exponent;
  while (m % ten == BigInt.zero) {
    m ~/= ten;
    e++;
  }
  return (m, e);
}

/// The decimal [value] in a unit of 10^[unitExponent] seconds, as a
/// normalised mantissa and exponent in seconds.
(BigInt, int) _decimal(String value, int unitExponent) {
  final point = value.indexOf('.');
  final fraction = point == -1 ? '' : value.substring(point + 1);
  final digits = point == -1 ? value : value.replaceFirst('.', '');
  return _normalise(BigInt.parse(digits), unitExponent - fraction.length);
}
