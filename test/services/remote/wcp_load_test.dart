// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's `load` of a `.wavecrux` session, and of a file it refuses, on real
// files. A session opens in a new tab with its signals, colours and decoders,
// as File > Open does. A refused file (not a session, not a waveform, not
// there, or a session whose waveform is gone) is an error reply, and the tab
// the command acted on keeps its file, signals, cursor and decoders: before
// this, a session sent to `load` was fed to the waveform reader, refused as
// "unknown file format", and left the tab with nothing loaded.

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/domain/models/stage_panel_config.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/stage_workspace_state.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/stage/providers/stage_workspace_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/unresolved_bindings_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/uart_decoder.dart';

import '../../helpers/wcp_test_app.dart';
import '../../helpers/wellen_ffi_library_gate.dart';

final String _uartBasic = p.absolute(
  'test',
  'fixtures',
  'protocol',
  'uart',
  'generated',
  'uart_basic.vcd',
);

/// A VCD whose `top` scope declares [names] in order, each 1 bit wide.
String _vcd(List<String> names) {
  const codes = r'!"#$%&';
  final decls = [
    for (var i = 0; i < names.length; i++)
      '\$var wire 1 ${codes[i]} ${names[i]} \$end',
  ].join('\n');
  final zeros = [for (var i = 0; i < names.length; i++) '0${codes[i]}'];
  return '''
\$timescale 1 ns \$end
\$scope module top \$end
$decls
\$upscope \$end
\$enddefinitions \$end
#0
${zeros.join('\n')}
#10
''';
}

/// Every signal row of [entries], groups flattened.
List<SignalEntry> _rows(List<SignalEntry> entries) => [
  for (final e in entries)
    if (e.kind == SignalEntryKind.signal)
      e
    else if (e.kind == SignalEntryKind.group)
      ..._rows(e.children),
];

void main() {
  if (!requireWellenFfiLibrary('WCP load of sessions and refused files')) {
    return;
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    DecoderRegistry.instance.register(
      UartDecoder.decoderDefinition,
      UartDecoder.new,
    );
  });
  tearDown(DecoderRegistry.instance.clear);

  late WcpTestApp app;
  late WcpTestClient ws;

  /// Loads [waveform] over WCP and builds a view on it: tb.tx and tb.rx
  /// displayed, tb.tx red, the cursor at 5000 and a UART decoder.
  Future<void> buildView(String waveform) async {
    await ws.ok('load', {'source': waveform});
    final added = await ws.ok('add_items', {
      'items': ['tb.tx', 'tb.rx'],
    });
    await ws.ok('set_item_color', {
      'id': (added['ids'] as List).first,
      'color': '#FF0000',
    });
    await ws.ok('set_cursor', {'timestamp': 5000});
    final decoder = await ws.ok('wavecrux.addDecoder', {
      'decoder': 'uart',
      'parameters': {'baud_rate': 1000000},
    });
    expect(decoder['transaction_count'], 3);
  }

  /// What a refused load must leave alone: the tab's file, its rows, its
  /// cursor and its decoder with its transactions.
  Future<void> expectViewKept(String waveform) async {
    final state = await ws.ok('wavecrux.getState');
    expect(state['file'], waveform);
    expect(state['is_loaded'], isTrue);
    expect(state['signals'], hasLength(2));
    expect(state['cursor'], 5000);
    final decoders = await ws.ok('wavecrux.listDecoders');
    final instance = (decoders['instances'] as List).single as Map;
    expect(instance['decoder'], 'uart');
    expect(instance['transaction_count'], 3);
    final rows = _rows(app.activeTab.read(signalGroupsProvider).entries);
    expect(rows.map((r) => r.signalPath), ['tb.tx', 'tb.rx']);
    expect(rows.first.argbColor, 0xFFFF0000);
  }

  int tabCount() => app.container.read(workspaceProvider).value!.tabs.length;

  setUp(() async {
    app = await WcpTestApp.start();
    ws = await app.connect();
  });

  group('a session', () {
    test('opens in a new tab with its signals, colours and decoders, as '
        'File > Open does', () async {
      await buildView(_uartBasic);
      final session = p.join(app.dir.path, 'view.wavecrux');
      await app.activeTab.read(sessionProvider.notifier).saveToPath(session);
      final first = app.container.read(activeTabIdProvider);

      await ws.ok('load', {'source': session});

      expect(tabCount(), 2);
      final active = app.container.read(activeTabIdProvider);
      expect(active, isNot(first));
      final tab = app.activeTab;
      expect(tab.read(sessionProvider), session);
      expect(
        tab.read(waveformSourceProvider.notifier).currentFilePath,
        _uartBasic,
      );
      expect(
        app.container
            .read(workspaceProvider)
            .value!
            .tabs
            .singleWhere((t) => t.id == active)
            .displayName,
        'uart_basic.vcd',
      );
      await expectViewKept(_uartBasic);

      // The decoder the session brought is one getTransactions can read.
      final instance =
          ((await ws.ok('wavecrux.listDecoders'))['instances'] as List).single
              as Map;
      final txs = await ws.ok('wavecrux.getTransactions', {
        'instance': instance['instance'],
        'start': 0,
        'end': 60000,
      });
      expect(
        [for (final t in txs['transactions'] as List) (t as Map)['label']],
        ['UART TX: Hi', 'UART TX: U', 'UART RX: OK'],
      );
    });

    test(
      'that is not a session is refused before any tab is touched',
      () async {
        await buildView(_uartBasic);
        final bad = File(p.join(app.dir.path, 'broken.wavecrux'))
          ..writeAsStringSync('this is not a session');
        final reply = await ws.legacy('load', {'source': bad.path});
        expect(reply['type'], 'error');
        expect(reply['code'], 4);
        expect(reply['message'], startsWith('Session load failed'));
        expect(tabCount(), 1);
        await expectViewKept(_uartBasic);
      },
    );

    test('whose waveform is gone is refused, its tab closed, and the tab '
        'that was active is active again', () async {
      final copy = p.join(app.dir.path, 'gone.vcd');
      File(_uartBasic).copySync(copy);
      await buildView(copy);
      final session = p.join(app.dir.path, 'gone.wavecrux');
      await app.activeTab.read(sessionProvider.notifier).saveToPath(session);
      // A second tab with the fixture, active when the session is sent.
      await ws.ok('load', {'source': session});
      expect(tabCount(), 2);
      final active = app.container.read(activeTabIdProvider);
      File(copy).deleteSync();

      final reply = await ws.legacy('load', {'source': session});
      expect(reply['type'], 'error');
      expect(reply['code'], 4);
      expect(tabCount(), 2);
      expect(app.container.read(activeTabIdProvider), active);
    });
  });

  group('a refused waveform file', () {
    test('that is not a waveform leaves the tab as it was', () async {
      await buildView(_uartBasic);
      final notes = File(p.join(app.dir.path, 'notes.txt'))
        ..writeAsStringSync('not a waveform\n');
      final reply = await ws.legacy('load', {'source': notes.path});
      expect(reply['type'], 'error');
      expect(reply['code'], 4);
      expect(tabCount(), 1);
      await expectViewKept(_uartBasic);
    });

    test('that is not there leaves the tab as it was', () async {
      await buildView(_uartBasic);
      final reply = await ws.legacy('load', {
        'source': p.join(app.dir.path, 'missing.vcd'),
      });
      expect(reply['type'], 'error');
      expect(tabCount(), 1);
      await expectViewKept(_uartBasic);
    });

    test('with no tab open leaves no tab behind', () async {
      expect(tabCount(), 0);
      final reply = await ws.legacy('load', {
        'source': p.join(app.dir.path, 'missing.vcd'),
      });
      expect(reply['type'], 'error');
      expect(tabCount(), 0);
    });

    test('mutation proof: the oracle fails a tab that kept the refused '
        "file's empty state", () async {
      // What `load` did before: the refused open leaves the tab cleared and
      // in error. The same checks then fail.
      await buildView(_uartBasic);
      await app.activeTab
          .read(waveformSourceProvider.notifier)
          .openFile(p.join(app.dir.path, 'missing.vcd'));
      expect(
        app.activeTab.read(waveformSourceProvider),
        isA<AsyncError<Object?>>(),
      );
      final state = await ws.ok('wavecrux.getState');
      expect(state['is_loaded'], isFalse);
      expect(app.activeTab.read(activeDecodersProvider), isEmpty);
      await expectLater(expectViewKept(_uartBasic), throwsA(anything));
    });
  });

  group('the Stage', () {
    late String firstPath;
    late String secondPath;

    setUp(() {
      firstPath = p.join(app.dir.path, 'first.vcd');
      secondPath = p.join(app.dir.path, 'second.vcd');
      // first: a, b. second: z, a. The old ref of top.a is the position z
      // takes in the second file.
      File(firstPath).writeAsStringSync(_vcd(['a', 'b']));
      File(secondPath).writeAsStringSync(_vcd(['z', 'a']));
    });

    String refOf(String name) => app.activeTab
        .read(waveformSourceProvider)
        .value!
        .findVariables(const SignalFilter())
        .singleWhere((v) => v.name == name)
        .signalRef;

    /// Loads the first file over WCP and binds a Stage widget's pins a and b
    /// to top.a and top.b. Returns the old ref of top.a.
    Future<String> loadAndBind() async {
      await ws.ok('load', {'source': firstPath});
      final a = refOf('a');
      app.activeTab
          .read(stageWorkspaceProvider.notifier)
          .restoreFromSession(
            StageWorkspaceState(
              activePanelId: 'p',
              panels: [
                StagePanelConfig(
                  id: 'p',
                  name: 'Bench',
                  instances: [
                    StageInstance(
                      id: 'i',
                      widgetId: 'led_strip',
                      signalBindings: {
                        'a': StageSignalBinding(signalRef: a),
                        'b': StageSignalBinding(signalRef: refOf('b')),
                      },
                    ),
                  ],
                ),
              ],
            ),
          );
      return a;
    }

    Map<String, StageSignalBinding> bindings() => app.activeTab
        .read(stageWorkspaceProvider)
        .panels
        .single
        .instances
        .single
        .signalBindings;

    test('survives a load, re-bound by path, and getState names the pin the '
        'new file lacks', () async {
      final oldA = await loadAndBind();

      final reply = await ws.ok('load', {'source': secondPath});
      // The standard reply gains no keys.
      expect(reply.keys.where((k) => k != 'id'), isEmpty);

      expect(refOf('z'), oldA);
      expect(bindings()['a']!.signalRef, refOf('a'));
      expect(bindings()['b']!.signalRef, '');
      expect(app.activeTab.read(unresolvedBindingsProvider), hasLength(1));

      final state = await ws.ok('wavecrux.getState');
      expect(state['unresolved_bindings'], [
        {'owner': 'led_strip', 'slot': 'b', 'path': 'top.b'},
      ]);

      // A session saved now keeps the panel (it was `"panels": []`).
      final session = p.join(app.dir.path, 'after.wavecrux');
      await app.activeTab.read(sessionProvider.notifier).saveToPath(session);
      expect(File(session).readAsStringSync(), contains('"Bench"'));
    });

    test(
      'getState reports no unresolved bindings when nothing is missing',
      () async {
        await loadAndBind();
        final state = await ws.ok('wavecrux.getState');
        expect(state['unresolved_bindings'], isEmpty);
      },
    );

    test(
      'a refused load restores the Stage with the rest of the tab',
      () async {
        final oldA = await loadAndBind();
        final reply = await ws.legacy('load', {
          'source': p.join(app.dir.path, 'missing.vcd'),
        });
        expect(reply['type'], 'error');

        expect(app.activeTab.read(stageWorkspaceProvider).panels, hasLength(1));
        expect(bindings()['a']!.signalRef, oldA);
        expect(bindings()['a']!.signalRef, refOf('a'));
        expect(bindings()['b']!.signalRef, refOf('b'));
        expect(app.activeTab.read(unresolvedBindingsProvider), isEmpty);
      },
    );
  });
}
