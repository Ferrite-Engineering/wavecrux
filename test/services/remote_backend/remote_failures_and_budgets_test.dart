// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The remote source never answers silently from nothing: a `range` or
// `values_at` the server fails is recorded and announced (never a blank lane
// that looks drawn, never an ellipsis that waits forever), and an exact
// window answers to the analysis budget in total.
//
// Expected values come from the signals' own change lists, served by an
// in-process server over a reader that fails on demand.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

import '../../helpers/fake_waveform_data_source.dart';

const int _end = 20000;

/// Toggles every 7 ticks.
final List<SignalChange> _bits = [
  for (var t = 0; t <= _end; t += 7)
    SignalChange(time: t, value: (t ~/ 7).isEven ? '0' : '1'),
];

/// Counts modulo 16 every 11 ticks.
final List<SignalChange> _bus = [
  for (var t = 0; t <= _end; t += 11)
    SignalChange(
      time: t,
      value: ((t ~/ 11) % 16).toRadixString(2).padLeft(4, '0'),
    ),
];

/// The value of [changes] at [t]: its last change at or before [t].
String? _valueAt(List<SignalChange> changes, int t) {
  String? v;
  for (final c in changes) {
    if (c.time > t) break;
    v = c.value;
  }
  return v;
}

/// Serves [inner], failing every read while [fail] is set.
class _FlakyReader implements BackendFileReader {
  _FlakyReader(this.inner);

  final DataSourceFileReader inner;
  bool fail = false;

  @override
  String get format => inner.format;

  @override
  List<Scope> get rootScopes => inner.rootScopes;

  @override
  int get startTime => inner.startTime;

  @override
  int get endTime => inner.endTime;

  @override
  Timescale? get timescale => inner.timescale;

  @override
  String? get date => inner.date;

  @override
  String? get version => inner.version;

  @override
  Future<List<WindowRead>> read(
    List<String> refs,
    int start,
    int end, {
    required int maxChanges,
  }) async {
    if (fail) throw StateError('read failed');
    return await inner.read(refs, start, end, maxChanges: maxChanges);
  }

  @override
  Future<void> close() => inner.close();
}

Future<(RemoteWaveformDataSource, _FlakyReader, InMemoryPair)> _connect({
  int analysisBudgetBytes =
      RemoteWaveformDataSource.kDefaultAnalysisBudgetBytes,
}) async {
  final fake = FakeWaveformDataSource(
    signals: {'1': _bits, '2': _bus},
    endTime: _end,
    scopes: const [
      Scope(
        name: 'top',
        type: ScopeType.module,
        path: 'top',
        variables: [
          Variable(
            name: 'bits',
            varType: VarType.wire,
            direction: VarDirection.implicit,
            signalRef: '1',
            scopePath: 'top',
            bitWidth: 1,
          ),
          Variable(
            name: 'bus',
            varType: VarType.reg,
            direction: VarDirection.output,
            signalRef: '2',
            scopePath: 'top',
            bitWidth: 4,
          ),
        ],
      ),
    ],
  );
  final reader = _FlakyReader(DataSourceFileReader(fake, format: 'TEST'));
  final pair = InMemoryPair();
  final server = BackendServer(
    transport: pair.server,
    openFile: (_) async => reader,
    compression: const [RawDeflate()],
    chunks: 5,
  );
  unawaited(server.serve());
  final client = BackendClient(pair.client, compression: const [RawDeflate()]);
  await client.connect();
  final remote = RemoteWaveformDataSource(
    client,
    analysisBudgetBytes: analysisBudgetBytes,
  );
  await remote.openFile('/synthetic');
  return (remote, reader, pair);
}

const DisplayWindow _window = (
  start: 0,
  end: 8000,
  ticksPerPixel: 5.0,
  origin: 0.0,
);

void main() {
  group('a failed range', () {
    test('is recorded and announced, and the next ensureDisplay asks '
        'again', () async {
      final (remote, reader, pair) = await _connect();
      reader.fail = true;
      final announced = remote.displayUpdates.first;

      await remote.ensureDisplay(['1', '2'], _window);
      await announced.timeout(const Duration(seconds: 5));

      for (final ref in ['1', '2']) {
        expect(remote.displayFailed(ref, _window), isTrue, reason: ref);
        expect(remote.isDisplayReady(ref, _window), isFalse, reason: ref);
        expect(
          remote.displayChanges(
            ref,
            _window.start,
            _window.end + 1,
            ticksPerColumn: _window.ticksPerPixel,
          ),
          isNull,
          reason: 'nothing drawn from a failed range',
        );
      }

      reader.fail = false;
      await remote.ensureDisplay(['1', '2'], _window);
      for (final ref in ['1', '2']) {
        expect(remote.displayFailed(ref, _window), isFalse, reason: ref);
        expect(remote.isDisplayReady(ref, _window), isTrue, reason: ref);
      }
      await pair.client.close();
    });

    test('a range that arrives is never reported failed', () async {
      final (remote, _, pair) = await _connect();
      await remote.ensureDisplay(['1'], _window);
      expect(remote.displayFailed('1', _window), isFalse);
      expect(remote.isDisplayReady('1', _window), isTrue);
      await pair.client.close();
    });
  });

  group('a failed values_at', () {
    test('ends the wait with no value, until the next view change asks '
        'again', () async {
      final (remote, reader, pair) = await _connect();
      reader.fail = true;
      const t = 5003;

      expect(remote.displayValueAt('2', t).pending, isTrue);
      await remote.displayUpdates.first.timeout(const Duration(seconds: 5));
      final failed = remote.displayValueAt('2', t);
      expect(failed.pending, isFalse, reason: 'never an endless ellipsis');
      expect(failed.value, isNull);
      // Asked again only after a view change: no request loop.
      expect(remote.displayValueAt('2', t).pending, isFalse);

      reader.fail = false;
      await remote.ensureDisplay(const [], _window);
      expect(remote.displayValueAt('2', t).pending, isTrue);
      await remote.displayUpdates.first.timeout(const Duration(seconds: 5));
      final answered = remote.displayValueAt('2', t);
      expect(answered.pending, isFalse);
      expect(answered.value, _valueAt(_bus, t));
      await pair.client.close();
    });
  });

  group('an exact window answers to the analysis budget', () {
    Future<int> windowBytes() async {
      final (remote, _, pair) = await _connect();
      final w = await remote.exactWindow(['1', '2'], 0, _end);
      var bytes = 0;
      for (final ref in ['1', '2']) {
        bytes += (w as CompactChangesSource)
            .compactChangesFor(ref)!
            .memoryBytes;
      }
      await pair.client.close();
      return bytes;
    }

    test('over it in total: RemoteAnalysisBudgetException, not a window '
        'outside every cache', () async {
      final bytes = await windowBytes();
      final (remote, _, pair) = await _connect(analysisBudgetBytes: bytes - 1);
      await expectLater(
        remote.exactWindow(['1', '2'], 0, _end),
        throwsA(
          isA<RemoteAnalysisBudgetException>().having(
            (e) => e.budgetBytes,
            'budgetBytes',
            bytes - 1,
          ),
        ),
      );
      // Each signal alone fits, so the caller's fallback to the lane alone
      // works under the same budget.
      final alone = await remote.exactWindow(['1'], 0, _end);
      expect(alone.valueAt('1', 700), _valueAt(_bits, 700));
      await pair.client.close();
    });

    test('inside it: the exact window', () async {
      final bytes = await windowBytes();
      final (remote, _, pair) = await _connect(analysisBudgetBytes: bytes);
      final w = await remote.exactWindow(['1', '2'], 0, _end);
      for (final t in [0, 6, 7, 5003, 19999]) {
        expect(w.valueAt('1', t), _valueAt(_bits, t), reason: '1 at $t');
        expect(w.valueAt('2', t), _valueAt(_bus, t), reason: '2 at $t');
      }
      await pair.client.close();
    });
  });
}
