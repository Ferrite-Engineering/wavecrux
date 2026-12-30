// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/config_param.dart';

void main() {
  group('ConfigParam', () {
    test('basic equality + hashCode honor every field', () {
      const a = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 42,
      );
      const b = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 42,
      );
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
    });

    test('different ids produce different instances', () {
      const a = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 0,
      );
      const b = ConfigParam(
        id: 'y',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 0,
      );
      expect(a, isNot(equals(b)));
    });

    test('isVisibleIn returns true when no predicate is set', () {
      const p = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.toggle,
        defaultValue: true,
      );
      expect(p.isVisibleIn(const {}), isTrue);
      expect(p.isVisibleIn(const {'x': false}), isTrue);
    });

    test('isVisibleIn matches the predicate against a stored value', () {
      const p = ConfigParam(
        id: 'stereoDisplay',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'stacked',
        visibleWhenKey: 'channelMode',
        visibleWhenValue: 'stereo',
      );
      // No value set: predicate fails (stored != 'stereo').
      expect(p.isVisibleIn(const {}), isFalse);
      // Mismatched value: predicate fails.
      expect(p.isVisibleIn(const {'channelMode': 'mono'}), isFalse);
      // Matching value: predicate passes.
      expect(p.isVisibleIn(const {'channelMode': 'stereo'}), isTrue);
    });

    test(
      'isVisibleIn matches OR-of-values when visibleWhenValues is set',
      () {
        const p = ConfigParam(
          id: 'channelWidth',
          labelKey: 'lbl',
          type: ConfigParamType.enumChoice,
          defaultValue: 'pwm1Bit',
          visibleWhenKey: 'mode',
          visibleWhenValues: {'direct3Channel', 'direct4ChannelWithIntensity'},
        );
        // No value set: predicate fails (stored value not in the set).
        expect(p.isVisibleIn(const {}), isFalse);
        // Either member of the set passes.
        expect(p.isVisibleIn(const {'mode': 'direct3Channel'}), isTrue);
        expect(
          p.isVisibleIn(const {'mode': 'direct4ChannelWithIntensity'}),
          isTrue,
        );
        // A value outside the set fails.
        expect(p.isVisibleIn(const {'mode': 'addressableStrip'}), isFalse);
      },
    );

    test(
      'constructing with both visibleWhenValue and visibleWhenValues asserts',
      () {
        expect(
          () => ConfigParam(
            id: 'x',
            labelKey: 'lbl',
            type: ConfigParamType.enumChoice,
            defaultValue: 'a',
            visibleWhenKey: 'mode',
            visibleWhenValue: 'a',
            visibleWhenValues: const {'a', 'b'},
          ),
          throwsA(isA<AssertionError>()),
        );
      },
    );

    test('visibleWhenValues participates in equality regardless of the '
        "set literal's insertion order", () {
      const a = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'a',
        visibleWhenKey: 'mode',
        visibleWhenValues: {'a', 'b'},
      );
      const b = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'a',
        visibleWhenKey: 'mode',
        visibleWhenValues: {'b', 'a'},
      );
      const c = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'a',
        visibleWhenKey: 'mode',
        visibleWhenValues: {'a', 'c'},
      );
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });

    test('choices list participates in equality', () {
      const a = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'a',
        choices: [
          ConfigParamChoice(id: 'a', labelKey: 'a.lbl'),
          ConfigParamChoice(id: 'b', labelKey: 'b.lbl'),
        ],
      );
      const b = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'a',
        choices: [
          ConfigParamChoice(id: 'a', labelKey: 'a.lbl'),
          ConfigParamChoice(id: 'b', labelKey: 'b.lbl'),
        ],
      );
      const c = ConfigParam(
        id: 'x',
        labelKey: 'lbl',
        type: ConfigParamType.enumChoice,
        defaultValue: 'a',
        choices: [
          ConfigParamChoice(id: 'a', labelKey: 'a.lbl'),
        ],
      );
      expect(a, equals(b));
      expect(a, isNot(equals(c)));
    });
  });

  group('ConfigParam presets', () {
    const rate = ConfigParam(
      id: 'sampleRateHz',
      labelKey: 'lbl',
      type: ConfigParamType.integer,
      defaultValue: 16000,
      min: 1,
      max: 1000000000,
      presets: [
        ConfigParamPreset(value: 8000, labelKey: 'p8k'),
        ConfigParamPreset(value: 22050, labelKey: 'p22k'),
        ConfigParamPreset(value: 48000, labelKey: 'p48k'),
      ],
    );

    test('presets participate in equality and hashCode', () {
      const same = ConfigParam(
        id: 'sampleRateHz',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 16000,
        min: 1,
        max: 1000000000,
        presets: [
          ConfigParamPreset(value: 8000, labelKey: 'p8k'),
          ConfigParamPreset(value: 22050, labelKey: 'p22k'),
          ConfigParamPreset(value: 48000, labelKey: 'p48k'),
        ],
      );
      const fewer = ConfigParam(
        id: 'sampleRateHz',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 16000,
        min: 1,
        max: 1000000000,
        presets: [ConfigParamPreset(value: 8000, labelKey: 'p8k')],
      );
      const none = ConfigParam(
        id: 'sampleRateHz',
        labelKey: 'lbl',
        type: ConfigParamType.integer,
        defaultValue: 16000,
        min: 1,
        max: 1000000000,
      );
      expect(rate, equals(same));
      expect(rate.hashCode, equals(same.hashCode));
      expect(rate, isNot(equals(fewer)));
      expect(rate, isNot(equals(none)));
    });

    test('presets on a non-numeric param assert', () {
      expect(
        () => ConfigParam(
          id: 'x',
          labelKey: 'lbl',
          type: ConfigParamType.enumChoice,
          defaultValue: 'a',
          presets: const [ConfigParamPreset(value: 1, labelKey: 'one')],
        ),
        throwsA(isA<AssertionError>()),
      );
    });

    test('presetFor finds the preset whose value equals the live value', () {
      expect(rate.presetFor(22050)?.labelKey, 'p22k');
      expect(rate.presetFor(24107), isNull);
      expect(rate.presetFor(null), isNull);
    });

    test('ConfigParamPreset equality + hashCode', () {
      const a = ConfigParamPreset(value: 8000, labelKey: 'p8k');
      const b = ConfigParamPreset(value: 8000, labelKey: 'p8k');
      const c = ConfigParamPreset(value: 16000, labelKey: 'p8k');
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });
  });

  group('ConfigParam.parseEntry', () {
    const rate = ConfigParam(
      id: 'sampleRateHz',
      labelKey: 'lbl',
      type: ConfigParamType.integer,
      defaultValue: 16000,
      min: 1,
      max: 1000000000,
    );
    const floor = ConfigParam(
      id: 'floorDb',
      labelKey: 'lbl',
      type: ConfigParamType.decimal,
      defaultValue: -80.0,
      min: -120,
      max: -20,
    );
    const unbounded = ConfigParam(
      id: 'count',
      labelKey: 'lbl',
      type: ConfigParamType.integer,
      defaultValue: 0,
    );

    test('an integer in range is valid and stored as an int', () {
      final r = rate.parseEntry('24107');
      expect(r.error, isNull);
      expect(r.value, 24107);
      expect(r.value, isA<int>());
    });

    test('the bounds themselves are valid (inclusive)', () {
      expect(rate.parseEntry('1').value, 1);
      expect(rate.parseEntry('1000000000').value, 1000000000);
      expect(floor.parseEntry('-120').value, -120.0);
      expect(floor.parseEntry('-20').value, -20.0);
    });

    test('surrounding whitespace is ignored', () {
      expect(rate.parseEntry(' 48000 ').value, 48000);
    });

    test('empty input is not a number and has no value', () {
      final r = rate.parseEntry('');
      expect(r.value, isNull);
      expect(r.error, ConfigEntryError.notANumber);
    });

    test('a non-integer for an integer param is not a number', () {
      for (final raw in const ['24107.5', 'abc', '-', '1e3']) {
        final r = rate.parseEntry(raw);
        expect(r.value, isNull, reason: raw);
        expect(r.error, ConfigEntryError.notANumber, reason: raw);
      }
    });

    test('below min and above max are rejected, never clamped', () {
      final low = rate.parseEntry('0');
      expect(low.value, isNull);
      expect(low.error, ConfigEntryError.belowMin);
      final negative = rate.parseEntry('-5');
      expect(negative.error, ConfigEntryError.belowMin);
      final high = rate.parseEntry('1000000001');
      expect(high.value, isNull);
      expect(high.error, ConfigEntryError.aboveMax);
      expect(floor.parseEntry('-120.5').error, ConfigEntryError.belowMin);
      expect(floor.parseEntry('-19.9').error, ConfigEntryError.aboveMax);
    });

    test('a whole number too long for an int is past the bound, not '
        'malformed', () {
      // 2^63 - 1 = 9223372036854775807 is the largest int on the VM; these
      // have 20 digits, so int.tryParse returns null for them there.
      expect(
        rate.parseEntry('99999999999999999999').error,
        ConfigEntryError.aboveMax,
      );
      expect(
        rate.parseEntry('-99999999999999999999').error,
        ConfigEntryError.belowMin,
      );
      expect(rate.parseEntry('99999999999999999999').value, isNull);
      // Without a bound there is no message to give but "not a number":
      // the value cannot be stored either way.
      expect(
        unbounded.parseEntry('99999999999999999999').error,
        ConfigEntryError.notANumber,
      );
      // A decimal past the double range (10^400 parses as infinity).
      final huge = '1${'0' * 400}';
      expect(floor.parseEntry(huge).error, ConfigEntryError.aboveMax);
      expect(floor.parseEntry('-$huge').error, ConfigEntryError.belowMin);
    });

    test('boundsError names the side a stored value lies past', () {
      expect(rate.boundsError(0), ConfigEntryError.belowMin);
      expect(rate.boundsError(2000000000), ConfigEntryError.aboveMax);
      expect(rate.boundsError(1), isNull);
      expect(rate.boundsError(1000000000), isNull);
      expect(unbounded.boundsError(-7), isNull);
      expect(floor.boundsError(-120.5), ConfigEntryError.belowMin);
    });

    test('a decimal param parses to a double', () {
      final r = floor.parseEntry('-62.5');
      expect(r.error, isNull);
      expect(r.value, -62.5);
      expect(r.value, isA<double>());
    });

    test('a decimal param rejects non-finite input', () {
      expect(floor.parseEntry('NaN').error, ConfigEntryError.notANumber);
      expect(
        floor.parseEntry('Infinity').error,
        ConfigEntryError.notANumber,
      );
    });

    test('an unbounded param accepts any integer', () {
      expect(unbounded.parseEntry('-7').value, -7);
      expect(unbounded.parseEntry('123456789').value, 123456789);
    });
  });

  group('ConfigParam.readNumber', () {
    const rate = ConfigParam(
      id: 'sampleRateHz',
      labelKey: 'lbl',
      type: ConfigParamType.integer,
      defaultValue: 16000,
    );
    const floor = ConfigParam(
      id: 'floorDb',
      labelKey: 'lbl',
      type: ConfigParamType.decimal,
      defaultValue: -80.0,
    );

    test('reads an int and a double as stored', () {
      expect(rate.readNumber(24107), 24107);
      expect(floor.readNumber(-62.5), -62.5);
    });

    test('reads a legacy String choice id (an old enumChoice session)', () {
      expect(rate.readNumber('22050'), 22050);
      expect(rate.readNumber('22050'), isA<int>());
      expect(floor.readNumber('-62.5'), -62.5);
    });

    test('an integer param reads a whole double as an int', () {
      expect(rate.readNumber(48000.0), 48000);
      expect(rate.readNumber(48000.0), isA<int>());
    });

    test('anything else reads as null', () {
      expect(rate.readNumber(null), isNull);
      expect(rate.readNumber('not-a-number'), isNull);
      expect(rate.readNumber(true), isNull);
      expect(rate.readNumber(48000.5), isNull);
    });
  });

  group('ConfigParamGroup', () {
    test('equality + hashCode', () {
      const a = ConfigParamGroup(id: 'fft', labelKey: 'fft.lbl');
      const b = ConfigParamGroup(id: 'fft', labelKey: 'fft.lbl');
      const c = ConfigParamGroup(id: 'audio', labelKey: 'fft.lbl');
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });
  });

  group('ConfigParamChoice', () {
    test('equality + hashCode', () {
      const a = ConfigParamChoice(id: 'hann', labelKey: 'hann.lbl');
      const b = ConfigParamChoice(id: 'hann', labelKey: 'hann.lbl');
      const c = ConfigParamChoice(id: 'hamming', labelKey: 'hann.lbl');
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
    });
  });
}
