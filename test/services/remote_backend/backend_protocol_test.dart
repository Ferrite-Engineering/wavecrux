// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The remote backend's framing, bodies, tiles over a dense synthetic signal,
// bounds and the too-large outcome. Frame vectors are written by hand from
// spec/remote-backend/protocol.md; tile expectations come from one
// `decimateChanges` pass over the whole signal.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';

import '../../helpers/fake_waveform_data_source.dart';

const int _end = 200000;

/// A dense signal: up to a dozen changes in a few ticks, runs of quiet, an
/// `x` now and then, and a 4-bit bus, from a fixed seed.
Map<String, List<SignalChange>> _signals() {
  final rnd = Random(20261231);
  final dense = <SignalChange>[];
  final bus = <SignalChange>[];
  var t = 0;
  String? last;
  while (t < _end) {
    t += rnd.nextInt(2000) == 0 ? rnd.nextInt(500) : 1;
    if (t > _end) break;
    final v = rnd.nextInt(25) == 0 ? 'x' : '${rnd.nextInt(2)}';
    if (v != last) dense.add(SignalChange(time: t, value: v));
    last = v;
    if (rnd.nextInt(4) == 0) {
      bus.add(
        SignalChange(
          time: t,
          value: rnd.nextInt(4).toRadixString(2).padLeft(4, '0'),
        ),
      );
    }
  }
  return {'1': dense, '2': bus, '3': const []};
}

FakeWaveformDataSource _fake() => FakeWaveformDataSource(
  signals: _signals(),
  endTime: _end,
  scopes: const [
    Scope(
      name: 'top',
      type: ScopeType.module,
      path: 'top',
      variables: [
        Variable(
          name: 'dense',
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
        Variable(
          name: 'quiet',
          varType: VarType.wire,
          direction: VarDirection.implicit,
          signalRef: '3',
          scopePath: 'top',
        ),
      ],
    ),
  ],
);

Future<RemoteWaveformDataSource> _connect({
  int chunks = 7,
  int budget = 1 << 30,
  int signalCap = RemoteWaveformDataSource.kDefaultSignalCap,
  int analysisBudget = RemoteWaveformDataSource.kDefaultAnalysisBudgetBytes,
}) async {
  final pair = InMemoryPair();
  final server = BackendServer(
    transport: pair.server,
    openFile: (_) async => DataSourceFileReader(_fake(), format: 'TEST'),
    compression: const [RawDeflate()],
    chunks: chunks,
    memoryBudgetBytes: budget,
  );
  unawaited(server.serve());
  final client = BackendClient(pair.client, compression: const [RawDeflate()]);
  await client.connect();
  final remote = RemoteWaveformDataSource(
    client,
    signalCap: signalCap,
    analysisBudgetBytes: analysisBudget,
  );
  await remote.openFile('/synthetic');
  return remote;
}

int _lower(List<int> times, int t) {
  var a = 0;
  var b = times.length;
  while (a < b) {
    final m = (a + b) >> 1;
    if (times[m] < t) {
      a = m + 1;
    } else {
      b = m;
    }
  }
  return a;
}

void main() {
  test('a declared index range travels, negative indexes included', () {
    const roots = [
      Scope(
        name: 'top',
        type: ScopeType.module,
        path: 'top',
        variables: [
          Variable(
            name: 'low',
            varType: VarType.wire,
            direction: VarDirection.implicit,
            signalRef: '1',
            scopePath: 'top',
            bitWidth: 4,
            indexRange: VarIndexRange(2, -1),
          ),
          Variable(
            name: 'asc',
            varType: VarType.wire,
            direction: VarDirection.implicit,
            signalRef: '2',
            scopePath: 'top',
            bitWidth: 8,
            indexRange: VarIndexRange(-8, -1),
          ),
          Variable(
            name: 'plain',
            varType: VarType.wire,
            direction: VarDirection.implicit,
            signalRef: '3',
            scopePath: 'top',
          ),
        ],
      ),
    ];
    final back = decodeHierarchy(encodeHierarchy(roots));
    expect(
      [for (final v in back.single.variables) v.indexRange],
      const [VarIndexRange(2, -1), VarIndexRange(-8, -1), null],
    );
    expect(
      [for (final v in back.single.variables) v.signalRef],
      ['1', '2', '3'],
    );
  });

  group('frames', () {
    test('the preamble is WCXB, NUL, major 1, CR LF', () {
      expect(kBackendPreamble, [
        0x57,
        0x43,
        0x58,
        0x42,
        0x00,
        0x01,
        0x0D,
        0x0A,
      ]);
    });

    test('a header-only frame is the header length, then the JSON', () {
      final payload = BackendFrame({'id': 1, 'op': 'ping'}).encodePayload();
      final json = utf8.encode('{"id":1,"op":"ping"}');
      expect(payload, [json.length, 0, 0, 0, ...json]);
      final framed = lengthPrefixed(payload);
      expect(framed.sublist(0, 4), [payload.length, 0, 0, 0]);
    });

    test('a body follows the header', () {
      final payload = BackendFrame(
        {'id': 2},
        Uint8List.fromList([9, 8, 7]),
      ).encodePayload();
      final json = utf8.encode('{"id":2}');
      expect(payload, [json.length, 0, 0, 0, ...json, 9, 8, 7]);
      final back = BackendFrame.decode(payload);
      expect(back.header, {'id': 2});
      expect(back.body, [9, 8, 7]);
    });

    test('the splitter joins frames split anywhere and refuses oversize', () {
      final a = lengthPrefixed(BackendFrame({'id': 1}).encodePayload());
      final b = lengthPrefixed(
        BackendFrame({'id': 2}, Uint8List(3000)).encodePayload(),
      );
      final all = [...a, ...b];
      for (var cut = 1; cut < all.length; cut += 97) {
        final s = FrameSplitter();
        final got = [...s.add(all.sublist(0, cut)), ...s.add(all.sublist(cut))];
        expect(got.map((p) => BackendFrame.decode(p).header['id']), [1, 2]);
      }
      final oversize = Uint8List(4)
        ..buffer.asByteData().setUint32(0, kMaxFrameBytes + 1, Endian.little);
      expect(
        () => FrameSplitter().add(oversize),
        throwsA(isA<BackendProtocolException>()),
      );
    });

    test('a truncated or non-JSON frame is refused', () {
      expect(
        () => BackendFrame.decode(Uint8List.fromList([10, 0, 0, 0, 0x7B])),
        throwsA(isA<BackendProtocolException>()),
      );
      expect(
        () => BackendFrame.decode(Uint8List.fromList([1, 0, 0, 0, 0x41])),
        throwsA(isA<BackendProtocolException>()),
      );
    });

    test('text before the preamble is a banner, quoted', () {
      final r = PreambleReader();
      expect(
        () =>
            r.add([...utf8.encode('Welcome to node7\n'), ...kBackendPreamble]),
        throwsA(
          isA<BackendBannerException>().having(
            (e) => e.banner,
            'banner',
            startsWith('Welcome to node7'),
          ),
        ),
      );
      final ok = PreambleReader();
      expect(ok.add(kBackendPreamble.sublist(0, 3)), isNull);
      expect(ok.add([...kBackendPreamble.sublist(3), 42]), [42]);
      final major = [...kBackendPreamble]..[5] = 2;
      expect(
        () => PreambleReader().add(major),
        throwsA(isA<BackendVersionException>()),
      );
    });
  });

  group('bodies', () {
    test('varints round-trip 64-bit times', () {
      final w = ByteWriter();
      const values = [0, 1, 127, 128, 300, 1 << 40, (1 << 62) + 12345];
      values.forEach(w.varint);
      final r = ByteReader(w.take());
      expect([for (final _ in values) r.varint()], values);
    });

    test('a varint of 300 is AC 02 (LEB128)', () {
      expect((ByteWriter()..varint(300)).take(), [0xAC, 0x02]);
    });
  });

  group('tiles over a dense signal', () {
    for (final level in [0, 2, 4, 7]) {
      test('level $level equals one pass, through a chunked read', () async {
        final remote = await _connect();
        final full = _signals();
        final tpc = 1 << level;
        final tileTicks = kTileColumns * tpc;
        final lastTile = _end ~/ tileTicks;
        final indexes = [for (var i = 0; i <= lastTile && i < 6; i++) i];
        final refs = ['1', '2', '3'];
        final got = <int, Map<int, TileBody>>{};
        var parts = 0;
        await for (final (k, tile) in remote.tiles(refs, level, indexes)) {
          (got[k] ??= {})[tile.index] = tile;
          parts++;
        }
        expect(parts, refs.length * indexes.length);
        for (var k = 0; k < refs.length; k++) {
          final changes = full[refs[k]]!;
          final picks = decimateChanges(
            changes,
            ticksPerColumn: tpc.toDouble(),
          );
          final fullTimes = [for (final c in changes) c.time];
          final pickTimes = [
            for (var j = 0; j < picks.length; j++) picks.timeAt(j),
          ];
          for (final i in indexes) {
            final tile = got[k]![i]!;
            final lo = i * tileTicks;
            final hi = lo + tileTicks;
            expect(
              [
                for (var j = 0; j < tile.picks.length; j++)
                  '${tile.picks.timeAt(j)}=${tile.picks.valueAt(j)}',
              ],
              [
                for (final c in picks)
                  if (c.time >= lo && c.time < hi) '${c.time}=${c.value}',
              ],
              reason: 'ref ${refs[k]} tile $i',
            );
            final before = _lower(fullTimes, lo) - 1;
            expect(tile.entry, before < 0 ? null : changes[before].value);
            var incomplete = 0;
            for (var col = 0; col < kTileColumns; col++) {
              final c0 = lo + col * tpc;
              final all = _lower(fullTimes, c0 + tpc) - _lower(fullTimes, c0);
              final kept = _lower(pickTimes, c0 + tpc) - _lower(pickTimes, c0);
              if (all != kept) incomplete++;
              expect(tile.isComplete(col), all == kept, reason: 'col $col');
            }
            if (level >= 4 && k == 0) {
              expect(incomplete, greaterThan(0), reason: 'the test is dense');
            }
          }
        }
        await remote.client.close();
      });
    }

    test('a deep range reads one window and answers in one part', () async {
      final remote = await _connect();
      final tiles = await remote.tiles(['1'], 0, [100]).toList();
      expect(tiles, hasLength(1));
      await remote.client.close();
    });
  });

  group('bounds and too large', () {
    test('a signal over the cap fails its load with the count', () async {
      final remote = await _connect(signalCap: 100);
      await expectLater(
        remote.loadSignal('1'),
        throwsA(
          isA<RemoteSignalTooLargeException>()
              .having((e) => e.cap, 'cap', 100)
              .having((e) => e.changes, 'changes', greaterThan(100)),
        ),
      );
      expect(remote.isSignalLoaded('1'), isFalse);
      expect(remote.valueAt('1', 5000), isNull, reason: 'no partial answer');
      await remote.loadSignal('3');
      expect(remote.isSignalLoaded('3'), isTrue);
      await expectLater(
        remote.exactWindow(['1'], 0, _end),
        throwsA(isA<RemoteSignalTooLargeException>()),
      );
      await remote.client.close();
    });

    test('the analysis set stays under its budget, least recent out', () {
      // Five changes of eight characters: 5 * (8 + 8) = 80 bytes (one width,
      // so no offsets), so two fit a 200-byte budget and a third does not.
      CompactChanges c() => buildCompactFromList([
        for (var i = 0; i < 5; i++) SignalChange(time: i, value: '01010101'),
      ]);
      final set = AnalysisSet(200)
        ..put('a', c())
        ..put('b', c());
      expect(set.bytes, 160);
      set.put('c', c());
      expect(set.bytes, lessThanOrEqualTo(200));
      expect(set.contains('a'), isFalse, reason: 'a was least recent');
      expect(set.contains('b'), isTrue);
      expect(set.contains('c'), isTrue);
      set
        ..hold('b')
        ..put('d', c());
      expect(set.contains('b'), isTrue, reason: 'held signals stay');
      expect(set.contains('c'), isFalse);
      set.release('b');
      expect(set.bytes, lessThanOrEqualTo(200));
    });

    test('overlapping loads of one signal both complete', () async {
      final remote = await _connect();
      final first = remote.loadSignals(['1']);
      final second = remote.loadSignals(['1']);
      final third = remote.loadSignal('1');
      await Future.wait([
        first,
        second,
        third,
      ]).timeout(const Duration(seconds: 20));
      expect(remote.isSignalLoaded('1'), isTrue);
      // A later load after the batch finished is answered from residency.
      await remote.loadSignal('1').timeout(const Duration(seconds: 20));
      await remote.client.close();
    });

    test('overlapping loads of a signal over the cap both fail', () async {
      final remote = await _connect(signalCap: 100);
      final first = remote.loadSignals(['1']);
      final second = remote.loadSignals(['1']);
      final tooLarge = throwsA(isA<RemoteSignalTooLargeException>());
      await expectLater(
        first.timeout(const Duration(seconds: 20)),
        tooLarge,
      );
      await expectLater(
        second.timeout(const Duration(seconds: 20)),
        tooLarge,
      );
      expect(remote.isSignalLoaded('1'), isFalse);
      // Nothing is left pending: asking again fails again, it does not hang.
      await expectLater(
        remote.loadSignal('1').timeout(const Duration(seconds: 20)),
        tooLarge,
      );
      await remote.client.close();
    });

    test('a signal alone over the analysis budget fails its load', () async {
      final remote = await _connect(analysisBudget: 1000);
      await expectLater(
        remote.loadSignal('1'),
        throwsA(
          isA<RemoteAnalysisBudgetException>()
              .having((e) => e.signalRefs, 'refs', ['1'])
              .having((e) => e.budgetBytes, 'budget', 1000)
              .having((e) => e.bytes, 'bytes', greaterThan(1000)),
        ),
      );
      expect(remote.isSignalLoaded('1'), isFalse);
      expect(remote.valueAt('1', 5000), isNull, reason: 'no partial answer');
      expect(remote.analysis.bytes, 0);
      await remote.client.close();
    });

    test('a batch that does not fit together loads all or none', () async {
      // Measure each signal's bytes with a roomy budget.
      final probe = await _connect();
      await probe.loadSignal('1');
      final size1 = probe.analysis.bytes;
      await probe.unloadSignal('1');
      await probe.loadSignal('2');
      final size2 = probe.analysis.bytes;
      await probe.client.close();
      expect(size1, greaterThan(0));
      expect(size2, greaterThan(0));

      // Each fits alone; both together do not.
      final budget = size1 + size2 - 1;
      final remote = await _connect(analysisBudget: budget);
      await expectLater(
        remote.loadSignals(['1', '2']),
        throwsA(
          isA<RemoteAnalysisBudgetException>().having(
            (e) => e.bytes,
            'bytes',
            size1 + size2,
          ),
        ),
      );
      expect(remote.isSignalLoaded('1'), isFalse);
      expect(remote.isSignalLoaded('2'), isFalse);
      expect(remote.analysis.bytes, 0);

      // One at a time: each load leaves its own signal loaded; the older
      // one outside the batch makes room.
      await remote.loadSignal('1');
      expect(remote.isSignalLoaded('1'), isTrue);
      await remote.loadSignal('2');
      expect(remote.isSignalLoaded('2'), isTrue);
      expect(remote.isSignalLoaded('1'), isFalse);
      expect(remote.analysis.bytes, lessThanOrEqualTo(budget));

      // A held signal is never evicted: a load that would need its room
      // fails instead.
      remote.analysis.hold('2');
      await expectLater(
        remote.loadSignal('1'),
        throwsA(isA<RemoteAnalysisBudgetException>()),
      );
      expect(remote.isSignalLoaded('2'), isTrue);
      expect(remote.isSignalLoaded('1'), isFalse);
      await remote.client.close();
    });

    test('a batch never evicts its own signals', () {
      CompactChanges c() => buildCompactFromList([
        for (var i = 0; i < 5; i++) SignalChange(time: i, value: '01010101'),
      ]);
      // 80 bytes each (see above): a, then the batch b+c, in 200 bytes.
      final set = AnalysisSet(200)
        ..put('a', c())
        ..putAll({'b': c(), 'c': c()});
      expect(set.contains('a'), isFalse, reason: 'outside the batch');
      expect(set.contains('b'), isTrue);
      expect(set.contains('c'), isTrue);
      expect(
        () => set.putAll({'d': c(), 'e': c(), 'f': c()}),
        throwsA(isA<RemoteAnalysisBudgetException>()),
      );
      expect(set.contains('b') && set.contains('c'), isTrue, reason: 'none');
      expect(set.bytes, 160);
    });

    test('the client counts the frame bytes it sends and receives', () async {
      final pair = InMemoryPair();
      final server = BackendServer(
        transport: pair.server,
        openFile: (_) async => DataSourceFileReader(_fake(), format: 'TEST'),
        compression: const [RawDeflate()],
      );
      unawaited(server.serve());
      final sent = <int>[];
      final client = BackendClient(
        pair.client,
        compression: const [RawDeflate()],
      );
      addTearDown(client.close);
      expect(client.bytesSent, 0);
      expect(client.bytesReceived, 0);
      await client.connect();
      sent.add(client.bytesSent);
      expect(client.bytesSent, greaterThan(4));
      expect(client.bytesReceived, greaterThan(4));
      await client.request(BackendOp.open, {'path': '/x'});
      expect(client.bytesSent, greaterThan(sent.last));
    });

    test('every op the server lists is served, search included', () async {
      final remote = await _connect();
      final client = remote.client;
      final caps = client.hello!.caps;
      expect(caps, contains(BackendOp.search));
      expect(client.supports(BackendOp.search), isTrue);
      expect(client.hello!.minor, 1);
      expect(caps, isNot(contains(BackendOp.list)), reason: 'no lister');
      final open = await client.request(BackendOp.open, {'path': '/x'});
      final file = open.header['file']! as int;
      final fields = <String, Map<String, Object?>>{
        BackendOp.open: {'path': '/x'},
        BackendOp.hierarchy: {'file': file},
        BackendOp.range: {
          'file': file,
          'refs': ['1'],
          'level': 10,
          'tiles': [0],
        },
        BackendOp.signal: {
          'file': file,
          'refs': ['3'],
          'max_changes': 10,
        },
        BackendOp.window: {
          'file': file,
          'refs': ['1'],
          'start': 0,
          'end': 100,
          'max_changes': 1000,
        },
        BackendOp.valuesAt: {
          'file': file,
          'refs': ['1'],
          'time': 50,
        },
        BackendOp.transition: {
          'file': file,
          'ref': '1',
          'time': 50,
          'dir': 'next',
        },
        BackendOp.search: {
          'file': file,
          'refs': ['1'],
          'expr': {'ref': '1', 'op': 'eq', 'value': '1'},
          'start': 0,
          'end': 100,
          'limit': 10,
        },
        BackendOp.list: {'dir': '/'},
        BackendOp.status: {},
        BackendOp.cancel: {'target': 999999},
        BackendOp.ping: {},
        BackendOp.close: {'file': file},
      };
      // close last, so the others have a file.
      final order = [
        for (final op in caps)
          if (op != BackendOp.close) op,
        if (caps.contains(BackendOp.close)) BackendOp.close,
      ];
      for (final op in order) {
        expect(fields, contains(op), reason: 'add minimal fields for $op');
        try {
          await client.request(op, fields[op]!);
        } on BackendRequestException catch (e) {
          expect(
            e.code,
            isNot(BackendErrorCode.unsupported),
            reason: '$op is listed in caps',
          );
        }
      }
      expect(order, hasLength(BackendOp.served.length - 1));
      await client.close();
    });

    test(
      'a whole-file range over the server budget stops collecting',
      () async {
        final full = _signals();
        var total = 0;
        for (final ref in ['1', '2']) {
          final c = buildCompactFromList(full[ref]!);
          total += c.memoryBytes;
        }
        for (final budget in [1, 1 << 30]) {
          final pair = InMemoryPair();
          final server = BackendServer(
            transport: pair.server,
            openFile: (_) async =>
                DataSourceFileReader(_fake(), format: 'TEST'),
            compression: const [RawDeflate()],
            chunks: 7,
            memoryBudgetBytes: budget,
          );
          unawaited(server.serve());
          final client = BackendClient(
            pair.client,
            compression: const [RawDeflate()],
          );
          await client.connect();
          final remote = RemoteWaveformDataSource(client);
          await remote.openFile('/synthetic');
          // Level 10: tile 0 covers 1024 * 1024 ticks, the whole file.
          final tiles = await remote.tiles(['1', '2'], 10, [0]).toList();
          expect(tiles, hasLength(2));
          final status = await client.request(BackendOp.status, {});
          if (budget == 1) {
            expect(status.header['resident'], 0);
            expect(
              server.debugPeakCollectedBytes,
              lessThan(total ~/ 2),
              reason: 'the pass dropped its lists at the first chunk over',
            );
          } else {
            expect(status.header['resident'], greaterThan(0));
            expect(server.debugPeakCollectedBytes, greaterThan(total ~/ 2));
          }
          await client.close();
        }
      },
    );

    test(
      'an unknown op is unsupported; a lost connection fails requests',
      () async {
        final remote = await _connect();
        await expectLater(
          remote.client.request('no_such_op', {}),
          throwsA(
            isA<BackendRequestException>().having(
              (e) => e.code,
              'code',
              BackendErrorCode.unsupported,
            ),
          ),
        );
        final pending = expectLater(
          remote.client.request(BackendOp.status, {}),
          throwsA(isA<BackendDisconnectedException>()),
        );
        await remote.client.transport.close();
        await pending;
        await expectLater(
          remote.client.request(BackendOp.ping, {}),
          throwsA(isA<BackendDisconnectedException>()),
        );
      },
    );
  });
}
