// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';

void main() {
  group('ActiveDecoder.argbColor', () {
    const plain = ActiveDecoder(
      id: 'decoder_0',
      decoderId: 'uart',
      config: DecoderConfig(signalBindings: {'tx': 'A'}),
      instanceNumber: 1,
    );

    test('a new decoder has no color of its own', () {
      expect(plain.argbColor, isNull);
    });

    test('copyWith sets, keeps, and with an explicit null clears it', () {
      final colored = plain.copyWith(argbColor: 0xFFFF8800);
      expect(colored.argbColor, 0xFFFF8800);
      // Not passed: kept, also through an unrelated change.
      expect(colored.copyWith().argbColor, 0xFFFF8800);
      expect(colored.copyWith(instanceNumber: 2).argbColor, 0xFFFF8800);
      // Passed as null: cleared, so the row inherits again.
      expect(colored.copyWith(argbColor: null).argbColor, isNull);
    });

    test('the color is part of equality and the hash', () {
      final a = plain.copyWith(argbColor: 0xFF0000FF);
      final b = plain.copyWith(argbColor: 0xFF0000FF);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(plain));
      expect(a, isNot(plain.copyWith(argbColor: 0xFF00FF00)));
    });
  });
}
