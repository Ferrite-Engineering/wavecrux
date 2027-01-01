// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's `wavecrux.exportImage`, in an offscreen widget tree. The image it
// writes is the one File > Export Waveform… writes for the same view: an SVG byte for
// byte the export dialog's document and a PNG byte for byte the dialog's
// image at its default 2x (both driven through the dialog). A PNG shows what
// the commands before it changed, drawn in the frame it waits for. Width,
// range, the educational mark, and the output path rules.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/core/providers/browser_download_provider.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/export_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../../helpers/fake_waveform_data_source.dart';
import '../../helpers/product_telemetry_config.dart';
import '../../helpers/wcp_test_app.dart';

const _mark = 'Made with WaveCrux Educational · Non-commercial use only';

/// The stand-in canvas's colour with no rows, and with rows.
const _noRows = Color(0xFF336699);
const _rows = Color(0xFFCC3300);

Variable _v(String name, {int bitWidth = 1}) => Variable(
  name: name,
  varType: VarType.wire,
  direction: VarDirection.unknown,
  signalRef: name,
  scopePath: 'top',
  bitWidth: bitWidth,
);

WaveformDataSource _source() => FakeWaveformDataSource(
  endTime: 400,
  scopes: [
    Scope(
      name: 'top',
      type: ScopeType.module,
      path: 'top',
      variables: [_v('clk'), _v('data', bitWidth: 2)],
    ),
  ],
  signals: {
    'clk': const [
      SignalChange(time: 0, value: '0'),
      SignalChange(time: 100, value: '1'),
      SignalChange(time: 200, value: '0'),
      SignalChange(time: 300, value: '1'),
    ],
    'data': const [
      SignalChange(time: 0, value: '00'),
      SignalChange(time: 150, value: '10'),
    ],
  },
);

class _FakeSourceNotifier extends WaveformSourceNotifier {
  _FakeSourceNotifier(this._source);
  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

class _Host implements WaveformExportHost {
  _Host(this.activeTabRepaintKey, this.colorScheme);

  @override
  final GlobalKey activeTabRepaintKey;

  @override
  final ColorScheme colorScheme;
}

/// The app's root and tab containers on a fake source, the WCP server
/// listening, a client, and the dialog's downloads.
class _Rig {
  _Rig._(this.container, this.tcm, this.ws, this.dir, this.downloads);

  final ProviderContainer container;
  final TabContainerManager tcm;
  final WcpTestClient ws;
  final Directory dir;
  final Map<String, List<int>> downloads;
  final GlobalKey repaintKey = GlobalKey();

  ProviderContainer get tab =>
      tcm.containerFor(container.read(activeTabIdProvider));

  static Future<_Rig> start(
    WidgetTester tester, {
    List<Override> overrides = const [],
  }) async => (await tester.runAsync(() async {
    final downloads = <String, List<int>>{};
    final source = _source();
    final tcm = TabContainerManager(
      extraTabOverrides: [
        waveformSourceProvider.overrideWith(() => _FakeSourceNotifier(source)),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        productTelemetryConfig,
        tabContainerManagerProvider.overrideWithValue(tcm),
        browserDownloadProvider.overrideWithValue(({
          required fileName,
          required bytes,
        }) async {
          downloads[fileName] = bytes;
        }),
        ...overrides,
      ],
    );
    tcm.init(container);
    await container.read(remoteControlProvider.notifier).startServer(0);
    final ws = await WcpTestClient.connect(
      container.read(remoteControlProvider).port,
    );
    final dir = await Directory.systemTemp.createTemp('wcp_export_');
    return _Rig._(container, tcm, ws, dir, downloads);
  }))!;

  /// Shows the active tab: a painted boundary under [repaintKey] and an
  /// Export button that opens File > Export Waveform…'s dialog on it. Publishes the
  /// screen as the export host, with the theme the dialog reads.
  Future<void> pump(WidgetTester tester) async {
    final tabContainer = tab;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: tabContainer,
        child: MaterialApp(
          localizationsDelegates: L10N.localizationsDelegates,
          supportedLocales: L10N.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  RepaintBoundary(
                    key: repaintKey,
                    child: SizedBox(
                      width: 400,
                      height: 100,
                      // Stands in for the canvas: drawn from the tab's rows,
                      // as the canvas is, so a WCP command that changes them
                      // changes what the next frame paints.
                      child: Consumer(
                        builder: (context, ref, _) => ColoredBox(
                          color: ref.watch(signalGroupsProvider).entries.isEmpty
                              ? _noRows
                              : _rows,
                          child: const Center(child: Text('tb.clk')),
                        ),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => tabContainer
                        .read(exportProvider.notifier)
                        .showExportDialog(
                          context,
                          waveformRepaintKey: repaintKey,
                        ),
                    child: const Text('Export'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final context = tester.element(find.byType(Scaffold));
    container.read(waveformExportHostProvider).host = _Host(
      repaintKey,
      Theme.of(context).colorScheme,
    );
  }

  /// Runs File > Export Waveform… with [format] and [range], and returns the download.
  Future<List<int>> exportThroughDialog(
    WidgetTester tester, {
    required String format,
    String? range,
  }) async {
    await tester.tap(find.text('Export'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(format));
    await tester.pump();
    if (range != null) {
      await tester.tap(find.text(range));
      await tester.pump();
    }
    await tester.tap(find.text('Export…'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    // A PNG is rendered by the engine, outside the test's fake clock.
    for (var i = 0; i < 200 && downloads.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
    return downloads.values.single;
  }

  Future<Map<String, dynamic>> send(
    WidgetTester tester,
    String command,
    Map<String, dynamic> data,
  ) async => (await tester.runAsync(() => ws.legacy(command, data)))!;

  /// Sends [command] and draws frames until it answers. The server runs
  /// first and a frame is drawn only after it, so a command that does not
  /// wait for the next frame answers from the last one.
  Future<Map<String, dynamic>> sendDrawing(
    WidgetTester tester,
    String command,
    Map<String, dynamic> data,
  ) async {
    Map<String, dynamic>? reply;
    await tester.runAsync(() async {
      unawaited(ws.legacy(command, data).then((r) => reply = r));
    });
    for (var i = 0; i < 300 && reply == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      if (reply != null) break;
      await tester.pump();
    }
    expect(reply, isNotNull, reason: 'no reply to $command');
    return reply!;
  }

  Future<void> stop(WidgetTester tester) async {
    await tester.runAsync(() async {
      await container.read(remoteControlProvider.notifier).stopServer();
      await dir.delete(recursive: true);
    });
    await tester.pumpWidget(const SizedBox());
    // Outside the test's fake clock: Riverpod schedules each provider's
    // disposal on a timer of its own.
    await tester.runAsync(() async {
      tcm.dispose();
      container.dispose();
      await Future<void>.delayed(Duration.zero);
    });
  }
}

/// The stand-in canvas as its last frame painted it, as a PNG.
Future<List<int>> _capture(WidgetTester tester, _Rig rig) async =>
    (await tester.runAsync(() async {
      final boundary =
          rig.repaintKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final image = await boundary.toImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data!.buffer.asUint8List();
    }))!;

/// The pixel at [x], [y] of the PNG [png], as 0xAARRGGBB.
Future<int> _pixel(WidgetTester tester, List<int> png, int x, int y) async =>
    (await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(png));
      final frame = await codec.getNextFrame();
      final image = frame.image;
      final data = (await image.toByteData())!;
      final at = (y * image.width + x) * 4;
      image.dispose();
      codec.dispose();
      return (data.getUint8(at + 3) << 24) |
          (data.getUint8(at) << 16) |
          (data.getUint8(at + 1) << 8) |
          data.getUint8(at + 2);
    }))!;

CruxLicenseStatus _edu() => CruxLicenseStatus(
  activation: CruxLicenseActivation.active,
  grant: LicenseGrant(
    issuerId: kEduLicenseIssuerId,
    tier: LicenseTier.edu,
    products: CruxProduct.values.toSet(),
    licenseId: 'lic-1',
    email: 'student@example.edu',
    expiry: DateTime.utc(2027, 8, 2, 12),
  ),
);

void main() {
  /// Adds both signals and lays the view out 800 pixels wide over 0..400.
  Future<void> buildView(WidgetTester tester, _Rig rig) async {
    final added = await rig.send(tester, 'add_items', {
      'items': ['top.clk', 'top.data'],
    });
    expect(added['type'], 'response');
    await tester.runAsync(() async {
      rig.tab
          .read(timeMapperProvider.notifier)
          .initialize(startTime: 0, endTime: 400, viewportWidth: 800);
    });
  }

  group('an SVG', () {
    testWidgets('of the view is the document File > Export Waveform… writes', (
      tester,
    ) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);
      final dialog = await rig.exportThroughDialog(
        tester,
        format: 'SVG Vector',
      );

      final path = p.join(rig.dir.path, 'view.svg');
      final reply = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
      });
      expect(reply['type'], 'response', reason: '$reply');
      final data = reply['data'] as Map;
      expect(data['format'], 'svg');
      expect(data['width'], 1200.0);
      final written = (await tester.runAsync(File(path).readAsBytes))!;
      expect(written, dialog);
      expect(utf8.decode(written), contains('>clk</text>'));
      await rig.stop(tester);
    });

    testWidgets("of a range is the dialog's Full Simulation over that "
        'range', (tester) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      // Zoom the view in, so the view and the whole trace differ.
      await tester.runAsync(() async {
        rig.tab.read(timeMapperProvider.notifier).zoomToRange(100, 200);
      });
      await rig.pump(tester);
      final dialog = await rig.exportThroughDialog(
        tester,
        format: 'SVG Vector',
        range: 'Full Simulation',
      );

      final path = p.join(rig.dir.path, 'range.svg');
      final reply = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
        'format': 'svg',
        'range': {'start': 0, 'end': 400},
      });
      expect(reply['type'], 'response', reason: '$reply');
      expect(await tester.runAsync(File(path).readAsBytes), dialog);
      await rig.stop(tester);
    });

    testWidgets('takes a width, and refuses one outside 320 to 16384', (
      tester,
    ) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);
      final path = p.join(rig.dir.path, 'wide.svg');
      final reply = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
        'width': 2000,
      });
      expect((reply['data'] as Map)['width'], 2000.0);
      final head = (await tester.runAsync(File(path).readAsString))!;
      expect(head, contains('width="2000.0"'));

      for (final width in [319, 16385]) {
        final refused = await rig.send(tester, 'wavecrux.exportImage', {
          'path': p.join(rig.dir.path, 'w$width.svg'),
          'width': width,
        });
        expect(refused['code'], 3, reason: '$width');
      }
      await rig.stop(tester);
    });

    testWidgets('carries the educational mark under an EDU licence, as the '
        "dialog's does", (tester) async {
      final rig = await _Rig.start(
        tester,
        overrides: [licenseStatusProvider.overrideWithValue(_edu())],
      );
      await buildView(tester, rig);
      await rig.pump(tester);
      final path = p.join(rig.dir.path, 'edu.svg');
      await rig.send(tester, 'wavecrux.exportImage', {'path': path});
      final svg = (await tester.runAsync(File(path).readAsString))!;
      expect(svg, contains('class="crux-edu-mark"'));
      expect(svg, contains(_mark));
      await rig.stop(tester);
    });
  });

  group('a PNG', () {
    testWidgets(
      'is the PNG File > Export Waveform… writes, at its default 2x',
      (
        tester,
      ) async {
        final rig = await _Rig.start(tester);
        await buildView(tester, rig);
        await rig.pump(tester);
        final dialog = await rig.exportThroughDialog(
          tester,
          format: 'PNG Image',
        );
        // The stand-in is 400 x 100 logical pixels; the dialog's default
        // resolution is 2x.
        expect(wcpPngSize(dialog), (width: 800, height: 200));

        final path = p.join(rig.dir.path, 'view.png');
        final reply = await rig.sendDrawing(tester, 'wavecrux.exportImage', {
          'path': path,
        });
        expect(reply['type'], 'response', reason: '$reply');
        final data = reply['data'] as Map;
        expect(data['format'], 'png');
        expect((data['width'], data['height']), (800, 200));
        final written = (await tester.runAsync(File(path).readAsBytes))!;
        expect(written, dialog);
        await rig.stop(tester);
      },
    );

    testWidgets('shows what the commands just before it changed, which the '
        'viewer has not drawn yet', (tester) async {
      final rig = await _Rig.start(tester);
      await rig.pump(tester);
      expect(
        await _pixel(tester, await _capture(tester, rig), 4, 4),
        _noRows.toARGB32(),
      );
      // Rows arrive over WCP and no frame is drawn before the export.
      await buildView(tester, rig);

      final path = p.join(rig.dir.path, 'fresh.png');
      final reply = await rig.sendDrawing(tester, 'wavecrux.exportImage', {
        'path': path,
      });
      expect(reply['type'], 'response', reason: '$reply');
      final written = (await tester.runAsync(File(path).readAsBytes))!;
      expect(await _pixel(tester, written, 4, 4), _rows.toARGB32());
      await rig.stop(tester);
    });

    testWidgets('when the viewer draws no frame, says so (4) and writes '
        'nothing', (tester) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);
      final path = p.join(rig.dir.path, 'stalled.png');
      // No frame is drawn while the command waits.
      final reply = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
      });
      expect(reply['code'], 4, reason: '$reply');
      expect(reply['message'], contains('did not draw a frame'));
      expect(await tester.runAsync(File(path).exists), isFalse);
      await rig.stop(tester);
    });

    testWidgets('takes a width up to 3 times the view', (tester) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);

      final path = p.join(rig.dir.path, 'small.png');
      final reply = await rig.sendDrawing(tester, 'wavecrux.exportImage', {
        'path': path,
        'width': 300,
      });
      final data = reply['data'] as Map;
      expect((data['width'], data['height']), (300, 75));
      final written = (await tester.runAsync(File(path).readAsBytes))!;
      expect(wcpPngSize(written), (width: 300, height: 75));

      final refused = await rig.sendDrawing(tester, 'wavecrux.exportImage', {
        'path': p.join(rig.dir.path, 'huge.png'),
        'width': 1201,
      });
      expect(refused['code'], 3);
      expect(refused['message'], contains('400 pixels wide'));
      await rig.stop(tester);
    });

    testWidgets('of a range first moves the view to it, as '
        'set_viewport_range does, and it stays there', (tester) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);
      final path = p.join(rig.dir.path, 'range.png');
      // The command waits one frame for the canvas to draw the range.
      final reply = await rig.sendDrawing(tester, 'wavecrux.exportImage', {
        'path': path,
        'range': {'start': 100, 'end': 200},
      });
      expect(reply['type'], 'response', reason: '$reply');
      final mapper = rig.tab.read(timeMapperProvider);
      expect(mapper.visibleStartTime, 100);
      expect(mapper.visibleEndTime, 200);
      final written = (await tester.runAsync(File(path).readAsBytes))!;
      expect(wcpPngSize(written), (width: 800, height: 200));
      await rig.stop(tester);
    });

    testWidgets('with no viewer on screen there is no view to export (4)', (
      tester,
    ) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      final path = p.join(rig.dir.path, 'none.png');
      final reply = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
      });
      expect(reply['code'], 4);
      expect(await tester.runAsync(File(path).exists), isFalse);
      await rig.stop(tester);
    });
  });

  group('arguments and the output path', () {
    testWidgets('a format other than png or svg, or one the extension '
        'contradicts, is a bad argument (3)', (tester) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);
      for (final data in <Map<String, dynamic>>[
        {'path': p.join(rig.dir.path, 'a.gif')},
        {'path': p.join(rig.dir.path, 'a.svg'), 'format': 'png'},
        {'path': p.join(rig.dir.path, 'a.png'), 'format': 'jpeg'},
        {'path': 'relative.png'},
        {
          'path': p.join(rig.dir.path, 'a.svg'),
          'range': {'start': 10, 'end': 10},
        },
        {'path': p.join(rig.dir.path, 'a.svg'), 'width': 'wide'},
        {'path': p.join(rig.dir.path, 'a.svg'), 'annotations': 'no'},
      ]) {
        final reply = await rig.send(tester, 'wavecrux.exportImage', data);
        expect(reply['code'], 3, reason: '$data');
      }
      await rig.stop(tester);
    });

    testWidgets('an existing file is replaced only with "overwrite"', (
      tester,
    ) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);
      final path = p.join(rig.dir.path, 'old.svg');
      await tester.runAsync(() => File(path).writeAsString('old'));
      final refused = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
      });
      expect(refused['code'], 4);
      expect(await tester.runAsync(File(path).readAsString), 'old');

      final replaced = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
        'overwrite': true,
      });
      expect(replaced['type'], 'response');
      expect(
        await tester.runAsync(File(path).readAsString),
        startsWith('<?xml'),
      );
      await rig.stop(tester);
    });
  });
}
