// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Next / previous transition navigation: a local or loaded signal answers at
// once; a remote lane drawn from tiles asks the source asynchronously, and
// an answer that arrives after the tab or its file changed is dropped.
//
// Expected values are the fixture's own change list.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_change.dart';

import '../../helpers/fake_waveform_data_source.dart';

const List<SignalChange> _changes = [
  SignalChange(time: 0, value: '0'),
  SignalChange(time: 100, value: '1'),
  SignalChange(time: 250, value: '0'),
];

/// A remote source holding nothing whole: its edges come only from
/// [transitionAsync], answered when the test completes [answer].
class _Remote extends FakeWaveformDataSource implements RemoteQuerySource {
  _Remote() : super(signals: const {'s': _changes}, endTime: 400);

  final List<(String, int, bool)> asked = [];
  Completer<SignalChange?> answer = Completer<SignalChange?>();
  bool loadedWhole = false;

  @override
  bool isSignalLoaded(String signalRef) => loadedWhole;

  @override
  Future<SignalChange?> transitionAsync(
    String signalRef,
    int time, {
    required bool next,
  }) {
    asked.add((signalRef, time, next));
    return answer.future;
  }

  @override
  Future<List<String?>> valuesAtAsync(List<String> signalRefs, int time) =>
      throw UnimplementedError();

  @override
  Future<WaveformDataSource> exactWindow(
    List<String> signalRefs,
    int start,
    int end,
  ) => throw UnimplementedError();
}

/// A plain (not a Future) change at [time].
Matcher _changeAt(int time) =>
    isA<SignalChange>().having((c) => c.time, 'time', time);

void main() {
  test('a local source answers at once, both ways', () {
    final local = FakeWaveformDataSource(
      signals: const {'s': _changes},
      endTime: 400,
    );
    final next = local.transitionForNavigation(
      's',
      120,
      forward: true,
      isStale: () => fail('a local answer is never stale-checked'),
    );
    final prev = local.transitionForNavigation(
      's',
      120,
      forward: false,
      isStale: () => fail('a local answer is never stale-checked'),
    );
    expect(next, _changeAt(250));
    expect(prev, _changeAt(100));
  });

  test('an unloaded remote lane asks the source, and its answer is '
      'used', () async {
    final remote = _Remote();
    final pending = remote.transitionForNavigation(
      's',
      120,
      forward: true,
      isStale: () => false,
    );
    expect(pending, isA<Future<SignalChange?>>());
    expect(remote.asked, [('s', 120, true)]);
    remote.answer.complete(_changes[2]);
    expect((await pending)?.time, 250);
  });

  test(
    'previous on an unloaded remote lane asks for the edge before',
    () async {
      final remote = _Remote();
      final pending = remote.transitionForNavigation(
        's',
        120,
        forward: false,
        isStale: () => false,
      );
      expect(remote.asked, [('s', 120, false)]);
      remote.answer.complete(_changes[1]);
      expect((await pending)?.time, 100);
    },
  );

  test('an answer that arrives after the tab changed is dropped', () async {
    final remote = _Remote();
    var stale = false;
    final pending = remote.transitionForNavigation(
      's',
      120,
      forward: true,
      isStale: () => stale,
    );
    stale = true;
    remote.answer.complete(_changes[2]);
    expect(await pending, isNull);
  });

  test('a remote signal loaded whole answers at once from memory', () {
    final remote = _Remote()..loadedWhole = true;
    final next = remote.transitionForNavigation(
      's',
      120,
      forward: true,
      isStale: () => true,
    );
    expect(next, _changeAt(250));
    expect(remote.asked, isEmpty);
  });
}
