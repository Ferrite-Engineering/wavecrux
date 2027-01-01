// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The app's surfaces refuse a path more than one variable holds, as the
// command line does (`test/headless/ambiguous_signal_path_test.dart`): the
// in-app assistant's `getTransitionsInWindow`, WCP's `wavecrux.getValueAt`
// and `add_items`, a CXP inbound `request_highlight`, and a `wavecrux://`
// link. Each reads a holder by its path and declared index instead.
//
// `test/fixtures/cxp_signal_values/bit_declared.vcd` declares `q [3]` and
// `q [1]` one bit at a time; the reader (wellen) names both `tb.dut.q`.
// `r [3]` and `r [2]` are joined into one 2-bit `tb.dut.r`. Every expected
// value below is read off the file's lines (its PROVENANCE.md): at #0 q [3]
// is 1, q [1] is 0 and r is 10; at #10 q [3] is 0, q [1] is 1 and r is 01.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpHandlerResult;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/core/providers/ai_tool_registry_provider.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/ai/ai_tool_result.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/headless/wave_file_cache.dart';
import 'package:wavecrux/services/links/wavecrux_link_handler.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../helpers/cxp_test_overrides.dart';
import '../helpers/product_telemetry_config.dart';
import '../helpers/wellen_ffi_library_gate.dart';

final String _file = p.absolute(
  'test',
  'fixtures',
  'cxp_signal_values',
  'bit_declared.vcd',
);

final Provider<Ref> _refProbe = Provider<Ref>((ref) => ref);

class _SourceNotifier extends WaveformSourceNotifier {
  _SourceNotifier(this._source);
  final WaveformDataSource? _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

/// The variable of `tb.dut.q` declared `[msb]`, found by its declaration
/// rather than by any resolver under test.
Variable _qBit(WaveformDataSource source, int msb) => source
    .findVariables(const SignalFilter())
    .singleWhere((v) => v.fullPath == 'tb.dut.q' && v.indexRange?.msb == msb);

// ── a WCP client ──────────────────────────────────────────────────────────────

class _WcpSocket {
  _WcpSocket(this._socket) {
    _socket.listen(_onData, onDone: () {}, onError: (_) {});
  }

  final Socket _socket;
  final List<int> _buf = [];
  final List<Map<String, dynamic>> _frames = [];
  Completer<void>? _waiting;

  void _onData(List<int> chunk) {
    _buf.addAll(chunk);
    while (true) {
      final idx = _buf.indexOf(0);
      if (idx < 0) break;
      final bytes = List<int>.from(_buf.sublist(0, idx));
      _buf.removeRange(0, idx + 1);
      if (bytes.isNotEmpty) {
        _frames.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
        _waiting?.complete();
        _waiting = null;
      }
    }
  }

  Future<Map<String, dynamic>> next() async {
    while (_frames.isEmpty) {
      _waiting = Completer<void>();
      await _waiting!.future.timeout(const Duration(seconds: 5));
    }
    return _frames.removeAt(0);
  }

  /// A legacy id-dialect command: parameters under `data`.
  Future<Map<String, dynamic>> send(
    String command,
    Map<String, dynamic> data,
  ) {
    _socket.add([
      ...utf8.encode(
        jsonEncode({
          'type': 'command',
          'id': 7,
          'command': command,
          'data': data,
        }),
      ),
      0,
    ]);
    return next();
  }
}

/// The app with [source] in its active tab and the WCP server listening: a
/// connected client, and the active tab's container.
Future<(_WcpSocket, ProviderContainer)> _connectWcp(
  WaveformDataSource source,
) async {
  final tcm = TabContainerManager(
    extraTabOverrides: [
      waveformSourceProvider.overrideWith(() => _SourceNotifier(source)),
    ],
  );
  final container = ProviderContainer(
    overrides: [
      productTelemetryConfig,
      tabContainerManagerProvider.overrideWithValue(tcm),
      waveformSourceProvider.overrideWith(() => _SourceNotifier(null)),
    ],
  );
  tcm.init(container);
  final notifier = container.read(remoteControlProvider.notifier);
  await notifier.startServer(0);
  addTearDown(() async {
    await notifier.stopServer();
    tcm.dispose();
    container.dispose();
  });
  final socket = await Socket.connect(
    '127.0.0.1',
    container.read(remoteControlProvider).port,
  );
  addTearDown(socket.destroy);
  final ws = _WcpSocket(socket);
  await ws.next(); // greeting
  return (ws, tcm.containerFor(container.read(activeTabIdProvider)));
}

/// A root container with [source] loaded, for the assistant and CXP.
ProviderContainer _app(WaveformDataSource source) {
  final container = ProviderContainer(
    overrides: [
      ...cxpTestOverrides,
      productTelemetryConfig,
      waveformSourceProvider.overrideWith(() => _SourceNotifier(source)),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<AiToolResult> _assistant(
  ProviderContainer c,
  String tool,
  Map<String, Object?> args,
) => c.read(aiToolRegistryProvider).invoke(c.read(_refProbe), tool, args);

List<(Object?, Object?)> _changes(Map<String, Object?> data) =>
    (data['transitions']! as List<Object?>)
        .cast<Map<String, Object?>>()
        .map((t) => (t['time'], t['value']))
        .toList();

/// A 1-bit wire [name] under [scope], declared [index] when given.
Variable _bit(String scope, String name, String ref, {int? index}) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.unknown,
  signalRef: ref,
  scopePath: scope,
  bitWidth: 1,
  indexRange: index == null ? null : VarIndexRange(index, index),
);

void main() {
  test('a link tail that a shared path also ends with names no signal, '
      'though one other path has that tail', () {
    // `a.q` is held by two bits, `b.q` by one wire: the tail `q` could mean
    // either, so it opens neither.
    final all = <Variable>[
      _bit('a', 'q', 's1', index: 3),
      _bit('a', 'q', 's2', index: 1),
      _bit('b', 'q', 's3'),
    ];
    expect(resolveWaveCruxLinkSignal('q', all), isNull);
    expect(resolveWaveCruxLinkSignal('b.q', all)?.signalRef, 's3');
    expect(resolveWaveCruxLinkSignal('a.q', all), isNull);
    expect(resolveWaveCruxLinkSignal('q[3]', all)?.signalRef, 's1');
  });

  if (!requireWellenFfiLibrary('ambiguous signal paths in the app')) return;

  late WaveFile wave;
  setUp(() async {
    wave = await openWithWellen(_file);
    addTearDown(wave.close);
  });

  group("the assistant's getTransitionsInWindow", () {
    test('refuses the shared path as ambiguous, naming each holder, and '
        'reads no value for it', () async {
      final c = _app(wave.source);
      final r = await _assistant(c, 'getTransitionsInWindow', {
        'signal': 'tb.dut.q',
        'startTime': 0,
        'endTime': 20,
      });
      expect(r.isError, isTrue, reason: '${r.data}');
      expect(r.error, contains('ambiguous'));
      expect(r.error, contains('`tb.dut.q[3]`'));
      expect(r.error, contains('`tb.dut.q[1]`'));
      expect(r.citations, isEmpty);
    });

    test('still reads a joined vector', () async {
      final c = _app(wave.source);
      final r = await _assistant(c, 'getTransitionsInWindow', {
        'signal': 'tb.dut.r',
        'startTime': 0,
        'endTime': 20,
      });
      expect(r.isError, isFalse, reason: r.error);
      expect(r.data['signal'], 'tb.dut.r');
      expect(_changes(r.data), <Object?>[(0, '10'), (10, '01')]);
    });

    test('reads a bit by its path and declared index, under that '
        'name', () async {
      final c = _app(wave.source);
      final r = await _assistant(c, 'getTransitionsInWindow', {
        'signal': 'tb.dut.q[3]',
        'startTime': 0,
        'endTime': 20,
      });
      expect(r.isError, isFalse, reason: r.error);
      expect(r.data['signal'], 'tb.dut.q[3]');
      expect(r.data['signalRef'], _qBit(wave.source, 3).signalRef);
      expect(_changes(r.data), <Object?>[(0, '1'), (10, '0')]);
    });
  });

  group("the assistant's getSelectionContext", () {
    test('refuses the shared path as ambiguous, naming each holder', () async {
      final c = _app(wave.source);
      final r = await _assistant(c, 'getSelectionContext', {
        'signals': ['tb.dut.r', 'tb.dut.q'],
        'startTime': 0,
        'endTime': 20,
      });
      expect(r.isError, isTrue, reason: '${r.data}');
      expect(r.error, contains('ambiguous'));
      expect(r.error, contains('`tb.dut.q[3]`'));
      expect(r.citations, isEmpty);
    });

    test('names a bit by its path and declared index', () async {
      final c = _app(wave.source);
      final r = await _assistant(c, 'getSelectionContext', {
        'signals': ['tb.dut.q[1]'],
        'startTime': 0,
        'endTime': 20,
      });
      expect(r.isError, isFalse, reason: r.error);
      final signals = (r.data['signals']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(signals.map((s) => s['path']), ['tb.dut.q[1]']);
      expect(
        r.citations.map((c) => c.signalPath).toSet(),
        {'tb.dut.q[1]'},
      );
    });
  });

  group('WCP', () {
    test('getValueAt refuses the shared path as ambiguous with its '
        'not-found error', () async {
      final (ws, _) = await _connectWcp(wave.source);
      final msg = await ws.send('wavecrux.getValueAt', {
        'signal_path': 'tb.dut.q',
        'time': 0,
      });
      expect(msg['type'], 'error', reason: '$msg');
      expect(msg['code'], 6);
      expect(msg['message'], contains('Item not found'));
      expect(msg['message'], contains('ambiguous'));
    });

    test('getValueAt still reads a joined vector, and a bit by its '
        'index', () async {
      final (ws, _) = await _connectWcp(wave.source);
      for (final (path, time, value) in <(String, int, String)>[
        ('tb.dut.r', 0, '10'),
        ('tb.dut.r', 10, '01'),
        ('tb.dut.q[3]', 0, '1'),
        ('tb.dut.q[1]', 0, '0'),
        ('tb.dut.q[1]', 10, '1'),
      ]) {
        final msg = await ws.send('wavecrux.getValueAt', {
          'signal_path': path,
          'time': time,
        });
        expect(msg['type'], 'response', reason: '$path: $msg');
        expect((msg['data'] as Map)['value'], value, reason: '$path @$time');
      }
    });

    test('add_items refuses the shared path and adds nothing', () async {
      final (ws, tab) = await _connectWcp(wave.source);
      final msg = await ws.send('add_items', {'item_path': 'tb.dut.q'});
      expect(msg['type'], 'error', reason: '$msg');
      expect(msg['code'], 6);
      expect(msg['message'], contains('ambiguous'));
      expect(tab.read(signalGroupsProvider).entries, isEmpty);
    });

    test('add_items adds the bit its indexed name names', () async {
      final (ws, tab) = await _connectWcp(wave.source);
      final msg = await ws.send('add_items', {'item_path': 'tb.dut.q[1]'});
      expect(msg['type'], 'response', reason: '$msg');
      final entries = tab.read(signalGroupsProvider).entries;
      expect(entries, hasLength(1));
      expect(entries.single.signalRef, _qBit(wave.source, 1).signalRef);
    });
  });

  group('a CXP inbound request_highlight', () {
    Future<CruxCxpHandlerResult> highlight(
      ProviderContainer c,
      String path,
    ) => dispatchCxpHighlight(
      c.read(_refProbe),
      ElementId(kind: ElementKind.signal, path: path),
    );

    test('declines the shared path as ambiguous and adds nothing', () async {
      final c = _app(wave.source);
      final result = await highlight(c, 'tb.dut.q');
      expect(result.honored, isFalse);
      expect(result.reason, contains('ambiguous'));
      expect(c.read(signalGroupsProvider).entries, isEmpty);
    });

    test('declines a differently rooted path whose tail is the shared '
        'one', () async {
      final c = _app(wave.source);
      final result = await highlight(c, 'top.dut.q');
      expect(result.honored, isFalse);
      expect(result.reason, contains('ambiguous'));
      expect(c.read(signalGroupsProvider).entries, isEmpty);
    });

    test('still highlights a joined vector', () async {
      final c = _app(wave.source);
      final result = await highlight(c, 'tb.dut.r');
      expect(result.honored, isTrue, reason: result.reason);
    });

    test('highlights the bit its indexed name names', () async {
      final c = _app(wave.source);
      final result = await highlight(c, 'tb.dut.q[3]');
      expect(result.honored, isTrue, reason: result.reason);
      expect(
        c.read(signalGroupsProvider).entries.map((e) => e.signalRef),
        <String?>[_qBit(wave.source, 3).signalRef],
      );
    });
  });

  group('a wavecrux:// link', () {
    test('names no signal by the shared path, or by its tail', () {
      final all = wave.source.findVariables(const SignalFilter());
      expect(resolveWaveCruxLinkSignal('tb.dut.q', all), isNull);
      expect(resolveWaveCruxLinkSignal('dut.q', all), isNull);
    });

    test('opens each bit by its indexed name, and a joined vector by its '
        'path', () {
      final all = wave.source.findVariables(const SignalFilter());
      expect(
        resolveWaveCruxLinkSignal('tb.dut.q[3]', all)?.signalRef,
        _qBit(wave.source, 3).signalRef,
      );
      expect(
        resolveWaveCruxLinkSignal('dut.q[1]', all)?.signalRef,
        _qBit(wave.source, 1).signalRef,
      );
      expect(resolveWaveCruxLinkSignal('tb.dut.r', all)?.bitWidth, 2);
    });
  });
}
