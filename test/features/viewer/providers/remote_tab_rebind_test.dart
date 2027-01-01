// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Binding a remote tab's waveform again keeps what the user was looking at:
// the live view when the tab still holds a source (a dropped link), else the
// sidecar the workspace saved for it (a placeholder restored at launch), else
// a new view. Each case builds the view the user had by hand in the tab's
// own container, binds a second source (the reconnect) and compares the
// signals, cursor and decoder afterwards with the ones put there before.
//
// The oracles are functions of the rebind under test, so a mutant that
// always takes the fresh branch runs through the same checks and must fail
// them.

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/protocol_decoder.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/remote_tab_rebind.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/session/session_service.dart';

import '../../../helpers/fake_waveform_data_source.dart';
import '../../../helpers/product_telemetry_config.dart';

const _edgeDefinition = DecoderDefinition(
  id: 'rebind_edges',
  displayName: 'Edges',
  description: 'One transaction per rising edge of clk',
  requiredSignals: [],
);

/// One transaction per rising edge of `clk`.
class _Edges implements ProtocolDecoder {
  const _Edges();

  @override
  DecoderDefinition get definition => _edgeDefinition;

  @override
  List<DecodedTransaction> decode(
    int startTime,
    int endTime,
    SignalValueQuery query,
    SignalChangesQuery changesQuery, {
    Timescale? timescale,
  }) => [
    for (final (t, v) in changesQuery('clk', startTime, endTime + 1))
      if (v == '1') DecodedTransaction(startTime: t, endTime: t, label: 'e'),
  ];
}

const _clk = Variable(
  name: 'clk',
  varType: VarType.wire,
  direction: VarDirection.implicit,
  signalRef: 'c',
  scopePath: 'top',
  bitWidth: 1,
);

const _data = Variable(
  name: 'data',
  varType: VarType.reg,
  direction: VarDirection.implicit,
  signalRef: 'd',
  scopePath: 'top',
  bitWidth: 8,
);

/// The file the host serves. Every call is a new source, as a new
/// connection to the same file is.
FakeWaveformDataSource _served() => FakeWaveformDataSource(
  endTime: 100,
  signals: {
    'c': [
      for (var t = 0; t <= 100; t += 10)
        SignalChange(time: t, value: (t ~/ 10).isEven ? '0' : '1'),
    ],
    'd': const [
      SignalChange(time: 0, value: '00000000'),
      SignalChange(time: 40, value: '00000101'),
    ],
  },
  scopes: const [
    Scope(
      name: 'top',
      type: ScopeType.module,
      path: 'top',
      variables: [_clk, _data],
    ),
  ],
);

class _SidecarWorkspaceService extends Fake implements WorkspaceService {
  _SidecarWorkspaceService(this.sidecar);

  final String? sidecar;

  @override
  Future<String?> sidecarPathFor(
    String tabId, {
    String extension = '.json',
  }) async => sidecar;
}

/// A tab's own container, as `TabContainerManager` makes one: its id, the
/// workspace service the sidecar comes from, and the real session service.
ProviderContainer _tab({String? sidecar}) {
  final c =
      ProviderContainer(
          overrides: <Override>[
            productTelemetryConfig,
            tabIdProvider.overrideWithValue(TabId.generate()),
            workspaceServiceProvider.overrideWithValue(
              _SidecarWorkspaceService(sidecar),
            ),
            sessionServiceProvider.overrideWithValue(const SessionService()),
          ],
        )
        ..listen(waveformSourceProvider, (_, _) {})
        ..listen(signalGroupsProvider, (_, _) {})
        ..listen(cursorStateProvider, (_, _) {})
        ..listen(markerStateProvider, (_, _) {})
        ..listen(activeDecodersProvider, (_, _) {})
        ..listen(panelLayoutProvider, (_, _) {})
        ..listen(timeMapperProvider, (_, _) {});
  addTearDown(c.dispose);
  return c;
}

/// Binds [source] into [tab] the way the remote backend does.
Future<void> Function() _bind(
  ProviderContainer tab,
  FakeWaveformDataSource source,
) => () async {
  final error = await tab
      .read(waveformSourceProvider.notifier)
      .openRemote(() async => source, 'top.fst');
  if (error != null) throw StateError('bind failed: $error');
};

/// The view the user built: two signals, the primary cursor at 30, and the
/// edge decoder bound to clk.
Future<void> _buildView(ProviderContainer tab) async {
  tab.read(signalGroupsProvider.notifier).addSignals(const [_clk, _data]);
  tab.read(cursorStateProvider.notifier).placePrimary(30);
  tab
      .read(activeDecodersProvider.notifier)
      .addDecoder(
        _edgeDefinition.id,
        const DecoderConfig(signalBindings: {'clk': 'c'}),
      );
  await tab.read(activeDecodersProvider.notifier).decodeAll();
}

/// What is wrong with [tab]'s view against the one [_buildView] made.
List<String> _viewProblems(ProviderContainer tab, {bool decoder = true}) {
  final problems = <String>[];
  final refs = [
    for (final e in tab.read(signalGroupsProvider).entries) e.signalRef,
  ];
  if (refs.length != 2 || refs[0] != 'c' || refs[1] != 'd') {
    problems.add('signals $refs, want [c, d]');
  }
  final cursor = tab.read(cursorStateProvider).primaryCursorTime;
  if (cursor != 30) problems.add('cursor $cursor, want 30');
  if (decoder) {
    final decoders = tab.read(activeDecodersProvider);
    if (decoders.length != 1 ||
        decoders.single.decoderId != _edgeDefinition.id ||
        decoders.single.config.signalBindings['clk'] != 'c') {
      problems.add(
        'decoders ${[for (final d in decoders) d.decoderId]}, want the edge '
        'decoder on c',
      );
    } else if (decoders.single.transactions.length != 5) {
      // Rising edges of clk at 10, 30, 50, 70 and 90 (the source's own
      // changes, counted by hand).
      problems.add(
        '${decoders.single.transactions.length} transactions, want 5',
      );
    }
  }
  return problems;
}

typedef _Rebind =
    Future<RemoteTabRebind> Function(
      ProviderContainer tab,
      Future<void> Function() bind,
    );

/// A tab still showing its view over a source whose link dropped; the
/// reconnect keeps that view. Returns what went wrong.
Future<List<String>> _liveViewOracle(_Rebind rebind) async {
  final tab = _tab();
  await _bind(tab, _served())();
  await _buildView(tab);
  expect(_viewProblems(tab), isEmpty, reason: 'the view before the drop');

  final second = _served();
  final how = await rebind(tab, _bind(tab, second));
  return [
    if (how != RemoteTabRebind.liveView) 'rebind said $how, want liveView',
    if (!identical(tab.read(waveformSourceProvider).value, second))
      'the new source is not bound',
    ..._viewProblems(tab),
  ];
}

/// A placeholder restored at launch (no source) whose workspace kept a
/// sidecar; the reconnect brings the saved view back. Returns what went
/// wrong.
Future<List<String>> _sidecarOracle(_Rebind rebind) async {
  final dir = Directory.systemTemp.createTempSync('wcx_rebind_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final sidecar = p.join(dir.path, 'tab.wavecrux');

  // The earlier launch: the view, saved through the session service.
  final earlier = _tab();
  await _bind(earlier, _served())();
  await _buildView(earlier);
  await earlier.read(sessionProvider.notifier).saveToPath(sidecar);

  final tab = _tab(sidecar: sidecar);
  final second = _served();
  final how = await rebind(tab, _bind(tab, second));
  return [
    if (how != RemoteTabRebind.sidecar) 'rebind said $how, want sidecar',
    if (!identical(tab.read(waveformSourceProvider).value, second))
      'the new source is not bound',
    ..._viewProblems(tab),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    DecoderRegistry.instance
      ..clear()
      ..register(_edgeDefinition, (_) => const _Edges());
  });
  tearDown(DecoderRegistry.instance.clear);

  test('a tab still holding a source keeps its signals, cursor and decoder '
      'across the rebind (liveView)', () async {
    expect(await _liveViewOracle(rebindRemoteTab), isEmpty);
  });

  test('a placeholder with a sidecar gets the saved signals and cursor back '
      '(sidecar)', () async {
    expect(await _sidecarOracle(rebindRemoteTab), isEmpty);
  });

  test('neither a source nor a sidecar: a new, empty view (fresh)', () async {
    final tab = _tab();
    final source = _served();
    final how = await rebindRemoteTab(tab, _bind(tab, source));
    expect(how, RemoteTabRebind.fresh);
    expect(identical(tab.read(waveformSourceProvider).value, source), isTrue);
    expect(tab.read(signalGroupsProvider).entries, isEmpty);
    expect(tab.read(activeDecodersProvider), isEmpty);
  });

  test('a sidecar that cannot be read falls through to a fresh bind', () async {
    final dir = Directory.systemTemp.createTempSync('wcx_rebind_bad_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sidecar = p.join(dir.path, 'tab.wavecrux');
    File(sidecar).writeAsStringSync('not a session');
    final tab = _tab(sidecar: sidecar);
    final source = _served();
    final how = await rebindRemoteTab(tab, _bind(tab, source));
    expect(how, RemoteTabRebind.fresh);
    expect(identical(tab.read(waveformSourceProvider).value, source), isTrue);
    expect(tab.read(signalGroupsProvider).entries, isEmpty);
  });

  test('mutant: a rebind that always binds fresh fails both oracles', () async {
    Future<RemoteTabRebind> alwaysFresh(
      ProviderContainer tab,
      Future<void> Function() bind,
    ) async {
      await bind();
      return RemoteTabRebind.fresh;
    }

    final live = await _liveViewOracle(alwaysFresh);
    expect(live, contains(startsWith('signals')));
    expect(live, contains(startsWith('cursor')));
    expect(live, contains(startsWith('decoders')));
    final saved = await _sidecarOracle(alwaysFresh);
    expect(saved, contains(startsWith('signals')));
    expect(saved, contains(startsWith('cursor')));
  });
}
