// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's row commands: `wavecrux.moveItems`, `wavecrux.renameItem` and
// `wavecrux.setItemHeight`, driven over a socket against the app's own
// providers. Each changes the signal list as its own drag, name and lane
// resize do; a decoder row (named by `instance`) is refused, since the
// signal list has no such action for one.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../../helpers/product_telemetry_config.dart';
import '../../helpers/wcp_test_app.dart';

class _MockSource extends Mock implements WaveformDataSource {}

class _FakeSourceNotifier extends WaveformSourceNotifier {
  _FakeSourceNotifier(this._source);
  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

Variable _v(String name) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.unknown,
  signalRef: name.toUpperCase(),
  scopePath: 'top',
  bitWidth: 1,
);

void main() {
  late ProviderContainer container;
  late TabContainerManager tcm;
  late WcpTestClient ws;

  final vars = [_v('a'), _v('b'), _v('c'), _v('d')];

  setUp(() async {
    final source = _MockSource();
    when(() => source.findVariables(const SignalFilter())).thenReturn(vars);
    when(() => source.rootScopes).thenReturn([
      Scope(
        name: 'top',
        type: ScopeType.module,
        path: 'top',
        variables: vars,
      ),
    ]);
    when(() => source.startTime).thenReturn(0);
    when(() => source.isSignalLoaded(any())).thenReturn(true);
    when(source.close).thenReturn(null);

    tcm = TabContainerManager(
      extraTabOverrides: [
        waveformSourceProvider.overrideWith(() => _FakeSourceNotifier(source)),
      ],
    );
    container = ProviderContainer(
      overrides: [
        productTelemetryConfig,
        tabContainerManagerProvider.overrideWithValue(tcm),
      ],
    );
    tcm.init(container);
    await container.read(remoteControlProvider.notifier).startServer(0);
    ws = await WcpTestClient.connect(
      container.read(remoteControlProvider).port,
    );
  });

  tearDown(() async {
    await container.read(remoteControlProvider.notifier).stopServer();
    tcm.dispose();
    container.dispose();
  });

  ProviderContainer tab() =>
      tcm.containerFor(container.read(activeTabIdProvider));

  List<SignalEntry> entries() => tab().read(signalGroupsProvider).entries;

  /// The names of the top-level rows: a signal row's path, a group's name.
  List<String?> names() => [
    for (final e in entries()) e.signalPath ?? e.groupName,
  ];

  /// Adds top.a to top.d and returns their item ids in that order.
  Future<List<int>> addFour() async {
    final added = await ws.ok('add_items', {
      'items': ['top.a', 'top.b', 'top.c', 'top.d'],
    });
    return [for (final id in added['ids'] as List) id as int];
  }

  group('wavecrux.moveItems', () {
    test('moves rows to an index among the rows left, together and in the '
        'order given', () async {
      final ids = await addFour();
      final reply = await ws.ok('wavecrux.moveItems', {
        'ids': [ids[3], ids[0]],
        'index': 1,
      });
      // b and c are left; d then a go in after b.
      expect(names(), ['top.b', 'top.d', 'top.a', 'top.c']);
      expect(reply['ids'], [ids[1], ids[3], ids[0], ids[2]]);
    });

    test('0 is the top and the count of the rows left is the bottom', () async {
      final ids = await addFour();
      await ws.ok('wavecrux.moveItems', {
        'ids': [ids[2]],
        'index': 0,
      });
      expect(names(), ['top.c', 'top.a', 'top.b', 'top.d']);
      await ws.ok('wavecrux.moveItems', {
        'ids': [ids[2]],
        'index': 3,
      });
      expect(names(), ['top.a', 'top.b', 'top.d', 'top.c']);
    });

    test('a group header counts as a row, as in the signal list', () async {
      final ids = await addFour();
      tab().read(signalGroupsProvider.notifier).addGroup('bus');
      await ws.ok('wavecrux.moveItems', {
        'ids': [ids[0]],
        'index': 4,
      });
      expect(names(), ['top.b', 'top.c', 'top.d', 'bus', 'top.a']);
    });

    test('an index past the bottom is a bad argument, and nothing '
        'moves', () async {
      final ids = await addFour();
      for (final index in [4, -1]) {
        final reply = await ws.legacy('wavecrux.moveItems', {
          'ids': [ids[0]],
          'index': index,
        });
        expect(reply['type'], 'error', reason: '$index');
        expect(reply['code'], 3, reason: '$index');
        expect(reply['message'], contains('from 0 to 3'));
      }
      expect(names(), ['top.a', 'top.b', 'top.c', 'top.d']);
    });

    test('an unknown id is not found (6), and nothing moves', () async {
      final ids = await addFour();
      final reply = await ws.legacy('wavecrux.moveItems', {
        'ids': [ids[1], 999],
        'index': 0,
      });
      expect(reply['code'], 6);
      expect(names(), ['top.a', 'top.b', 'top.c', 'top.d']);
    });

    test('bad ids, a repeated id, a marker or a decoder row is a bad '
        'argument (3)', () async {
      final ids = await addFour();
      final marker = await ws.ok('add_markers', {
        'markers': [
          {'time': 5},
        ],
      });
      final markerId = (marker['ids'] as List).single as int;
      for (final data in <Map<String, dynamic>>[
        {'ids': <int>[], 'index': 0},
        {'ids': 'x', 'index': 0},
        {
          'ids': [ids[0], ids[0]],
          'index': 0,
        },
        {
          'ids': [ids[0]],
          'index': '1',
        },
        {
          'ids': [markerId],
          'index': 0,
        },
        {
          'instances': ['decoder_0'],
          'index': 0,
        },
      ]) {
        final reply = await ws.legacy('wavecrux.moveItems', data);
        expect(reply['type'], 'error', reason: '$data');
        expect(reply['code'], 3, reason: '$data');
      }
      expect(names(), ['top.a', 'top.b', 'top.c', 'top.d']);
    });

    test('a row inside a group is not moved: the signal list moves top-level '
        'rows only', () async {
      final ids = await addFour();
      tab().read(signalGroupsProvider.notifier)
        ..addGroup('bus')
        ..moveSignalIntoGroup(0, 4);
      final reply = await ws.legacy('wavecrux.moveItems', {
        'ids': [ids[0]],
        'index': 0,
      });
      expect(reply['code'], 3);
      expect(reply['message'], contains('inside a group'));
      expect(names(), ['top.b', 'top.c', 'top.d', 'bus']);
    });
  });

  group('wavecrux.renameItem', () {
    test("names a row, and null gives it back its signal's name", () async {
      final ids = await addFour();
      final reply = await ws.ok('wavecrux.renameItem', {
        'id': ids[1],
        'name': '  clock enable ',
      });
      expect(reply['name'], 'clock enable');
      expect(entries()[1].displayName, 'clock enable');
      // Only that row.
      expect(entries()[0].displayName, 'a');

      final reset = await ws.ok('wavecrux.renameItem', {
        'id': ids[1],
        'name': null,
      });
      expect(reset['name'], 'b');
      expect(entries()[1].displayName, 'b');
    });

    test('in the id dialect too, and a row inside a group', () async {
      final ids = await addFour();
      tab().read(signalGroupsProvider.notifier)
        ..addGroup('bus')
        ..moveSignalIntoGroup(2, 4);
      final reply = await ws.legacy('wavecrux.renameItem', {
        'id': ids[2],
        'name': 'C',
      });
      expect(reply['type'], 'response');
      final group = entries().singleWhere(
        (e) => e.kind == SignalEntryKind.group,
      );
      expect(group.children.single.displayName, 'C');
    });

    test('a blank or missing name, or both id and instance, is a bad '
        'argument (3)', () async {
      final ids = await addFour();
      for (final data in <Map<String, dynamic>>[
        {'id': ids[0], 'name': '   '},
        {'id': ids[0], 'name': 3},
        {'id': ids[0]},
        {'id': ids[0], 'instance': 'decoder_0', 'name': 'x'},
        {'name': 'x'},
      ]) {
        final reply = await ws.legacy('wavecrux.renameItem', data);
        expect(reply['code'], 3, reason: '$data');
      }
      expect(entries()[0].displayName, 'a');
    });

    test('an unknown id is not found (6)', () async {
      await addFour();
      final reply = await ws.legacy('wavecrux.renameItem', {
        'id': 999,
        'name': 'x',
      });
      expect(reply['code'], 6);
    });

    test('a decoder row is refused (3); an unknown one is not found '
        '(6)', () async {
      final id = tab()
          .read(activeDecodersProvider.notifier)
          .addDecoder('uart', const DecoderConfig(signalBindings: {'tx': 'A'}));
      final refused = await ws.legacy('wavecrux.renameItem', {
        'instance': id,
        'name': 'x',
      });
      expect(refused['code'], 3);
      expect(refused['message'], contains('decoder row'));
      final unknown = await ws.legacy('wavecrux.renameItem', {
        'instance': 'decoder_99',
        'name': 'x',
      });
      expect(unknown['code'], 6);
    });
  });

  group('wavecrux.setItemHeight', () {
    test("sets a row's lane height, in the spec envelope too", () async {
      final ids = await addFour();
      final reply = await ws.ok('wavecrux.setItemHeight', {
        'id': ids[3],
        'height': 64,
      });
      expect(reply['height'], 64.0);
      expect(entries()[3].laneHeight, 64.0);
      expect(entries()[0].laneHeight, 30.0);
    });

    test('takes both ends of the range', () async {
      final ids = await addFour();
      await ws.ok('wavecrux.setItemHeight', {
        'id': ids[0],
        'height': kMinLaneHeight,
      });
      expect(entries()[0].laneHeight, kMinLaneHeight);
      await ws.ok('wavecrux.setItemHeight', {
        'id': ids[0],
        'height': kMaxLaneHeight,
      });
      expect(entries()[0].laneHeight, kMaxLaneHeight);
    });

    test('a height outside the range is a bad argument, never clamped '
        'silently', () async {
      final ids = await addFour();
      for (final height in <Object?>[15.9, 200.5, -1, '40', null]) {
        final reply = await ws.legacy('wavecrux.setItemHeight', {
          'id': ids[0],
          'height': height,
        });
        expect(reply['code'], 3, reason: '$height');
        expect(reply['message'], contains('from 16 to 200'));
      }
      expect(entries()[0].laneHeight, 30.0);
    });

    test('an unknown id is not found (6); a decoder row is refused '
        '(3)', () async {
      await addFour();
      final unknown = await ws.legacy('wavecrux.setItemHeight', {
        'id': 999,
        'height': 40,
      });
      expect(unknown['code'], 6);
      final id = tab()
          .read(activeDecodersProvider.notifier)
          .addDecoder('uart', const DecoderConfig(signalBindings: {'tx': 'A'}));
      final refused = await ws.legacy('wavecrux.setItemHeight', {
        'instance': id,
        'height': 40,
      });
      expect(refused['code'], 3);
    });
  });
}
