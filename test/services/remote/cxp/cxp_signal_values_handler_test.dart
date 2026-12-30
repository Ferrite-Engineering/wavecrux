// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The request handler's `signalValues` hook: a peer's `request_signal_values`
// answered from the trace the window has open, in the radix the canvas shows
// each signal in, with the cursor and the selection left as they were.
// Expected values from `test/fixtures/cxp_signal_values/PROVENANCE.md`.

@TestOn('vm')
library;

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/headless/wave_file_cache.dart';
import 'package:wavecrux/services/remote/cxp/cxp_signal_values.dart';
import 'package:wavecrux/services/remote/cxp/cxp_value_traces.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_binding.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_request_handler.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/wave_session/wave_queries.dart';

import '../../../helpers/cxp_test_overrides.dart';
import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

final String _fixture = p.absolute(
  'test',
  'fixtures',
  'cxp_signal_values',
  'values.vcd',
);

const PeerIdentity _netcrux = PeerIdentity(
  peerId: 'netcrux-1-1',
  productName: 'netcrux',
  productVersion: '2.1.0',
);

void main() {
  test('WaveCrux advertises that it answers values and sends its cursor', () {
    expect(
      kWaveCruxCxpBinding.advertisedCapabilities,
      containsAll(<String>[
        CxpMessageKind.requestSignalValues,
        CxpMessageKind.notifyCursor,
      ]),
    );
  });

  if (!requireWellenFfiLibrary('cxp signal values handler')) return;

  late WaveFile wave;

  setUpAll(() async => wave = await openWithWellen(_fixture));
  tearDownAll(() => wave.close());

  ProviderContainer makeContainer({bool loaded = true}) => ProviderContainer(
    overrides: [
      ...cxpTestOverrides,
      productTelemetryConfig,
      waveformSourceProvider.overrideWith(
        () => _PreloadedSourceNotifier(loaded ? wave.source : null),
      ),
    ],
  );

  RequestSignalValues ask(
    List<String> paths, {
    String time = '10ns',
    String? traceId,
    String? designId,
  }) => RequestSignalValues(
    time: CxpTime.parse(time),
    elements: <ElementId>[
      for (final path in paths) ElementId(kind: ElementKind.net, path: path),
    ],
    traceId: traceId,
    designId: designId,
    radixHint: 'hex',
  );

  test('answers from the open trace, names it, and changes nothing the user '
      'sees', () async {
    final container = makeContainer();
    addTearDown(container.dispose);
    // Held, as the canvas holds it: an unwatched cursor is disposed.
    final cursorSub = container.listen(cursorStateProvider, (_, _) {});
    addTearDown(cursorSub.close);
    container.read(cursorStateProvider.notifier).placePrimary(20);
    container.read(selectedSignalProvider.notifier).select('none');
    final handler = WaveCruxCxpRequestHandler(container.read(_refProvider));

    final result = await handler.signalValues(
      ask(<String>['top.data', 'top.bus', 'top.nope']),
      _netcrux,
    );

    expect(result.honored, isTrue);
    expect(result.time, CxpTime.parse('10ns'));
    expect(result.root, 'tb.dut');
    expect(
      result.traceId,
      cxpTraceIdFor(container.read(activeTabIdProvider).value, _fixture),
    );
    expect(
      result.values.map((v) => (v.path, v.state, v.value)).toList(),
      <(String, String, String?)>[
        ('top.data', 'x', 'x6'),
        ('top.bus', 'x', 'x'),
        ('top.nope', 'unknown_path', null),
      ],
    );
    expect(container.read(cursorStateProvider).primaryCursorTime, 20);
    expect(container.read(selectedSignalProvider), 'none');
  });

  test('a signal on the canvas goes in the radix it is shown in', () async {
    final container = makeContainer();
    addTearDown(container.dispose);
    final data = WaveSignalIndex(wave.source.rootScopes).byPath['tb.dut.data']!;
    container.read(signalGroupsProvider.notifier)
      ..addSignals([data])
      ..setSignalFormatByRef(data.signalRef, DisplayFormat.binary);
    final handler = WaveCruxCxpRequestHandler(container.read(_refProvider));

    final result = await handler.signalValues(
      ask(<String>['top.data'], time: '0ns'),
      _netcrux,
    );

    expect(result.values.single.radix, 'binary');
    expect(result.values.single.value, '10100101');
  });

  test('a trace_id or design_id that names no open trace is declined, and '
      'so is a request with no trace open', () async {
    final container = makeContainer();
    addTearDown(container.dispose);
    final handler = WaveCruxCxpRequestHandler(container.read(_refProvider));

    final stale = await handler.signalValues(
      ask(<String>['top.data'], traceId: 'tab-gone-00000000'),
      _netcrux,
    );
    expect(stale.honored, isFalse);
    expect(stale.reason, kCxpValuesTraceClosedReason);

    final otherDesign = await handler.signalValues(
      ask(<String>['top.data'], designId: 'not-this-design'),
      _netcrux,
    );
    expect(otherDesign.reason, kCxpValuesNoDesignTraceReason);

    final sameDesign = await handler.signalValues(
      ask(<String>['top.data'], designId: cxpDesignIdForPath(_fixture)),
      _netcrux,
    );
    expect(sameDesign.honored, isTrue);

    final empty = makeContainer(loaded: false);
    addTearDown(empty.dispose);
    final none = await WaveCruxCxpRequestHandler(
      empty.read(_refProvider),
    ).signalValues(ask(<String>['top.data']), _netcrux);
    expect(none.reason, kCxpValuesNoTraceReason);
  });
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

class _PreloadedSourceNotifier extends WaveformSourceNotifier {
  _PreloadedSourceNotifier(this._source);
  final WaveformDataSource? _source;
  @override
  AsyncValue<WaveformDataSource> build() {
    final source = _source;
    if (source == null) return const AsyncLoading();
    currentFilePath = _fixture;
    return AsyncData(source);
  }
}
