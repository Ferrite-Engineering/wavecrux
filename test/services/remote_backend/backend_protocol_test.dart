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
      // Five changes of eight characters: 5 * (8 + 8) + 6 * 4 = 104 bytes,
      // so two fit a 250-byte budget and a third does not.
      CompactChanges c() => buildCompactFromList([
        for (var i = 0; i < 5; i++) SignalChange(time: i, value: '01010101'),
      ]);
      final set = AnalysisSet(250)
        ..put('a', c())
        ..put('b', c());
      expect(set.bytes, 208);
      set.put('c', c());
      expect(set.bytes, lessThanOrEqualTo(250));
      expect(set.contains('a'), isFalse, reason: 'a was least recent');
      expect(set.contains('b'), isTrue);
      expect(set.contains('c'), isTrue);
      set
        ..hold('b')
        ..put('d', c());
      expect(set.contains('b'), isTrue, reason: 'held signals stay');
      expect(set.contains('c'), isFalse);
      set.release('b');
      expect(set.bytes, lessThanOrEqualTo(250));
    });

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
