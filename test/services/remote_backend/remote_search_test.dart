// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The server-side pattern search, the server's request order, and
// `range`'s analog magnitude on the wire.
//
// Expected matches are worked by hand from the signals below and checked
// against the local `PatternSearchService` over the same signals (the path a
// local file takes); the server's chunk edges are placed so true regions
// cross one and two of them.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/pattern_match.dart';
import 'package:wavecrux/domain/models/q_format_config.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/protocol/search_codec.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/server/read_queue.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/signal_query/pattern_search_service.dart';
import 'package:wavecrux/services/value_format/analog_magnitude.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

import '../../helpers/fake_waveform_data_source.dart';

/// The file ends at 4000. A search over [0, 4001) in 4 chunks reads chunks
/// of 1001 ticks: edges at 1001, 2002 and 3003.
const int _end = 4000;

const _en = [
  SignalChange(time: 0, value: '0'),
  SignalChange(time: 900, value: '1'), // true across the edge at 1001
  SignalChange(time: 1100, value: '0'),
  SignalChange(time: 1500, value: '1'), // across 2002 and 3003
  SignalChange(time: 3600, value: '0'),
  SignalChange(time: 3900, value: '1'), // still true at the end
];

const _bus = [
  SignalChange(time: 0, value: '0000'),
  SignalChange(time: 1000, value: '0101'),
  SignalChange(time: 2500, value: '1111'),
  SignalChange(time: 3950, value: 'x1x1'),
];

/// A clock with 5000 high phases, one tick each, to 9999: more matches than
/// one reply part holds (served from a file that ends at 20000).
final List<SignalChange> _clk = [
  for (var t = 0; t < 10000; t++) SignalChange(time: t, value: '${t % 2}'),
];

const _enIs1 = SignalCondition(
  signalPath: 'en',
  operator: ConditionOperator.eq,
  value: '1',
);

const _enAndBus = AndExpression(
  left: _enIs1,
  right: SignalCondition(
    signalPath: 'bus',
    operator: ConditionOperator.neq,
    value: '0',
  ),
);

/// Worked by hand: `en == 1` is true on [900, 1100), [1500, 3600) and from
/// 3900 to the end of the range.
final _enIs1Matches = [
  const PatternMatch(time: 900, endTime: 1100, signalValues: {'en': '1'}),
  const PatternMatch(time: 1500, endTime: 3600, signalValues: {'en': '1'}),
  const PatternMatch(time: 3900, endTime: 4001, signalValues: {'en': '1'}),
];

/// Worked by hand: `bus` is non-zero from 1000 and unknown from 3950.
final _enAndBusMatches = [
  const PatternMatch(
    time: 1000,
    endTime: 1100,
    signalValues: {'en': '1', 'bus': '0101'},
  ),
  const PatternMatch(
    time: 1500,
    endTime: 3600,
    signalValues: {'en': '1', 'bus': '0101'},
  ),
  const PatternMatch(
    time: 3900,
    endTime: 3950,
    signalValues: {'en': '1', 'bus': '1111'},
  ),
];

Variable _var(String name, int width) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.implicit,
  signalRef: name,
  scopePath: 'top',
  bitWidth: width,
);

FakeWaveformDataSource _fake({int end = _end}) => FakeWaveformDataSource(
  signals: {'en': _en, 'bus': _bus, 'clk': _clk},
  endTime: end,
  scopes: [
    Scope(
      name: 'top',
      type: ScopeType.module,
      path: 'top',
      variables: [_var('en', 1), _var('bus', 4), _var('clk', 1)],
    ),
  ],
);

Future<(RemoteWaveformDataSource, BackendClient, int)> _connect({
  int chunks = 4,
  bool skipMerge = false,
  int end = _end,
  int searchMatchLimit = RemoteWaveformDataSource.kSearchMatchLimit,
}) async {
  final pair = InMemoryPair();
  final server = BackendServer(
    transport: pair.server,
    openFile: (_) async => DataSourceFileReader(_fake(end: end), format: 'T'),
    compression: const [RawDeflate()],
    chunks: chunks,
    debugSkipSearchMerge: skipMerge,
  );
  unawaited(server.serve());
  final client = BackendClient(pair.client, compression: const [RawDeflate()]);
  await client.connect();
  final remote = RemoteWaveformDataSource(
    client,
    searchMatchLimit: searchMatchLimit,
  );
  await remote.openFile('/t');
  final open = await client.request(BackendOp.open, {'path': '/t'});
  return (remote, client, open.header['file']! as int);
}

/// One `search` request as it travels: its matches, in order, and whether
/// the scan finished.
Future<(List<PatternMatch>, bool)> _search(
  BackendClient client,
  int file,
  PatternExpression expr, {
  int start = 0,
  int end = _end + 1,
  String dir = 'next',
  int limit = 1000000,
}) async {
  final refs = expr.signalPaths.toList();
  final matches = <PatternMatch>[];
  var complete = false;
  var parts = 0;
  await for (final part in client.requestParts(BackendOp.search, {
    'file': file,
    'refs': refs,
    'expr': encodePatternExpression(expr),
    'start': start,
    'end': end,
    'dir': dir,
    'limit': limit,
  })) {
    parts++;
    matches.addAll(decodeMatches(part.body, refs));
    if (!part.more) complete = part.header['complete'] == true;
  }
  expect(parts, greaterThan(0));
  return (matches, complete);
}

List<PatternMatch> _local(PatternExpression expr, {int end = _end + 1}) =>
    const PatternSearchService().search(expr, _fake(), 0, end).matches;

void main() {
  group('the expression and matches codec', () {
    test('every operator and combinator survives the round trip', () {
      for (final op in ConditionOperator.values) {
        final e = NotExpression(
          operand: OrExpression(
            left: SignalCondition(signalPath: 'a', operator: op, value: '0x1F'),
            right: AndExpression(
              left: const SignalCondition(
                signalPath: 'b',
                operator: ConditionOperator.eq,
                value: 'x',
              ),
              right: SignalCondition(signalPath: 'c', operator: op, value: '3'),
            ),
          ),
        );
        expect(decodePatternExpression(encodePatternExpression(e)), e);
      }
      // The wire names, by hand from the spec.
      expect(encodePatternExpression(_enIs1), {
        'ref': 'en',
        'op': 'eq',
        'value': '1',
      });
    });

    test('a malformed or too deep expression is refused', () {
      for (final bad in <Object?>[
        null,
        'en == 1',
        {'ref': 'en', 'op': 'equals', 'value': '1'},
        {
          'and': [
            {'ref': 'en', 'op': 'eq', 'value': '1'},
          ],
        },
        {'xor': <Object?>[]},
      ]) {
        expect(
          () => decodePatternExpression(bad),
          throwsA(isA<BackendProtocolException>()),
          reason: '$bad',
        );
      }
      Object? deep = {'ref': 'en', 'op': 'eq', 'value': '1'};
      for (var i = 0; i < kMaxExpressionDepth; i++) {
        deep = {'not': deep};
      }
      expect(
        () => decodePatternExpression(deep),
        throwsA(isA<BackendProtocolException>()),
      );
    });
  });

  group('search on the server equals the local search', () {
    test('the hand-worked regions, local agreeing', () {
      expect(_local(_enIs1), _enIs1Matches);
      expect(_local(_enAndBus), _enAndBusMatches);
    });

    test(
      'a chunked search merges regions across one and two chunk edges',
      () async {
        final (_, client, file) = await _connect();
        final (a, aDone) = await _search(client, file, _enIs1);
        expect(a, _enIs1Matches);
        expect(aDone, isTrue);
        final (b, bDone) = await _search(client, file, _enAndBus);
        expect(b, _enAndBusMatches);
        expect(bDone, isTrue);
        await client.close();
      },
    );

    test('the same on resident data, in one pass', () async {
      final (remote, client, file) = await _connect();
      // A whole-signal load makes both resident on the server.
      await client.request(BackendOp.signal, {
        'file': file,
        'refs': ['en', 'bus'],
        'max_changes': 1000,
      });
      final (b, _) = await _search(client, file, _enAndBus);
      expect(b, _enAndBusMatches);
      await client.close();
      expect(remote.analysis.bytes, 0);
    });

    test(
      'a limit counts merged regions once and says the scan stopped',
      () async {
        final (_, client, file) = await _connect();
        final (one, oneDone) = await _search(client, file, _enIs1, limit: 1);
        expect(one, [_enIs1Matches[0]], reason: 'merged before it counts');
        expect(oneDone, isFalse);
        final (two, twoDone) = await _search(client, file, _enIs1, limit: 2);
        expect(two, _enIs1Matches.sublist(0, 2));
        expect(twoDone, isFalse);
        final (all, allDone) = await _search(client, file, _enIs1, limit: 3);
        expect(all, _enIs1Matches);
        expect(allDone, isTrue, reason: 'no fourth region exists');
        await client.close();
      },
    );

    test('a backward search is the mirror', () async {
      final (_, client, file) = await _connect();
      final (back, done) = await _search(client, file, _enIs1, dir: 'prev');
      expect(back, _enIs1Matches.reversed.toList());
      expect(done, isTrue);
      final (two, twoDone) = await _search(
        client,
        file,
        _enIs1,
        dir: 'prev',
        limit: 2,
      );
      expect(two, [_enIs1Matches[2], _enIs1Matches[1]]);
      expect(twoDone, isFalse);
      await client.close();
    });

    test('a range inside the file and one past its end', () async {
      final (_, client, file) = await _connect();
      final (inner, _) = await _search(
        client,
        file,
        _enAndBus,
        start: 1050,
        end: 3000,
      );
      expect(
        inner,
        const PatternSearchService()
            .search(_enAndBus, _fake(), 1050, 3000)
            .matches,
      );
      final (past, _) = await _search(
        client,
        file,
        _enIs1,
        start: 3000,
        end: 9000,
      );
      expect(past, [
        const PatternMatch(
          time: 3000,
          endTime: 3600,
          signalValues: {'en': '1'},
        ),
        const PatternMatch(
          time: 3900,
          endTime: 9000,
          signalValues: {'en': '1'},
        ),
      ]);
      await client.close();
    });

    test('many matches arrive in several parts, all of them', () async {
      final (_, client, file) = await _connect(chunks: 3, end: 20000);
      const clkHigh = SignalCondition(
        signalPath: 'clk',
        operator: ConditionOperator.eq,
        value: '1',
      );
      final (got, done) = await _search(client, file, clkHigh, end: 10001);
      final want = _local(clkHigh, end: 10001);
      expect(want.length, 5000);
      expect(want.length, greaterThan(kSearchMatchesPerPart));
      expect(got, want);
      expect(done, isTrue);
      await client.close();
    });

    test(
      'mutation proof: without the merge the spanning regions fail',
      () async {
        final (_, client, file) = await _connect(skipMerge: true);
        final (a, _) = await _search(client, file, _enIs1);
        expect(a, isNot(_enIs1Matches));
        expect(
          a.map((m) => m.time),
          contains(1001),
          reason: 'a match start that does not exist locally',
        );
        final (one, _) = await _search(client, file, _enIs1, limit: 1);
        expect(one.single.endTime, 1001, reason: 'the limit falls mid-region');
        await client.close();
      },
    );

    test("refs must be the expression's refs", () async {
      final (_, client, file) = await _connect();
      await expectLater(
        client.request(BackendOp.search, {
          'file': file,
          'refs': ['en', 'bus'],
          'expr': encodePatternExpression(_enIs1),
          'start': 0,
          'end': 10,
          'limit': 5,
        }),
        throwsA(
          isA<BackendRequestException>().having(
            (e) => e.code,
            'code',
            BackendErrorCode.badRequest,
          ),
        ),
      );
      await client.close();
    });
  });

  group("range's magnitude", () {
    test('round-trips through its wire form', () {
      const q = QFormatConfig(m: 3, n: 4);
      for (final m in const <AnalogMagnitude>[
        RealMagnitude(),
        FormatMagnitude(bitWidth: 8, format: DisplayFormat.signedDecimal),
        FormatMagnitude(bitWidth: 8, format: DisplayFormat.fixedPointQ, q: q),
      ]) {
        expect(AnalogMagnitude.fromWire(m.toWire()), m);
      }
      // Q1.2 signed, 0b1110 = -2 / 4.
      const fixed = FormatMagnitude(
        bitWidth: 4,
        format: DisplayFormat.fixedPointQ,
        q: QFormatConfig(m: 1, n: 2),
      );
      expect(fixed('1110'), -0.5);
      expect(const RealMagnitude()('2.5'), 2.5);
      expect(const RealMagnitude()('x').isNaN, isTrue);
      expect(AnalogMagnitude.fromWire({'kind': 'translator'}), isNull);
      expect(
        AnalogMagnitude.fromWire({'kind': 'format', 'bits': 4}),
        isNull,
      );
    });

    for (final bad in <Object?>[
      [
        {'kind': 'translator'},
      ],
      [null, null],
      'real',
    ]) {
      test('a malformed magnitude is a bad request: $bad', () async {
        final (_, client, file) = await _connect();
        await expectLater(
          client.request(BackendOp.range, {
            'file': file,
            'refs': ['en'],
            'level': 0,
            'tiles': [0],
            'magnitude': bad,
          }),
          throwsA(
            isA<BackendRequestException>().having(
              (e) => e.code,
              'code',
              BackendErrorCode.badRequest,
            ),
          ),
        );
        await client.close();
      });
    }
  });

  group('the remote source searches on the server', () {
    test('searchAsync returns the local result and loads nothing', () async {
      final (remote, client, _) = await _connect();
      expect(remote.servesSearch, isTrue);
      final result = await remote.searchAsync(_enAndBus, 0, _end + 1);
      expect(result.matches, _enAndBusMatches);
      expect(result.expression, _enAndBus);
      expect(remote.analysis.bytes, 0);
      expect(remote.isSignalLoaded('en'), isFalse);
      await client.close();
    });

    test('more matches than the limit fail the search', () async {
      final (remote, client, _) = await _connect(searchMatchLimit: 2);
      await expectLater(
        remote.searchAsync(_enIs1, 0, _end + 1),
        throwsA(
          isA<RemoteSearchLimitException>().having((e) => e.limit, 'limit', 2),
        ),
      );
      // Exactly as many as the limit: complete.
      final exact = await remote.searchAsync(_enAndBus, 1050, 3000);
      expect(exact.matches, hasLength(2));
      await client.close();
    });
  });

  group('request order', () {
    test(
      'the most urgent waiting read runs first, then arrival order',
      () async {
        final queue = ReadQueue();
        final gate = Completer<void>();
        final order = <String>[];
        Future<String> read(String name, {Future<void>? wait}) async {
          order.add(name);
          if (wait != null) await wait;
          return name;
        }

        final all = [
          queue.run(ReadPriority.bulk, () => read('signal', wait: gate.future)),
        ];
        await pumpEventQueue();
        expect(order, ['signal'], reason: 'the first read starts at once');
        all
          ..add(queue.run(ReadPriority.bulk, () => read('window')))
          ..add(queue.run(ReadPriority.range, () => read('range')))
          ..add(queue.run(ReadPriority.small, () => read('values_at')))
          ..add(queue.run(ReadPriority.small, () => read('transition')));
        await pumpEventQueue();
        expect(queue.waiting, 4);
        gate.complete();
        await Future.wait(all);
        expect(order, ['signal', 'values_at', 'transition', 'range', 'window']);
      },
    );

    test('a chunked pass keeps its place between its chunks', () async {
      final queue = ReadQueue();
      final order = <String>[];
      Future<void> pass() async {
        for (var c = 0; c < 3; c++) {
          await queue.run(ReadPriority.range, () async => order.add('chunk$c'));
        }
      }

      final running = pass();
      await Future<void>.delayed(Duration.zero);
      final bulk = queue.run(ReadPriority.bulk, () async => order.add('bulk'));
      final small = queue.run(
        ReadPriority.small,
        () async => order.add('small'),
      );
      await Future.wait([running, bulk, small]);
      expect(order.indexOf('bulk'), order.length - 1);
      expect(order.indexOf('small'), lessThan(order.indexOf('chunk2')));
    });

    test(
      'the server reads a cursor value before a load that came first',
      () async {
        final reader = _GatedReader();
        final pair = InMemoryPair();
        unawaited(
          BackendServer(
            transport: pair.server,
            openFile: (_) async => reader,
            chunks: 1,
          ).serve(),
        );
        final client = BackendClient(pair.client);
        await client.connect();
        final file =
            (await client.request(BackendOp.open, {
                  'path': '/g',
                })).header['file']!
                as int;
        final replies = [
          client.request(BackendOp.signal, {
            'file': file,
            'refs': ['a'],
            'max_changes': 10,
          }),
        ];
        await pumpEventQueue();
        expect(reader.started, ['0-999']);
        replies
          ..add(
            client.request(BackendOp.window, {
              'file': file,
              'refs': ['a'],
              'start': 10,
              'end': 20,
              'max_changes': 10,
            }),
          )
          ..add(
            client.requestParts(BackendOp.range, {
              'file': file,
              'refs': ['a'],
              'level': 0,
              'tiles': [0],
            }).last,
          )
          ..add(
            client.request(BackendOp.valuesAt, {
              'file': file,
              'refs': ['a'],
              'time': 50,
            }),
          );
        await pumpEventQueue();
        reader.gate.complete();
        await Future.wait(replies);
        expect(reader.started, ['0-999', '50-50', '0-999', '10-20']);
        await client.close();
      },
    );
  });
}

/// A reader whose first read waits on [gate]; it records each read's window.
class _GatedReader implements BackendFileReader {
  final Completer<void> gate = Completer<void>();
  final List<String> started = [];

  @override
  String get format => 'T';

  @override
  List<Scope> get rootScopes => const [];

  @override
  int get startTime => 0;

  @override
  int get endTime => 999;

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
  }) async {
    started.add('$start-$end');
    if (started.length == 1) await gate.future;
    return [
      for (final _ in refs)
        WindowRead(
          before: null,
          changes: CompactChanges.empty,
          total: 0,
          overCap: false,
        ),
    ];
  }

  @override
  Future<void> close() async {}
}
