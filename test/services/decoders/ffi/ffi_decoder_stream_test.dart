// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Decoder chains through the plugin ABI (1.4), end to end: the C fixture
// `test_plugin_stream` (producer, relay, reader) loaded by the real loader
// and run by the real decode run over a waveform written here. Every expected
// label, time and status is derived by hand from the fixture's documented
// behaviour (its header comment) and the waveform below, never from the Dart
// code under test.
//
// The waveform, at a 10 ps timescale (10 000 fs per tick):
//   bus 1: clk1 rises at ticks 10, 30, 50; data1 is 5, 7, 9 at those edges.
//   bus 2: clk2 rises at ticks 20, 40; data2 is 0x11 (17), 0x22 (34).

@TestOn('vm')
library;

import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:crux_license/crux_license.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/timescale_unit.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_plugin/decoder_plugin_load_status.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/ffi/decoder_abi_bindings.g.dart';
import 'package:wavecrux/services/decoders/ffi/ffi_decoder_loader.dart';
import 'package:wavecrux/services/decoders/ffi/plugin_directory_resolver.dart';

import '../../../helpers/fake_waveform_data_source.dart';
import '../../../helpers/product_telemetry_config.dart';

const _fixtures = <String, String>{
  'test_plugin_stream': 'test_stream',
  'test_plugin_stream_v13': 'test_stream_v13',
  'test_plugin_v13_slot': 'test_v13_slot',
};

const _tick = 10000; // fs per tick at 10 ps

List<SignalChange> _clock(List<int> rises) => [
  const SignalChange(time: 0, value: '0'),
  for (final t in rises) ...[
    SignalChange(time: t, value: '1'),
    SignalChange(time: t + 5, value: '0'),
  ],
];

List<SignalChange> _data(List<(int, int)> values) => [
  const SignalChange(time: 0, value: '00000000'),
  for (final (t, v) in values)
    SignalChange(time: t, value: v.toRadixString(2).padLeft(8, '0')),
];

final _waveform = <String, List<SignalChange>>{
  'clk1': _clock([10, 30, 50]),
  'data1': _data([(5, 5), (25, 7), (45, 9)]),
  'clk2': _clock([20, 40]),
  'data2': _data([(15, 0x11), (35, 0x22)]),
};

class _FakeSourceNotifier extends WaveformSourceNotifier {
  _FakeSourceNotifier(this._source);

  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

void main() {
  late Directory pluginRoot;
  late String ext;
  late bool toolchain;

  setUpAll(() {
    pluginRoot = Directory(
      '${_findRepoRoot().path}/test/fixtures/decoder_plugins',
    );
    ext = _platformLibraryExtension();
    toolchain = _ensureToolchainAndBuild(pluginRoot, ext);
  });

  tearDown(DecoderRegistry.instance.clear);

  /// Loads [fixture] into the app's registry, as the app's loader does.
  Future<List<DecoderPluginInfoLike>> load(String fixture) async {
    final dir = await Directory.systemTemp.createTemp('wc_stream_test_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final lib = _fixtures[fixture]!;
    await File(
      '${pluginRoot.path}/$fixture/lib$lib.$ext',
    ).copy('${dir.path}/lib$lib.$ext');
    DecoderRegistry.instance.clear();
    final loader = FfiDecoderLoader(
      resolver: _OverrideResolver(directory: dir),
      registry: DecoderRegistry.instance,
    );
    addTearDown(loader.dispose);
    final infos = await loader.scan();
    return [
      for (final i in infos)
        (
          status: i.loadStatus,
          error: i.errorMessage,
          ids: i.registeredDecoderIds,
        ),
    ];
  }

  ProviderContainer container() {
    final source = FakeWaveformDataSource(
      signals: _waveform,
      endTime: 100,
      timescale: const Timescale(factor: 10, unit: TimescaleUnit.picoSeconds),
    );
    final c = ProviderContainer(
      overrides: <Override>[
        productTelemetryConfig,
        waveformSourceProvider.overrideWith(() => _FakeSourceNotifier(source)),
        betaPeriodProvider.overrideWithValue(true),
        licenseTierProvider.overrideWithValue(LicenseTier.openCore),
      ],
    )..listen(activeDecodersProvider, (_, _) {});
    addTearDown(c.dispose);
    return c;
  }

  String producer(
    ActiveDecodersNotifier n,
    int bus, {
    Map<String, Object> parameters = const {},
  }) => n.addDecoder(
    'test_stream_producer',
    DecoderConfig(
      signalBindings: {'clk': 'clk$bus', 'data': 'data$bus'},
      parameters: parameters,
    ),
  );

  DecoderInputRef ref(String decoderId, int instance) => DecoderInputRef(
    decoderId: decoderId,
    instanceNumber: instance,
    output: 'out',
  );

  String reader(
    ActiveDecodersNotifier n,
    DecoderInputRef a, {
    DecoderInputRef? b,
    Map<String, Object> parameters = const {},
  }) => n.addDecoder(
    'test_stream_reader',
    DecoderConfig(
      signalBindings: const {},
      parameters: parameters,
      inputs: {'a': a, 'b': ?b},
    ),
  );

  String relay(
    ActiveDecodersNotifier n,
    DecoderInputRef input, {
    Map<String, Object> parameters = const {},
  }) => n.addDecoder(
    'test_stream_relay',
    DecoderConfig(
      signalBindings: const {},
      parameters: parameters,
      inputs: {'in': input},
    ),
  );

  ActiveDecoder byId(ProviderContainer c, String id) =>
      c.read(activeDecodersProvider).singleWhere((d) => d.id == id);

  List<String> labels(ProviderContainer c, String id) => [
    for (final t in byId(c, id).transactions) t.label,
  ];

  group('stream plugins', () {
    test('the manifest streams load into the definitions', () async {
      if (_skip(toolchain)) return;
      final infos = await load('test_plugin_stream');
      expect(infos.single.status, DecoderPluginLoadStatus.loaded);
      expect(infos.single.ids, [
        'test_stream_producer',
        'test_stream_relay',
        'test_stream_reader',
      ]);
      final producerDef = DecoderRegistry.instance.getDefinition(
        'test_stream_producer',
      )!;
      expect(producerDef.outputs.single.stream, 'test.counter');
      expect(
        [for (final f in producerDef.outputs.single.fields) f.name],
        ['value', 'edge', 'tag'],
      );
      final readerDef = DecoderRegistry.instance.getDefinition(
        'test_stream_reader',
      )!;
      expect([for (final i in readerDef.inputs) i.name], ['a', 'b']);
      expect(readerDef.inputs.first.displayName, 'Input A');
      expect(readerDef.inputs.last.optional, isTrue);
      expect(readerDef.requiredSignals, isEmpty);
    });

    test('two producers on two buses feed two readers, each its own, at '
        'exact femtosecond times', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final c = container();
      final n = c.read(activeDecodersProvider.notifier);
      producer(n, 1);
      producer(n, 2);
      final r1 = reader(n, ref('test_stream_producer', 1));
      final r2 = reader(n, ref('test_stream_producer', 2));

      await n.decodeAll();

      expect(labels(c, r1), ['a:5', 'a:7', 'a:9']);
      expect(
        [for (final t in byId(c, r1).transactions) t.startTime],
        [
          10,
          30,
          50,
        ],
      );
      expect(
        [for (final t in byId(c, r1).transactions) t.fields['start_fs']],
        ['${10 * _tick}', '${30 * _tick}', '${50 * _tick}'],
      );
      expect(labels(c, r2), ['a:17', 'a:34']);
      expect(
        [for (final t in byId(c, r2).transactions) t.startTime],
        [
          20,
          40,
        ],
      );
      expect(byId(c, r1).inputStatus, DecoderInputStatus.ok);
    });

    test(
      'config_json requests an output only when a reader is bound',
      () async {
        if (_skip(toolchain)) return;
        await load('test_plugin_stream');
        final c = container();
        final n = c.read(activeDecodersProvider.notifier);
        final alone = producer(n, 1);
        final read = producer(n, 2);
        reader(n, ref('test_stream_producer', 2));

        await n.decodeAll();

        expect(labels(c, alone), ['v=5', 'v=7', 'v=9']);
        for (final t in byId(c, alone).transactions) {
          expect(t.fields.containsKey('outputs'), isFalse);
        }
        for (final t in byId(c, read).transactions) {
          expect(t.fields['outputs'], 'out');
        }
      },
    );

    test('a chain of three, drained after every record, with '
        'NEED_MORE_SLOTS on the relay drain and the reader feed', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final c = container();
      final n = c.read(activeDecodersProvider.notifier);
      producer(n, 1);
      final mid = relay(
        n,
        ref('test_stream_producer', 1),
        parameters: const {'slots': 1},
      );
      final end = reader(
        n,
        ref('test_stream_relay', 1),
        parameters: const {'slots': 1},
      );

      await n.decodeAll();

      // The relay adds 1 to each value and 1 fs to each time; a relay that
      // was not drained after every record would have returned an error
      // and left the reader `failed`.
      expect(byId(c, mid).inputStatus, DecoderInputStatus.ok);
      expect(byId(c, end).inputStatus, DecoderInputStatus.ok);
      expect(labels(c, end), ['a:6', 'a:8', 'a:10']);
      expect(
        [for (final t in byId(c, end).transactions) t.fields['start_fs']],
        ['${10 * _tick + 1}', '${30 * _tick + 1}', '${50 * _tick + 1}'],
      );
      // 1 fs past a tick: the start rounds down to the tick, the end up.
      expect(
        [
          for (final t in byId(c, end).transactions) (t.startTime, t.endTime),
        ],
        [(10, 11), (30, 31), (50, 51)],
      );
    });

    test('a drain that asks for no more slots than it was given gets a '
        'bigger buffer instead of the same one forever', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final c = container();
      final n = c.read(activeDecodersProvider.notifier);
      producer(n, 1);
      // `slots` = 2: the relay's drain returns NEED_MORE_SLOTS with the
      // count left as given until it is offered more than its first call
      // had. A host that re-offers the same size never returns.
      final mid = relay(
        n,
        ref('test_stream_producer', 1),
        parameters: const {'slots': 2},
      );
      final end = reader(n, ref('test_stream_relay', 1));

      await n.decodeAll();

      // Same chain as above: values + 1, so 5, 7, 9 become 6, 8, 10.
      expect(byId(c, mid).inputStatus, DecoderInputStatus.ok);
      expect(byId(c, end).inputStatus, DecoderInputStatus.ok);
      expect(labels(c, end), ['a:6', 'a:8', 'a:10']);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('an optional input bound to a second producer: both inputs reach '
        'the reader merged by time', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final c = container();
      final n = c.read(activeDecodersProvider.notifier);
      producer(n, 1);
      producer(n, 2);
      final r = reader(
        n,
        ref('test_stream_producer', 1),
        b: ref('test_stream_producer', 2),
      );

      await n.decodeAll();

      expect(labels(c, r), ['a:5', 'b:17', 'a:7', 'b:34', 'a:9']);
    });

    test('an invalid record gives the reader failed and nothing, directly '
        'and through a relay', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final c = container();
      final n = c.read(activeDecodersProvider.notifier);
      producer(n, 1, parameters: const {'fail_at': 2});
      final direct = reader(n, ref('test_stream_producer', 1));
      final mid = relay(n, ref('test_stream_producer', 1));
      final end = reader(n, ref('test_stream_relay', 1));

      await n.decodeAll();

      expect(byId(c, direct).transactions, isEmpty);
      expect(byId(c, direct).inputStatus, DecoderInputStatus.failed);
      expect(byId(c, mid).inputStatus, DecoderInputStatus.failed);
      expect(byId(c, end).transactions, isEmpty);
      expect(byId(c, end).inputStatus, DecoderInputStatus.failed);
      expect(byId(c, end).inputStatusInput, 'a');
    });

    test('a reader with no producer bound is unbound and not run', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final c = container();
      final n = c.read(activeDecodersProvider.notifier);
      final r = n.addDecoder(
        'test_stream_reader',
        const DecoderConfig(signalBindings: {}),
      );

      await n.decodeAll();

      expect(byId(c, r).transactions, isEmpty);
      expect(byId(c, r).inputStatus, DecoderInputStatus.unbound);
      expect(byId(c, r).inputStatusInput, 'a');
    });

    test('a reading decoder is never fed samples: its plain decode is '
        'empty', () async {
      if (_skip(toolchain)) return;
      await load('test_plugin_stream');
      final factory = DecoderRegistry.instance.getFactory(
        'test_stream_reader',
      )!;
      // The fixture's `feed` returns an error if it is ever called; the
      // adapter does not call it for a decoder that declares inputs.
      final txs = factory(const DecoderConfig(signalBindings: {})).decode(
        0,
        100,
        (_, _) => null,
        (_, _, _) => const [],
      );
      expect(txs, isEmpty);
    });
  });

  group('ABI version rule', () {
    test('a 1.3 library that declares streams is refused with "rebuild '
        'against 1.4" and registers nothing', () async {
      if (_skip(toolchain)) return;
      final infos = await load('test_plugin_stream_v13');
      expect(infos.single.status, DecoderPluginLoadStatus.manifestInvalid);
      expect(infos.single.error, contains('rebuild against 1.4'));
      expect(infos.single.ids, isEmpty);
      expect(
        DecoderRegistry.instance.isRegistered('test_stream_v13'),
        isFalse,
      );
    });

    test('a 1.3 plugin still loads and decodes; its streams slot is never '
        'read', () async {
      if (_skip(toolchain)) return;
      final infos = await load('test_plugin_v13_slot');
      expect(infos.single.status, DecoderPluginLoadStatus.loaded);
      final def = DecoderRegistry.instance.getDefinition('test_v13_slot')!;
      expect(def.outputs, isEmpty);
      expect(def.inputs, isEmpty);
      final txs = DecoderRegistry.instance
          .getFactory('test_v13_slot')!(
            const DecoderConfig(signalBindings: {'data': 'd'}),
          )
          .decode(0, 10, (_, _) => '1', (_, _, _) => const [(0, '1')]);
      expect([for (final t in txs) t.label], ['ok']);
    });
  });

  group('struct sizes', () {
    test('match the header on a 64-bit host', () {
      expect(ffi.sizeOf<WcValue>(), 32);
      expect(ffi.sizeOf<WcRecord>(), 40);
      expect(ffi.sizeOf<WcDecoderStreams>(), 24);
    });
  });
}

typedef DecoderPluginInfoLike = ({
  DecoderPluginLoadStatus status,
  String? error,
  List<String> ids,
});

bool _skip(bool toolchain) {
  if (!toolchain) {
    markTestSkipped('C toolchain unavailable; cannot build plugin fixtures');
    return true;
  }
  return false;
}

class _OverrideResolver extends PluginDirectoryResolver {
  _OverrideResolver({required this.directory})
    : super(
        context: PluginPlatformContext(
          platform: Platform.isMacOS
              ? PluginHostPlatform.macos
              : Platform.isWindows
              ? PluginHostPlatform.windows
              : PluginHostPlatform.linux,
          appSupportPath: directory.path,
        ),
      );

  final Directory directory;

  @override
  List<Directory> resolveDirectories({
    List<String> userConfigured = const <String>[],
    String? envVarRaw,
    bool Function(String path)? exists,
  }) => <Directory>[directory];
}

String _platformLibraryExtension() {
  if (Platform.isMacOS) return 'dylib';
  if (Platform.isWindows) return 'dll';
  return 'so';
}

Directory _findRepoRoot() {
  var dir = Directory.current;
  for (var i = 0; i < 8; i++) {
    if (File('${dir.path}/pubspec.yaml').existsSync()) return dir;
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  throw StateError('cannot find pubspec.yaml from ${Directory.current.path}');
}

/// Builds the fixtures unless every one of them is already built, as the
/// loader test does; false when there is no C toolchain.
bool _ensureToolchainAndBuild(Directory pluginRoot, String ext) {
  final allBuilt = _fixtures.entries.every(
    (e) => File('${pluginRoot.path}/${e.key}/lib${e.value}.$ext').existsSync(),
  );
  if (allBuilt) return true;
  if (Platform.isWindows) {
    final result = Process.runSync('cmd', [
      '/c',
      '${pluginRoot.path}\\build_test_plugins.bat',
    ], runInShell: true);
    return result.exitCode == 0;
  }
  final result = Process.runSync('bash', [
    '${pluginRoot.path}/build_test_plugins.sh',
  ]);
  return result.exitCode == 0;
}
