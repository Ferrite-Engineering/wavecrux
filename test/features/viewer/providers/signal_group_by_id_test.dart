// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The signal list's row edits by row id, which WCP's row commands call:
// moving top-level signal rows as a block, and a row's name and lane height
// at any depth. Expected orders are worked by hand from reorderSignal's
// post-removal convention.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';

SignalEntry _row(String name) => SignalEntry.signal(
  id: name,
  signalRef: 'ref_$name',
  signalPath: 'top.$name',
  displayName: name,
);

ProviderContainer _container(List<SignalEntry> entries) {
  final c = ProviderContainer();
  addTearDown(c.dispose);
  c
      .read(signalGroupsProvider.notifier)
      .restoreFromSession(
        SignalGroup(entries: entries),
      );
  return c;
}

List<String?> _names(ProviderContainer c) => [
  for (final e in c.read(signalGroupsProvider).entries)
    if (e.kind == SignalEntryKind.signal) e.id else e.groupName,
];

void main() {
  group('moveSignalsById', () {
    test('moves a block to an index among the rows left, in the order '
        'given', () {
      final c = _container([_row('a'), _row('b'), _row('c'), _row('d')]);
      final notifier = c.read(signalGroupsProvider.notifier);
      // Left: b, c. Index 1 is after b.
      expect(notifier.moveSignalsById(['d', 'a'], 1), isTrue);
      expect(_names(c), ['b', 'd', 'a', 'c']);
    });

    test('0 is the top and the count of the rows left is the bottom', () {
      final c = _container([_row('a'), _row('b'), _row('c')]);
      final notifier = c.read(signalGroupsProvider.notifier);
      expect(notifier.moveSignalsById(['c'], 0), isTrue);
      expect(_names(c), ['c', 'a', 'b']);
      expect(notifier.moveSignalsById(['c'], 2), isTrue);
      expect(_names(c), ['a', 'b', 'c']);
    });

    test('a group header is a row it moves past', () {
      final c = _container([
        _row('a'),
        const SignalEntry.group(groupName: 'bus'),
        _row('b'),
      ]);
      expect(
        c.read(signalGroupsProvider.notifier).moveSignalsById(['a'], 1),
        isTrue,
      );
      expect(_names(c), ['bus', 'a', 'b']);
    });

    test('changes nothing for an index outside the rows left, a repeated id, '
        'a missing id or a row inside a group', () {
      final c = _container([
        _row('a'),
        _row('b'),
        SignalEntry.group(groupName: 'bus', children: [_row('c')]),
      ]);
      final notifier = c.read(signalGroupsProvider.notifier);
      final before = c.read(signalGroupsProvider);
      expect(notifier.moveSignalsById(['a'], 3), isFalse);
      expect(notifier.moveSignalsById(['a'], -1), isFalse);
      expect(notifier.moveSignalsById(['a', 'a'], 0), isFalse);
      expect(notifier.moveSignalsById(['x'], 0), isFalse);
      expect(notifier.moveSignalsById(['c'], 0), isFalse);
      expect(notifier.moveSignalsById([], 0), isFalse);
      expect(c.read(signalGroupsProvider), same(before));
    });
  });

  group('by id at any depth', () {
    List<SignalEntry> tree() => [
      _row('a'),
      SignalEntry.group(groupName: 'bus', children: [_row('b')]),
    ];

    test('setSignalAliasById names a row inside a group', () {
      final c = _container(tree());
      expect(
        c.read(signalGroupsProvider.notifier).setSignalAliasById('b', 'B'),
        isTrue,
      );
      final entries = c.read(signalGroupsProvider).entries;
      expect(entries[1].children.single.displayName, 'B');
      expect(entries[0].displayName, 'a');
      expect(
        c.read(signalGroupsProvider.notifier).setSignalAliasById('x', 'X'),
        isFalse,
      );
    });

    test('setLaneHeightById sets a row inside a group, clamped to the '
        'range', () {
      final c = _container(tree());
      final notifier = c.read(signalGroupsProvider.notifier);
      expect(notifier.setLaneHeightById('b', 64), isTrue);
      expect(
        c.read(signalGroupsProvider).entries[1].children.single.laneHeight,
        64,
      );
      notifier.setLaneHeightById('a', 1000);
      expect(
        c.read(signalGroupsProvider).entries[0].laneHeight,
        kMaxLaneHeight,
      );
      notifier.setLaneHeightById('a', 1);
      expect(
        c.read(signalGroupsProvider).entries[0].laneHeight,
        kMinLaneHeight,
      );
      expect(notifier.setLaneHeightById('x', 40), isFalse);
    });
  });
}
