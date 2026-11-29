// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's decoder commands on a real dump: `wavecrux.addDecoder`,
// `wavecrux.configureDecoder`, `wavecrux.getTransactions`,
// `wavecrux.removeDecoder` and `wavecrux.listDecoders`, driven over a socket
// against the app's own providers. The expected transactions are the
// fixture's own `uart_basic.expected_transactions.json`, worked by hand from
// `uart_basic.vcd` (1 Mbaud, 8N1, 1 ns ticks): TX "Hi" from 1000 to 21000,
// TX 0x55 with a framing error from 32000 to 42000, RX "OK" from 35000 to
// 55000. The transaction table's own export is the second oracle.

@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crux_license/crux_license.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/decoders/providers/transaction_table_provider.dart';
import 'package:wavecrux/features/decoders/widgets/transaction_table_panel.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/uart_decoder.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/remote/wcp_server.dart';

import '../../helpers/wcp_test_app.dart';
import '../../helpers/wellen_ffi_library_gate.dart';

final String uartBasic = p.absolute(
  'test',
  'fixtures',
  'protocol',
  'uart',
  'generated',
  'uart_basic.vcd',
);

/// `uart_basic.expected_transactions.json` in the shape
/// `wavecrux.getTransactions` gives a transaction.
List<Map<String, Object?>> expectedUartBasic() {
  final raw =
      jsonDecode(
            File(
              p.absolute(
                'test',
                'fixtures',
                'protocol',
                'uart',
                'generated',
                'uart_basic.expected_transactions.json',
              ),
            ).readAsStringSync(),
          )
          as List<dynamic>;
  return [
    for (final t in raw.cast<Map<String, dynamic>>())
      {
        'start': t['startTime'],
        'end': t['endTime'],
        'label': t['label'],
        'is_error': t['isError'],
        'error_message': t['errorMessage'],
        'fields': t['fields'],
      },
  ];
}

List<Map<String, dynamic>> _txs(Map<String, dynamic> reply) =>
    (reply['transactions'] as List).cast<Map<String, dynamic>>();

Map<String, dynamic> _row(Map<String, dynamic> reply, String name) =>
    (reply['bindings'] as List).cast<Map<String, dynamic>>().singleWhere(
      (b) => b['name'] == name,
    );

DecodedTransaction _tx(int start) =>
    DecodedTransaction(startTime: start, endTime: start + 1, label: '$start');

// ── the tiling oracle ─────────────────────────────────────────────────────────

typedef _Range = List<int> Function(int start, int end);

/// What goes wrong when [range] answers two ranges that meet at a tick:
/// every split of `[0, last)` into `[0, e)` and `[e, last)` must give the
/// starts of `[0, last)`, each once. A range that drops a transaction starting
/// exactly at its `from` loses the one at the seam.
List<String> _tilingFaults(_Range range, int last) {
  final whole = range(0, last);
  return [
    for (var e = 0; e <= last; e++)
      if (!_same([...range(0, e), ...range(e, last)], whole))
        'split at $e: ${[...range(0, e), ...range(e, last)]}, not $whole',
  ];
}

bool _same(List<int> a, List<int> b) => jsonEncode(a) == jsonEncode(b);

void main() {
  group('wcpTransactionsInRange', () {
    // Starts at 0, 5, 5, 9 and 12: two share tick 5.
    final txs = [_tx(0), _tx(5), _tx(5), _tx(9), _tx(12)];
    List<int> starts(int s, int e, {int limit = 100}) => [
      for (final t in wcpTransactionsInRange(
        txs,
        start: s,
        end: e,
        limit: limit,
      ).page)
        t.startTime,
    ];

    test('a transaction starting exactly at from is in the range, and one '
        'starting exactly at end is not', () {
      expect(starts(5, 12), [5, 5, 9]);
      expect(starts(9, 12), [9]);
      expect(starts(12, 13), [12]);
      expect(starts(0, 0), isEmpty);
    });

    test('ranges that meet at a tick give every transaction once', () {
      expect(_tilingFaults(starts, 13), isEmpty);
    });

    test('mutation proof: the oracle fails a range that drops a transaction '
        'starting exactly at from', () {
      // The deliberately broken variant: `>` where the range needs `>=`.
      List<int> dropsFrom(int s, int e) => [
        for (final t in txs)
          if (t.startTime > s && t.startTime < e) t.startTime,
      ];
      expect(_tilingFaults(dropsFrom, 13), isNotEmpty);
      // And keeping the one at `end` too fails it from the other side.
      List<int> closed(int s, int e) => [
        for (final t in txs)
          if (t.startTime >= s && t.startTime <= e) t.startTime,
      ];
      expect(_tilingFaults(closed, 13), isNotEmpty);
    });

    test('a page cut short says so, where to go on, and when it split a '
        'tick', () {
      final cut = wcpTransactionsInRange(txs, start: 0, end: 13, limit: 2);
      expect([for (final t in cut.page) t.startTime], [0, 5]);
      expect(cut.total, 5);
      expect(cut.truncated, isTrue);
      expect(cut.nextFrom, 6);
      expect(cut.sameTickSplit, isTrue);
      final clean = wcpTransactionsInRange(txs, start: 0, end: 13, limit: 3);
      expect(clean.nextFrom, 6);
      expect(clean.sameTickSplit, isFalse);
      final all = wcpTransactionsInRange(txs, start: 0, end: 13, limit: 5);
      expect(all.truncated, isFalse);
      expect(all.nextFrom, isNull);
    });
  });

  test('the greeting announces the decoder commands', () async {
    final app = await WcpTestApp.start();
    final socket = await Socket.connect(
      '127.0.0.1',
      app.container.read(remoteControlProvider).port,
    );
    addTearDown(socket.destroy);
    final greeting = await WcpTestClient(socket).next();
    expect(
      greeting['commands'],
      containsAll(<String>[
        'wavecrux.listDecoders',
        'wavecrux.addDecoder',
        'wavecrux.configureDecoder',
        'wavecrux.removeDecoder',
        'wavecrux.getTransactions',
      ]),
    );
  });

  if (!requireWellenFfiLibrary('WCP decoders on a fixture')) return;

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    DecoderRegistry.instance.register(
      UartDecoder.decoderDefinition,
      UartDecoder.new,
    );
  });
  tearDown(DecoderRegistry.instance.clear);

  group('add, configure, getTransactions and remove', () {
    late WcpTestApp app;
    late WcpTestClient ws;

    setUp(() async {
      app = await WcpTestApp.start();
      ws = await app.connect();
      await ws.ok('load', {'source': uartBasic});
    });

    test('the decoder binds, decodes, and its transactions are the '
        "fixture's and the export's", () async {
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'bindings': {'tx': 'tb.tx'},
        'parameters': {'baud_rate': 1000000},
      });
      expect(added['added'], isTrue);
      expect(added['decoder'], 'uart');
      expect(added['label'], 'UART #1');
      expect(added['missing'], isEmpty);
      expect(_row(added, 'tx'), containsPair('signal', 'tb.tx'));
      expect(_row(added, 'tx'), containsPair('how', 'given'));
      expect(_row(added, 'rx'), containsPair('signal', 'tb.rx'));
      expect(_row(added, 'rx'), containsPair('how', 'auto'));
      expect(_row(added, 'clk')['signal'], isNull);
      expect(added['transaction_count'], 3);
      expect((added['parameters'] as Map)['baud_rate'], 1000000);

      final instance = added['instance'] as String;
      final all = await ws.ok('wavecrux.getTransactions', {
        'instance': instance,
        'start': 0,
        'end': 60000,
      });
      expect(all['total'], 3);
      expect(all['truncated'], isFalse);
      expect(all['next_from'], isNull);
      expect(all['timescale'], isNotNull);
      expect(jsonEncode(_txs(all)), jsonEncode(expectedUartBasic()));

      // The transaction table's CSV export of the same decoder, rebuilt from
      // the reply, is byte for byte the export the app writes.
      final rows = [
        for (final r in app.activeTab.read(filteredTransactionsProvider))
          if (r.decoderInstanceId == instance) r,
      ];
      final keys = {
        for (final r in rows) ...r.transaction.fields.keys,
      }.toList();
      final fromWcp = [
        for (final (i, t) in _txs(all).indexed)
          TableTransaction(
            rowIndex: rows[i].rowIndex,
            decoderInstanceId: instance,
            decoderDisplayName: all['label'] as String,
            transaction: DecodedTransaction(
              startTime: t['start'] as int,
              endTime: t['end'] as int,
              label: t['label'] as String,
              isError: t['is_error'] as bool,
              errorMessage: t['error_message'] as String?,
              fields: (t['fields'] as Map).cast<String, String>(),
            ),
          ),
      ];
      expect(
        TransactionTablePanel.buildCsvContent(fromWcp, keys),
        TransactionTablePanel.buildCsvContent(rows, keys),
      );

      // Configure: the tx binding moves to the rx line, so both channels
      // decode "OK" over the same span; the parameters given before stay.
      final configured = await ws.ok('wavecrux.configureDecoder', {
        'instance': instance,
        'bindings': {'tx': 'tb.rx'},
      });
      expect(configured['applied'], isTrue);
      expect(_row(configured, 'tx'), containsPair('signal', 'tb.rx'));
      expect(_row(configured, 'rx'), containsPair('how', 'kept'));
      expect((configured['parameters'] as Map)['baud_rate'], 1000000);
      final after = await ws.ok('wavecrux.getTransactions', {
        'instance': instance,
        'start': 0,
        'end': 60000,
      });
      expect(
        [for (final t in _txs(after)) (t['start'], t['end'], t['label'])],
        unorderedEquals([
          (35000, 55000, 'UART TX: OK'),
          (35000, 55000, 'UART RX: OK'),
        ]),
      );

      // Remove: the instance is gone and asking for it is "not found".
      final removed = await ws.ok('wavecrux.removeDecoder', {
        'instance': instance,
      });
      expect(removed['removed'], instance);
      final listed = await ws.ok('wavecrux.listDecoders');
      expect(listed['instances'], isEmpty);
      final gone = await ws.legacy('wavecrux.getTransactions', {
        'instance': instance,
        'start': 0,
        'end': 60000,
      });
      expect(gone['type'], 'error');
      expect(gone['code'], 6);
    });

    test('a range returns the transactions that start in it, including one '
        'that starts exactly at its start', () async {
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': 1000000},
      });
      final instance = added['instance'] as String;
      Future<List<int>> starts(int s, int e) async => [
        for (final t in _txs(
          await ws.ok('wavecrux.getTransactions', {
            'instance': instance,
            'start': s,
            'end': e,
          }),
        ))
          t['start'] as int,
      ];
      expect(await starts(32000, 35000), [32000]);
      expect(await starts(32001, 60000), [35000]);
      expect(await starts(0, 32000), [1000]);
      expect(await starts(1000, 1000), isEmpty);

      final paged = await ws.ok('wavecrux.getTransactions', {
        'instance': instance,
        'start': 0,
        'end': 60000,
        'limit': 1,
      });
      expect(paged['returned'], 1);
      expect(paged['total'], 3);
      expect(paged['truncated'], isTrue);
      expect(paged['next_from'], 1001);
      expect(paged['same_tick_split'], isFalse);
    });

    test('auto-bind alone binds tx and rx by name', () async {
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': 1000000},
      });
      expect(_row(added, 'tx'), containsPair('how', 'auto'));
      expect(_row(added, 'tx'), contains('confidence'));
      expect(_row(added, 'tx'), contains('reason'));
      expect(_row(added, 'rx'), containsPair('signal', 'tb.rx'));
      expect(added['transaction_count'], 3);
    });

    test('parameter values written as text are read exactly, as a command '
        'line sends them', () async {
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': '1000000', 'stop_bits': 1},
      });
      final params = added['parameters'] as Map;
      expect(params['baud_rate'], 1000000);
      expect(params['stop_bits'], '1');
      expect(added['transaction_count'], 3);
    });

    test('a decoder whose required binding cannot be bound is not added, '
        'and the reply names it', () async {
      final reply = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'auto_bind': false,
      });
      expect(reply['added'], isFalse);
      expect(reply['instance'], isNull);
      expect(reply['missing'], ['tx']);
      expect(app.activeTab.read(activeDecodersProvider), isEmpty);
    });

    test('bad arguments are errors and change nothing', () async {
      Future<int?> code(String command, Map<String, dynamic> data) async {
        final r = await ws.legacy(command, data);
        expect(r['type'], 'error', reason: '$command $data: $r');
        return r['code'] as int?;
      }

      expect(await code('wavecrux.addDecoder', {}), 3);
      expect(await code('wavecrux.addDecoder', {'decoder': 'nope'}), 6);
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'uart',
          'bindings': {'mosi': 'tb.tx'},
        }),
        3,
      );
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'uart',
          'bindings': {'tx': 'tb.nothing'},
        }),
        6,
      );
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'uart',
          'parameters': {'baud_rate': 'fast'},
        }),
        3,
      );
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'uart',
          'parameters': {'parity': 'sometimes'},
        }),
        3,
      );
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'uart',
          'parameters': {'speed': 1},
        }),
        3,
      );
      expect(app.activeTab.read(activeDecodersProvider), isEmpty);

      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': 1000000},
      });
      final instance = added['instance'];
      for (final bad in <Map<String, dynamic>>[
        {'instance': instance, 'start': 10, 'end': 5},
        {'instance': instance, 'start': -1, 'end': 5},
        {'instance': instance, 'start': 0, 'end': 5, 'limit': 0},
        {'instance': instance, 'start': 0, 'end': 5, 'limit': 10001},
        {'instance': instance, 'start': '0', 'end': 5},
      ]) {
        expect(await code('wavecrux.getTransactions', bad), 3, reason: '$bad');
      }
      expect(await code('wavecrux.removeDecoder', {'instance': 'x'}), 6);
      expect(await code('wavecrux.configureDecoder', {'instance': 'x'}), 6);
    });

    test('listDecoders names the decoders this build can add and the '
        'instances in the tab', () async {
      await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': 1000000},
      });
      final listed = await ws.ok('wavecrux.listDecoders');
      final uart = (listed['available'] as List)
          .cast<Map<String, dynamic>>()
          .singleWhere((d) => d['decoder'] == 'uart');
      expect(uart['name'], 'UART');
      expect(uart['tier'], 'openCore');
      expect(uart['required'], ['tx']);
      expect(uart['optional'], ['rx', 'clk']);
      expect(listed['instances'], [
        {
          'instance': 'decoder_0',
          'decoder': 'uart',
          'label': 'UART #1',
          'transaction_count': 3,
          'withheld': false,
        },
      ]);
    });
  });

  group('tier', () {
    const uart = UartDecoder.decoderDefinition;
    final proUart = DecoderDefinition(
      id: 'uart_pro_test',
      displayName: 'Pro UART (test)',
      description: 'The UART decoder registered at the Pro tier, for tests.',
      requiredSignals: uart.requiredSignals,
      optionalSignals: uart.optionalSignals,
      parameters: uart.parameters,
      requiredTier: LicenseTier.pro,
    );

    setUp(() {
      DecoderRegistry.instance.register(proUart, UartDecoder.new);
    });

    Future<(WcpTestApp, WcpTestClient)> open(LicenseTier tier) async {
      final app = await WcpTestApp.start(
        overrides: [
          betaPeriodProvider.overrideWithValue(false),
          licenseTierProvider.overrideWithValue(tier),
        ],
      );
      final ws = await app.connect();
      await ws.ok('load', {'source': uartBasic});
      return (app, ws);
    }

    test('a Pro decoder is refused below Pro with the licence error, and '
        'nothing is added', () async {
      final (app, ws) = await open(LicenseTier.openCore);
      final spec = await ws.spec('wavecrux.addDecoder', {
        'decoder': proUart.id,
        'parameters': {'baud_rate': 1000000},
      });
      expect(spec['type'], 'error');
      expect(spec['arguments'], [kWcpTierRequired]);
      expect(
        spec['message'],
        'The Pro UART (test) decoder needs a Pro licence, and no licence '
        'that admits it was found.',
      );
      final legacy = await ws.legacy('wavecrux.addDecoder', {
        'decoder': proUart.id,
      });
      expect(legacy['code'], kWcpTierRequiredCode);
      expect(app.activeTab.read(activeDecodersProvider), isEmpty);
      // An Open Core decoder is still added at Open Core.
      final openCore = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': 1000000},
      });
      expect(openCore['added'], isTrue);
    });

    test('a Pro decoder a session put back below Pro is listed as withheld '
        'and its transactions are refused', () async {
      final (app, ws) = await open(LicenseTier.openCore);
      final source = app.activeTab.read(waveformSourceProvider).value!;
      String ref(String path) => source
          .findVariables(const SignalFilter())
          .singleWhere((v) => v.fullPath == path)
          .signalRef;
      final decoders = app.activeTab.read(activeDecodersProvider.notifier)
        ..restoreDecoders([
          PersistedDecoder(
            decoderId: proUart.id,
            instanceNumber: 1,
            config: DecoderConfig(
              signalBindings: {'tx': ref('tb.tx')},
              parameters: const {'baud_rate': 1000000},
            ),
          ),
        ]);
      await decoders.decodeAll();
      final listed = await ws.ok('wavecrux.listDecoders');
      final instance = (listed['instances'] as List).single as Map;
      expect(instance['withheld'], isTrue);
      expect(instance['transaction_count'], 0);
      final refused = await ws.legacy('wavecrux.getTransactions', {
        'instance': instance['instance'],
        'start': 0,
        'end': 60000,
      });
      expect(refused['code'], kWcpTierRequiredCode);
    });

    test('at Pro the Pro decoder is added and decodes', () async {
      final (_, ws) = await open(LicenseTier.pro);
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': proUart.id,
        'parameters': {'baud_rate': 1000000},
      });
      expect(added['added'], isTrue);
      expect(added['transaction_count'], 3);
    });
  });
}
