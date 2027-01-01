// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart' show CxpMessage;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/host_bridge/host_item_notice_emitter.dart';

import '../../helpers/cxp_test_overrides.dart';
import '../../helpers/product_telemetry_config.dart';

/// `crux.item_added` / `crux.item_removed`: every row that comes or goes is
/// reported once, by path, whoever moved it, and nothing else is.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Variable variable(String name) => Variable(
    name: name,
    varType: VarType.wire,
    direction: VarDirection.input,
    signalRef: 'ref_$name',
    scopePath: 'top',
    bitWidth: 1,
  );

  ({ProviderContainer container, List<HostBridgeItemNotice> posted}) start() {
    final container = ProviderContainer(
      overrides: <Override>[
        ...cxpTestOverrides,
        productTelemetryConfig,
        appSettingsProvider.overrideWith(_FakeAppSettings.new),
      ],
    );
    final posted = <HostBridgeItemNotice>[];
    final emitter = HostItemNoticeEmitter(
      ref: container.read(_refProvider),
      post: (message) => posted.add(message as HostBridgeItemNotice),
    )..start();
    addTearDown(() {
      emitter.dispose();
      container.dispose();
    });
    return (container: container, posted: posted);
  }

  test('an addition is reported with its paths and the displayed list', () {
    final (:container, :posted) = start();

    container.read(signalGroupsProvider.notifier).addSignals([
      variable('a'),
      variable('b'),
    ]);

    final notice = posted.single;
    expect(notice.kind, kHostBridgeItemAddedKind);
    expect(notice.paths, ['top.a', 'top.b']);
    expect(notice.count, 2);
    expect(notice.displayed, ['top.a', 'top.b']);
  });

  test('a removal is reported, and the displayed list follows it', () {
    final (:container, :posted) = start();
    final rows = container.read(signalGroupsProvider.notifier)
      ..addSignals([variable('a'), variable('b')]);
    posted.clear();

    rows.removeSignalsWhere((entry) => entry.signalPath == 'top.a');

    final notice = posted.single;
    expect(notice.kind, kHostBridgeItemRemovedKind);
    expect(notice.paths, ['top.a']);
    expect(notice.count, 1);
    expect(notice.displayed, ['top.b']);
  });

  test('a signal shown twice is two rows, each reported', () {
    final (:container, :posted) = start();
    container.read(signalGroupsProvider.notifier)
      ..addSignals([variable('a')])
      ..addSignals([variable('a')]);

    expect(posted.map((n) => n.paths), [
      ['top.a'],
      ['top.a'],
    ]);
    expect(posted.last.displayed, ['top.a', 'top.a']);
  });

  test('a change that moves no row in or out says nothing', () {
    final (:container, :posted) = start();
    final rows = container.read(signalGroupsProvider.notifier)
      ..addSignals([variable('a'), variable('b')]);
    posted.clear();

    rows
      ..reorderSignal(0, 2)
      ..setSignalAlias(0, 'renamed');

    expect(posted, isEmpty);
  });

  test('a row with no path is left out rather than named by its handle', () {
    final (:container, :posted) = start();
    container
        .read(signalGroupsProvider.notifier)
        .restoreFromSession(
          SignalGroup(
            entries: [
              SignalEntry.signal(signalRef: '17', displayName: 'legacy'),
              SignalEntry.signal(
                signalRef: 'ref_a',
                displayName: 'a',
                signalPath: 'top.a',
              ),
            ],
          ),
        );

    expect(posted.single.paths, ['top.a']);
    expect(posted.single.displayed, ['top.a']);
  });

  test('past the bound the paths are cut, the count is not, and the '
      'displayed list is left out', () {
    final (:container, :posted) = start();
    final many = [
      for (var i = 0; i <= kHostBridgeMaxItemNoticePaths; i++) variable('v$i'),
    ];

    container.read(signalGroupsProvider.notifier).addSignals(many);

    final notice = posted.single;
    expect(notice.count, kHostBridgeMaxItemNoticePaths + 1);
    expect(notice.paths, hasLength(kHostBridgeMaxItemNoticePaths));
    expect(notice.displayed, isNull);
    expect(notice.toJson().containsKey('displayed'), isFalse);
  });

  test('nothing is posted after dispose', () {
    final container = ProviderContainer(
      overrides: <Override>[
        ...cxpTestOverrides,
        productTelemetryConfig,
        appSettingsProvider.overrideWith(_FakeAppSettings.new),
      ],
    );
    addTearDown(container.dispose);
    final posted = <CxpMessage>[];
    HostItemNoticeEmitter(ref: container.read(_refProvider), post: posted.add)
      ..start()
      ..dispose();

    container.read(signalGroupsProvider.notifier).addSignals([variable('a')]);

    expect(posted, isEmpty);
  });
}

final _refProvider = Provider<Ref>((ref) => ref);

class _FakeAppSettings extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async => const AppSettings();
}
