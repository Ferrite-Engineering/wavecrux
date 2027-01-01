// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Batched signal loading in the web provider: loadSignal calls that arrive
// together become one WASM load call, and the compact change lists the module
// hands back are read as it wrote them.
//
// The WASM module is not served to `flutter test --platform chrome`, so a fake
// stands in at `globalThis.waveCruxWellen` with the shape of the wasm-bindgen
// handle; its lists are written out here. The same provider against the real
// module is integration_test/web/web_batch_load_test.dart, and the module's
// own lists are tested in native/wellen_wasm.
//
// Runs under `tool/run_web_widget_tests.sh`.

@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/wellen_wasm_provider.dart';

/// One signal's list as `signalChangesCompact` returns it.
typedef _List = ({
  List<double> times,
  List<int>? offsets,
  int width,
  String values,
});

const _lists = <int, _List>{
  // A clock.
  1: (times: [0, 5, 10], offsets: null, width: 1, values: '010'),
  // A 4-bit bus with an unknown bit.
  2: (times: [0, 10], offsets: null, width: 4, values: '00001x00'),
  // A real: the widths differ.
  3: (times: [0, 10], offsets: [0, 3, 8], width: -1, values: '1.510.25'),
};

class _FakeModule {
  final loads = <List<int>>[];
  final unloaded = <int>[];

  void install() {
    final loader = JSObject()
      ..setProperty(
        'ensureReady'.toJS,
        (() => Future<JSAny?>.value().toJS).toJS,
      )
      ..setProperty('abiVersion'.toJS, (() => 3.toJS).toJS)
      ..setProperty(
        'createWaveform'.toJS,
        ((JSString name, JSUint8Array bytes) => _handle()).toJS,
      );
    globalContext.setProperty('waveCruxWellen'.toJS, loader);
  }

  JSObject _handle() {
    JSAny? number(int v) => v.toJS;
    JSString empty() => ''.toJS;
    return JSObject()
      ..setProperty('free'.toJS, (() {}).toJS)
      ..setProperty('fileFormat'.toJS, (() => number(1)).toJS)
      ..setProperty('timeEnd'.toJS, (() => number(10)).toJS)
      ..setProperty('date'.toJS, empty.toJS)
      ..setProperty('version'.toJS, empty.toJS)
      ..setProperty('timescale'.toJS, (() => null).toJS)
      ..setProperty('numScopes'.toJS, (() => number(0)).toJS)
      ..setProperty('numVars'.toJS, (() => number(0)).toJS)
      ..setProperty('loadCallCount'.toJS, (() => number(loads.length)).toJS)
      ..setProperty(
        'loadSignals'.toJS,
        ((JSUint32Array refs) {
          final asked = refs.toDart.toList();
          loads.add(asked);
          return Uint32List.fromList([
            for (final r in asked)
              if (!_lists.containsKey(r)) r,
          ]).toJS;
        }).toJS,
      )
      ..setProperty(
        'signalChangesCompact'.toJS,
        ((JSNumber ref, JSNumber end) {
          final list = _lists[ref.toDartInt]!;
          final offsets = list.offsets;
          return JSObject()
            ..setProperty(
              'times'.toJS,
              Float64List.fromList(list.times).toJS,
            )
            ..setProperty(
              'offsets'.toJS,
              offsets == null ? null : Uint32List.fromList(offsets).toJS,
            )
            ..setProperty('width'.toJS, list.width.toJS)
            ..setProperty(
              'values'.toJS,
              Uint8List.fromList(list.values.codeUnits).toJS,
            );
        }).toJS,
      )
      ..setProperty(
        'unloadSignal'.toJS,
        ((JSNumber ref) => unloaded.add(ref.toDartInt)).toJS,
      );
  }
}

List<(int, String)> _pairs(List<SignalChange> changes) => [
  for (final c in changes) (c.time, c.value),
];

void main() {
  late _FakeModule module;
  late WellenWasmProvider provider;

  setUp(() async {
    WellenWasmProvider.resetInitForTests();
    module = _FakeModule()..install();
    provider = WellenWasmProvider();
    await provider.openBytes(Uint8List(0), 'fake.vcd');
  });

  tearDown(() {
    provider.close();
    WellenWasmProvider.resetInitForTests();
    globalContext.delete('waveCruxWellen'.toJS);
  });

  test('signals asked for together make one WASM load call', () async {
    expect(provider, isA<BatchSignalSource>());
    await Future.wait([
      provider.loadSignal('1'),
      provider.loadSignal('2'),
      provider.loadSignal('1'),
      provider.loadSignals(['3']),
    ]);
    expect(module.loads, [
      [1, 2, 3],
    ]);
    expect(provider.debugWasmLoadCallCount(), 1);
    expect(module.unloaded, [1, 2, 3], reason: 'the Dart copy answers now');

    expect(_pairs(provider.changesInRange('1', 0, 11)), [
      (0, '0'),
      (5, '1'),
      (10, '0'),
    ]);
    expect(_pairs(provider.changesInRange('2', 0, 11)), [
      (0, '0000'),
      (10, '1x00'),
    ]);
    expect(_pairs(provider.changesInRange('3', 0, 11)), [
      (0, '1.5'),
      (10, '10.25'),
    ]);
    expect(provider.compactChangesFor('2')!.valueOffsets, isNull);
    expect(provider.compactChangesFor('2')!.xChangeIndex, [1]);
    expect(provider.compactChangesFor('3')!.valueOffsets, [0, 3, 8]);
    expect(
      _pairs(provider.changesForDisplay('2', 0, 11, ticksPerColumn: 100)),
      [(0, '0000'), (10, '1x00')],
    );

    // Loaded signals cost no further call.
    await provider.loadSignal('2');
    expect(module.loads, hasLength(1));
  });

  test('an unknown ref fails alone; the rest of its batch loads', () async {
    final outcomes = await Future.wait([
      for (final r in ['1', '99', '2'])
        provider
            .loadSignal(r)
            .then<Object?>((_) => null, onError: (Object e) => e),
    ]);
    expect(outcomes[0], isNull);
    expect(outcomes[1], isA<Exception>());
    expect(outcomes[2], isNull);
    expect(provider.isSignalLoaded('99'), isFalse);
    expect(provider.isSignalLoaded('2'), isTrue);
  });

  test('a ref outside u32 is refused, not truncated', () async {
    await expectLater(
      provider.loadSignal('4294967297'),
      throwsArgumentError,
    );
    await expectLater(provider.loadSignal('-1'), throwsArgumentError);
    expect(module.loads, isEmpty);
  });

  test('closing before the batch runs cancels it', () async {
    final load = expectLater(
      provider.loadSignal('1'),
      throwsA(isA<SignalLoadCancelledException>()),
    );
    provider.close();
    await load;
    await Future<void>.delayed(Duration.zero);
    expect(module.loads, isEmpty);
  });
}
