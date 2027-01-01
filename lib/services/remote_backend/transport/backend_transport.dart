// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:typed_data';

/// A connection to a remote backend: frame payloads in each direction
/// (spec/remote-backend/protocol.md §2; the transport owns the length prefix
/// and the preamble, where it has them).
abstract interface class BackendTransport {
  /// Frame payloads from the other end. Ends when the connection does; an
  /// error on it is a transport failure the client reports.
  Stream<Uint8List> get frames;

  /// Sends one frame payload.
  void send(Uint8List payload);

  /// Closes this end.
  Future<void> close();

  /// Completes when the connection has ended, from either side.
  Future<void> get done;

  /// What the transport knows about why it ended (the server's stderr, an
  /// exit code), for the connection log and the error a client raises.
  String? get endDetail;
}

/// Two connected in-process transports: the in-process server the parity
/// tests drive, and any test that needs a backend without a process.
class InMemoryPair {
  InMemoryPair() {
    client = _InMemoryEnd(_toClient, _toServer, _done);
    server = _InMemoryEnd(_toServer, _toClient, _done);
  }

  final StreamController<Uint8List> _toClient = StreamController<Uint8List>();
  final StreamController<Uint8List> _toServer = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();

  late final BackendTransport client;
  late final BackendTransport server;

  /// Bytes sent each way, for the bench and the bounds tests.
  int get bytesToClient => (client as _InMemoryEnd).received;
  int get bytesToServer => (server as _InMemoryEnd).received;
}

class _InMemoryEnd implements BackendTransport {
  _InMemoryEnd(this._in, this._out, this._done);

  final StreamController<Uint8List> _in;
  final StreamController<Uint8List> _out;
  final Completer<void> _done;
  int received = 0;
  late final Stream<Uint8List> _frames = _in.stream.map((f) {
    received += f.length;
    return f;
  });

  @override
  Stream<Uint8List> get frames => _frames;

  @override
  void send(Uint8List payload) {
    if (_out.isClosed) return;
    _out.add(Uint8List.fromList(payload));
  }

  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
    await Future.wait([
      if (!_in.isClosed) _in.close(),
      if (!_out.isClosed) _out.close(),
    ]);
  }

  @override
  Future<void> get done => _done.future;

  @override
  String? get endDetail => null;
}
