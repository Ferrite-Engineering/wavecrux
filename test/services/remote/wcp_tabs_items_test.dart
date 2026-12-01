// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP over the workspace's tabs, on real files: `wavecrux.getState` lists
// the tabs with the id `wavecrux.setActiveTab` takes; a viewport command
// sent straight after activating a tab that is still opening its file waits
// for it instead of answering "No waveform file loaded"; and item ids stay
// true to the rows when a session is opened over another whose rows carry
// the same saved ids (before, `get_item_info` answered with the first
// session's names).

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crux_workspace/crux_workspace.dart' show TabId;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';

import '../../helpers/wcp_test_app.dart';
import '../../helpers/wellen_ffi_library_gate.dart';

/// A two-signal VCD under scope [scope], each signal toggling once.
String _vcd(String scope, String first, String second) =>
    '''
\$timescale 1ns \$end
\$scope module $scope \$end
\$var wire 1 ! $first \$end
\$var wire 1 " $second \$end
\$upscope \$end
\$enddefinitions \$end
\$dumpvars
0!
0"
\$end
#1000
1!
#2000
1"
#10000
0!
''';

/// A hand-written session on [waveform] showing [rows], each `(id, path)`,
/// in that order. The ids are the rows' saved entry ids.
String _session(String waveform, List<(String, String)> rows) => jsonEncode({
  'sourceFilePath': waveform,
  'signals': [
    for (final (id, path) in rows)
      {
        'kind': 'signal',
        'id': id,
        'ref': '',
        'path': path,
        'name': path.split('.').last,
        'format': 'hexadecimal',
        'height': 30.0,
      },
  ],
  'cursor': {'primary': null, 'secondary': null},
  'markers': <String, Object?>{},
  'view': {'ticksPerPixel': 1.0, 'panOffsetTicks': 0.0, 'scrollOffset': 0.0},
  'panels': {
    'signalTree': true,
    'valueColumn': true,
    'transactionView': false,
    'stageView': false,
    'statisticsStrip': false,
  },
  'translateFilters': <String, Object?>{},
  'stage': {'panels': <Object?>[]},
  'activeTheme': 'wavecrux-dark',
});

void main() {
  if (!requireWellenFfiLibrary('WCP tabs and item ids')) return;

  TestWidgetsFlutterBinding.ensureInitialized();

  late WcpTestApp app;
  late WcpTestClient ws;
  late String vcdA;
  late String vcdB;

  setUp(() async {
    app = await WcpTestApp.start();
    ws = await app.connect();
    vcdA = p.join(app.dir.path, 'bench_a.vcd');
    vcdB = p.join(app.dir.path, 'bench_b.vcd');
    File(vcdA).writeAsStringSync(_vcd('tb_a', 'nreset', 'gen2'));
    File(vcdB).writeAsStringSync(_vcd('tb_b', 'clk_ref', 'arst_n'));
  });

  TabId activeId() => app.container.read(activeTabIdProvider);

  /// [vcdA] in a tab opened over WCP, then [vcdB] in a second tab that has
  /// not opened its file yet, as a tab restored with the workspace is until
  /// it is first activated; the first tab is the active one again. Returns
  /// both tab ids.
  Future<(TabId, TabId)> twoTabs() async {
    await ws.ok('load', {'source': vcdA});
    final first = activeId();
    final second = await app.container.wavecruxWorkspace.openFile(vcdB);
    await ws.ok('wavecrux.setActiveTab', {'tab_id': first.value});
    expect(activeId(), first);
    return (first, second);
  }

  group('wavecrux.getState', () {
    test('lists every tab with its id, pane and file, the active one '
        'flagged', () async {
      final (first, second) = await twoTabs();
      final panes = {
        for (final t in app.container.read(workspaceProvider).value!.tabs)
          t.id: t.paneId.value,
      };

      List<Map<String, dynamic>> tabs(Map<String, dynamic> state) =>
          (state['tabs'] as List).cast<Map<String, dynamic>>();

      final before = tabs(await ws.ok('wavecrux.getState'));
      expect(before, [
        {
          'tab_id': first.value,
          'pane_id': panes[first],
          'file': vcdA,
          'active': true,
        },
        {
          'tab_id': second.value,
          'pane_id': panes[second],
          'file': vcdB,
          'active': false,
        },
      ]);

      // The id listed is the one setActiveTab takes.
      await ws.ok('wavecrux.setActiveTab', {'tab_id': before[1]['tab_id']});
      final after = tabs(await ws.ok('wavecrux.getState'));
      expect([for (final t in after) t['active']], [false, true]);
    });

    test('lists no tabs in an empty workspace', () async {
      final state = await ws.ok('wavecrux.getState');
      expect(state['tabs'], isEmpty);
    });
  });

  group('a viewport command after setActiveTab', () {
    test('waits for the tab to open its file, then acts, without a '
        'retry', () async {
      final (_, second) = await twoTabs();
      final tab = app.tcm.containerFor(second);
      // Stand in for the app: a tab opens its file a moment after it is
      // first activated, and its canvas then lays the trace out.
      final mapperSub = tab.listen(timeMapperProvider, (_, _) {});
      addTearDown(mapperSub.close);
      final loaded = Completer<void>();
      final activeSub = app.container.listen(activeTabIdProvider, (_, next) {
        if (next != second || loaded.isCompleted) return;
        unawaited(() async {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          await tab.read(waveformSourceProvider.notifier).openFile(vcdB);
          tab
              .read(timeMapperProvider.notifier)
              .initialize(startTime: 0, endTime: 10000, viewportWidth: 1000);
          loaded.complete();
        }());
      });
      addTearDown(activeSub.close);

      await ws.ok('wavecrux.setActiveTab', {'tab_id': second.value});
      expect(tab.read(waveformSourceProvider).value, isNull);
      await ws.ok('set_viewport_range', {'start': 2000, 'end': 4000});

      expect(loaded.isCompleted, isTrue);
      final mapper = tab.read(timeMapperProvider);
      expect(mapper.panOffsetTicks, closeTo(2000, 1));
      expect(mapper.ticksPerPixel, closeTo(2, 0.01));
    });

    test('answers "No waveform file loaded" when the file never opens in '
        'time', () async {
      final (_, second) = await twoTabs();
      await ws.ok('wavecrux.setActiveTab', {'tab_id': second.value});
      final started = DateTime.now();
      final reply = await ws.legacy('set_viewport_range', {
        'start': 0,
        'end': 1000,
      });
      expect(reply['type'], 'error');
      expect(reply['code'], 5);
      expect(reply['message'], 'No waveform file loaded');
      // It waited for the file rather than answering at once.
      expect(
        DateTime.now().difference(started),
        greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
      );
    });

    test('answers at once for a tab without a file', () async {
      await app.container.wavecruxWorkspace.newTab(displayName: 'New tab');
      final started = DateTime.now();
      final reply = await ws.legacy('zoom_to_fit');
      expect(reply['type'], 'error');
      expect(reply['message'], 'No waveform file loaded');
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(milliseconds: 500)),
      );
    });
  });

  group('item ids across sessions with the same saved row ids', () {
    late String sessionA;
    late String sessionB;

    setUp(() {
      // Both sessions save their rows under the ids row-1 and row-2, as two
      // sessions saved from one workspace do.
      sessionA = p.join(app.dir.path, 'a.wavecrux');
      sessionB = p.join(app.dir.path, 'b.wavecrux');
      File(sessionA).writeAsStringSync(
        _session(vcdA, [('row-1', 'tb_a.nreset'), ('row-2', 'tb_a.gen2')]),
      );
      File(sessionB).writeAsStringSync(
        _session(vcdB, [('row-1', 'tb_b.clk_ref'), ('row-2', 'tb_b.arst_n')]),
      );
    });

    /// `get_item_info` for [ids] in the id dialect, which carries paths.
    Future<Map<String, dynamic>> info(List<Object?> ids) =>
        ws.legacy('get_item_info', {'ids': ids});

    List<(String, String)> namesAndPaths(Map<String, dynamic> reply) => [
      for (final item
          in ((reply['data'] as Map<String, dynamic>)['items'] as List)
              .cast<Map<String, dynamic>>())
        (item['name'] as String, item['path'] as String),
    ];

    Future<List<Object?>> listIds() async =>
        (await ws.ok('get_item_list'))['ids'] as List<Object?>;

    test("get_item_info answers with the second session's rows when it is "
        'opened in the same tab', () async {
      await ws.ok('load', {'source': sessionA});
      final idsA = await listIds();
      expect(namesAndPaths(await info(idsA)), [
        ('nreset', 'tb_a.nreset'),
        ('gen2', 'tb_a.gen2'),
      ]);

      // The second session over the first, in the same tab.
      await app.activeTab.read(sessionProvider.notifier).loadFromPath(sessionB);

      // The first session's ids no longer denote anything displayed.
      final stale = await info(idsA);
      expect(stale['type'], 'error');
      expect(stale['code'], 6);

      final idsB = await listIds();
      expect(idsB, hasLength(2));
      for (final id in idsB) {
        expect(idsA, isNot(contains(id)), reason: 'ids are never reused');
      }
      expect(namesAndPaths(await info(idsB)), [
        ('clk_ref', 'tb_b.clk_ref'),
        ('arst_n', 'tb_b.arst_n'),
      ]);
    });

    test("get_item_list answers with the second session's rows when it is "
        'loaded over WCP', () async {
      await ws.ok('load', {'source': sessionA});
      final idsA = await listIds();
      await ws.ok('load', {'source': sessionB});
      final idsB = await listIds();
      expect(idsB.toSet().intersection(idsA.toSet()), isEmpty);
      expect(namesAndPaths(await info(idsB)), [
        ('clk_ref', 'tb_b.clk_ref'),
        ('arst_n', 'tb_b.arst_n'),
      ]);
    });

    test('the same session opened again keeps its ids', () async {
      await ws.ok('load', {'source': sessionA});
      final ids = await listIds();
      await app.activeTab.read(sessionProvider.notifier).loadFromPath(sessionA);
      expect(await listIds(), ids);
    });
  });
}
