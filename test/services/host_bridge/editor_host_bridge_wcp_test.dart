// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/timescale_unit.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/host_bridge/editor_host_bridge.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../../helpers/cxp_test_overrides.dart';
import '../../helpers/fake_waveform_data_source.dart';
import '../../helpers/product_telemetry_config.dart';
import '../../support/fake_host_bridge_transport.dart';

/// The WCP relay over the editor-host bridge (`crux.wcp_command`).
///
/// The claim is that a frame from the host runs the WCP dispatcher's own
/// handlers against the active tab, the same tab a WCP client over TCP acts
/// on: every assertion reads the providers those handlers write
/// (`signalGroupsProvider`, `cursorStateProvider`) or the result the handler
/// itself returned. Expected values are derived by hand from the fixture
/// below: a 1 ns timescale over ticks 0 to 1000, `top.clk` 0 then 1 at tick
/// 500, `top.data` 0x00 then 0xa5 at tick 200.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const clk = Variable(
    name: 'clk',
    varType: VarType.wire,
    direction: VarDirection.input,
    signalRef: 's_clk',
    scopePath: 'top',
    bitWidth: 1,
  );
  const data = Variable(
    name: 'data',
    varType: VarType.wire,
    direction: VarDirection.input,
    signalRef: 's_data',
    scopePath: 'top',
    bitWidth: 8,
  );

  FakeWaveformDataSource fixture({Timescale? timescale}) =>
      FakeWaveformDataSource(
        scopes: const [
          Scope(
            name: 'top',
            path: 'top',
            type: ScopeType.module,
            variables: [clk, data],
          ),
        ],
        signals: const {
          's_clk': [
            SignalChange(time: 0, value: '0'),
            SignalChange(time: 500, value: '1'),
          ],
          's_data': [
            SignalChange(time: 0, value: '00000000'),
            SignalChange(time: 200, value: '10100101'),
          ],
        },
        timescale:
            timescale ??
            const Timescale(factor: 1, unit: TimescaleUnit.nanoSeconds),
      );

  /// A root container whose active tab holds [source]: the tab the WCP
  /// handlers resolve through `tabContainerManagerProvider`, as in the app.
  ({ProviderContainer root, ProviderContainer tab}) makeContainers(
    WaveformDataSource? source,
  ) {
    final tcm = TabContainerManager(
      extraTabOverrides: <Override>[
        waveformSourceProvider.overrideWith(() => _SourceNotifier(source)),
      ],
    );
    final root = ProviderContainer(
      overrides: <Override>[
        ...cxpTestOverrides,
        productTelemetryConfig,
        appSettingsProvider.overrideWith(_FakeAppSettings.new),
        tabContainerManagerProvider.overrideWithValue(tcm),
        waveformSourceProvider.overrideWith(() => _SourceNotifier(null)),
      ],
    );
    tcm.init(root);
    addTearDown(() {
      tcm.dispose();
      root.dispose();
    });
    final tab = tcm.containerFor(root.read(activeTabIdProvider));
    return (root: root, tab: tab);
  }

  Map<String, Object?> frameOf(
    Map<String, Object?> payload, {
    String messageId = 'w1',
  }) => <String, Object?>{
    'type': kHostBridgeCxpFrameType,
    'envelope': <String, Object?>{
      'cxp_version': cxpProtocolVersion,
      'message_id': messageId,
      'from': 'vscode.host',
      'kind': kHostBridgeWcpCommandKind,
      'payload': payload,
    },
  };

  /// The payload of every frame of [kind] the bridge posted, in order.
  List<Map<String, Object?>> payloadsOf(
    FakeHostBridgeTransport transport,
    String kind,
  ) => <Map<String, Object?>>[
    for (final frame in transport.posted)
      if (frame['type'] == kHostBridgeCxpFrameType)
        if (CxpEnvelope.fromJson(frame['envelope']! as Map<String, Object?>)
            case final envelope when envelope.kind == kind)
          envelope.payload,
  ];

  Future<Map<String, Object?>> relay(
    EditorHostBridge bridge,
    FakeHostBridgeTransport transport,
    Map<String, Object?> payload, {
    String messageId = 'w1',
  }) async {
    await bridge.handleFrame(frameOf(payload, messageId: messageId));
    return payloadsOf(transport, kHostBridgeWcpResultKind).last;
  }

  EditorHostBridge startBridge(
    ProviderContainer root,
    FakeHostBridgeTransport transport,
  ) {
    final bridge = EditorHostBridge(
      ref: root.read(_refProvider),
      channel: transport,
    )..start();
    addTearDown(bridge.dispose);
    return bridge;
  }

  group('set_cursor', () {
    test('a bare tick places the primary cursor with no signal', () async {
      final (:root, :tab) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': '250',
      });

      expect(result['ok'], isTrue);
      expect(result['in_reply_to'], 'w1');
      expect(result['tick'], 250);
      expect(result.containsKey('time_reason'), isFalse);
      expect(tab.read(cursorStateProvider).primaryCursorTime, 250);
      // No signal was named, so none was added or selected.
      expect(tab.read(signalGroupsProvider).signalCount, 0);
    });

    test('a time with a unit is converted with the timescale', () async {
      // 1 ns per tick: 0.3 us is 300 ticks.
      final (:root, :tab) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': '0.3us',
      });

      expect(result['tick'], 300);
      expect(tab.read(cursorStateProvider).primaryCursorTime, 300);
    });

    test('the secondary cursor moves and the primary does not', () async {
      final (:root, :tab) = makeContainers(fixture());
      tab.read(cursorStateProvider.notifier).placePrimary(100);
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'data': <String, Object?>{'cursor': 'secondary'},
        'time': '700',
      });

      expect(result['ok'], isTrue);
      final cursor = tab.read(cursorStateProvider);
      expect(cursor.secondaryCursorTime, 700);
      expect(cursor.primaryCursorTime, 100);
    });

    test('a time past the end is clamped and says so', () async {
      final (:root, :tab) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': '5000',
      });

      expect(result['ok'], isTrue);
      expect(result['tick'], 1000);
      expect(result['time_reason'], contains('outside the open waveform'));
      expect(tab.read(cursorStateProvider).primaryCursorTime, 1000);
    });

    test('a unit on a waveform with no timescale is refused, the cursor '
        'unmoved', () async {
      final (:root, :tab) = makeContainers(
        FakeWaveformDataSource(
          scopes: const [
            Scope(
              name: 'top',
              path: 'top',
              type: ScopeType.module,
              variables: [clk],
            ),
          ],
        ),
      );
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': '50ns',
      });

      expect(result['ok'], isFalse);
      expect(result['code'], 3);
      expect(result['message'], contains('no timescale'));
      expect(tab.read(cursorStateProvider).primaryCursorTime, isNull);
    });

    test("a cursor the host placed is not announced back as the user's", () {
      // `placePrimary(fromPeer: true)`: the CXP selection emitter skips it.
      final (:root, :tab) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      return relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': '40',
      }).then((_) {
        expect(tab.read(cursorStateProvider.notifier).appliedFromPeer, isTrue);
      });
    });
  });

  group('wavecrux.getValueAt', () {
    test('reads the value at a time, converted with the timescale', () async {
      // 0.25 us is tick 250: `top.data` changed to 10100101 at 200.
      final (:root, tab: _) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'wavecrux.getValueAt',
        'data': <String, Object?>{'signal_path': 'top.data'},
        'time': '0.25us',
      });

      expect(result['ok'], isTrue);
      expect(result['tick'], 250);
      expect(result['result'], <String, Object?>{
        'signal_path': 'top.data',
        'time': 250,
        'value': '10100101',
      });
    });

    test('a time past the end is read there, not clamped', () async {
      // The last value holds after the last change.
      final (:root, tab: _) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'wavecrux.getValueAt',
        'data': <String, Object?>{'signal_path': 'top.clk'},
        'time': '9000',
      });

      expect(result['tick'], 9000);
      expect((result['result']! as Map)['value'], '1');
      expect(result.containsKey('time_reason'), isFalse);
    });

    test("a name the waveform does not hold is WCP's not-found", () async {
      final (:root, tab: _) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'wavecrux.getValueAt',
        'data': <String, Object?>{'signal_path': 'clk'},
        'time': '10',
      });

      // Exact names only: the leaf `clk` is not matched to `top.clk`.
      expect(result['ok'], isFalse);
      expect(result['code'], 6);
    });
  });

  group('the displayed list', () {
    test(
      'add_items, get_item_list and remove_items act on the active tab',
      () async {
        final (:root, :tab) = makeContainers(fixture());
        final transport = FakeHostBridgeTransport();
        final bridge = startBridge(root, transport);

        final added = await relay(bridge, transport, <String, Object?>{
          'command': 'add_items',
          'data': <String, Object?>{
            'items': ['top.clk', 'top.data'],
          },
        });
        expect(added['ok'], isTrue);
        expect(tab.read(signalGroupsProvider).signalCount, 2);

        final listed = await relay(bridge, transport, <String, Object?>{
          'command': 'get_item_list',
        }, messageId: 'w2');
        final items = ((listed['result']! as Map)['items'] as List)
            .cast<Map<String, Object?>>();
        expect(items.map((i) => i['path']), ['top.clk', 'top.data']);

        final clkId = items.firstWhere((i) => i['path'] == 'top.clk')['id'];
        final removed = await relay(bridge, transport, <String, Object?>{
          'command': 'remove_items',
          'data': <String, Object?>{
            'ids': [clkId],
          },
        }, messageId: 'w3');
        expect(removed['ok'], isTrue);
        expect(removed['result'], <String, Object?>{});
        expect(
          tab.read(signalGroupsProvider).entries.map((e) => e.signalPath),
          ['top.data'],
        );
      },
    );

    test('clear empties the viewer', () async {
      final (:root, :tab) = makeContainers(fixture());
      tab.read(signalGroupsProvider.notifier).addSignals([clk, data]);
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'clear',
      });

      expect(result['ok'], isTrue);
      expect(tab.read(signalGroupsProvider).signalCount, 0);
    });

    test(
      'wavecrux.getState reports the displayed signals and both cursors',
      () async {
        final (:root, :tab) = makeContainers(fixture());
        tab.read(signalGroupsProvider.notifier).addSignals([clk]);
        tab.read(cursorStateProvider.notifier)
          ..placePrimary(10)
          ..placeSecondary(20);
        final transport = FakeHostBridgeTransport();
        final bridge = startBridge(root, transport);

        final result = await relay(bridge, transport, <String, Object?>{
          'command': 'wavecrux.getState',
        });

        final state = result['result']! as Map;
        expect(state['is_loaded'], isTrue);
        expect(state['cursor'], 10);
        expect(state['secondary_cursor'], 20);
        expect(state['signals'], ['s_clk']);
      },
    );
  });

  group('refusals', () {
    test('a command that is not relayed is refused with WCP code 2, and '
        'nothing runs', () async {
      final (:root, :tab) = makeContainers(fixture());
      tab.read(signalGroupsProvider.notifier).addSignals([clk]);
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      for (final command in ['load', 'shutdown', 'wavecrux.saveSession']) {
        final result = await relay(bridge, transport, <String, Object?>{
          'command': command,
          'data': <String, Object?>{'source': '/tmp/x.vcd'},
        });
        expect(result['ok'], isFalse, reason: command);
        expect(result['code'], 2, reason: command);
      }
      expect(tab.read(signalGroupsProvider).signalCount, 1);
    });

    test('a time on a command that takes none is refused', () async {
      final (:root, tab: _) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'get_item_list',
        'time': '10',
      });

      expect(result['ok'], isFalse);
      expect(result['code'], 3);
    });

    test('a time outside the link grammar is refused', () async {
      final (:root, :tab) = makeContainers(fixture());
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': 'soon',
      });

      expect(result['ok'], isFalse);
      expect(result['code'], 3);
      expect(tab.read(cursorStateProvider).primaryCursorTime, isNull);
    });

    test('no waveform loaded is WCP code 5', () async {
      final (:root, tab: _) = makeContainers(null);
      final transport = FakeHostBridgeTransport();
      final bridge = startBridge(root, transport);

      final result = await relay(bridge, transport, <String, Object?>{
        'command': 'set_cursor',
        'time': '10',
      });

      expect(result['ok'], isFalse);
      expect(result['code'], 5);
    });

    test('a malformed frame is not decoded', () {
      expect(HostBridgeWcpCommand.tryFromJson(<String, Object?>{}), isNull);
      expect(
        HostBridgeWcpCommand.tryFromJson(<String, Object?>{'command': ''}),
        isNull,
      );
      expect(
        HostBridgeWcpCommand.tryFromJson(<String, Object?>{
          'command': 'set_cursor',
          'data': 'x',
        }),
        isNull,
      );
      expect(
        HostBridgeWcpCommand.tryFromJson(<String, Object?>{
          'command': 'set_cursor',
          'time': 5,
        }),
        isNull,
      );
      expect(
        HostBridgeWcpCommand.tryFromJson(<String, Object?>{
          'command': 'x' * (kHostBridgeMaxWcpCommandLength + 1),
        }),
        isNull,
      );
    });
  });

  test('the kind literals match the host side', () {
    // crux-vscode `packages/wavecrux/src/webview/wcp-relay.ts`.
    expect(kHostBridgeWcpCommandKind, 'crux.wcp_command');
    expect(kHostBridgeWcpResultKind, 'crux.wcp_result');
    expect(kHostBridgeItemAddedKind, 'crux.item_added');
    expect(kHostBridgeItemRemovedKind, 'crux.item_removed');
  });
}

final _refProvider = Provider<Ref>((ref) => ref);

class _FakeAppSettings extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async => const AppSettings();
}

class _SourceNotifier extends WaveformSourceNotifier {
  _SourceNotifier(this._source);
  final WaveformDataSource? _source;
  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}
