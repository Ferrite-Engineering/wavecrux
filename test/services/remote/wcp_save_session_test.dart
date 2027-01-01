// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's `wavecrux.saveSession`, on real files. The file it writes is byte for
// byte the one File > Save Session As… writes for the same tab, and a session
// saved over WCP and opened again over WCP (`load`) brings back the rows, their
// order, names, heights and colours, the decoders and the Stage. Its audit
// line says WCP asked for it. Output paths follow the rules of every WCP
// command that writes a file.

@TestOn('vm')
library;

import 'dart:io';

import 'package:crux_audit/crux_audit.dart';
import 'package:crux_license/crux_license.dart' show cruxAuditSinkProvider;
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
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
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

/// Keeps every audit event the app records.
class _CapturingSink implements AuditSink {
  final List<AuditEvent> events = <AuditEvent>[];

  @override
  Future<void> record(AuditEvent event) async => events.add(event);

  @override
  Future<void> close() async {}

  @override
  AuditSinkHealth get health => AuditSinkHealth.healthy;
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
  if (!requireWellenFfiLibrary('WCP saveSession')) return;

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
  late _CapturingSink audit;

  setUp(() async {
    audit = _CapturingSink();
    app = await WcpTestApp.start(
      overrides: [cruxAuditSinkProvider.overrideWithValue(audit)],
    );
    ws = await app.connect();
  });

  String refOf(String path) => app.activeTab
      .read(waveformSourceProvider)
      .value!
      .findVariables(const SignalFilter())
      .singleWhere((v) => v.fullPath == path)
      .signalRef;

  /// Builds a view over WCP: tb.tx and tb.rx, reordered (rx first), tx
  /// renamed, rx resized and coloured, a UART decoder and a Stage panel.
  Future<void> buildView() async {
    await ws.ok('load', {'source': _uartBasic});
    final added = await ws.ok('add_items', {
      'items': ['tb.tx', 'tb.rx'],
    });
    final ids = [for (final id in added['ids'] as List) id as int];
    await ws.ok('wavecrux.moveItems', {
      'ids': [ids[1]],
      'index': 0,
    });
    await ws.ok('wavecrux.renameItem', {'id': ids[0], 'name': 'serial out'});
    await ws.ok('wavecrux.setItemHeight', {'id': ids[1], 'height': 48});
    await ws.ok('set_item_color', {'id': ids[1], 'color': '#00FF00'});
    final decoder = await ws.ok('wavecrux.addDecoder', {
      'decoder': 'uart',
      'parameters': {'baud_rate': 1000000},
    });
    expect(decoder['transaction_count'], 3);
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
                      'a': StageSignalBinding(
                        signalRef: refOf('tb.tx'),
                        signalPath: 'tb.tx',
                      ),
                    },
                  ),
                ],
              ),
            ],
          ),
        );
  }

  test('writes the bytes File > Save Session As… writes', () async {
    await buildView();
    final viaWcp = p.join(app.dir.path, 'wcp.wavecrux');
    final viaApp = p.join(app.dir.path, 'app.wavecrux');
    final reply = await ws.ok('wavecrux.saveSession', {'path': viaWcp});
    expect(reply['path'], viaWcp);
    await app.activeTab.read(sessionProvider.notifier).saveToPath(viaApp);
    expect(File(viaWcp).readAsBytesSync(), File(viaApp).readAsBytesSync());
    // And it is the tab's session file from then on, as after Save As.
    expect(app.activeTab.read(sessionProvider), viaApp);
  });

  test("the audit line names a WCP save's trigger wcp, and File > Save "
      "Session's user", () async {
    await buildView();
    audit.events.clear();
    await ws.ok('wavecrux.saveSession', {
      'path': p.join(app.dir.path, 'wcp.wavecrux'),
    });
    await app.activeTab
        .read(sessionProvider.notifier)
        .saveToPath(p.join(app.dir.path, 'app.wavecrux'));
    await pumpEventQueue();
    expect(
      [
        for (final e in audit.events)
          if (e.kind == 'session.saved') e.payload,
      ],
      [
        {'file': 'wcp.wavecrux', 'trigger': 'wcp'},
        {'file': 'app.wavecrux', 'trigger': 'user'},
      ],
    );
  });

  test("the tab's session file is the saved one, as after Save As", () async {
    await buildView();
    final path = p.join(app.dir.path, 'view.wavecrux');
    await ws.ok('wavecrux.saveSession', {'path': path});
    expect(app.activeTab.read(sessionProvider), path);
  });

  test("a waveform under the session's folder is written relative to "
      'it', () async {
    final local = p.join(app.dir.path, 'uart.vcd');
    File(_uartBasic).copySync(local);
    await ws.ok('load', {'source': local});
    final path = p.join(app.dir.path, 'local.wavecrux');
    await ws.ok('wavecrux.saveSession', {'path': path});
    expect(
      File(path).readAsStringSync(),
      contains('"sourceFilePath": "uart.vcd"'),
    );
  });

  test('saved and opened again over WCP keeps rows, order, names, heights, '
      'colours, decoders and the Stage', () async {
    await buildView();
    final before = _rows(app.activeTab.read(signalGroupsProvider).entries);
    final beforeDecoders = app.activeTab.read(activeDecodersProvider);
    final path = p.join(app.dir.path, 'round.wavecrux');
    await ws.ok('wavecrux.saveSession', {'path': path});
    final first = app.container.read(activeTabIdProvider);

    await ws.ok('load', {'source': path});
    expect(app.container.read(activeTabIdProvider), isNot(first));

    final after = _rows(app.activeTab.read(signalGroupsProvider).entries);
    expect(after.map((r) => r.signalPath), ['tb.rx', 'tb.tx']);
    expect(after.map((r) => r.displayName), ['rx', 'serial out']);
    expect(after.map((r) => r.laneHeight), [48.0, 30.0]);
    expect(after.first.argbColor, 0xFF00FF00);
    expect(
      [
        for (final r in after)
          (r.signalPath, r.displayName, r.laneHeight, r.argbColor),
      ],
      [
        for (final r in before)
          (r.signalPath, r.displayName, r.laneHeight, r.argbColor),
      ],
    );

    final decoders = app.activeTab.read(activeDecodersProvider);
    expect(decoders, hasLength(1));
    expect(decoders.single.decoderId, beforeDecoders.single.decoderId);
    expect(
      decoders.single.config.parameters['baud_rate'],
      beforeDecoders.single.config.parameters['baud_rate'],
    );
    expect(decoders.single.transactions, hasLength(3));

    final stage = app.activeTab.read(stageWorkspaceProvider);
    expect(stage.activePanelId, 'p');
    final panel = stage.panels.single;
    expect(panel.name, 'Bench');
    final instance = panel.instances.single;
    expect(instance.widgetId, 'led_strip');
    expect(instance.signalBindings['a']!.signalPath, 'tb.tx');
    expect(instance.signalBindings['a']!.signalRef, refOf('tb.tx'));
  });

  group('the output path', () {
    test('an existing file is replaced only with "overwrite"', () async {
      await buildView();
      final path = p.join(app.dir.path, 'twice.wavecrux');
      File(path).writeAsStringSync('old');
      final refused = await ws.legacy('wavecrux.saveSession', {'path': path});
      expect(refused['type'], 'error');
      expect(refused['code'], 4);
      expect(refused['message'], contains('"overwrite": true'));
      expect(File(path).readAsStringSync(), 'old');

      await ws.ok('wavecrux.saveSession', {'path': path, 'overwrite': true});
      expect(File(path).readAsStringSync(), contains('"signals"'));
    });

    test('relative, the wrong extension, a folder or a link to another kind '
        'is a bad argument (3)', () async {
      await buildView();
      final folder = Directory(p.join(app.dir.path, 'folder.wavecrux'))
        ..createSync();
      final notes = File(p.join(app.dir.path, 'notes.txt'))
        ..writeAsStringSync('keep');
      final link = Link(p.join(app.dir.path, 'link.wavecrux'))
        ..createSync(notes.path);
      for (final path in [
        'relative.wavecrux',
        p.join(app.dir.path, 'session.json'),
        folder.path,
        link.path,
      ]) {
        final reply = await ws.legacy('wavecrux.saveSession', {
          'path': path,
          'overwrite': true,
        });
        expect(reply['code'], 3, reason: path);
      }
      expect(notes.readAsStringSync(), 'keep');
    });

    test('a folder that is not there is not found (6)', () async {
      await buildView();
      final reply = await ws.legacy('wavecrux.saveSession', {
        'path': p.join(app.dir.path, 'missing', 'view.wavecrux'),
      });
      expect(reply['code'], 6);
      expect(Directory(p.join(app.dir.path, 'missing')).existsSync(), isFalse);
    });

    test('with no waveform loaded there is nothing to save (5)', () async {
      final path = p.join(app.dir.path, 'empty.wavecrux');
      final reply = await ws.legacy('wavecrux.saveSession', {'path': path});
      expect(reply['code'], 5);
      expect(File(path).existsSync(), isFalse);
    });
  });
}
