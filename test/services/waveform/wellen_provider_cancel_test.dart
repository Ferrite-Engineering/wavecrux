// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/waveform/wellen_isolate_orchestrator.dart';
import 'package:wavecrux/services/waveform/wellen_provider.dart';

import '../../helpers/product_telemetry_config.dart';

/// A worker that lives in the test isolate. [handler] answers a message, or
/// returns null to leave it in flight, the way a worker stuck in a long
/// native call leaves it.
class _FakeWorker {
  Map<String, dynamic>? Function(Map<String, dynamic>)? handler;
  final List<Map<String, dynamic>> received = [];
  final List<String> events = [];
  int killCount = 0;
  SendPort? _mainPort;
  ReceivePort? _myPort;

  IsolateSpawner get spawner => (mainPort, {debugName}) async {
    _mainPort = mainPort;
    final myPort = ReceivePort();
    _myPort = myPort;
    myPort.listen(_onMessage);
    mainPort.send(myPort.sendPort);
    return IsolateHandle(_onKill);
  };

  /// Sends [reply] as the worker's late answer to a message left in flight.
  void reply(Map<String, dynamic> reply) => _mainPort?.send(reply);

  void _onMessage(dynamic raw) {
    final msg = (raw as Map).cast<String, dynamic>();
    received.add(msg);
    events.add('op:${msg['op']}');
    final reply = handler?.call(msg);
    if (reply != null) _mainPort?.send(reply);
  }

  void _onKill() {
    killCount++;
    events.add('kill');
    _myPort?.close();
    _myPort = null;
  }

  Iterable<Map<String, dynamic>> sent(String op) =>
      received.where((m) => m['op'] == op);
}

Map<String, dynamic> _openReply(Map<String, dynamic> msg) => {
  'id': msg['id'],
  'ok': true,
  'rootScopes': <Object?>[],
  'endTime': 100,
  'timescale': null,
  'date': null,
  'version': null,
  'fileFormat': 'FST',
};

/// A fetch reply for a signal with no changes, in the worker's layout:
/// malloc'd buffers the provider adopts (and frees) by address.
Map<String, dynamic> _emptyFetchReply(Map<String, dynamic> msg) {
  final offsets = malloc<ffi.Uint32>()..value = 0;
  return {
    'id': msg['id'],
    'ok': true,
    'count': 0,
    'bytes': 0,
    'times': malloc<ffi.Uint64>().address,
    'valueWidth': -1,
    'valueOffsets': offsets.address,
    'valueBuf': malloc<ffi.Uint8>().address,
    'xChangeIndex': Uint32List(0),
  };
}

/// Lets the batch timer and the port round trips run.
Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Completes with the error [future] fails with, or null when it succeeds.
Future<Object?> _errorOf(Future<void> future) =>
    future.then<Object?>((_) => null, onError: (Object e) => e);

void main() {
  group('closing stops the work', () {
    test('close with a load in flight kills the worker at once and cancels '
        'the load', () async {
      final fake = _FakeWorker()
        ..handler = (msg) => msg['op'] == 'open' ? _openReply(msg) : null;
      final provider = WellenProvider(spawner: fake.spawner);
      await provider.openFile('/tmp/heavy.fst');
      final load = _errorOf(provider.loadSignal('1'));
      await _settle();
      expect(fake.sent('loadSignals'), hasLength(1));

      final sw = Stopwatch()..start();
      await provider.closeAndRelease();
      sw.stop();

      // The worker cannot answer `close` until its native call returns, so
      // waiting for it only kept a busy worker alive for the shutdown
      // timeout. It is killed now; its handle is freed by the finalizer as
      // the native call returns.
      expect(fake.killCount, 1);
      expect(
        sw.elapsed,
        lessThan(WellenIsolateOrchestrator.defaultShutdownTimeout ~/ 2),
      );
      expect(await load, isA<SignalLoadCancelledException>());
      expect(provider.isSignalLoaded('1'), isFalse);
    });

    test('disposing the tab container closes its source: loads cancelled, '
        'worker gone, cache cleared', () async {
      final fake = _FakeWorker()
        ..handler = (msg) => msg['op'] == 'open' ? _openReply(msg) : null;
      final provider = WellenProvider(spawner: fake.spawner);
      await provider.openFile('/tmp/heavy.fst');
      provider.injectLoadedSignal('7', const [
        SignalChange(time: 0, value: '1'),
      ]);

      final container = ProviderContainer(overrides: [productTelemetryConfig]);
      container
          .read(waveformSourceProvider.notifier)
          .attachStreamingSource(provider);
      final inFlight = _errorOf(provider.loadSignal('1'));
      await _settle();
      expect(fake.sent('loadSignals'), hasLength(1));
      final queued = _errorOf(provider.loadSignal('2'));

      // What closing a tab does: the workspace drops the tab and its
      // container is disposed.
      container.dispose();
      await _settle();

      expect(await inFlight, isA<SignalLoadCancelledException>());
      expect(await queued, isA<SignalLoadCancelledException>());
      expect(fake.killCount, 1);
      expect(provider.isSignalLoaded('7'), isFalse);
      expect(provider.totalTransitions, 0);
      // The queued ref never reached the worker.
      expect(
        fake.sent('loadSignals').expand((m) => m['refs'] as List),
        isNot(contains(2)),
      );
    });

    test('disposing the container while a file is opening releases the '
        'source being opened', () async {
      final fake = _FakeWorker()..handler = (_) => null; // open never returns
      final provider = WellenProvider(spawner: fake.spawner);
      final container = ProviderContainer(overrides: [productTelemetryConfig]);
      container
          .read(waveformSourceProvider.notifier)
          .attachStreamingSource(provider);
      unawaited(provider.openFile('/tmp/heavy.fst').catchError((Object _) {}));
      await _settle();

      container.dispose();
      await _settle();
      expect(fake.killCount, 1);
    });
  });

  group('cancelling chosen loads', () {
    test('a queued ref never reaches the worker; a running ref is not '
        'fetched and its native copy is unloaded', () async {
      Map<String, dynamic>? heldLoad;
      final fake = _FakeWorker()
        ..handler = (msg) {
          switch (msg['op']) {
            case 'open':
              return _openReply(msg);
            case 'loadSignals':
              heldLoad = msg;
              return null;
            case 'fetchSignal':
              return _emptyFetchReply(msg);
            default:
              return {'id': msg['id'], 'ok': true};
          }
        };
      final provider = WellenProvider(spawner: fake.spawner);
      await provider.openFile('/tmp/heavy.fst');

      final one = _errorOf(provider.loadSignal('1'));
      final two = _errorOf(provider.loadSignal('2'));
      await _settle();
      expect(heldLoad, isNotNull);
      final three = _errorOf(provider.loadSignal('3'));

      provider.cancelSignalLoads(['2', '3']);
      expect(await three, isA<SignalLoadCancelledException>());

      fake.reply({
        'id': heldLoad!['id'],
        'ok': true,
        'errors': <int, String>{},
      });
      expect(await one, isNull);
      expect(await two, isA<SignalLoadCancelledException>());
      await _settle();

      expect(provider.isSignalLoaded('1'), isTrue);
      expect(provider.isSignalLoaded('2'), isFalse);
      expect(fake.sent('fetchSignal').map((m) => m['ref']), [1]);
      expect(fake.sent('unloadSignal').map((m) => m['ref']), [2]);
      expect(
        fake.sent('loadSignals').expand((m) => m['refs'] as List),
        isNot(contains(3)),
      );
      await provider.closeAndRelease();
    });

    test('asking again after a cancel loads the signal', () async {
      final fake = _FakeWorker()
        ..handler = (msg) => switch (msg['op']) {
          'open' => _openReply(msg),
          'loadSignals' => {
            'id': msg['id'],
            'ok': true,
            'errors': <int, String>{},
          },
          'fetchSignal' => _emptyFetchReply(msg),
          _ => {'id': msg['id'], 'ok': true},
        };
      final provider = WellenProvider(spawner: fake.spawner);
      await provider.openFile('/tmp/heavy.fst');
      final first = _errorOf(provider.loadSignal('4'));
      provider.cancelSignalLoads(['4']);
      expect(await first, isA<SignalLoadCancelledException>());

      expect(await _errorOf(provider.loadSignal('4')), isNull);
      expect(provider.isSignalLoaded('4'), isTrue);
      await provider.closeAndRelease();
    });
  });

  group('tabs do not wait for each other', () {
    // A regression guard, not a red-first test: it passes without the tab
    // close work too, because no provider shares a static, a queue or a
    // worker with another. It pins that, so one never appears. The cause of
    // other tabs waiting on a heavy one was a Stage widget's state build on
    // the UI isolate, covered by the Stage widget tests.
    test("tab B's load completes while tab A's worker is blocked", () async {
      final blocked = _FakeWorker()
        ..handler = (msg) => msg['op'] == 'open' ? _openReply(msg) : null;
      final free = _FakeWorker()
        ..handler = (msg) => switch (msg['op']) {
          'open' => _openReply(msg),
          'loadSignals' => {
            'id': msg['id'],
            'ok': true,
            'errors': <int, String>{},
          },
          'fetchSignal' => _emptyFetchReply(msg),
          _ => {'id': msg['id'], 'ok': true},
        };
      final tabA = WellenProvider(spawner: blocked.spawner);
      final tabB = WellenProvider(spawner: free.spawner);
      await tabA.openFile('/tmp/heavy.fst');
      await tabB.openFile('/tmp/light.fst');

      final stuck = _errorOf(tabA.loadSignal('1'));
      await _settle();
      expect(blocked.sent('loadSignals'), hasLength(1));

      await tabB.loadSignal('1').timeout(const Duration(seconds: 2));
      expect(tabB.isSignalLoaded('1'), isTrue);
      expect(tabA.isSignalLoaded('1'), isFalse);

      await tabA.closeAndRelease();
      expect(await stuck, isA<SignalLoadCancelledException>());
      await tabB.closeAndRelease();
    });
  });
}
