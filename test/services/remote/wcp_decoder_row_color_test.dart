// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// `set_item_color` on a decoder row. Decoder rows are not WCP items (they are
// not in `get_item_list`); a client addresses one by its decoder instance id,
// the `instance` every `wavecrux.*Decoder` command takes, in place of `id`.
// The colour `inherit` takes the row's own colour back. Driven over a socket
// against the app's own providers, in both envelopes.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../../helpers/product_telemetry_config.dart';

class _Frames {
  _Frames(this._socket) {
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
      await _waiting!.future.timeout(const Duration(seconds: 3));
    }
    return _frames.removeAt(0);
  }

  void send(Map<String, dynamic> msg) =>
      _socket.add([...utf8.encode(jsonEncode(msg)), 0]);
}

class _MockSource extends Mock implements WaveformDataSource {}

class _FakeSourceNotifier extends WaveformSourceNotifier {
  _FakeSourceNotifier(this._source);
  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

void main() {
  late ProviderContainer container;
  late TabContainerManager tcm;
  late int port;

  const sigA = Variable(
    name: 'a',
    varType: VarType.wire,
    direction: VarDirection.unknown,
    signalRef: 'A',
    scopePath: 'top',
    bitWidth: 1,
  );
  const sigB = Variable(
    name: 'b',
    varType: VarType.wire,
    direction: VarDirection.unknown,
    signalRef: 'B',
    scopePath: 'top',
    bitWidth: 1,
  );

  setUp(() async {
    final source = _MockSource();
    when(
      () => source.findVariables(const SignalFilter()),
    ).thenReturn([sigA, sigB]);
    when(() => source.rootScopes).thenReturn(const [
      Scope(
        name: 'top',
        type: ScopeType.module,
        path: 'top',
        variables: [sigA, sigB],
      ),
    ]);
    when(() => source.startTime).thenReturn(0);
    when(() => source.isSignalLoaded(any())).thenReturn(true);
    when(source.close).thenReturn(null);

    tcm = TabContainerManager(
      extraTabOverrides: [
        waveformSourceProvider.overrideWith(() => _FakeSourceNotifier(source)),
      ],
    );
    container = ProviderContainer(
      overrides: [
        productTelemetryConfig,
        tabContainerManagerProvider.overrideWithValue(tcm),
      ],
    );
    tcm.init(container);
    await container.read(remoteControlProvider.notifier).startServer(0);
    port = container.read(remoteControlProvider).port;
  });

  tearDown(() async {
    await container.read(remoteControlProvider.notifier).stopServer();
    tcm.dispose();
    container.dispose();
  });

  ProviderContainer tab() =>
      tcm.containerFor(container.read(activeTabIdProvider));

  Future<_Frames> connect() async {
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    final frames = _Frames(socket);
    await frames.next(); // greeting
    return frames;
  }

  /// The id dialect, as `wavecrux_ctl` sends it.
  Future<Map<String, dynamic>> send(
    _Frames ws,
    String command,
    Map<String, dynamic> data,
  ) async {
    ws.send({'type': 'command', 'id': 7, 'command': command, 'data': data});
    return await ws.next();
  }

  String addUart(String txRef) => tab()
      .read(activeDecodersProvider.notifier)
      .addDecoder('uart', DecoderConfig(signalBindings: {'tx': txRef}));

  ActiveDecoder decoder(String id) =>
      tab().read(activeDecodersProvider).singleWhere((d) => d.id == id);

  test('"instance" in place of "id" colours that decoder row, and only '
      'it', () async {
    final ws = await connect();
    final first = addUart('A');
    final second = addUart('B');

    final reply = await send(ws, 'set_item_color', {
      'instance': first,
      'color': '#ff8800',
    });
    expect(reply['type'], 'response');
    expect(decoder(first).argbColor, 0xFFFF8800);
    expect(decoder(second).argbColor, isNull);

    // The colour names and short hex a signal row takes work here too.
    await send(ws, 'set_item_color', {'instance': second, 'color': 'Blue'});
    expect(decoder(second).argbColor, 0xFF0000FF);
  });

  test('the spec envelope carries "instance" the same way', () async {
    final ws = await connect();
    final id = addUart('A');
    ws.send({
      'type': 'command',
      'command': 'set_item_color',
      'instance': id,
      'color': '#0f0',
    });
    final reply = await ws.next();
    expect(reply, {'type': 'response', 'command': 'ack'});
    expect(decoder(id).argbColor, 0xFF00FF00);
  });

  test('"inherit" takes the row\'s own colour back', () async {
    final ws = await connect();
    final id = addUart('A');
    await send(ws, 'set_item_color', {'instance': id, 'color': 'red'});
    expect(decoder(id).argbColor, 0xFFFF0000);

    final reply = await send(ws, 'set_item_color', {
      'instance': id,
      'color': ' Inherit ',
    });
    expect(reply['type'], 'response');
    expect(decoder(id).argbColor, isNull);
  });

  test('an unknown instance is "not found" (6) and changes nothing', () async {
    final ws = await connect();
    final id = addUart('A');
    final reply = await send(ws, 'set_item_color', {
      'instance': 'decoder_99',
      'color': 'red',
    });
    expect(reply['type'], 'error');
    expect(reply['code'], 6);
    expect(reply['message'], contains('decoder_99'));
    expect(decoder(id).argbColor, isNull);
  });

  test('both "id" and "instance", neither, or an empty instance is a bad '
      'argument (3)', () async {
    final ws = await connect();
    final id = addUart('A');
    for (final data in <Map<String, dynamic>>[
      {'id': 1, 'instance': id, 'color': 'red'},
      {'color': 'red'},
      {'instance': '', 'color': 'red'},
      {'instance': 3, 'color': 'red'},
    ]) {
      final reply = await send(ws, 'set_item_color', data);
      expect(reply['type'], 'error', reason: '$data');
      expect(reply['code'], 3, reason: '$data');
    }
    expect(decoder(id).argbColor, isNull);
  });

  test('a bad colour on a decoder row is a bad argument (3)', () async {
    final ws = await connect();
    final id = addUart('A');
    final reply = await send(ws, 'set_item_color', {
      'instance': id,
      'color': 'not-a-color',
    });
    expect(reply['code'], 3);
    expect(decoder(id).argbColor, isNull);
  });

  test('"inherit" on a signal row is a bad argument: a signal row has no '
      'colour to inherit', () async {
    final ws = await connect();
    final add = await send(ws, 'add_items', {'item_path': 'top.a'});
    final item =
        (((add['data'] as Map)['items'] as List).first as Map)['id'] as int;
    final before = tab().read(signalGroupsProvider).entries.single.argbColor;
    final reply = await send(ws, 'set_item_color', {
      'id': item,
      'color': 'inherit',
    });
    expect(reply['type'], 'error');
    expect(reply['code'], 3);
    expect(tab().read(signalGroupsProvider).entries.single.argbColor, before);
  });

  test('a signal row inside a group takes its colour by item id', () async {
    final ws = await connect();
    final add = await send(ws, 'add_items', {'item_path': 'top.a'});
    final item =
        (((add['data'] as Map)['items'] as List).first as Map)['id'] as int;
    tab().read(signalGroupsProvider.notifier)
      ..addGroup('bus')
      ..moveSignalIntoGroup(0, 1);
    final group = tab().read(signalGroupsProvider).entries.single;
    expect(group.kind, SignalEntryKind.group);

    final reply = await send(ws, 'set_item_color', {
      'id': item,
      'color': '#123456',
    });
    expect(reply['type'], 'response');
    expect(
      tab().read(signalGroupsProvider).entries.single.children.single.argbColor,
      0xFF123456,
    );
  });

  test('decoder rows are not in get_item_list', () async {
    final ws = await connect();
    addUart('A');
    final list = await send(ws, 'get_item_list', {});
    expect((list['data'] as Map)['items'], isEmpty);
  });
}
