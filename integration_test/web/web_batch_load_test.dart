// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// integration_test/web/web_batch_load_test.dart
//
// On the web, signals asked for together load with one WebAssembly call, and
// their values are the ones loading each signal on its own gives.
//
// Gated to web only via `skip: !kIsWeb`. Run with:
//   tool/run_web_integration_tests.sh web_batch_load_test

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/services/waveform/wellen_wasm_provider.dart';

import 'web_fixture_bundle.g.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final fx in kWebFixtures) {
    testWidgets(
      'WASM batch load equals the per-signal path — ${fx.format} ${fx.name}',
      (tester) async {
        final batched = WellenWasmProvider();
        final single = WellenWasmProvider();
        addTearDown(batched.close);
        addTearDown(single.close);
        await batched.openBytes(fx.bytes, fx.displayName);
        await single.openBytes(fx.bytes, fx.displayName);

        final refs = {
          for (final v in batched.findVariables(const SignalFilter()))
            v.signalRef,
        }.toList();
        expect(refs, isNotEmpty);

        await batched.loadSignals(refs);
        expect(batched.debugWasmLoadCallCount(), 1, reason: fx.displayName);
        for (final ref in refs) {
          await single.loadSignal(ref);
        }
        expect(single.debugWasmLoadCallCount(), refs.length);

        for (final ref in refs) {
          final end = batched.endTime + 1;
          expect(
            batched.changesInRange(ref, 0, end),
            single.changesInRange(ref, 0, end),
            reason: '${fx.displayName} ref $ref',
          );
        }
      },
      skip: !kIsWeb,
    );
  }
}
