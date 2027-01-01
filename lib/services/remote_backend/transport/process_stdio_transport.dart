// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';

/// A backend over a child process's stdio: `wavecrux serve --stdio` run
/// locally, or the same behind `ssh`. The argv runs with no shell. The
/// child's first bytes must be the preamble; frames follow, length-prefixed.
/// Its stderr is kept line by line for the connection log, never parsed.
class ProcessStdioTransport implements BackendTransport {
  ProcessStdioTransport._(this._process) {
    _process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _addStderr,
          onError: (Object _) {},
          onDone: _stderrDone.complete,
        );
    _process.stdout.listen(
      _onStdout,
      onError: _end,
      // The exit code and the last stderr lines say why; wait a moment for
      // them before ending.
      onDone: () => unawaited(_endAfterExit()),
      cancelOnError: true,
    );
    unawaited(
      _process.exitCode.then((code) {
        _exitCode = code;
        // stdout may close before the exit code is known; end only once.
        return _endAfterExit();
      }),
    );
  }

  /// Starts [argv] (no shell) and waits for the preamble. Throws
  /// [BackendBannerException] when the child prints anything else first,
  /// [BackendVersionException] for another protocol major, and a
  /// [ProcessException] when it cannot start.
  static Future<ProcessStdioTransport> start(
    List<String> argv, {
    Map<String, String>? environment,
    String? workingDirectory,
    Duration preambleTimeout = const Duration(seconds: 60),
  }) async {
    final process = await Process.start(
      argv.first,
      argv.sublist(1),
      environment: environment,
      workingDirectory: workingDirectory,
    );
    final t = ProcessStdioTransport._(process);
    try {
      await t._ready.future.timeout(preambleTimeout);
    } on TimeoutException {
      t._killQuietly();
      throw BackendBannerException(
        'no answer within ${preambleTimeout.inSeconds} s'
        '${t._banner.isEmpty ? '' : ': ${t._banner}'}',
      );
    } on Object {
      t._killQuietly();
      rethrow;
    }
    return t;
  }

  final Process _process;

  /// How many of the child's last stderr lines are kept.
  static const int stderrLines = 200;

  final PreambleReader _preamble = PreambleReader();
  bool _pastPreamble = false;
  final Completer<void> _ready = Completer<void>();
  final FrameSplitter _splitter = FrameSplitter();
  final StreamController<Uint8List> _frames = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  final List<String> _stderr = [];
  final Completer<void> _stderrDone = Completer<void>();
  int? _exitCode;
  String _banner = '';
  int _bytesIn = 0;
  int _bytesOut = 0;

  /// The child's last stderr lines.
  List<String> get stderr => List.unmodifiable(_stderr);

  /// Bytes received from and sent to the child.
  int get bytesIn => _bytesIn;
  int get bytesOut => _bytesOut;

  /// The child's process id.
  int get pid => _process.pid;

  void _addStderr(String line) {
    _stderr.add(line);
    if (_stderr.length > stderrLines) _stderr.removeAt(0);
  }

  void _onStdout(List<int> chunk) {
    _bytesIn += chunk.length;
    try {
      var data = chunk;
      if (!_pastPreamble) {
        final rest = _preamble.add(chunk);
        if (rest == null) return;
        _pastPreamble = true;
        if (!_ready.isCompleted) _ready.complete();
        data = rest;
      }
      _splitter.add(data).forEach(_frames.add);
    } on BackendBannerException catch (e) {
      _banner = e.banner;
      _end(e);
    } on Object catch (e) {
      _end(e);
    }
  }

  Future<void> _endAfterExit() async {
    try {
      _exitCode ??= await _process.exitCode.timeout(const Duration(seconds: 2));
      await _stderrDone.future.timeout(const Duration(seconds: 1));
    } on TimeoutException {
      // Still running with stdout closed, or stderr held open: end anyway.
    }
    _end(null);
  }

  void _end(Object? error) {
    if (!_ready.isCompleted) {
      if (error != null) {
        _ready.completeError(error);
      } else if (_bytesIn == 0) {
        _ready.completeError(
          BackendProcessExitedException(_exitCode, List.of(_stderr)),
        );
      } else {
        try {
          _preamble.end();
        } on Object catch (e) {
          _ready.completeError(e);
        }
      }
    }
    if (_done.isCompleted) return;
    _done.complete();
    if (error != null && _pastPreamble) _frames.addError(error);
    unawaited(_frames.close());
  }

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  void send(Uint8List payload) {
    if (_done.isCompleted) return;
    final framed = lengthPrefixed(payload);
    _bytesOut += framed.length;
    try {
      _process.stdin.add(framed);
    } on Object catch (e) {
      _end(e);
    }
  }

  @override
  Future<void> close() async {
    try {
      await _process.stdin.close();
    } on Object {
      // The child is gone already.
    }
    // EOF on stdin ends the server; make sure of it.
    await _process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        _killQuietly();
        return -1;
      },
    );
    _end(null);
  }

  void _killQuietly() {
    try {
      _process.kill();
    } on Object {
      // Already exited.
    }
  }

  @override
  Future<void> get done => _done.future;

  @override
  String? get endDetail {
    final parts = <String>[
      if (_exitCode != null) 'exit code $_exitCode',
      if (_stderr.isNotEmpty) _stderr.last,
    ];
    return parts.isEmpty ? null : parts.join(': ');
  }

  /// The child's exit code, once it has exited.
  int? get exitCode => _exitCode;
}

/// The child ended before writing anything: its exit code and its last
/// stderr lines say why (a launcher such as `ssh` reports its own failures
/// there).
class BackendProcessExitedException implements Exception {
  const BackendProcessExitedException(this.exitCode, this.stderr);

  final int? exitCode;
  final List<String> stderr;

  @override
  String toString() =>
      'The server process ended before it started'
      '${exitCode == null ? '' : ' (exit code $exitCode)'}'
      '${stderr.isEmpty ? '' : ': ${stderr.last}'}';
}

/// The server side of stdio: reads frames from [input] and writes the
/// preamble, then frames, to [output]. Used by `serve --stdio`.
class StdioServerTransport implements BackendTransport {
  StdioServerTransport(Stream<List<int>> input, this._output) {
    _output.add(kBackendPreamble);
    _sub = input.listen(
      (chunk) {
        try {
          _splitter.add(chunk).forEach(_frames.add);
        } on Object catch (e) {
          _frames.addError(e);
          _finish();
        }
      },
      onError: (Object e) {
        _frames.addError(e);
        _finish();
      },
      onDone: _finish,
    );
  }

  final StreamSink<List<int>> _output;
  late final StreamSubscription<List<int>> _sub;
  final FrameSplitter _splitter = FrameSplitter();
  final StreamController<Uint8List> _frames = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();

  void _finish() {
    if (_done.isCompleted) return;
    _done.complete();
    unawaited(_frames.close());
  }

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  void send(Uint8List payload) {
    if (_done.isCompleted) return;
    _output.add(lengthPrefixed(payload));
  }

  @override
  Future<void> close() async {
    await _sub.cancel();
    _finish();
    final out = _output;
    if (out is IOSink) await out.flush();
  }

  @override
  Future<void> get done => _done.future;

  @override
  String? get endDetail => null;
}
