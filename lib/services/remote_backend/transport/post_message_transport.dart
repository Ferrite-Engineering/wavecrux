// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The webview's transport to the remote backend: frames over the editor-host
// bridge, with the extension host relaying to `wavecrux serve --stdio` beside
// the file (spec/remote-backend/protocol.md §2.2, "On a message channel").
//
// The relay owns the preamble and the length prefix; each bridge message here
// is one frame payload. Pure Dart over the bridge's transport seam, so the VM
// suite drives it with a fake channel.

import 'dart:async';
import 'dart:typed_data';

import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_transport.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';

/// A [BackendTransport] over the editor-host bridge.
///
/// Inbound: every [kHostBridgeBackendFrameType] message carrying `frame`
/// bytes is one frame payload. A message with `ended: true` is the host
/// saying the backend process ended; a `frame` that is not bytes or is over
/// [kMaxFrameBytes] ends the connection (both ends refuse a malformed frame
/// and close, §2.2). Outbound: each payload is posted as `{type, protocol,
/// frame}`, and [close] posts `close: true` so the host stops the process.
class PostMessageTransport implements BackendTransport {
  /// Listens on [channel] at once, so no frame the host relays before a
  /// client subscribes is lost.
  PostMessageTransport(this._channel) {
    _sub = _channel.inbound.listen(
      _onFrame,
      onDone: () => _end('the editor host closed the bridge'),
    );
  }

  final HostBridgeTransport _channel;
  late final StreamSubscription<Map<String, Object?>> _sub;
  final StreamController<Uint8List> _frames = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  String? _endDetail;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Future<void> get done => _done.future;

  @override
  String? get endDetail => _endDetail;

  void _onFrame(Map<String, Object?> frame) {
    if (_done.isCompleted) return;
    if (frame['type'] != kHostBridgeBackendFrameType) return;
    if (frame['ended'] == true) {
      final detail = frame['detail'];
      _end(
        detail is String && detail.isNotEmpty
            ? detail
            : 'the backend process ended',
      );
      return;
    }
    final payload = hostBridgeBytesFrom(
      frame['frame'],
      maxBytes: kMaxFrameBytes,
    );
    if (payload == null) {
      _end('the editor host relayed a malformed or oversized frame');
      return;
    }
    _frames.add(payload);
  }

  @override
  void send(Uint8List payload) {
    if (_done.isCompleted) {
      throw BackendProtocolException(
        'The backend connection has ended: ${_endDetail ?? 'closed'}',
      );
    }
    if (payload.length > kMaxFrameBytes) {
      throw BackendProtocolException(
        'A frame of ${payload.length} bytes is over the limit',
      );
    }
    if (!_channel.canPost) {
      _end('the editor host cannot be reached');
      throw const BackendProtocolException(
        'The editor host cannot be reached',
      );
    }
    _channel.post(<String, Object?>{
      'type': kHostBridgeBackendFrameType,
      'protocol': kHostBridgeProtocolVersion,
      'frame': payload,
    });
  }

  @override
  Future<void> close() async {
    if (_done.isCompleted) return;
    _channel.post(<String, Object?>{
      'type': kHostBridgeBackendFrameType,
      'protocol': kHostBridgeProtocolVersion,
      'close': true,
    });
    _end('closed by the client');
  }

  void _end(String detail) {
    if (_done.isCompleted) return;
    _endDetail = detail;
    _done.complete();
    unawaited(_sub.cancel());
    unawaited(_frames.close());
  }
}
