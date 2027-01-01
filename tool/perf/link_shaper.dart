// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A slow link between a client and a command's stdio, without root: every
// byte in each direction waits half the round trip, and a token bucket paces
// each direction to the bandwidth. Used to measure the remote backend at
// 50 ms RTT and 20 Mbit/s on one machine.
//
//   dart run tool/perf/link_shaper.dart --rtt-ms 50 --mbit 20 -- \
//       build/cli/bundle/bin/wavecrux serve --stdio
//
// The command's stderr passes through unshaped.

import 'dart:async';
import 'dart:io';

Future<void> main(List<String> argv) async {
  final sep = argv.indexOf('--');
  if (sep < 0 || sep == argv.length - 1) {
    stderr.writeln(
      'Usage: link_shaper.dart [--rtt-ms N] [--mbit N] -- <command> [args...]',
    );
    exitCode = 64;
    return;
  }
  var rttMs = 50.0;
  var mbit = 20.0;
  final opts = argv.sublist(0, sep);
  for (var i = 0; i + 1 < opts.length; i += 2) {
    final v = double.tryParse(opts[i + 1]);
    if (v == null || v < 0) {
      stderr.writeln('link_shaper: ${opts[i]} needs a number');
      exitCode = 64;
      return;
    }
    switch (opts[i]) {
      case '--rtt-ms':
        rttMs = v;
      case '--mbit':
        mbit = v;
      default:
        stderr.writeln('link_shaper: unknown option ${opts[i]}');
        exitCode = 64;
        return;
    }
  }
  final command = argv.sublist(sep + 1);
  final child = await Process.start(command.first, command.sublist(1));
  unawaited(stderr.addStream(child.stderr));
  final up = _ShapedPipe(rttMs / 2, mbit, child.stdin.add);
  final down = _ShapedPipe(rttMs / 2, mbit, stdout.add);
  final inDone = stdin.listen(up.push).asFuture<void>();
  final outDone = child.stdout.listen(down.push).asFuture<void>();
  await inDone;
  await up.drained;
  await child.stdin.close();
  await outDone;
  await down.drained;
  await stdout.flush();
  exitCode = await child.exitCode;
}

/// One direction of the link: delivers each chunk no earlier than the one
/// way delay after it arrived and no faster than the bandwidth allows.
class _ShapedPipe {
  _ShapedPipe(this.delayMs, this.mbit, this.deliver);

  final double delayMs;
  final double mbit;
  final void Function(List<int>) deliver;
  final Stopwatch _clock = Stopwatch()..start();

  /// When the link finishes sending what it holds, in ms on [_clock].
  double _busyUntil = 0;
  int _inFlight = 0;
  Completer<void>? _idle;

  Future<void> get drained =>
      _inFlight == 0 ? Future.value() : (_idle ??= Completer<void>()).future;

  void push(List<int> chunk) {
    final now = _clock.elapsedMicroseconds / 1000;
    final sendMs = mbit <= 0 ? 0.0 : chunk.length * 8 / (mbit * 1000);
    final start = now > _busyUntil ? now : _busyUntil;
    _busyUntil = start + sendMs;
    final at = _busyUntil + delayMs;
    _inFlight++;
    Timer(Duration(microseconds: ((at - now) * 1000).round()), () {
      deliver(chunk);
      _inFlight--;
      if (_inFlight == 0) {
        _idle?.complete();
        _idle = null;
      }
    });
  }
}
