// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A decoder on a remote waveform reads every binding it was given: a
// binding another view loaded earlier is held while the unloaded ones load,
// so the load's room-making never evicts it and the decoder never runs on
// nulls while reporting ok.
//
// Expected values come from the same decoder over the local source holding
// the same changes, not from the remote path under test.

import 'dart:async';

import 'package:crux_license/crux_license.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/protocol_decoder.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';

import '../../../helpers/fake_waveform_data_source.dart';
import '../../../helpers/product_telemetry_config.dart';

const _samplerDefinition = DecoderDefinition(
  id: 'pair_sampler',
  displayName: 'Pair Sampler',
  description: 'Samples data on each rising edge of clk',
  requiredSignals: [],
);

/// One transaction per rising edge of `clk`, labelled with both bindings'
/// values there, read through the host's query callbacks.
class _PairSampler implements ProtocolDecoder {
  const _PairSampler();

  @override
  DecoderDefinition get definition => _samplerDefinition;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => [
    for (final (t, v) in changesQuery('clk', startTime, endTime + 1))
      if (v == '1')
        DecodedTransaction(
          startTime: t,
          endTime: t,
          label: 'clk=${query('clk', t)} data=${query('data', t)}',
        ),
  ];
}

const int _end = 4000;

final Map<String, List<SignalChange>> _signals = {
  // clk toggles every 5 ticks.
  'c': [
    for (var t = 0; t <= _end; t += 5)
      SignalChange(time: t, value: (t ~/ 5).isEven ? '0' : '1'),
  ],
  // data counts every 13 ticks.
  'd': [
    for (var t = 0; t <= _end; t += 13)
      SignalChange(
        time: t,
        value: ((t ~/ 13) % 256).toRadixString(2).padLeft(8, '0'),
      ),
  ],
  // another signal some other view loaded.
  'o': [
    for (var t = 0; t <= _end; t += 3)
      SignalChange(time: t, value: (t ~/ 3).isEven ? '1' : '0'),
  ],
};

const List<Scope> _scopes = [
  Scope(
    name: 'top',
    type: ScopeType.module,
    path: 'top',
    variables: [
      Variable(
        name: 'clk',
        varType: VarType.wire,
        direction: VarDirection.implicit,
        signalRef: 'c',
        scopePath: 'top',
        bitWidth: 1,
      ),
      Variable(
        name: 'data',
        varType: VarType.reg,
        direction: VarDirection.implicit,
        signalRef: 'd',
        scopePath: 'top',
        bitWidth: 8,
      ),
      Variable(
        name: 'other',
        varType: VarType.wire,
        direction: VarDirection.implicit,
        signalRef: 'o',
        scopePath: 'top',
        bitWidth: 1,
      ),
    ],
  ),
];

FakeWaveformDataSource _local() =>
    FakeWaveformDataSource(signals: _signals, scopes: _scopes, endTime: _end);

Future<(RemoteWaveformDataSource, InMemoryPair)> _remote({
  int analysisBudgetBytes =
      RemoteWaveformDataSource.kDefaultAnalysisBudgetBytes,
  Object? signalFailure,
  bool silentLoads = false,
}) async {
  final pair = InMemoryPair();
  final server = BackendServer(
    transport: pair.server,
    openFile: (_) async => DataSourceFileReader(_local(), format: 'TEST'),
    compression: const [RawDeflate()],
  );
  unawaited(server.serve());
  final client = signalFailure == null
      ? BackendClient(pair.client, compression: const [RawDeflate()])
      : _FailingSignalClient(pair.client, signalFailure);
  await client.connect();
  final remote = silentLoads
      ? _SilentLoadRemote(client)
      : RemoteWaveformDataSource(
          client,
          analysisBudgetBytes: analysisBudgetBytes,
        );
  await remote.openFile('/synthetic');
  return (remote, pair);
}

/// A client whose every `signal` request fails with [failure] (the SSH link
/// dropping mid-load, or the server answering an error).
class _FailingSignalClient extends BackendClient {
  _FailingSignalClient(super.transport, this.failure)
    : super(compression: const [RawDeflate()]);

  final Object failure;

  @override
  Future<BackendReply> request(String op, Map<String, Object?> fields) {
    if (op == BackendOp.signal) return Future.error(failure);
    return super.request(op, fields);
  }
}

/// A remote source whose load completes without loading anything: a
/// regression of its contract, which the decoder must not read as data.
class _SilentLoadRemote extends RemoteWaveformDataSource {
  _SilentLoadRemote(super.client);

  @override
  Future<void> loadSignals(Iterable<String> signalRefs) async {}
}

class _SourceNotifier extends WaveformSourceNotifier {
  _SourceNotifier(this._source);

  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

/// The sampler's transactions over [source], bound to clk and data.
Future<(List<String>, ActiveDecoder)> _decode(WaveformDataSource source) async {
  final c = ProviderContainer(
    overrides: <Override>[
      productTelemetryConfig,
      waveformSourceProvider.overrideWith(() => _SourceNotifier(source)),
      betaPeriodProvider.overrideWithValue(false),
      licenseTierProvider.overrideWithValue(LicenseTier.pro),
    ],
  )..listen(activeDecodersProvider, (_, _) {});
  addTearDown(c.dispose);
  final n = c.read(activeDecodersProvider.notifier);
  final id = n.addDecoder(
    'pair_sampler',
    const DecoderConfig(signalBindings: {'clk': 'c', 'data': 'd'}),
  );
  await n.decodeAll();
  final d = c.read(activeDecodersProvider).singleWhere((d) => d.id == id);
  return ([for (final t in d.transactions) t.label], d);
}

void main() {
  setUp(() {
    DecoderRegistry.instance
      ..clear()
      ..register(_samplerDefinition, (_) => const _PairSampler());
  });
  tearDown(DecoderRegistry.instance.clear);

  test('a binding loaded earlier is held while the others load: the '
      'transactions equal the local source', () async {
    final (want, _) = await _decode(_local());
    expect(want, isNotEmpty);
    expect(want.first, startsWith('clk=1 data='));

    // Each signal's size in the analysis set, measured alone.
    final (probe, probePair) = await _remote();
    final size = <String, int>{};
    for (final ref in ['c', 'd', 'o']) {
      final before = probe.analysis.bytes;
      await probe.loadSignal(ref);
      size[ref] = probe.analysis.bytes - before;
    }
    await probePair.client.close();

    // Room for clk and data, or clk and other, never all three. clk was
    // loaded first (by the canvas, say), so it is the least recent: loading
    // data without a hold would evict it, and the decoder would read nulls.
    final budget = size['c']! + size['d']! + size['o']! - 1;
    final (remote, pair) = await _remote(analysisBudgetBytes: budget);
    await remote.loadSignal('c');
    await remote.loadSignal('o');

    final (got, decoder) = await _decode(remote);

    expect(decoder.inputStatus, isNot(DecoderInputStatus.tooLarge));
    expect(got, want);
    expect(remote.isSignalLoaded('c'), isTrue);
    expect(remote.isSignalLoaded('d'), isTrue);
    expect(remote.isSignalLoaded('o'), isFalse, reason: 'evicted for data');
    await pair.client.close();
  });

  group('a bound signal that fails to load: the decoder does not run and '
      'says so, never ok with no transactions', () {
    final failures = <String, Object>{
      'the link drops': const BackendDisconnectedException('link dropped'),
      'the server answers an error': const BackendRequestException(
        BackendErrorCode.internal,
        'read failed',
      ),
    };
    for (final MapEntry(key: why, value: failure) in failures.entries) {
      test(why, () async {
        final (remote, pair) = await _remote(signalFailure: failure);
        final (got, decoder) = await _decode(remote);
        expect(got, isEmpty);
        expect(decoder.inputStatus, DecoderInputStatus.loadFailed);
        expect(DecoderInputStatus.loadFailed.wireName, 'load_failed');
        await pair.client.close();
      });
    }

    test('a load that completes with the signals still not loaded', () async {
      final (remote, pair) = await _remote(silentLoads: true);
      final (got, decoder) = await _decode(remote);
      expect(got, isEmpty);
      expect(decoder.inputStatus, DecoderInputStatus.loadFailed);
      await pair.client.close();
    });
  });
}
