// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The app's root and per-tab providers with a hydrated workspace and the WCP
// server listening, and a client that speaks both envelopes: for tests that
// drive WaveCrux over WCP against real files.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crux_workspace/crux_workspace.dart' show CruxRecentStore;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/recent_lists.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/workspace/wavecrux_workspace_codec.dart';

import 'product_telemetry_config.dart';

/// A WCP client on a socket: sends a command and returns the next frame that
/// is not an event.
class WcpTestClient {
  WcpTestClient(this._socket) {
    _socket.listen(_onData, onDone: () {}, onError: (_) {});
  }

  /// A client connected to the WCP server on [port], past the greeting.
  static Future<WcpTestClient> connect(int port) async {
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    final client = WcpTestClient(socket);
    await client.next(); // greeting
    return client;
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

  /// The next frame that is not an event.
  Future<Map<String, dynamic>> next() async {
    while (true) {
      while (_frames.isEmpty) {
        _waiting = Completer<void>();
        await _waiting!.future.timeout(const Duration(seconds: 20));
      }
      final frame = _frames.removeAt(0);
      if (frame['type'] != 'event') return frame;
    }
  }

  /// A spec-envelope command: parameters at the top level, no id.
  Future<Map<String, dynamic>> spec(
    String command, [
    Map<String, dynamic> params = const {},
  ]) {
    _socket.add([
      ...utf8.encode(
        jsonEncode({'type': 'command', 'command': command, ...params}),
      ),
      0,
    ]);
    return next();
  }

  /// A legacy id-dialect command: parameters under `data`.
  Future<Map<String, dynamic>> legacy(
    String command, [
    Map<String, dynamic> data = const {},
  ]) {
    _socket.add([
      ...utf8.encode(
        jsonEncode({
          'type': 'command',
          'id': 9,
          'command': command,
          'data': data,
        }),
      ),
      0,
    ]);
    return next();
  }

  /// [command]'s reply payload, failing the test on an error frame.
  Future<Map<String, dynamic>> ok(
    String command, [
    Map<String, dynamic> params = const {},
  ]) async {
    final frame = await spec(command, params);
    expect(frame['type'], 'response', reason: '$command: $frame');
    return Map<String, dynamic>.of(frame)
      ..remove('type')
      ..remove('command');
  }
}

class _NoRecentStore implements CruxRecentStore {
  const _NoRecentStore();

  @override
  Future<List<String>> load() async => const <String>[];

  @override
  Future<void> save(List<String> entries) async {}
}

/// The app with an empty, hydrated workspace and the WCP server listening.
/// Torn down at the end of the test that starts it.
class WcpTestApp {
  WcpTestApp._(this.container, this.tcm, this.dir);

  /// The root container.
  final ProviderContainer container;

  /// The per-tab containers, with the app's own tab overrides.
  final TabContainerManager tcm;

  /// A scratch directory, deleted at tear-down; the workspace lives here.
  final Directory dir;

  static Future<WcpTestApp> start({List<Override> overrides = const []}) async {
    final dir = await Directory.systemTemp.createTemp('wcp_test_app_');
    final tcm = TabContainerManager();
    final container = ProviderContainer(
      overrides: [
        productTelemetryConfig,
        recentFiles.storeProvider.overrideWithValue(const _NoRecentStore()),
        tabContainerManagerProvider.overrideWithValue(tcm),
        workspaceServiceProvider.overrideWithValue(
          WorkspaceService(
            codec: const WaveCruxWorkspaceCodec(),
            directoryFactory: () async => dir,
            logger: (_) {},
          ),
        ),
        ...overrides,
      ],
    );
    tcm.init(container);
    await container.read(workspaceProvider.future);
    await container.read(remoteControlProvider.notifier).startServer(0);
    final app = WcpTestApp._(container, tcm, dir);
    addTearDown(app._stop);
    return app;
  }

  Future<void> _stop() async {
    await container.read(remoteControlProvider.notifier).stopServer();
    final tabs = container.read(workspaceProvider).value?.tabs;
    for (final tab in tabs ?? const <Never>[]) {
      tcm.containerFor(tab.id).read(waveformSourceProvider).value?.close();
    }
    tcm.dispose();
    container.dispose();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException catch (_) {}
  }

  /// A connected client, past the greeting.
  Future<WcpTestClient> connect() =>
      WcpTestClient.connect(container.read(remoteControlProvider).port);

  /// The active tab's container.
  ProviderContainer get activeTab =>
      tcm.containerFor(container.read(activeTabIdProvider));
}
