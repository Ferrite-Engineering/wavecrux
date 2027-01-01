// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Batched signal loading in the FFI provider: loadSignal calls that arrive
// together become one native load call (one pass over an FST file), and the
// values they produce are the ones the file defines.
//
// Expected values come from outside the code under test: the dense capture is
// written here from a stated definition, and the FST fixture is the mirror of
// test/fixtures/vcd/scalar_basics.vcd, whose changes are read off that text.

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

import '../../helpers/wellen_ffi_library_gate.dart';

/// The dense capture's definition: `clk` changes at `t = 5k` to `k % 2`;
/// `cnt` at every fourth clock change to `(k / 4) % 256` as 8 bits; `vsync`
/// seven times, at `t = 5 * j * (clockChanges ~/ 7)`, to `j % 2`.
const _clockChanges = 1000000;
const _halfPeriod = 5;
const _vsyncChanges = 7;
const int _vsyncStep = _clockChanges ~/ _vsyncChanges;

String _bits8(int v) => v.toRadixString(2).padLeft(8, '0');

/// Writes the dense capture as a VCD (`!` clk, `"` vsync, `#` cnt).
File _writeDenseVcd(Directory dir) {
  final out = StringBuffer()
    ..writeln(r'$timescale 1 ps $end')
    ..writeln(r'$scope module top $end')
    ..writeln(r'$var wire 1 ! clk $end')
    ..writeln(r'$var wire 1 " vsync $end')
    ..writeln(r'$var wire 8 # cnt $end')
    ..writeln(r'$upscope $end')
    ..writeln(r'$enddefinitions $end');
  for (var k = 0; k < _clockChanges; k++) {
    out
      ..writeln('#${k * _halfPeriod}')
      ..writeln('${k % 2}!');
    if (k % 4 == 0) out.writeln('b${_bits8((k ~/ 4) % 256)} #');
    if (k % _vsyncStep == 0 && k ~/ _vsyncStep < _vsyncChanges) {
      out.writeln('${(k ~/ _vsyncStep) % 2}"');
    }
  }
  return File('${dir.path}/dense.vcd')..writeAsStringSync(out.toString());
}

final _fstFixture =
    '${Directory.current.path}/test/fixtures/fst/scalar_basics.fst';

/// Ref of the variable named [name] in the first root scope.
String _ref(WellenProvider p, String name) => p.rootScopes
    .expand((s) => s.variables)
    .firstWhere((v) => v.name == name)
    .signalRef;

List<SignalChange> _all(WellenProvider p, String ref) =>
    p.changesInRange(ref, 0, p.endTime + 1);

void main() {
  if (!requireWellenFfiLibrary('WellenProvider batch load')) return;

  group('a dense capture', () {
    late Directory dir;
    late WellenProvider provider;
    late String clk;
    late String vsync;
    late String cnt;

    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('wavecrux_batch_');
      final vcd = _writeDenseVcd(dir);
      provider = WellenProvider();
      await provider.openFile(vcd.path);
      clk = _ref(provider, 'clk');
      vsync = _ref(provider, 'vsync');
      cnt = _ref(provider, 'cnt');
      await Future.wait([
        provider.loadSignal(clk),
        provider.loadSignal(vsync),
        provider.loadSignal(cnt),
      ]);
    });

    tearDownAll(() async {
      await provider.closeAndRelease();
      dir.deleteSync(recursive: true);
    });

    test(
      'three signals asked for together take one native load call',
      () async {
        expect(await provider.debugNativeLoadCallCount(), 1);
      },
    );

    test('bit vectors are held at their width, without offsets', () {
      for (final (ref, width) in [(clk, 1), (vsync, 1), (cnt, 8)]) {
        final store = provider.compactChangesFor(ref)!;
        expect(store.valueOffsets, isNull);
        expect(store.valueWidth, width);
        expect(store.valueBuf.length, store.length * width);
      }
    });

    test('the clock carries every change of its definition', () {
      final store = provider.compactChangesFor(clk)!;
      expect(store.length, _clockChanges);
      for (var k = 0; k < _clockChanges; k++) {
        if (store.timeAt(k) != k * _halfPeriod ||
            store.valueAt(k) != '${k % 2}') {
          fail(
            'change $k is (${store.timeAt(k)}, ${store.valueAt(k)}), '
            'expected (${k * _halfPeriod}, ${k % 2})',
          );
        }
      }
    });

    test('the seven-change signal is exactly its definition', () {
      expect(_all(provider, vsync), [
        for (var j = 0; j < _vsyncChanges; j++)
          SignalChange(time: j * _vsyncStep * _halfPeriod, value: '${j % 2}'),
      ]);
    });

    test('the counter is exactly its definition', () {
      final expected = [
        for (var k = 0; k < _clockChanges; k += 4)
          SignalChange(time: k * _halfPeriod, value: _bits8((k ~/ 4) % 256)),
      ];
      expect(_all(provider, cnt), expected);
    });
  });

  group('an FST (scalar_basics mirror)', () {
    test('concurrent loads batch; sequential loads do not; values agree '
        'with the fixture', () async {
      final batched = WellenProvider();
      final sequential = WellenProvider();
      addTearDown(batched.closeAndRelease);
      addTearDown(sequential.closeAndRelease);
      await batched.openFile(_fstFixture);
      await sequential.openFile(_fstFixture);
      final names = ['clk', 'rst', 'data'];

      await batched.loadSignals([for (final n in names) _ref(batched, n)]);
      for (final n in names) {
        await sequential.loadSignal(_ref(sequential, n));
      }
      expect(await batched.debugNativeLoadCallCount(), 1);
      expect(await sequential.debugNativeLoadCallCount(), 3);

      // Read off scalar_basics.vcd: clk toggles every 10 ns from 0; rst
      // drops at 30; data steps at 30, 50 and 90.
      final expected = {
        'clk': [
          for (var t = 0; t <= 100; t += 10)
            SignalChange(time: t, value: '${(t ~/ 10) % 2}'),
        ],
        'rst': const [
          SignalChange(time: 0, value: '1'),
          SignalChange(time: 30, value: '0'),
        ],
        'data': const [
          SignalChange(time: 0, value: '00000000'),
          SignalChange(time: 30, value: '00000001'),
          SignalChange(time: 50, value: '00000010'),
          SignalChange(time: 90, value: '11111111'),
        ],
      };
      for (final n in names) {
        expect(_all(batched, _ref(batched, n)), expected[n], reason: n);
        expect(_all(sequential, _ref(sequential, n)), expected[n], reason: n);
      }
    });

    test('loads that arrive while a batch runs form the next batch', () async {
      final p = WellenProvider();
      addTearDown(p.closeAndRelease);
      await p.openFile(_fstFixture);
      final first = Future.wait([
        p.loadSignal(_ref(p, 'clk')),
        p.loadSignal(_ref(p, 'clk')),
      ]);
      // Let the first batch start, then ask for the other two.
      await Future<void>.delayed(Duration.zero);
      final second = Future.wait([
        p.loadSignal(_ref(p, 'rst')),
        p.loadSignal(_ref(p, 'data')),
      ]);
      await Future.wait([first, second]);
      expect(await p.debugNativeLoadCallCount(), 2);
      for (final n in ['clk', 'rst', 'data']) {
        expect(p.isSignalLoaded(_ref(p, n)), isTrue, reason: n);
      }
    });

    test('a bad ref fails alone; the rest of its batch loads', () async {
      final p = WellenProvider();
      addTearDown(p.closeAndRelease);
      await p.openFile(_fstFixture);
      final clk = _ref(p, 'clk');
      final data = _ref(p, 'data');
      const missing = '999999';
      final outcomes = await Future.wait([
        for (final r in [clk, missing, data])
          p.loadSignal(r).then<Object?>((_) => null, onError: (Object e) => e),
      ]);
      expect(outcomes[0], isNull);
      expect(outcomes[1], isA<Exception>());
      expect(outcomes[2], isNull);
      expect(p.isSignalLoaded(clk), isTrue);
      expect(p.isSignalLoaded(missing), isFalse);
      expect(p.isSignalLoaded(data), isTrue);
      await expectLater(p.loadSignals([clk, missing]), throwsException);
    });

    test('a ref outside the native range is refused, not truncated', () async {
      final p = WellenProvider();
      addTearDown(p.closeAndRelease);
      await p.openFile(_fstFixture);
      // 2^32 + the clk ref would truncate to the clk ref on the way in.
      final wrapped = '${(1 << 32) + int.parse(_ref(p, 'clk'))}';
      await expectLater(p.loadSignal(wrapped), throwsArgumentError);
      await expectLater(p.loadSignal('-1'), throwsArgumentError);
      expect(p.isSignalLoaded(wrapped), isFalse);
      expect(await p.debugNativeLoadCallCount(), 0);
    });

    test(
      'cancelling before the batch starts sends nothing to the worker',
      () async {
        final p = WellenProvider();
        addTearDown(p.closeAndRelease);
        await p.openFile(_fstFixture);
        final load = p.loadSignal(_ref(p, 'clk'));
        p.cancelPendingLoads();
        await expectLater(load, throwsA(isA<SignalLoadCancelledException>()));
        expect(p.isSignalLoaded(_ref(p, 'clk')), isFalse);
        expect(await p.debugNativeLoadCallCount(), 0);
      },
    );

    test('cancelling a running batch stops it before its next native call; '
        'asking again loads without another pass', () async {
      final p = WellenProvider();
      addTearDown(p.closeAndRelease);
      await p.openFile(_fstFixture);
      final refs = [_ref(p, 'clk'), _ref(p, 'rst')];
      final loads = [
        for (final r in refs)
          expectLater(
            p.loadSignal(r),
            throwsA(isA<SignalLoadCancelledException>()),
          ),
      ];
      // The batch has sent its load call and is waiting on the worker.
      await Future<void>.delayed(Duration.zero);
      p.cancelPendingLoads();
      await Future.wait(loads);
      expect(await p.debugNativeLoadCallCount(), 1);
      for (final r in refs) {
        expect(p.isSignalLoaded(r), isFalse, reason: 'no fetch after cancel');
      }
      await p.loadSignals(refs);
      expect(
        await p.debugNativeLoadCallCount(),
        1,
        reason: 'the worker kept what it had loaded',
      );
      expect(_all(p, refs[1]), const [
        SignalChange(time: 0, value: '1'),
        SignalChange(time: 30, value: '0'),
      ]);
    });

    test(
      'a load in flight when the file closes fails instead of landing',
      () async {
        final p = WellenProvider();
        await p.openFile(_fstFixture);
        final load = expectLater(
          p.loadSignal(_ref(p, 'clk')),
          throwsA(isA<SignalLoadCancelledException>()),
        );
        await p.closeAndRelease();
        await load;
      },
    );
  });

  test('values of differing width keep offsets, and an x in a bus is '
      'indexed', () async {
    final dir = Directory.systemTemp.createTempSync('wavecrux_width_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final vcd = File('${dir.path}/width.vcd')
      ..writeAsStringSync(
        [
          r'$timescale 1 ns $end',
          r'$scope module top $end',
          r'$var real 64 ! r $end',
          r'$var wire 4 " bus $end',
          r'$upscope $end',
          r'$enddefinitions $end',
          '#0',
          'r1.5 !',
          'b0000 "',
          '#10',
          'r10.25 !',
          'b1x00 "',
          '#20',
          'b1111 "',
          '',
        ].join('\n'),
      );
    final p = WellenProvider();
    addTearDown(p.closeAndRelease);
    await p.openFile(vcd.path);
    final r = _ref(p, 'r');
    final bus = _ref(p, 'bus');
    await p.loadSignals([r, bus]);

    expect(_all(p, r), const [
      SignalChange(time: 0, value: '1.5'),
      SignalChange(time: 10, value: '10.25'),
    ]);
    expect(p.compactChangesFor(r)!.valueOffsets, [0, 3, 8]);
    expect(_all(p, bus), const [
      SignalChange(time: 0, value: '0000'),
      SignalChange(time: 10, value: '1x00'),
      SignalChange(time: 20, value: '1111'),
    ]);
    final held = p.compactChangesFor(bus)!;
    expect(held.valueOffsets, isNull);
    expect(held.xChangeIndex, [1]);
  });

  group('loadSignals on a source without batching', () {
    test('loads one at a time, skips loaded refs, and keeps going past a '
        'failure', () async {
      final source = _SequentialSource(loaded: {'a'}, failing: {'b'});
      await expectLater(
        source.loadSignals(['a', 'b', 'c']),
        throwsA(isA<StateError>()),
      );
      expect(source.calls, ['b', 'c']);
      expect(source.isSignalLoaded('c'), isTrue);
    });
  });
}

class _SequentialSource implements WaveformDataSource {
  _SequentialSource({required Set<String> loaded, required this.failing})
    : _loaded = {...loaded};

  final Set<String> _loaded;
  final Set<String> failing;
  final calls = <String>[];
  var _inFlight = 0;

  @override
  bool isSignalLoaded(String signalRef) => _loaded.contains(signalRef);

  @override
  Future<void> loadSignal(String signalRef) async {
    calls.add(signalRef);
    expect(_inFlight, 0, reason: 'one load at a time');
    _inFlight++;
    await Future<void>.delayed(Duration.zero);
    _inFlight--;
    if (failing.contains(signalRef)) throw StateError('no $signalRef');
    _loaded.add(signalRef);
  }

  // Nothing else is reached by loadSignals.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
