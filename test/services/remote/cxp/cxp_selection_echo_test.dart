// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/cxp/cxp_selection_emitter.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_binding.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_request_handler.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';

import '../../../helpers/product_telemetry_config.dart';
import '../../../support/fake_waveform_source.dart';

/// A selection WaveCrux applies because a peer asked for it is not sent back
/// out as WaveCrux's own. With "Broadcast selection automatically" on in two
/// apps that both echoed what they received, a cross-probe of a timing path
/// (two registers) bounced between them without end, hundreds of messages a
/// second each way.
///
/// The inbound side runs through [WaveCruxCxpRequestHandler], the object the
/// CXP runtime calls for every peer message; the outbound side is the real
/// [CxpSelectionEmitter] with a recording sink.
void main() {
  // The reference trace: `top.clk` has the opaque ref `s_clk`, `top.data`
  // has `s_data`; 0 to 40 ns on a 1 ns timescale.
  const clkRef = 's_clk';
  const peer = PeerIdentity(
    peerId: 'netcrux-4242-1',
    productName: 'netcrux',
    productVersion: '1.2.1',
  );

  late ProviderContainer container;
  late List<NotifySelection> sent;
  late WaveCruxCxpRequestHandler handler;

  setUp(() {
    container = ProviderContainer(
      overrides: [
        cruxCxpProductBindingProvider.overrideWithValue(kWaveCruxCxpBinding),
        cruxCxpTransportAvailableProvider.overrideWithValue(false),
        // Broadcast on, as in the report; no dock bounce in a test.
        cruxCxpLaunchSettingsProvider.overrideWithValue(
          const CruxCxpSettings(
            enabled: false,
            port: 54322,
            requestAttention: false,
          ),
        ),
        productTelemetryConfig,
        waveformSourceProvider.overrideWith(
          () => _PreloadedSourceNotifier(FakeWaveformSource.reference()),
        ),
      ],
    );
    addTearDown(container.dispose);
    sent = <NotifySelection>[];
    final emitter = CxpSelectionEmitter(
      ref: container.read(_refProvider),
      sink: (message, {summary}) {
        if (message is NotifySelection) sent.add(message);
      },
      cursorDebounce: const Duration(milliseconds: 40),
    )..start();
    addTearDown(emitter.dispose);
    handler = WaveCruxCxpRequestHandler(container.read(_refProvider));
  });

  /// Lets the fire-and-forget live highlight of an inbound selection, and any
  /// debounced cursor broadcast, run to completion.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 150));

  String? focus() => container.read(selectedSignalProvider);

  group('an inbound notify_selection', () {
    test('moves the focus and sends nothing back', () async {
      handler.selection(
        const NotifySelection(
          elements: [ElementId(kind: ElementKind.net, path: 'dut.clk')],
        ),
        peer,
      );
      await settle();

      expect(focus(), clkRef);
      expect(sent, isEmpty);
    });

    test('of a two-register timing path sends nothing back', () async {
      // What a worst-path cross-probe hands on: start and end register.
      handler.selection(
        const NotifySelection(
          elements: [
            ElementId(kind: ElementKind.net, path: 'dut.data'),
            ElementId(kind: ElementKind.net, path: 'dut.clk'),
          ],
        ),
        peer,
      );
      await settle();
      // A second path from the same peer moves the focus again.
      handler.selection(
        const NotifySelection(
          elements: [
            ElementId(kind: ElementKind.net, path: 'dut.clk'),
            ElementId(kind: ElementKind.net, path: 'dut.data'),
          ],
        ),
        peer,
      );
      await settle();

      expect(focus(), clkRef);
      expect(sent, isEmpty);
    });
  });

  group('an inbound request_highlight', () {
    test('moves the focus and the cursor and sends nothing back', () async {
      final result = await handler.highlight(
        const RequestHighlight(
          element: ElementId(kind: ElementKind.signal, path: 'top.data'),
          metadata: <String, Object?>{'crux.time_ps': 20000},
        ),
        peer,
      );
      await settle();

      expect(result.honored, isTrue);
      expect(focus(), 's_data');
      expect(container.read(cursorStateProvider).primaryCursorTime, 20);
      expect(sent, isEmpty);
    });
  });

  group('a user selection after an inbound one', () {
    test('of the same signal still goes out', () async {
      handler.selection(
        const NotifySelection(
          elements: [ElementId(kind: ElementKind.net, path: 'dut.clk')],
        ),
        peer,
      );
      await settle();
      expect(sent, isEmpty);

      // The signal-list row click writes the focus this way.
      container
          .read(selectedSignalProvider.notifier)
          .select(clkRef, notifyIfUnchanged: true);

      expect(sent, hasLength(1));
      expect(sent.single.elements.single.path, 'top.clk');
    });

    test('of another signal still goes out', () async {
      handler.selection(
        const NotifySelection(
          elements: [ElementId(kind: ElementKind.net, path: 'dut.clk')],
        ),
        peer,
      );
      await settle();

      container.read(selectedSignalProvider.notifier).select('s_data');

      expect(sent, hasLength(1));
      expect(sent.single.elements.single.path, 'top.data');
    });

    test('a cursor move by the user still goes out', () async {
      await handler.highlight(
        const RequestHighlight(
          element: ElementId(kind: ElementKind.signal, path: 'top.data'),
          metadata: <String, Object?>{'crux.time_ps': 20000},
        ),
        peer,
      );
      await settle();
      expect(sent, isEmpty);

      container.read(cursorStateProvider.notifier).placePrimary(30);
      await settle();

      expect(sent, hasLength(1));
      expect(sent.single.elements.single.path, 'top.data');
      expect(sent.single.metadata['wavecrux.cursor_time_fs'], 30);
    });
  });

  test('a peer placement drops a pending broadcast of an earlier user move, '
      'which it replaced', () async {
    container.read(selectedSignalProvider.notifier).select(clkRef);
    expect(sent, hasLength(1));
    // The user scrubs, and before the debounce fires a peer places the
    // cursor elsewhere.
    container.read(cursorStateProvider.notifier).placePrimary(5);
    await handler.highlight(
      const RequestHighlight(
        element: ElementId(kind: ElementKind.signal, path: 'top.clk'),
        metadata: <String, Object?>{'crux.time_ps': 30000},
      ),
      peer,
    );
    await settle();

    expect(container.read(cursorStateProvider).primaryCursorTime, 30);
    expect(sent, hasLength(1));
  });
}

final _refProvider = Provider<Ref>((ref) => ref);

class _PreloadedSourceNotifier extends WaveformSourceNotifier {
  _PreloadedSourceNotifier(this._source);
  final WaveformDataSource _source;
  @override
  AsyncValue<WaveformDataSource> build() => AsyncData(_source);
}
