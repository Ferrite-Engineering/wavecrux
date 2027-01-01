// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Decoder chains in the decode run: each reader is bound to one producer
// instance, never to every instance of a type. The expected transactions are
// derived by hand from the stub decoders below, each of which says exactly
// what it emits.

import 'dart:async';

import 'package:crux_license/crux_license.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/protocol_decoder.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/spi_decoder.dart';
import 'package:wavecrux/services/decoders/spi_flash/spi_flash_decoder.dart';

import '../../../helpers/fake_waveform_data_source.dart';
import '../../../helpers/product_telemetry_config.dart';

// ── stubs ───────────────────────────────────────────────────────────────────

/// Stands in for the SPI decoder: one SPI transaction per instance, whose
/// MOSI byte and time come from the instance's `bus` parameter. Bus `a`
/// sends 0x9F (RDID) at 100..200; bus `b` sends 0x06 (WREN) at 300..400. The
/// real `spi_flash` decoder then names each command by its mnemonic.
class _SpiStub implements ProtocolDecoder {
  _SpiStub(this._config);

  final DecoderConfig _config;

  @override
  DecoderDefinition get definition => SpiDecoder.decoderDefinition;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => switch (_config.parameters['bus']) {
    'a' => const [
      DecodedTransaction(
        startTime: 100,
        endTime: 200,
        label: 'SPI',
        fields: {'mosi': '0x9F', 'miso': '0x00 0xEF 0x40 0x18'},
      ),
    ],
    'b' => const [
      DecodedTransaction(
        startTime: 300,
        endTime: 400,
        label: 'SPI',
        fields: {'mosi': '0x06'},
      ),
    ],
    _ => const [],
  };
}

const _baseDefinition = DecoderDefinition(
  id: 'chain_base',
  displayName: 'Chain Base',
  description: 'Emits one transaction labelled with its tag parameter',
  requiredSignals: [],
);

const _midDefinition = DecoderDefinition(
  id: 'chain_mid',
  displayName: 'Chain Mid',
  description: 'Stacks on chain_base',
  requiredSignals: [],
  parentDecoderId: 'chain_base',
);

const _topDefinition = DecoderDefinition(
  id: 'chain_top',
  displayName: 'Chain Top',
  description: 'Stacks on chain_mid',
  requiredSignals: [],
  parentDecoderId: 'chain_mid',
);

const _proBaseDefinition = DecoderDefinition(
  id: 'chain_pro_base',
  displayName: 'Chain Pro Base',
  description: 'A Pro base decoder',
  requiredSignals: [],
  requiredTier: LicenseTier.pro,
);

const _counterOutput = StreamOutputSpec(
  name: 'out',
  stream: 'test.counter',
  version: 1,
  fields: [
    StreamField(name: 'value', type: StreamFieldType.u64),
    StreamField(name: 'tag', type: StreamFieldType.string),
  ],
);

const _producerDefinition = DecoderDefinition(
  id: 'chain_producer',
  displayName: 'Chain Producer',
  description: 'Produces test.counter records',
  requiredSignals: [],
  outputs: [_counterOutput],
);

const _proProducerDefinition = DecoderDefinition(
  id: 'chain_pro_producer',
  displayName: 'Chain Pro Producer',
  description: 'A Pro producer of test.counter records',
  requiredSignals: [],
  requiredTier: LicenseTier.pro,
  outputs: [_counterOutput],
);

const _readerDefinition = DecoderDefinition(
  id: 'chain_reader',
  displayName: 'Chain Reader',
  description: 'Reads test.counter on a (required) and b (optional)',
  requiredSignals: [],
  inputs: [
    StreamInputSpec(
      name: 'a',
      stream: 'test.counter',
      version: 1,
      fields: [StreamField(name: 'value', type: StreamFieldType.u64)],
    ),
    StreamInputSpec(
      name: 'b',
      stream: 'test.counter',
      version: 1,
      optional: true,
      fields: [StreamField(name: 'value', type: StreamFieldType.u64)],
    ),
  ],
);

/// Emits one transaction at 10..20 labelled `base:<tag>`.
class _BaseStub implements ProtocolDecoder {
  _BaseStub(this._config);

  final DecoderConfig _config;

  @override
  DecoderDefinition get definition => _baseDefinition;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => [
    DecodedTransaction(
      startTime: 10,
      endTime: 20,
      label: 'base:${_config.parameters['tag']}',
    ),
  ];
}

/// Relabels each parent transaction `<prefix>(<label>)`.
class _StackedStub extends StackedDecoder {
  const _StackedStub(this._definition, this._prefix);

  final DecoderDefinition _definition;
  final String _prefix;

  @override
  DecoderDefinition get definition => _definition;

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
        label: '$_prefix(${t.label})',
      ),
  ];
}

/// Produces records with `value` = each entry of its `values` parameter (a
/// comma list), at femtosecond times 1000 * value. Its own transactions are
/// one per record, labelled `p:<value>`. With parameter `fail` it stops
/// early ([DecoderOutput.complete] false).
class _ProducerStub implements StreamProducerDecoder {
  _ProducerStub(this._config, [this._definition = _producerDefinition]);

  final DecoderConfig _config;
  final DecoderDefinition _definition;

  /// The `outputs` sets each run was asked for, across every instance.
  static final requested = <Set<String>>[];

  @override
  DecoderDefinition get definition => _definition;

  List<int> get _values => [
    for (final v in '${_config.parameters['values'] ?? ''}'.split(','))
      if (v.isNotEmpty) int.parse(v),
  ];

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => decodeWithOutputs(
    startTime,
    endTime,
    query,
    changesQuery,
    outputs: const {},
  ).transactions;

  @override
  DecoderOutput decodeWithOutputs(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    required Set<String> outputs,
    Timescale? timescale,
  }) {
    requested.add(outputs);
    final values = _values;
    return DecoderOutput(
      transactions: [
        for (final v in values)
          DecodedTransaction(startTime: v, endTime: v, label: 'p:$v'),
      ],
      records: {
        if (outputs.contains('out'))
          'out': [
            for (final v in values)
              StreamRecord(
                startFs: v * 1000,
                endFs: v * 1000,
                values: [v, 'tag'],
              ),
          ],
      },
      complete: _config.parameters['fail'] == null,
    );
  }
}

/// One transaction per record, in the order received, labelled
/// `<input>:<value>`; times are the record's femtoseconds / 1000.
class _ReaderStub implements StreamConsumerDecoder {
  const _ReaderStub();

  @override
  DecoderDefinition get definition => _readerDefinition;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => const [];

  /// The inputs of the last [decodeRecords] call, as received.
  static Map<String, List<StreamRecord>> lastInputs = const {};

  @override
  DecoderOutput decodeRecords(
    Map<String, List<StreamRecord>> inputs, {
    required Set<String> outputs,
    Timescale? timescale,
  }) {
    lastInputs = inputs;
    return DecoderOutput(
      transactions: [
        for (final name in ['a', 'b'])
          for (final r in inputs[name] ?? const <StreamRecord>[])
            DecodedTransaction(
              startTime: r.startFs ~/ 1000,
              endTime: r.endFs ~/ 1000,
              label: '$name:${r.values.single}',
            ),
      ],
    );
  }
}

// ── harness ─────────────────────────────────────────────────────────────────

class _FakeSourceNotifier extends WaveformSourceNotifier {
  _FakeSourceNotifier(this._source);

  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

/// A source whose signal loads wait on [gate] while it is set, so a test can
/// change the decoder set while a run is in flight.
class _GatedSource extends FakeWaveformDataSource {
  _GatedSource()
    : super(
        signals: {
          'top.sig': const [SignalChange(time: 0, value: '0')],
        },
      );

  Completer<void>? gate;
  final _loaded = <String>{};

  @override
  bool isSignalLoaded(String signalRef) => _loaded.contains(signalRef);

  @override
  Future<void> loadSignal(String signalRef) async {
    final g = gate;
    if (g != null) await g.future;
    _loaded.add(signalRef);
  }
}

ProviderContainer _container({
  WaveformDataSource? source,
  LicenseTier tier = LicenseTier.pro,
  bool beta = false,
}) {
  final c = ProviderContainer(
    overrides: <Override>[
      productTelemetryConfig,
      waveformSourceProvider.overrideWith(
        () => _FakeSourceNotifier(source ?? FakeWaveformDataSource()),
      ),
      betaPeriodProvider.overrideWithValue(beta),
      licenseTierProvider.overrideWithValue(tier),
    ],
  )..listen(activeDecodersProvider, (_, _) {});
  addTearDown(c.dispose);
  return c;
}

ActiveDecoder _byId(ProviderContainer c, String id) =>
    c.read(activeDecodersProvider).singleWhere((d) => d.id == id);

List<String> _labels(ProviderContainer c, String id) => [
  for (final t in _byId(c, id).transactions) t.label,
];

DecoderInputRef _ref(String decoderId, int instanceNumber, [String? output]) =>
    DecoderInputRef(
      decoderId: decoderId,
      instanceNumber: instanceNumber,
      output: output,
    );

void main() {
  setUp(() {
    _ProducerStub.requested.clear();
    DecoderRegistry.instance
      ..clear()
      ..register(SpiDecoder.decoderDefinition, _SpiStub.new)
      ..register(SpiFlashDecoder.decoderDefinition, SpiFlashDecoder.new)
      ..register(_baseDefinition, _BaseStub.new)
      ..register(_proBaseDefinition, _BaseStub.new)
      ..register(
        _midDefinition,
        (_) => const _StackedStub(_midDefinition, 'mid'),
      )
      ..register(
        _topDefinition,
        (_) => const _StackedStub(_topDefinition, 'top'),
      )
      ..register(_producerDefinition, _ProducerStub.new)
      ..register(
        _proProducerDefinition,
        (config) => _ProducerStub(config, _proProducerDefinition),
      )
      ..register(_readerDefinition, (_) => const _ReaderStub());
  });
  tearDown(DecoderRegistry.instance.clear);

  group('the type-level merge defect', () {
    test('two SPI flash rows each read only their own SPI bus', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      _addSpiBuses(n);
      final flashA = n.addDecoder(
        'spi_flash',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('spi', 1)},
        ),
      );
      final flashB = n.addDecoder(
        'spi_flash',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('spi', 2)},
        ),
      );

      await n.decodeAll();

      // Bus a carried one RDID at 100, bus b one WREN at 300. Before the
      // fix both rows held both commands, interleaved.
      expect(_labels(c, flashA), ['RDID']);
      expect(_byId(c, flashA).transactions.single.startTime, 100);
      expect(_labels(c, flashB), ['WREN']);
      expect(_byId(c, flashB).transactions.single.startTime, 300);
      expect(_byId(c, flashA).inputStatus, DecoderInputStatus.ok);
    });

    test('without an input both rows are unbound and empty, never '
        'merged', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      _addSpiBuses(n);
      final flashA = n.addDecoder(
        'spi_flash',
        const DecoderConfig(signalBindings: {}),
      );
      final flashB = n.addDecoder(
        'spi_flash',
        const DecoderConfig(signalBindings: {}),
      );

      await n.decodeAll();

      for (final id in [flashA, flashB]) {
        expect(_byId(c, id).transactions, isEmpty);
        expect(_byId(c, id).inputStatus, DecoderInputStatus.unbound);
        expect(_byId(c, id).inputStatusInput, kParentInputName);
      }
    });

    test('TX and RX producers feed separate downstream rows', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      _addProducer(n, '1,2');
      _addProducer(n, '5');
      final readTx = _addReader(n, a: _ref('chain_producer', 1, 'out'));
      final readRx = _addReader(n, a: _ref('chain_producer', 2, 'out'));

      await n.decodeAll();

      expect(_labels(c, readTx), ['a:1', 'a:2']);
      expect(
        [for (final t in _byId(c, readTx).transactions) t.startTime],
        [
          1,
          2,
        ],
      );
      expect(_labels(c, readRx), ['a:5']);
      // Each producer was asked for exactly the output its reader reads.
      expect(_ProducerStub.requested, [
        {'out'},
        {'out'},
      ]);
    });

    test('a producer no reader is bound to is asked for no output', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      final p = _addProducer(n, '1');

      await n.decodeAll();

      expect(_labels(c, p), ['p:1']);
      expect(_ProducerStub.requested.single, isEmpty);
      expect(_byId(c, p).inputStatus, DecoderInputStatus.none);
    });

    test('each input reaches the reader sorted by time', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      _addProducer(n, '3,1');
      _addProducer(n, '4,2');
      final r = _addReader(
        n,
        a: _ref('chain_producer', 1, 'out'),
        b: _ref('chain_producer', 2, 'out'),
      );

      await n.decodeAll();

      // Each input arrives sorted by start time although the producers
      // emitted their records in reverse, projected to the reader's one
      // field (`value`; the producer's `tag` is not delivered).
      List<Object?> values(String input) => [
        for (final rec in _ReaderStub.lastInputs[input]!) ...rec.values,
      ];
      expect(values('a'), [1, 3]);
      expect(values('b'), [2, 4]);
      expect(_labels(c, r), ['a:1', 'b:2', 'a:3', 'b:4']);
    });
  });

  group('legacy sessions migrate to instance-level parents', () {
    test('a version 4 session entry, as read from the file, binds its SPI '
        'flash row to the one SPI instance', () async {
      // The `decoders` list of a session written by 2.0 (schema version 4).
      final persisted = [
        for (final json in const <Map<String, Object?>>[
          {
            'decoderId': 'spi',
            'instanceNumber': 2,
            'config': {
              'bindings': <String, Object?>{},
              'parameters': {'bus': 'b'},
            },
          },
          {
            'decoderId': 'spi_flash',
            'instanceNumber': 1,
            'config': {'bindings': <String, Object?>{}},
          },
        ])
          PersistedDecoder.fromJson(json),
      ];
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier)
        ..restoreDecoders(persisted);
      final flash = c.read(activeDecodersProvider)[1];
      expect(flash.config.inputs, {kParentInputName: _ref('spi', 2)});

      await n.decodeAll();

      expect(_labels(c, flash.id), ['WREN']);
    });

    test('one parent instance: the stacked row binds to it', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier)
        ..restoreDecoders(const [
          PersistedDecoder(
            decoderId: 'chain_base',
            instanceNumber: 3,
            config: DecoderConfig(signalBindings: {}, parameters: {'tag': 'x'}),
          ),
          PersistedDecoder(
            decoderId: 'chain_mid',
            instanceNumber: 1,
            config: DecoderConfig(signalBindings: {}),
          ),
        ]);
      final mid = c.read(activeDecodersProvider)[1];
      expect(mid.config.inputs, {kParentInputName: _ref('chain_base', 3)});

      await n.decodeAll();

      expect(_labels(c, mid.id), ['mid(base:x)']);
      expect(_byId(c, mid.id).inputStatus, DecoderInputStatus.ok);
    });

    test('two parent instances: left unbound, never merged', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier)
        ..restoreDecoders(const [
          PersistedDecoder(
            decoderId: 'chain_base',
            instanceNumber: 1,
            config: DecoderConfig(signalBindings: {}, parameters: {'tag': 'x'}),
          ),
          PersistedDecoder(
            decoderId: 'chain_base',
            instanceNumber: 2,
            config: DecoderConfig(signalBindings: {}, parameters: {'tag': 'y'}),
          ),
          PersistedDecoder(
            decoderId: 'chain_mid',
            instanceNumber: 1,
            config: DecoderConfig(signalBindings: {}),
          ),
        ]);
      final mid = c.read(activeDecodersProvider)[2];
      expect(mid.config.inputs, isEmpty);

      await n.decodeAll();

      expect(_byId(c, mid.id).transactions, isEmpty);
      expect(_byId(c, mid.id).inputStatus, DecoderInputStatus.unbound);
    });

    test('a reference to an instance the session lacks is dropped; one to a '
        'held decoder is kept and reads unavailable', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier)
        ..restoreDecoders([
          const PersistedDecoder(
            decoderId: 'not_in_this_build',
            instanceNumber: 1,
            config: DecoderConfig(signalBindings: {}),
          ),
          PersistedDecoder(
            decoderId: 'chain_reader',
            instanceNumber: 1,
            config: DecoderConfig(
              signalBindings: const {},
              inputs: {'a': _ref('not_in_this_build', 1, 'out')},
            ),
          ),
          PersistedDecoder(
            decoderId: 'chain_reader',
            instanceNumber: 2,
            config: DecoderConfig(
              signalBindings: const {},
              inputs: {'a': _ref('chain_producer', 9, 'out')},
            ),
          ),
        ]);
      final readers = c.read(activeDecodersProvider);
      expect(readers[0].config.inputs.keys, ['a']);
      expect(readers[1].config.inputs, isEmpty);

      await n.decodeAll();

      expect(
        _byId(c, readers[0].id).inputStatus,
        DecoderInputStatus.unavailable,
      );
      expect(_byId(c, readers[1].id).inputStatus, DecoderInputStatus.unbound);
    });
  });

  group('removal', () {
    test('removing a producer unbinds and empties its reader and everything '
        'downstream, in the same assignment', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      final base = n.addDecoder(
        'chain_base',
        const DecoderConfig(signalBindings: {}, parameters: {'tag': 'x'}),
      );
      final mid = n.addDecoder(
        'chain_mid',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('chain_base', 1)},
        ),
      );
      final top = n.addDecoder(
        'chain_top',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('chain_mid', 1)},
        ),
      );
      await n.decodeAll();
      expect(_labels(c, top), ['top(mid(base:x))']);

      n.removeDecoder(base);

      // Synchronously, before any run.
      expect(_byId(c, mid).config.inputs, isEmpty);
      expect(_byId(c, mid).transactions, isEmpty);
      expect(_byId(c, mid).inputStatus, DecoderInputStatus.unbound);
      expect(_byId(c, top).transactions, isEmpty);
      expect(_byId(c, top).inputStatus, DecoderInputStatus.unbound);

      await n.decodeAll();
      expect(_byId(c, mid).inputStatus, DecoderInputStatus.unbound);
      expect(_byId(c, top).transactions, isEmpty);
      expect(_byId(c, top).inputStatus, DecoderInputStatus.unbound);
    });
  });

  group('no partial input', () {
    test('a withheld producer on a required input gives withheld', () async {
      final c = _container(tier: LicenseTier.openCore);
      final n = c.read(activeDecodersProvider.notifier)
        ..addDecoder(
          'chain_pro_producer',
          const DecoderConfig(signalBindings: {}, parameters: {'values': '1'}),
        );
      final r = _addReader(n, a: _ref('chain_pro_producer', 1, 'out'));

      await n.decodeAll();

      expect(_byId(c, r).transactions, isEmpty);
      expect(_byId(c, r).inputStatus, DecoderInputStatus.withheld);
      expect(_byId(c, r).inputStatusInput, 'a');
    });

    test('a withheld producer on a bound optional input gives withheld '
        'too', () async {
      final c = _container(tier: LicenseTier.openCore);
      final n = c.read(activeDecodersProvider.notifier);
      _addProducer(n, '1');
      n.addDecoder(
        'chain_pro_producer',
        const DecoderConfig(signalBindings: {}, parameters: {'values': '2'}),
      );
      final r = _addReader(
        n,
        a: _ref('chain_producer', 1, 'out'),
        b: _ref('chain_pro_producer', 1, 'out'),
      );

      await n.decodeAll();

      expect(_byId(c, r).transactions, isEmpty);
      expect(_byId(c, r).inputStatus, DecoderInputStatus.withheld);
      expect(_byId(c, r).inputStatusInput, 'b');
    });

    test('an optional input left at None: the reader runs on the '
        'others', () async {
      final c = _container(tier: LicenseTier.openCore);
      final n = c.read(activeDecodersProvider.notifier);
      _addProducer(n, '7');
      final r = _addReader(n, a: _ref('chain_producer', 1, 'out'));

      await n.decodeAll();

      expect(_labels(c, r), ['a:7']);
      expect(_byId(c, r).inputStatus, DecoderInputStatus.ok);
      expect(_byId(c, r).inputStatusInput, isNull);
    });

    test('a producer that stopped early gives failed, not part of its '
        'stream', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier)
        ..addDecoder(
          'chain_producer',
          const DecoderConfig(
            signalBindings: {},
            parameters: {'values': '1,2', 'fail': 'yes'},
          ),
        );
      final r = _addReader(n, a: _ref('chain_producer', 1, 'out'));

      await n.decodeAll();

      expect(_byId(c, r).transactions, isEmpty);
      expect(_byId(c, r).inputStatus, DecoderInputStatus.failed);
    });

    test('a reader of itself is a loop, and its reader inherits the '
        'status', () async {
      final c = _container();
      final n = c.read(activeDecodersProvider.notifier);
      final mid = n.addDecoder(
        'chain_mid',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('chain_mid', 1)},
        ),
      );
      final top = n.addDecoder(
        'chain_top',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('chain_mid', 1)},
        ),
      );

      await n.decodeAll();

      expect(_byId(c, mid).inputStatus, DecoderInputStatus.cycle);
      expect(_byId(c, top).inputStatus, DecoderInputStatus.cycle);
      expect(_byId(c, top).transactions, isEmpty);
    });
  });

  group('a superseded run assigns nothing', () {
    test('a decoder added while a run waits on a signal load is still there '
        'afterwards', () async {
      final source = _GatedSource()..gate = Completer<void>();
      final c = _container(source: source);
      final n = c.read(activeDecodersProvider.notifier);
      final first = n.addDecoder('chain_base', _gatedBase('x'));
      final run = n.decodeAll();

      final second = n.addDecoder('chain_base', _gatedBase('y'));
      source.gate!.complete();
      await run;
      await pumpEventQueue();

      expect(c.read(activeDecodersProvider).map((d) => d.id), [first, second]);
      expect(_labels(c, first), ['base:x']);
      expect(_labels(c, second), ['base:y']);
    });

    test('a producer removed while a run is in flight stays gone', () async {
      final source = _GatedSource()..gate = Completer<void>();
      final c = _container(source: source);
      final n = c.read(activeDecodersProvider.notifier);
      final base = n.addDecoder('chain_base', _gatedBase('x'));
      final mid = n.addDecoder(
        'chain_mid',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('chain_base', 1)},
        ),
      );
      final run = n.decodeAll();

      n.removeDecoder(base);
      source.gate!.complete();
      await run;
      await pumpEventQueue();

      expect(c.read(activeDecodersProvider).map((d) => d.id), [mid]);
      expect(_byId(c, mid).transactions, isEmpty);
      expect(_byId(c, mid).inputStatus, DecoderInputStatus.unbound);
      expect(_byId(c, mid).config.inputs, isEmpty);
    });

    test('a config change made mid-run survives', () async {
      final source = _GatedSource()..gate = Completer<void>();
      final c = _container(source: source);
      final n = c.read(activeDecodersProvider.notifier);
      final base = n.addDecoder('chain_base', _gatedBase('x'));
      final run = n.decodeAll();

      n.updateConfig(base, _gatedBase('y'));
      source.gate!.complete();
      await run;
      await pumpEventQueue();

      expect(_byId(c, base).config.parameters['tag'], 'y');
      expect(_labels(c, base), ['base:y']);
    });
  });

  group('a remote signal too large to load whole', () {
    for (final (name, error) in <(String, Exception)>[
      (
        'over the analysis cap',
        const RemoteSignalTooLargeException(
          signalRef: 'top.gated',
          changes: 9,
          cap: 4,
        ),
      ),
      (
        'over the analysis budget',
        const RemoteAnalysisBudgetException(
          signalRefs: ['top.gated'],
          bytes: 9,
          budgetBytes: 4,
        ),
      ),
    ]) {
      test('$name: the decoder does not run, says why, and its reader '
          'inherits the status', () async {
        final c = _container(source: _FailingSource(error));
        final n = c.read(activeDecodersProvider.notifier);
        final base = n.addDecoder('chain_base', _gatedBase('x'));
        final mid = n.addDecoder(
          'chain_mid',
          DecoderConfig(
            signalBindings: const {},
            inputs: {kParentInputName: _ref('chain_base', 1)},
          ),
        );

        await n.decodeAll();

        expect(_byId(c, base).transactions, isEmpty);
        expect(_byId(c, base).inputStatus, DecoderInputStatus.tooLarge);
        expect(_byId(c, mid).transactions, isEmpty);
        expect(_byId(c, mid).inputStatus, DecoderInputStatus.tooLarge);
        expect(DecoderInputStatus.tooLarge.wireName, 'too_large');
      });
    }

    // Before: any other failure decoded on nulls and reported ok with what
    // that gave (a missing input as a clean decode).
    test('any other load failure: the decoder does not run, says so, and '
        'its reader inherits the status', () async {
      final c = _container(source: _FailingSource(Exception('io')));
      final n = c.read(activeDecodersProvider.notifier);
      final base = n.addDecoder('chain_base', _gatedBase('x'));
      final mid = n.addDecoder(
        'chain_mid',
        DecoderConfig(
          signalBindings: const {},
          inputs: {kParentInputName: _ref('chain_base', 1)},
        ),
      );

      await n.decodeAll();

      expect(_byId(c, base).transactions, isEmpty);
      expect(_byId(c, base).inputStatus, DecoderInputStatus.loadFailed);
      expect(_byId(c, mid).transactions, isEmpty);
      expect(_byId(c, mid).inputStatus, DecoderInputStatus.loadFailed);
      expect(DecoderInputStatus.loadFailed.wireName, 'load_failed');
    });
  });
}

/// A source whose every signal load fails with [error].
class _FailingSource extends FakeWaveformDataSource {
  _FailingSource(this.error);

  final Exception error;

  @override
  bool isSignalLoaded(String signalRef) => false;

  @override
  Future<void> loadSignal(String signalRef) async => throw error;
}

/// Two SPI stub instances: #1 on bus a, #2 on bus b.
void _addSpiBuses(ActiveDecodersNotifier n) {
  for (final bus in ['a', 'b']) {
    n.addDecoder(
      'spi',
      DecoderConfig(signalBindings: const {}, parameters: {'bus': bus}),
    );
  }
}

String _addProducer(ActiveDecodersNotifier n, String values) => n.addDecoder(
  'chain_producer',
  DecoderConfig(signalBindings: const {}, parameters: {'values': values}),
);

String _addReader(
  ActiveDecodersNotifier n, {
  DecoderInputRef? a,
  DecoderInputRef? b,
}) => n.addDecoder(
  'chain_reader',
  DecoderConfig(signalBindings: const {}, inputs: {'a': ?a, 'b': ?b}),
);

/// A base stub bound to a signal the gated source has not loaded, so its
/// run waits on the gate.
DecoderConfig _gatedBase(String tag) => DecoderConfig(
  signalBindings: const {'sig': 'top.gated'},
  parameters: {'tag': tag},
);
