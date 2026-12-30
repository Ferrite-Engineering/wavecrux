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
import 'package:wavecrux/domain/interfaces/protocol_decoder.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/timescale.dart';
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
        'The Pro UART (test) decoder needs a Pro license, and no license '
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

  // Decoder chains over WCP: `inputs` and `input` on add and configure,
  // `inputs`, `outputs` and `input_status` in the listing. The stubs below
  // say what they produce; every expectation follows from them.
  group('inputs', () {
    late WcpTestApp app;
    late WcpTestClient ws;

    setUp(() async {
      DecoderRegistry.instance
        ..register(_producerDef, (_) => const _ProducerStub())
        ..register(_otherDef, (_) => const _ProducerStub())
        ..register(_relayDef, (_) => const _ReaderStub(_relayDef))
        ..register(_readerDef, (_) => const _ReaderStub(_readerDef))
        ..register(_stackedDef, (_) => const _StackedStub());
      app = await WcpTestApp.start();
      ws = await app.connect();
      await ws.ok('load', {'source': uartBasic});
    });

    Map<String, dynamic> inputRow(Map<String, dynamic> reply, String name) =>
        (reply['inputs'] as List).cast<Map<String, dynamic>>().singleWhere(
          (r) => r['input'] == name,
        );

    Future<int?> code(String command, Map<String, dynamic> data) async {
      final r = await ws.legacy(command, data);
      expect(r['type'], 'error', reason: '$command $data: $r');
      return r['code'] as int?;
    }

    test('listDecoders describes inputs and outputs, and each reader '
        "instance's inputs and status", () async {
      final producer = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_producer',
      });
      final reader = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_reader',
      });
      final listed = await ws.ok('wavecrux.listDecoders');
      Map<String, dynamic> available(String id) => (listed['available'] as List)
          .cast<Map<String, dynamic>>()
          .singleWhere(
            (d) => d['decoder'] == id,
          );
      expect(available('wcp_reader')['inputs'], [
        {
          'name': 'a',
          'stream': 'test.counter',
          'version': 1,
          'optional': false,
          'fields': [
            {'name': 'value', 'type': 'u64', 'optional': false},
          ],
        },
        {
          'name': 'b',
          'stream': 'test.counter',
          'version': 1,
          'optional': true,
          'fields': [
            {'name': 'value', 'type': 'u64', 'optional': false},
          ],
        },
      ]);
      expect(available('wcp_producer')['outputs'], [
        {
          'name': 'out',
          'stream': 'test.counter',
          'version': 1,
          'fields': [
            {'name': 'value', 'type': 'u64', 'optional': false},
          ],
        },
      ]);
      expect(available('wcp_stacked')['inputs'], [
        {'name': 'parent', 'transactions_of': 'uart', 'optional': false},
      ]);
      expect(available('wcp_stacked')['stacked_on'], 'uart');
      expect(available('uart')['inputs'], isEmpty);

      final instances = (listed['instances'] as List)
          .cast<Map<String, dynamic>>();
      final readerInstance = instances.singleWhere(
        (i) => i['instance'] == reader['instance'],
      );
      expect(readerInstance['inputs'], {
        'a': {'instance': producer['instance'], 'output': 'out'},
        'b': null,
      });
      expect(readerInstance['input_status'], 'ok');
      expect(readerInstance.containsKey('input_status_input'), isFalse);
      // A decoder without inputs carries none of these keys.
      final producerInstance = instances.singleWhere(
        (i) => i['instance'] == producer['instance'],
      );
      expect(producerInstance.containsKey('inputs'), isFalse);
      expect(producerInstance.containsKey('input_status'), isFalse);
    });

    test('add binds a required input to the one compatible output; the '
        'reader decodes the producer records', () async {
      final producer = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_producer',
      });
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_reader',
      });
      expect(added['added'], isTrue);
      expect(inputRow(added, 'a'), {
        'input': 'a',
        'instance': producer['instance'],
        'output': 'out',
        'how': 'auto',
      });
      expect(inputRow(added, 'b'), {
        'input': 'b',
        'instance': null,
        'output': null,
        'how': null,
      });
      expect(added['missing_inputs'], isEmpty);
      // The producer's three records, one transaction each.
      expect(added['transaction_count'], 3);
    });

    test('a required input with no single candidate is not added, and the '
        'tab is unchanged', () async {
      await ws.ok('wavecrux.addDecoder', {'decoder': 'wcp_producer'});
      await ws.ok('wavecrux.addDecoder', {'decoder': 'wcp_producer'});
      final before = app.activeTab.read(activeDecodersProvider).length;
      final reply = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_reader',
      });
      expect(reply['added'], isFalse);
      expect(reply['missing_inputs'], ['a']);
      expect(app.activeTab.read(activeDecodersProvider), hasLength(before));
    });

    test('inputs name an instance, or an instance and output; configure '
        'unbinds an optional input with null', () async {
      final p1 = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_producer',
      });
      final p2 = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_producer',
      });
      final added = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_reader',
        'inputs': {
          'a': p1['instance'],
          'b': {'instance': p2['instance'], 'output': 'out'},
        },
      });
      expect(inputRow(added, 'a')['how'], 'given');
      expect(inputRow(added, 'b')['instance'], p2['instance']);
      // Three records from each producer.
      expect(added['transaction_count'], 6);

      final unbound = await ws.ok('wavecrux.configureDecoder', {
        'instance': added['instance'],
        'inputs': {'b': null},
      });
      expect(unbound['applied'], isTrue);
      expect(inputRow(unbound, 'a')['how'], 'kept');
      expect(inputRow(unbound, 'b')['instance'], isNull);
      expect(unbound['transaction_count'], 3);
    });

    test('input is the shorthand for a decoder with one input', () async {
      final uart = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'uart',
        'parameters': {'baud_rate': 1000000},
      });
      final stacked = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_stacked',
        'input': uart['instance'],
      });
      expect(stacked['added'], isTrue);
      expect(inputRow(stacked, 'parent'), {
        'input': 'parent',
        'instance': uart['instance'],
        'output': null,
        'how': 'given',
      });
      // One relabelled transaction per UART transaction (the fixture has 3).
      expect(stacked['transaction_count'], 3);
    });

    test('bad inputs are errors and change nothing', () async {
      final producer = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_producer',
      });
      final other = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_other',
      });
      final before = app.activeTab.read(activeDecodersProvider).length;
      // An instance that does not exist.
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'wcp_reader',
          'inputs': {'a': 'decoder_99'},
        }),
        6,
      );
      // An output of another stream.
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'wcp_reader',
          'inputs': {'a': other['instance']},
        }),
        3,
      );
      // An input the decoder does not have.
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'wcp_reader',
          'inputs': {'c': producer['instance']},
        }),
        3,
      );
      // The shorthand on a decoder with two inputs.
      expect(
        await code('wavecrux.addDecoder', {
          'decoder': 'wcp_reader',
          'input': producer['instance'],
        }),
        3,
      );
      expect(app.activeTab.read(activeDecodersProvider), hasLength(before));

      // A loop: a relay reading itself.
      final relay = await ws.ok('wavecrux.addDecoder', {
        'decoder': 'wcp_relay',
        'input': producer['instance'],
      });
      expect(
        await code('wavecrux.configureDecoder', {
          'instance': relay['instance'],
          'input': relay['instance'],
        }),
        3,
      );
    });
  });
}

// ── chain stubs ─────────────────────────────────────────────────────────────

const _counterFields = [StreamField(name: 'value', type: StreamFieldType.u64)];

const _producerDef = DecoderDefinition(
  id: 'wcp_producer',
  displayName: 'WCP Producer',
  description: 'Three test.counter records, values 1, 2, 3',
  requiredSignals: [],
  outputs: [
    StreamOutputSpec(
      name: 'out',
      stream: 'test.counter',
      version: 1,
      fields: _counterFields,
    ),
  ],
);

const _otherDef = DecoderDefinition(
  id: 'wcp_other',
  displayName: 'WCP Other',
  description: 'A stream no reader here reads',
  requiredSignals: [],
  outputs: [
    StreamOutputSpec(
      name: 'out',
      stream: 'test.other',
      version: 1,
      fields: _counterFields,
    ),
  ],
);

const _relayDef = DecoderDefinition(
  id: 'wcp_relay',
  displayName: 'WCP Relay',
  description: 'Reads and produces test.counter',
  requiredSignals: [],
  inputs: [
    StreamInputSpec(
      name: 'in',
      stream: 'test.counter',
      version: 1,
      fields: _counterFields,
    ),
  ],
  outputs: [
    StreamOutputSpec(
      name: 'out',
      stream: 'test.counter',
      version: 1,
      fields: _counterFields,
    ),
  ],
);

const _readerDef = DecoderDefinition(
  id: 'wcp_reader',
  displayName: 'WCP Reader',
  description: 'Reads test.counter on a (required) and b (optional)',
  requiredSignals: [],
  inputs: [
    StreamInputSpec(
      name: 'a',
      stream: 'test.counter',
      version: 1,
      fields: _counterFields,
    ),
    StreamInputSpec(
      name: 'b',
      stream: 'test.counter',
      version: 1,
      optional: true,
      fields: _counterFields,
    ),
  ],
);

const _stackedDef = DecoderDefinition(
  id: 'wcp_stacked',
  displayName: 'WCP Stacked',
  description: 'Relabels the transactions of one UART instance',
  requiredSignals: [],
  parentDecoderId: 'uart',
);

/// Three records at 1, 2 and 3 ps with values 1, 2, 3; no transactions.
class _ProducerStub implements StreamProducerDecoder {
  const _ProducerStub();

  @override
  DecoderDefinition get definition => _producerDef;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => const [];

  @override
  DecoderOutput decodeWithOutputs(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    required Set<String> outputs,
    Timescale? timescale,
  }) => DecoderOutput(
    transactions: const [],
    records: {
      for (final o in outputs)
        o: [
          for (final v in [1, 2, 3])
            StreamRecord(startFs: v * 1000, endFs: v * 1000, values: [v]),
        ],
    },
  );
}

/// One transaction per record received on any input.
class _ReaderStub implements StreamConsumerDecoder {
  const _ReaderStub(this._definition);

  final DecoderDefinition _definition;

  @override
  DecoderDefinition get definition => _definition;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => const [];

  @override
  DecoderOutput decodeRecords(
    Map<String, List<StreamRecord>> inputs, {
    required Set<String> outputs,
    Timescale? timescale,
  }) => DecoderOutput(
    transactions: [
      for (final records in inputs.values)
        for (final r in records)
          DecodedTransaction(
            startTime: 0,
            endTime: 1,
            label: '${r.values.single}',
          ),
    ],
  );
}

/// Relabels each parent transaction.
class _StackedStub extends StackedDecoder {
  const _StackedStub();

  @override
  DecoderDefinition get definition => _stackedDef;

  @override
  List<DecodedTransaction> decodeStacked(
    List<DecodedTransaction> parentTransactions,
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => [
    for (final t in parentTransactions)
      DecodedTransaction(
        startTime: t.startTime,
        endTime: t.endTime,
        label: 'stacked ${t.label}',
      ),
  ];
}
