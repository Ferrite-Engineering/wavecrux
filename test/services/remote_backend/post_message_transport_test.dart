// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The webview's transport: frames over the editor-host bridge, with a fake
// bridge standing in for the extension host's relay to an in-process server.
// Expected values come from the local `WellenProvider` for the same file and
// from the protocol spec (§2.2: one frame per message, the relay owns the
// length prefix; an end that receives a malformed or oversized frame closes).

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/editor_host_kind.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_transport.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/host_backend_connection.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/server/open_backend_file_io.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/remote_backend/transport/post_message_transport.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

import '../../helpers/wellen_ffi_library_gate.dart';

/// The extension host as the webview sees it: every `crux.backend` frame the
/// app posts goes to an in-process server, and every frame the server sends
/// comes back as a `crux.backend` message carrying the payload as bytes.
class _RelayBridge implements HostBridgeTransport {
  _RelayBridge() {
    final server = BackendServer(
      transport: _pair.server,
      openFile: openBackendFile,
      // The server offers deflate; the webview client must not get it.
      compression: const [RawDeflate()],
    );
    unawaited(server.serve());
    _pair.client.frames.listen((payload) {
      if (!_inbound.isClosed) {
        _inbound.add(<String, Object?>{
          'type': kHostBridgeBackendFrameType,
          'protocol': kHostBridgeProtocolVersion,
          'frame': payload,
        });
      }
    });
  }

  final InMemoryPair _pair = InMemoryPair();
  final StreamController<Map<String, Object?>> _inbound =
      StreamController<Map<String, Object?>>.broadcast();

  /// Every frame the app posted.
  final List<Map<String, Object?>> posted = [];

  /// Frame headers the app sent to the server.
  final List<Map<String, Object?>> sentHeaders = [];

  @override
  EditorHostKind get hostKind => EditorHostKind.vscode;

  @override
  bool get canPost => true;

  @override
  Stream<Map<String, Object?>> get inbound => _inbound.stream;

  @override
  void post(Map<String, Object?> frame) {
    posted.add(frame);
    if (frame['type'] != kHostBridgeBackendFrameType) return;
    if (frame['close'] == true) {
      unawaited(_pair.client.close());
      return;
    }
    final payload = frame['frame']! as Uint8List;
    sentHeaders.add(BackendFrame.decode(payload).header);
    _pair.client.send(payload);
  }

  /// The host posting [frame] into the webview.
  void deliver(Map<String, Object?> frame) => _inbound.add(frame);

  @override
  void dispose() => unawaited(_inbound.close());
}

/// A bridge with nothing behind it: frames the app posts are recorded, and
/// handed to [onPost] when given.
class _QuietBridge implements HostBridgeTransport {
  _QuietBridge({this.onPost});

  final void Function(_QuietBridge self, Map<String, Object?> frame)? onPost;
  final StreamController<Map<String, Object?>> _inbound =
      StreamController<Map<String, Object?>>.broadcast();
  final List<Map<String, Object?>> posted = [];

  @override
  EditorHostKind get hostKind => EditorHostKind.vscode;

  @override
  bool get canPost => true;

  @override
  Stream<Map<String, Object?>> get inbound => _inbound.stream;

  @override
  void post(Map<String, Object?> frame) {
    posted.add(frame);
    onPost?.call(this, frame);
  }

  void deliver(Map<String, Object?> frame) => _inbound.add(frame);

  @override
  void dispose() => unawaited(_inbound.close());
}

Map<String, Object?> _backendFrame(Object? frame) => <String, Object?>{
  'type': kHostBridgeBackendFrameType,
  'protocol': kHostBridgeProtocolVersion,
  'frame': frame,
};

void main() {
  group('framing over the bridge (no server)', () {
    test('send posts one payload per message, as bytes', () {
      final bridge = _QuietBridge();
      final transport = PostMessageTransport(bridge);
      final payload = BackendFrame({'id': 1, 'op': 'ping'}).encodePayload();
      transport.send(payload);
      expect(bridge.posted, hasLength(1));
      expect(bridge.posted.single['type'], 'crux.backend');
      expect(bridge.posted.single['protocol'], 1);
      expect(bridge.posted.single['frame'], payload);
    });

    test('an inbound backend frame is one payload; other frames are not '
        'for it', () async {
      final bridge = _QuietBridge();
      final transport = PostMessageTransport(bridge);
      final got = <Uint8List>[];
      transport.frames.listen(got.add);
      final payload = BackendFrame({'id': 1, 'ok': true}).encodePayload();
      bridge
        ..deliver(<String, Object?>{'type': 'crux.cxp', 'frame': payload})
        ..deliver(_backendFrame(payload));
      await pumpEventQueue();
      expect(got, [payload]);
    });

    test('`ended` from the host ends the connection with its detail, and a '
        'pending request fails with it', () async {
      final bridge = _QuietBridge();
      final client = BackendClient(PostMessageTransport(bridge));
      final pending = client.request(BackendOp.ping, const {});
      bridge.deliver(<String, Object?>{
        'type': kHostBridgeBackendFrameType,
        'ended': true,
        'detail': 'wavecrux exited with code 3',
      });
      await expectLater(
        pending,
        throwsA(
          isA<BackendDisconnectedException>().having(
            (e) => '$e',
            'text',
            contains('wavecrux exited with code 3'),
          ),
        ),
      );
      expect(client.isClosed, isTrue);
    });

    test('a transport made after the host said `ended` still fails connect '
        'once it sends, from the host repeating it', () async {
      // The host's first `ended` went out before any transport listened, and
      // the bridge's broadcast stream dropped it. The extension host's relay
      // answers every later frame with the same message (protocol.md §2.4).
      const detail = 'the backend exited with code 127';
      Map<String, Object?> ended() => <String, Object?>{
        'type': kHostBridgeBackendFrameType,
        'protocol': kHostBridgeProtocolVersion,
        'ended': true,
        'detail': detail,
      };
      final bridge = _QuietBridge(
        onPost: (self, frame) {
          if (frame['frame'] != null) self.deliver(ended());
        },
      )..deliver(ended());
      await pumpEventQueue();
      final client = BackendClient(PostMessageTransport(bridge));
      await expectLater(
        client.connect(product: 'wavecrux webview'),
        throwsA(
          isA<BackendDisconnectedException>().having(
            (e) => '$e',
            'text',
            contains(detail),
          ),
        ),
      );
      expect(bridge.posted.where((f) => f['frame'] != null), hasLength(1));
    });

    test('the capability global and key match the shim that reads them', () {
      // crux-vscode's shim reads `window.cruxWaveCruxCapabilities.remoteBackend`
      // (WAVECRUX_CAPABILITIES_GLOBAL in packages/wavecrux/src/webview/html.ts)
      // and pins the same literals; a rename on one side alone would send
      // every editor tab down the byte path without an error.
      expect(kHostBridgeCapabilitiesGlobal, 'cruxWaveCruxCapabilities');
      expect(kHostBridgeRemoteBackendCapability, 'remoteBackend');
      expect(kHostBridgeOpenWaveformBackendKind, 'crux.open_waveform_backend');
      expect(kHostBridgeBackendFrameType, 'crux.backend');
    });

    test('a frame that is not bytes ends the connection', () async {
      final bridge = _QuietBridge();
      final transport = PostMessageTransport(bridge);
      bridge.deliver(_backendFrame(42));
      await transport.done;
      expect(transport.endDetail, contains('malformed or oversized'));
    });

    test('a frame over 16 MiB ends the connection', () async {
      final bridge = _QuietBridge();
      final transport = PostMessageTransport(bridge);
      bridge.deliver(_backendFrame(Uint8List(kMaxFrameBytes + 1)));
      await transport.done;
      expect(transport.endDetail, contains('malformed or oversized'));
    });

    test('a frame of exactly 16 MiB is delivered', () async {
      final bridge = _QuietBridge();
      final transport = PostMessageTransport(bridge);
      final got = <int>[];
      transport.frames.listen((f) => got.add(f.length));
      bridge.deliver(_backendFrame(Uint8List(kMaxFrameBytes)));
      await pumpEventQueue();
      expect(got, [kMaxFrameBytes]);
    });

    test('close asks the host to stop the process, once', () async {
      final bridge = _QuietBridge();
      final transport = PostMessageTransport(bridge);
      await transport.close();
      await transport.close();
      expect(
        bridge.posted.where((f) => f['close'] == true),
        hasLength(1),
      );
      expect(() => transport.send(Uint8List(8)), throwsA(anything));
    });
  });

  if (!requireWellenFfiLibrary('post message transport')) return;

  group('through a relay to an in-process server', () {
    const path = 'test/fixtures/fst/vector_formats.fst';
    late WellenProvider local;
    setUp(() async {
      local = WellenProvider();
      await local.openFile(path);
    });
    tearDown(() => local.closeAndRelease());

    test('opens the file, and hierarchy and signals equal local', () async {
      final bridge = _RelayBridge();
      final remote = await openHostBackendWaveform(bridge, path);
      expect(remote.format, 'FST');
      final localVars = local
          .findVariables(const SignalFilter())
          .map((v) => v.signalRef)
          .toList();
      final remoteVars = remote
          .findVariables(const SignalFilter())
          .map((v) => v.signalRef)
          .toList();
      expect(remoteVars, localVars);
      final refs = localVars.toSet().take(8).toList();
      await local.loadSignals(refs);
      await remote.loadSignals(refs);
      for (final r in refs) {
        expect(
          remote.changesInRange(r, 0, local.endTime + 1).map((c) => c.value),
          local.changesInRange(r, 0, local.endTime + 1).map((c) => c.value),
          reason: r,
        );
        expect(
          remote.changesInRange(r, 0, local.endTime + 1).map((c) => c.time),
          local.changesInRange(r, 0, local.endTime + 1).map((c) => c.time),
          reason: r,
        );
      }
      // The webview offers only uncompressed bodies.
      final hello = bridge.sentHeaders.first;
      expect(hello['op'], 'hello');
      expect(hello['z'], ['none']);
      expect(remote.client.hello, isNotNull);
      remote.close();
      await pumpEventQueue();
      expect(bridge.posted.last['close'], isTrue);
      expect(remote.client.isClosed, isTrue);
    });

    test('a file the server cannot open fails, and the connection is '
        'closed', () async {
      final bridge = _RelayBridge();
      await expectLater(
        openHostBackendWaveform(bridge, 'test/fixtures/no_such_file.fst'),
        throwsA(isA<BackendRequestException>()),
      );
      expect(bridge.posted.last['close'], isTrue);
    });
  });
}
