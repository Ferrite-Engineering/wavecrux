// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's `wavecrux.exportImage`, in an offscreen widget tree. The image it
// writes is the one File > Export Waveform… writes for the same view: an SVG byte for
// byte the export dialog's document (driven through the dialog), and a PNG
// byte for byte the capture the dialog makes (`ExportNotifier`'s shared
// capture, at the dialog's default 2x). Width, range, the educational mark,
// and the output path rules.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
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
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

import '../../helpers/fake_waveform_data_source.dart';
import '../../helpers/product_telemetry_config.dart';
import '../../helpers/wcp_test_app.dart';

const _mark = 'Made with WaveCrux Educational · Non-commercial use only';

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
                    child: const SizedBox(
                      width: 400,
                      height: 100,
                      child: ColoredBox(
                        color: Color(0xFF336699),
                        child: Center(child: Text('tb.clk')),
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
    expect(tester.takeException(), isNull);
    return downloads.values.single;
  }

  Future<Map<String, dynamic>> send(
    WidgetTester tester,
    String command,
    Map<String, dynamic> data,
  ) async => (await tester.runAsync(() => ws.legacy(command, data)))!;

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
      'is the capture File > Export Waveform… makes, at its default 2x',
      (
        tester,
      ) async {
        final rig = await _Rig.start(tester);
        await buildView(tester, rig);
        await rig.pump(tester);
        final background = Theme.of(
          tester.element(find.byType(Scaffold)),
        ).colorScheme.surface;

        final path = p.join(rig.dir.path, 'view.png');
        final reply = await rig.send(tester, 'wavecrux.exportImage', {
          'path': path,
        });
        expect(reply['type'], 'response', reason: '$reply');
        final data = reply['data'] as Map;
        expect(data['format'], 'png');
        expect((data['width'], data['height']), (800, 200));

        final app = (await tester.runAsync(
          () => rig.tab
              .read(exportProvider.notifier)
              .capturePngImage(
                rig.repaintKey,
                pixelRatio: 2,
                background: background,
                includeAnnotations: true,
              ),
        ))!;
        final written = (await tester.runAsync(File(path).readAsBytes))!;
        expect(written, app);
        expect(wcpPngSize(written), (width: 800, height: 200));
        await rig.stop(tester);
      },
    );

    testWidgets('takes a width up to 3 times the view', (tester) async {
      final rig = await _Rig.start(tester);
      await buildView(tester, rig);
      await rig.pump(tester);

      final path = p.join(rig.dir.path, 'small.png');
      final reply = await rig.send(tester, 'wavecrux.exportImage', {
        'path': path,
        'width': 300,
      });
      final data = reply['data'] as Map;
      expect((data['width'], data['height']), (300, 75));
      final written = (await tester.runAsync(File(path).readAsBytes))!;
      expect(wcpPngSize(written), (width: 300, height: 75));

      final refused = await rig.send(tester, 'wavecrux.exportImage', {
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
      Map<String, dynamic>? reply;
      await tester.runAsync(() async {
        unawaited(
          rig.ws
              .legacy('wavecrux.exportImage', {
                'path': path,
                'range': {'start': 100, 'end': 200},
              })
              .then((r) => reply = r),
        );
      });
      // The command waits one frame for the canvas to draw the range.
      for (var i = 0; i < 200 && reply == null; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(reply?['type'], 'response', reason: '$reply');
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
