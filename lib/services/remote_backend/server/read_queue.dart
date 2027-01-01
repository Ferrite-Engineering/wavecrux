// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:collection';

/// The class of a read behind a request, highest first: what the server
/// answers first when reads of one file wait (spec
/// `spec/remote-backend/protocol.md` §3.1).
enum ReadPriority {
  /// `values_at` and `transition`: a cursor or an edge the user waits on.
  small,

  /// `range`: the tiles the view draws.
  range,

  /// `signal`, `window` and `search`: analyses that read a lot.
  bulk,
}

/// One file's reads, run one at a time, the waiting read of the highest
/// [ReadPriority] first and, within a class, in arrival order.
///
/// The file's reader does one read at a time anyway (its worker isolate owns
/// the native handle), so holding reads here costs no parallelism and lets a
/// cursor value overtake a whole-signal load that arrived before it. A read
/// already running is never interrupted; a chunked pass re-queues for each
/// chunk, so small reads slip in between its chunks.
class ReadQueue {
  final List<Queue<_Waiting>> _waiting = [
    for (final _ in ReadPriority.values) Queue<_Waiting>(),
  ];
  bool _running = false;
  bool _pickScheduled = false;

  /// Reads waiting to start.
  int get waiting => _waiting.fold(0, (n, q) => n + q.length);

  /// Runs [read] once every read of a higher class that is waiting, and every
  /// read of its own class that arrived before it, has run.
  Future<T> run<T>(ReadPriority priority, Future<T> Function() read) {
    final done = Completer<T>();
    _waiting[priority.index].add(
      _Waiting(() async {
        try {
          done.complete(await read());
        } on Object catch (e, st) {
          done.completeError(e, st);
        }
      }),
    );
    _schedulePick();
    return done.future;
  }

  /// Picks the next read on a later turn of the event loop, so a caller that
  /// continues after its read (a chunked pass queuing its next chunk) queues
  /// before the pick and keeps its class's place.
  void _schedulePick() {
    if (_running || _pickScheduled) return;
    _pickScheduled = true;
    Timer.run(_pick);
  }

  void _pick() {
    _pickScheduled = false;
    if (_running) return;
    for (final q in _waiting) {
      if (q.isEmpty) continue;
      final next = q.removeFirst();
      _running = true;
      unawaited(
        next.start().whenComplete(() {
          _running = false;
          _schedulePick();
        }),
      );
      return;
    }
  }
}

class _Waiting {
  _Waiting(this.start);

  final Future<void> Function() start;
}
