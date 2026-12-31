// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// integration_test/web/web_declared_ranges_test.dart
//
// On the web, the WebAssembly reader gives each variable the index range it
// is declared with, and a CXP bit or part select is read against it.
//
// `test/fixtures/cxp_signal_values/declared_ranges.vcd` declares `hi
// [15:8]`, an ascending `asc [0:7]` and `plain` with no range. Its
// `declared_ranges.expected.json` companion is derived by hand from the
// file's lines (PROVENANCE.md); the FFI reader is held to the same gold in
// `test/services/remote/cxp/cxp_signal_values_test.dart`, so both readers
// answer every select alike.
//
// Gated to web only via `skip: !kIsWeb`. Run with:
//   tool/run_web_integration_tests.sh web_declared_ranges_test

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/services/remote/cxp/cxp_signal_values.dart';
import 'package:wavecrux/services/waveform/wellen_wasm_provider.dart';

import 'web_fixture_bundle.g.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final fx in kWebRangeFixtures) {
    testWidgets(
      'WASM reader: declared ranges and the selects read against them, '
      '${fx.displayName}',
      (tester) async {
        final provider = WellenWasmProvider();
        addTearDown(provider.close);
        await provider.openBytes(fx.bytes, fx.displayName);
        final gold = fx.expected;

        final byPath = {
          for (final v in provider.findVariables(const SignalFilter()))
            v.fullPath: v,
        };
        final ranges = gold['index_ranges'] as Map<String, dynamic>;
        for (final MapEntry(key: path, value: range) in ranges.entries) {
          final pair = range as List<dynamic>?;
          expect(
            byPath[path]?.indexRange,
            pair == null
                ? isNull
                : VarIndexRange(pair[0] as int, pair[1] as int),
            reason: path,
          );
        }

        for (final request
            in (gold['requests'] as List<dynamic>)
                .cast<Map<String, dynamic>>()) {
          final values = (request['values'] as List<dynamic>)
              .cast<Map<String, dynamic>>();
          final answer = await readCxpSignalValues(
            request: RequestSignalValues(
              time: CxpTime.parse(request['time'] as String),
              elements: <ElementId>[
                for (final v in values)
                  ElementId(kind: ElementKind.net, path: v['path'] as String),
              ],
              root: request['root'] as String,
            ),
            source: provider,
          );
          expect(answer.honored, isTrue, reason: '${request['time']}');
          expect(answer.root, request['root']);
          for (var i = 0; i < values.length; i++) {
            final want = values[i];
            final got = answer.values[i];
            final at = '${request['time']} ${want['path']}';
            expect(got.path, want['path'], reason: at);
            expect(got.state, want['state'], reason: at);
            expect(got.value, want['value'], reason: at);
            expect(got.radix, want['radix'], reason: at);
            expect(got.width, want['width'], reason: at);
          }
        }
      },
      skip: !kIsWeb,
    );
  }
}
