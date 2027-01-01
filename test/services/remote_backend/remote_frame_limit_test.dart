// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A reply never fails as a malformed request because its content is larger
// than one frame (spec/remote-backend/protocol.md §2: 16 MiB). A signal whose
// exact data does not fit one frame fails as too large to load, typed, the
// way a signal over the change cap does; a batch whose signals fit one by one
// is asked for again in smaller batches; `range` and `search` split their
// parts by bytes; and anything else over the limit answers `too_large`.
//
// Expected values: the frame limit and the §6.2 body layout from the spec
// (a 1-bit change with a time delta of 1 costs 3 bytes), the signals' own
// change lists, and the same requests answered by a server at the real limit
// (one part, one decimation pass).

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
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
import 'package:wavecrux/services/waveform/window_read.dart';

import '../../helpers/fake_waveform_data_source.dart';

Variable _var(String ref, int width) => Variable(
  name: ref,
  varType: VarType.wire,
  direction: VarDirection.implicit,
  signalRef: ref,
  scopePath: 'top',
  bitWidth: width,
);

/// Records the size of every frame the server sends.
class _Recording implements BackendTransport {
  _Recording(this.inner);

  final BackendTransport inner;
  final List<int> sent = [];

  @override
  Stream<Uint8List> get frames => inner.frames;

  @override
  void send(Uint8List payload) {
    sent.add(payload.length);
    inner.send(payload);
  }

  @override
  Future<void> close() => inner.close();

  @override
  Future<void> get done => inner.done;

  @override
  String? get endDetail => inner.endDetail;
}

// ── a signal over the real limit ─────────────────────────────────────────────

/// 6,000,000 toggles of a 1-bit clock, one a tick: about 18 MB of §6.2 body
/// (3 bytes a change), over the 16 MiB frame, well under the 16M-change cap.
const int _toggles = 6000000;

/// Serves one such clock (`big`) and a short one (`small`) straight from
/// compact stores, so the test builds no list of six million objects.
class _BigReader implements BackendFileReader {
  _BigReader() {
    final times = Uint64List(_toggles);
    final values = Uint8List(_toggles);
    for (var i = 0; i < _toggles; i++) {
      times[i] = i;
      values[i] = i.isEven ? 0x30 : 0x31;
    }
    _signals['big'] = CompactChanges.fixedWidth(
      times: times,
      valueWidth: 1,
      valueBuf: values,
    );
    _signals['small'] = CompactChanges.fixedWidth(
      times: Uint64List.fromList([0, 10, 20]),
      valueWidth: 1,
      valueBuf: Uint8List.fromList([0x30, 0x31, 0x30]),
    );
  }

  final Map<String, CompactChanges> _signals = {};

  @override
  String get format => 'TEST';

  @override
  List<Scope> get rootScopes => [
    Scope(
      name: 'top',
      type: ScopeType.module,
      path: 'top',
      variables: [_var('big', 1), _var('small', 1)],
    ),
  ];

  @override
  int get startTime => 0;

  @override
  int get endTime => _toggles;

  @override
  Timescale? get timescale => null;

  @override
  String? get date => null;

  @override
  String? get version => null;

  @override
  Future<List<WindowRead>> read(
    List<String> refs,
    int start,
    int end, {
    required int maxChanges,
  }) async => [
    for (final ref in refs)
      () {
        final c = _signals[ref]!;
        final from = c.lowerBoundGE(start);
        final to = c.lowerBoundGT(end);
        final n = to - from;
        return WindowRead(
          before: from > 0 ? c.valueAt(from - 1) : null,
          changes: n > maxChanges
              ? CompactChanges.empty
              : sliceCompact(c, from, to),
          total: n,
          overCap: n > maxChanges,
        );
      }(),
  ];

  @override
  Future<void> close() async {}
}

// ── small signals under a lowered limit ──────────────────────────────────────

const int _end = 20000;

/// A 1-bit signal toggling every tick to 2000, then still.
final List<SignalChange> _clk = [
  for (var t = 0; t <= 2000; t++) SignalChange(time: t, value: '${t % 2}'),
];

/// An 8-bit bus counting every [step] ticks, offset by [phase]: about
/// 10 bytes a change (delta, length, 8 value bytes).
List<SignalChange> _bus(int step, int phase) => [
  for (var t = 0; t <= _end; t += step)
    SignalChange(
      time: t,
      value: ((t ~/ step + phase) % 256).toRadixString(2).padLeft(8, '0'),
    ),
];

/// Buses of 1000 changes each: about 10 KB of body apiece.
final Map<String, List<SignalChange>> _buses = {
  for (var k = 0; k < 4; k++) 'b$k': _bus(20, k),
};

/// Twelve 1-bit lanes toggling every tick over the first tile: a level-0
/// tile of each carries 1024 picks, about 3 KB.
final Map<String, List<SignalChange>> _lanes = {
  for (var k = 0; k < 12; k++)
    'l$k': [
      for (var t = 0; t < 1024; t++)
        SignalChange(time: t, value: '${(t + k) % 2}'),
    ],
};

/// A 4-bit bus changing every tick over the first tile: a level-0 tile of it
/// is about 6 KB.
final List<SignalChange> _wide = [
  for (var t = 0; t < 1024; t++)
    SignalChange(time: t, value: (t % 16).toRadixString(2).padLeft(4, '0')),
];

FakeWaveformDataSource _fake() {
  final signals = <String, List<SignalChange>>{
    'clk': _clk,
    'wide': _wide,
    ..._buses,
    ..._lanes,
  };
  return FakeWaveformDataSource(
    signals: signals,
    endTime: _end,
    scopes: [
      Scope(
        name: 'top',
        type: ScopeType.module,
        path: 'top',
        variables: [
          _var('clk', 1),
          _var('wide', 4),
          for (final r in _buses.keys) _var(r, 8),
          for (final r in _lanes.keys) _var(r, 1),
        ],
      ),
    ],
  );
}

typedef _Conn = ({
  RemoteWaveformDataSource remote,
  BackendClient client,
  _Recording recorded,
  InMemoryPair pair,
});

Future<_Conn> _connect({
  BackendFileReader? reader,
  int maxFrameBytes = kMaxFrameBytes,
  bool deflate = false,
  int chunks = BackendServer.kChunkCount,
}) async {
  final pair = InMemoryPair();
  final recorded = _Recording(pair.server);
  final file = reader ?? DataSourceFileReader(_fake(), format: 'TEST');
  final server = BackendServer(
    transport: recorded,
    openFile: (_) async => file,
    compression: const [RawDeflate()],
    maxFrameBytes: maxFrameBytes,
    chunks: chunks,
  );
  unawaited(server.serve());
  // The webview's client asks for no compression: the worst case.
  final client = BackendClient(
    pair.client,
    compression: deflate ? const [RawDeflate()] : const [],
  );
  await client.connect();
  final remote = RemoteWaveformDataSource(client);
  await remote.openFile('/synthetic');
  return (remote: remote, client: client, recorded: recorded, pair: pair);
}

String? _valueAt(List<SignalChange> changes, int t) {
  String? v;
  for (final c in changes) {
    if (c.time > t) break;
    v = c.value;
  }
  return v;
}

/// The `range` tiles of [refs], decoded, keyed by ref and tile index.
Future<(Map<(int, int), TileBody>, int)> _tiles(
  BackendClient client,
  List<String> refs,
  int level,
  List<int> tiles,
) async {
  final open = await client.request(BackendOp.open, {'path': '/synthetic'});
  final out = <(int, int), TileBody>{};
  var parts = 0;
  await for (final part in client.requestParts(BackendOp.range, {
    'file': open.header['file'],
    'refs': refs,
    'level': level,
    'tiles': tiles,
  })) {
    parts++;
    for (final entry in unpackBodies(part.body)) {
      final r = ByteReader(entry);
      final k = r.varint();
      final rest = r.bytes(entry.length - 1);
      final tile = decodeTile(rest);
      out[(k, tile.index)] = tile;
    }
  }
  return (out, parts);
}

void main() {
  group('a signal over the 16 MiB frame', () {
    late _Conn conn;

    setUpAll(() async {
      conn = await _connect(reader: _BigReader());
    });

    tearDownAll(() async {
      await conn.pair.client.close();
    });

    test('fails to load as too large, typed, never as a bad request', () async {
      await expectLater(
        conn.remote.loadSignal('big'),
        throwsA(
          isA<RemoteSignalTooLargeException>()
              .having((e) => e.signalRef, 'signalRef', 'big')
              .having((e) => e.changes, 'changes', _toggles)
              .having((e) => e.overFrame, 'overFrame', isTrue)
              .having(
                (e) => e.toString(),
                'toString',
                isNot(contains('over the')),
              ),
        ),
      );
      expect(conn.remote.isSignalLoaded('big'), isFalse);
      // The connection is fine: a signal that fits still loads.
      await conn.remote.loadSignal('small');
      expect(conn.remote.valueAt('small', 15), '1');
    });

    test('an exact window over it fails the same way', () async {
      await expectLater(
        conn.remote.exactWindow(['big', 'small'], 0, _toggles),
        throwsA(
          isA<RemoteSignalTooLargeException>()
              .having((e) => e.signalRef, 'signalRef', 'big')
              .having((e) => e.overFrame, 'overFrame', isTrue),
        ),
      );
      // A window that fits the frame still answers.
      final w = await conn.remote.exactWindow(['big'], 1000, 2000);
      expect(w.valueAt('big', 1001), '1');
    });

    test('every frame the server sent is within the limit', () {
      expect(
        conn.recorded.sent,
        everyElement(lessThanOrEqualTo(kMaxFrameBytes)),
      );
    });
  });

  group('under a lowered frame limit', () {
    // 24 KiB: each bus (about 10 KB) fits alone, two fit together, four do
    // not.
    const limit = 24 * 1024;

    test('a batch whose signals fit one by one loads whole', () async {
      final c = await _connect(maxFrameBytes: limit);
      final refs = _buses.keys.toList();
      await c.remote.loadSignals(refs);
      for (final r in refs) {
        expect(c.remote.isSignalLoaded(r), isTrue, reason: r);
        for (final t in [0, 19, 20, 7777, _end]) {
          expect(
            c.remote.valueAt(r, t),
            _valueAt(_buses[r]!, t),
            reason: '$r at $t',
          );
        }
      }
      expect(c.recorded.sent, everyElement(lessThanOrEqualTo(limit)));
      await c.pair.client.close();
    });

    test('so does an exact window', () async {
      final c = await _connect(maxFrameBytes: limit);
      final refs = _buses.keys.toList();
      final w = await c.remote.exactWindow(refs, 0, _end);
      for (final r in refs) {
        for (final t in [0, 19, 20, 7777, _end]) {
          expect(w.valueAt(r, t), _valueAt(_buses[r]!, t), reason: '$r at $t');
        }
      }
      expect(c.recorded.sent, everyElement(lessThanOrEqualTo(limit)));
      await c.pair.client.close();
    });

    test('a signal that fits only once compressed goes in one frame', () async {
      // 4 KiB: the clock's 2001 changes are about 6 KB raw, over the
      // frame; the check is of the real frame, after deflate, so it loads
      // in one reply.
      final c = await _connect(maxFrameBytes: 4 * 1024, deflate: true);
      expect(
        encodeChanges(
          ChangesBody(
            before: null,
            changes: buildCompactFromList(_clk),
          ),
        ).length,
        greaterThan(4 * 1024),
        reason: 'the raw body is over the limit',
      );
      final before = c.recorded.sent.length;
      await c.remote.loadSignal('clk');
      expect(c.recorded.sent.length - before, 1);
      expect(c.remote.valueAt('clk', 1001), '1');
      await c.pair.client.close();
    });

    test('a range over many refs comes in parts, each within the limit, '
        'equal to one pass', () async {
      final refs = _lanes.keys.toList();
      final whole = await _connect();
      final (want, wantParts) = await _tiles(whole.client, refs, 0, [0]);
      await whole.pair.client.close();
      expect(wantParts, 1, reason: 'one decimation pass, one part');
      expect(want, hasLength(refs.length));

      final c = await _connect(maxFrameBytes: 8 * 1024);
      final before = c.recorded.sent.length;
      final (got, parts) = await _tiles(c.client, refs, 0, [0]);
      expect(parts, greaterThan(1));
      expect(
        c.recorded.sent.sublist(before),
        everyElement(lessThanOrEqualTo(8 * 1024)),
      );
      expect(got.keys.toSet(), want.keys.toSet());
      for (final key in want.keys) {
        final a = want[key]!;
        final b = got[key]!;
        expect(b.entry, a.entry, reason: '$key entry');
        expect(b.complete, a.complete, reason: '$key complete');
        expect(b.picks.times, a.picks.times, reason: '$key times');
        expect(
          [for (var i = 0; i < b.picks.length; i++) b.picks.valueAt(i)],
          [for (var i = 0; i < a.picks.length; i++) a.picks.valueAt(i)],
          reason: '$key values',
        );
      }
      await c.pair.client.close();
    });

    test('a single tile over the limit fails the range as too large', () async {
      final c = await _connect(maxFrameBytes: 4 * 1024);
      await expectLater(
        _tiles(c.client, ['wide'], 0, [0]),
        throwsA(
          isA<BackendRequestException>().having(
            (e) => e.code,
            'code',
            BackendErrorCode.tooLarge,
          ),
        ),
      );
      await c.pair.client.close();
    });

    test(
      'a search comes in parts within the limit, with every match',
      () async {
        const expr = SignalCondition(
          signalPath: 'clk',
          operator: ConditionOperator.eq,
          value: '1',
        );
        final whole = await _connect();
        final want = await whole.remote.searchAsync(expr, 0, _end + 1);
        await whole.pair.client.close();
        expect(want.matches, hasLength(1000));

        // One chunk, so every match closes in one flush: about 5 KB of
        // matches (5 bytes each) for a 2 KiB frame.
        final c = await _connect(maxFrameBytes: 2 * 1024, chunks: 1);
        final before = c.recorded.sent.length;
        final got = await c.remote.searchAsync(expr, 0, _end + 1);
        expect(got.matches, want.matches);
        expect(
          c.recorded.sent.sublist(before),
          everyElement(lessThanOrEqualTo(2 * 1024)),
        );
        await c.pair.client.close();
      },
    );

    test('any other reply over the limit answers too_large, never '
        'bad_request', () async {
      final c = await _connect(maxFrameBytes: 4 * 1024);
      final open = await c.client.request(BackendOp.open, {
        'path': '/synthetic',
      });
      // 800 values of 8 characters in the reply header: over 4 KiB.
      await expectLater(
        c.client.request(BackendOp.valuesAt, {
          'file': open.header['file'],
          'refs': List.filled(800, 'b0'),
          'time': 100,
        }),
        throwsA(
          isA<BackendRequestException>().having(
            (e) => e.code,
            'code',
            BackendErrorCode.tooLarge,
          ),
        ),
      );
      await c.pair.client.close();
    });
  });
}
