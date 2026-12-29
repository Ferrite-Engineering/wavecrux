// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Array elements over WCP and in sessions, on real files (wavecrux#132,
// wavecrux#139). `add_items` takes an element by the name the dump gives it;
// a session saved now round-trips that name; a session saved by 2.0, which
// stored wellen's split path (`top.cam_dphy_dat.cam_dphy_dat.[0]`) for rows,
// decoder and Stage bindings and annotations, loads onto the element.
//
// Names come from the dumps (test/fixtures/array_elements/PROVENANCE.md);
// legacy_2_0.wavecrux is a session in the 2.0 document format (version 4)
// with the paths 2.0 wrote for array_scope.vcd.

@TestOn('vm')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/models/annotation.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/features/annotations/providers/annotation_providers.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/stage/providers/stage_workspace_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/unresolved_bindings_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/uart_decoder.dart';

import '../../helpers/wcp_test_app.dart';
import '../../helpers/wellen_ffi_library_gate.dart';

String _fixture(String name) =>
    p.absolute('test', 'fixtures', 'array_elements', name);

List<SignalEntry> _rows(List<SignalEntry> entries) => [
  for (final e in entries)
    if (e.kind == SignalEntryKind.signal)
      e
    else if (e.kind == SignalEntryKind.group)
      ..._rows(e.children),
];

void main() {
  if (!requireWellenFfiLibrary('WCP and sessions with array elements')) {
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

  setUp(() async {
    app = await WcpTestApp.start();
    ws = await app.connect();
  });

  List<SignalEntry> rows() =>
      _rows(app.activeTab.read(signalGroupsProvider).entries);

  group('add_items', () {
    test('takes a Verilator element by its full path', () async {
      await ws.ok('load', {'source': _fixture('array_scope.vcd')});
      await ws.ok('add_items', {
        'items': ['top.cam_dphy_dat.cam_dphy_dat[0]'],
      });
      expect(rows().map((r) => r.signalPath), [
        'top.cam_dphy_dat.cam_dphy_dat[0]',
      ]);
      expect(rows().single.displayName, 'cam_dphy_dat[0]');
    });

    test('takes the elements of the array scope', () async {
      await ws.ok('load', {'source': _fixture('array_scope.vcd')});
      await ws.ok('add_items', {
        'items': ['top.cam_dphy_dat'],
      });
      expect(rows().map((r) => r.signalPath), [
        'top.cam_dphy_dat.cam_dphy_dat[0]',
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      ]);
    });

    test('takes an Icarus escaped word as the file writes it', () async {
      await ws.ok('load', {'source': _fixture('esc.vcd')});
      await ws.ok('add_items', {
        'items': [r'top.\mem[0]'],
      });
      expect(rows().map((r) => r.signalPath), [r'top.\mem[0]']);
      expect(rows().single.displayName, r'\mem[0]');
    });
  });

  group('a session', () {
    test('saved now keeps the element name through a reload', () async {
      await ws.ok('load', {'source': _fixture('array_scope.vcd')});
      await ws.ok('add_items', {
        'items': ['top.cam_dphy_dat.cam_dphy_dat[1]'],
      });
      final session = p.join(app.dir.path, 'elements.wavecrux');
      await app.activeTab.read(sessionProvider.notifier).saveToPath(session);

      await ws.ok('load', {'source': session});

      expect(rows().map((r) => r.signalPath), [
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      ]);
      final source = app.activeTab.read(waveformSourceProvider).value!;
      expect(source.valueAt(rows().single.signalRef!, 10), isNotNull);
    });

    test('saved by 2.0 loads onto the elements', () async {
      await ws.ok('load', {'source': _fixture('legacy_2_0.wavecrux')});
      final tab = app.activeTab;
      final source = tab.read(waveformSourceProvider).value!;
      final byPath = {
        for (final v in source.findVariables(const SignalFilter()))
          v.fullPath: v.signalRef,
      };

      // Signal rows: path moved, ref re-resolved, the old `[0]` name
      // replaced, a name the user gave kept.
      final r = rows();
      expect(r.map((e) => e.signalPath), [
        'top.clk',
        'top.cam_dphy_dat.cam_dphy_dat[0]',
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      ]);
      expect(r[1].signalRef, byPath['top.cam_dphy_dat.cam_dphy_dat[0]']);
      expect(r[1].displayName, 'cam_dphy_dat[0]');
      expect(r[2].signalRef, byPath['top.cam_dphy_dat.cam_dphy_dat[1]']);
      expect(r[2].displayName, 'lane one');

      // Decoder binding.
      final decoder = tab.read(activeDecodersProvider).single;
      expect(
        decoder.config.signalBindings['rx'],
        byPath['top.cam_dphy_dat.cam_dphy_dat[1]'],
      );
      expect(
        decoder.config.signalPaths['rx'],
        'top.cam_dphy_dat.cam_dphy_dat[1]',
      );

      // Stage binding.
      final instance = tab
          .read(stageWorkspaceProvider)
          .panels
          .single
          .instances
          .single;
      final pin = instance.signalBindings['instruction']!;
      expect(pin.signalPath, 'top.cam_dphy_dat.cam_dphy_dat[0]');
      expect(pin.signalRef, byPath['top.cam_dphy_dat.cam_dphy_dat[0]']);

      // Nothing reported as unresolved.
      expect(tab.read(unresolvedBindingsProvider), isEmpty);

      // The annotation follows its row.
      final note = tab.read(annotationsProvider).single;
      expect(
        (note.anchor as PointAnchor).rowId,
        'top.cam_dphy_dat.cam_dphy_dat[0]',
      );
    });
  });
}
