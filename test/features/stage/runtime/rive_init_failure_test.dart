// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter_test/flutter_test.dart';
import 'package:rive/rive.dart' as rive;
import 'package:wavecrux/features/stage/runtime/custom_stage_widget_runtime_descriptor.dart';
import 'package:wavecrux/features/stage/runtime/rive_runtime_state_machine_host.dart';

void main() {
  group('riveInitFailureFor (rive 0.15 RiveNativeInit mapping)', () {
    test('Ready lets the decode proceed', () {
      expect(riveInitFailureFor(const rive.RiveNativeReady()), isNull);
    });

    test('RendererUnavailable lets the decode proceed (Factory.flutter)', () {
      expect(
        riveInitFailureFor(const rive.RiveRendererUnavailable('no GPU')),
        isNull,
      );
    });

    test('InitFailed refuses with the generic kind and the Rive message', () {
      final failure = riveInitFailureFor(
        rive.RiveNativeInitFailed(
          'library missing: libfoo',
          StateError('x'),
          StackTrace.empty,
        ),
      );
      expect(failure, isNotNull);
      expect(
        failure!.userMessageKey,
        StageWidgetRuntimeFailureKind.generic,
      );
      expect(failure.diagnostic, contains('library missing: libfoo'));
      expect(failure.diagnostic, contains('RiveNative failed to initialize'));
    });
  });
}
