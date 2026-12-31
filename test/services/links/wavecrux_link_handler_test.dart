// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crux_material/crux_material.dart';
import 'package:crux_telemetry/crux_telemetry.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/viewer/widgets/value_column_panel.dart';
import 'package:wavecrux/features/viewer/widgets/value_column_row.dart';
import 'package:wavecrux/features/workspace/providers/recent_lists.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/links/wavecrux_link.dart';
import 'package:wavecrux/services/links/wavecrux_link_handler.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/waveform/streaming_vcd_service.dart';
import 'package:wavecrux/services/waveform_geom/time_mapper.dart';

import '../../helpers/in_memory_workspace_service.dart';
import '../../helpers/product_telemetry_config.dart';

/// The whole link flow over the real workspace, tab container manager and VCD
/// reader: the confirmation is asked exactly when the file is new to the user
/// and its answer is not remembered, an open file's tab is focused rather than
/// duplicated, the signal is added and selected, the time lands on the right
/// tick and clamps to the file, and every refusal opens nothing.

/// `scalar_basics.vcd`: 1 ns timescale, `top.clk` / `top.rst` / `top.data`,
/// time 0 to 100.
final String _fixture = p.join(
  Directory.current.path,
  'test',
  'fixtures',
  'vcd',
  'scalar_basics.vcd',
);

/// Captures every recorded [TelemetryEvent].
class _RecordingTelemetryService implements TelemetryService {
  final List<TelemetryEvent> events = [];

  @override
  void record(TelemetryEvent event) => events.add(event);

  List<Map<String, Object?>> get links => [
    for (final e in events)
      if (e.name == 'link.opened') e.properties,
  ];
}

/// The file name [_RealVcdSourceNotifier] fails to read.
const String _unreadable = 'unreadable.vcd';

class _Harness {
  _Harness(this.root, this.tcm, this.dir, this.telemetry);

  final ProviderContainer root;
  final TabContainerManager tcm;
  final Directory dir;
  final _RecordingTelemetryService telemetry;
  final List<String> asked = [];
  bool answer = true;

  Future<bool> confirm(String path) async {
    asked.add(path);
    return answer;
  }

  Future<WaveCruxLinkOutcome> open(String raw) =>
      openWaveCruxLink(root, raw, confirm: confirm);

  ProviderContainer activeTab() =>
      tcm.containerFor(root.read(activeTabIdProvider));

  int get tabCount => root.read(tabListProvider).length;
}

/// The harness. [recordTelemetry] replaces the app's telemetry service with
/// one that records; false keeps the real one and its gate. [extra] is added
/// to the root's overrides.
Future<_Harness> _harness({
  bool recordTelemetry = true,
  List<Override> extra = const [],
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final telemetry = _RecordingTelemetryService();
  final tcm = TabContainerManager(
    extraTabOverrides: [
      waveformSourceProvider.overrideWith(_RealVcdSourceNotifier.new),
    ],
  );
  final root = ProviderContainer(
    overrides: [
      productTelemetryConfig,
      ...testWorkspaceOverrides(),
      tabContainerManagerProvider.overrideWithValue(tcm),
      if (recordTelemetry)
        telemetryServiceProvider.overrideWithValue(telemetry),
      ...extra,
    ],
  );
  tcm.init(root);
  await root.read(workspaceProvider.future);
  final dir = Directory(
    Directory.systemTemp
        .createTempSync('wavecrux_link_handler_')
        .resolveSymbolicLinksSync(),
  );
  addTearDown(() {
    tcm.dispose();
    root.dispose();
    dir.deleteSync(recursive: true);
  });
  return _Harness(root, tcm, dir, telemetry);
}

/// A copy of the fixture in the harness's own folder, so each test starts
/// with a file the user has never opened.
String _copy(_Harness h, [String name = 'dump.vcd']) {
  final path = p.join(h.dir.path, name);
  File(_fixture).copySync(path);
  return path;
}

/// The hierarchical names of the signals shown in [tab].
List<String?> _shown(ProviderContainer tab) => [
  for (final e in tab.read(signalGroupsProvider).entries) e.signalPath,
];

/// A trace at a 1 ns timescale, ticks 0 to [end] (a multiple of 20), whose one
/// signal, `top.tx`, changes at every multiple of 20 ticks, the last change at
/// [end]. At the default 60 us it is long enough that the whole-trace view
/// cannot show the changes around one moment apart.
String _longTrace(_Harness h, {int end = 60000}) {
  final path = p.join(h.dir.path, 'long$end.vcd');
  final out = StringBuffer()
    ..writeln(r'$timescale 1 ns $end')
    ..writeln(r'$scope module top $end')
    ..writeln(r'$var wire 1 ! tx $end')
    ..writeln(r'$upscope $end')
    ..writeln(r'$enddefinitions $end')
    ..writeln(r'$dumpvars')
    ..writeln('0!')
    ..writeln(r'$end');
  for (var t = 20; t <= end; t += 20) {
    out
      ..writeln('#$t')
      ..writeln('${(t ~/ 20).isOdd ? 1 : 0}!');
  }
  File(path).writeAsStringSync(out.toString());
  return path;
}

/// What the canvas does when it is first laid out: initializes the tab's view
/// over the loaded trace, here 1000 px wide.
TimeMapper _layOut(ProviderContainer tab) {
  final source = tab.read(waveformSourceProvider).value!;
  tab
      .read(timeMapperProvider.notifier)
      .initialize(
        startTime: source.startTime,
        endTime: source.endTime,
        viewportWidth: 1000,
      );
  return tab.read(timeMapperProvider);
}

String _link(String file, {String? signal, String? t}) {
  final query = [
    'file=${Uri.encodeComponent(file)}',
    if (signal != null) 'signal=${Uri.encodeComponent(signal)}',
    if (t != null) 't=${Uri.encodeComponent(t)}',
  ].join('&');
  return 'wavecrux://open?$query';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the confirmation', () {
    test('a file the user has not opened is confirmed first, by its resolved '
        'path', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await h.open(_link(path));
      expect(h.asked, [path]);
      expect(outcome.opened, isTrue);
      expect(outcome.openedTab, isTrue);
      expect(h.tabCount, 1);
      expect(h.activeTab().read(waveformSourceProvider).value, isNotNull);
    });

    test('declining opens nothing', () async {
      final h = await _harness();
      final path = _copy(h);
      h.answer = false;
      final outcome = await h.open(_link(path, signal: 'top.clk', t: '20ns'));
      expect(outcome.declined, isTrue);
      expect(outcome.opened, isFalse);
      expect(h.tabCount, 0);
    });

    test('a confirmation that throws counts as Cancel', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await openWaveCruxLink(
        h.root,
        _link(path),
        confirm: (_) async => throw StateError('no navigator'),
      );
      expect(outcome.declined, isTrue);
      expect(h.tabCount, 0);
    });

    test('a file open in a tab is focused without asking, never '
        'duplicated', () async {
      final h = await _harness();
      final path = _copy(h);
      await h.open(_link(path));
      final other = _copy(h, 'other.vcd');
      await h.open(_link(other));
      expect(h.tabCount, 2);
      h.asked.clear();

      final outcome = await h.open(_link(path, signal: 'top.rst'));
      expect(h.asked, isEmpty);
      expect(outcome.openedTab, isFalse);
      expect(h.tabCount, 2);
      final active = h.root
          .read(tabListProvider)
          .singleWhere((t) => t.id == h.root.read(activeTabIdProvider));
      expect(active.filePath, path);
    });

    test('a file in Recent Files opens without asking', () async {
      final h = await _harness();
      final path = _copy(h);
      h.root.read(recentFiles.provider.notifier).markOpened(path);
      final outcome = await h.open(_link(path));
      expect(h.asked, isEmpty);
      expect(outcome.opened, isTrue);
    });

    test('consent is not remembered: closing the tab asks again', () async {
      final h = await _harness();
      final path = _copy(h);
      await h.open(_link(path));
      expect(h.asked, hasLength(1));
      expect(
        h.root.read(recentFiles.provider),
        isNot(contains(path)),
        reason: 'a link open must not quietly add the file to Recent Files',
      );
      final tabId = h.root.read(activeTabIdProvider);
      await h.root.wavecruxWorkspace.closeTab(tabId);
      expect(h.tabCount, 0);

      await h.open(_link(path));
      expect(h.asked, hasLength(2));
    });

    test('a file swapped while the question was up is not opened', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await openWaveCruxLink(
        h.root,
        _link(path),
        confirm: (asked) async {
          File(asked).deleteSync();
          return true;
        },
      );
      expect(outcome.failure, WaveCruxLinkFailure.fileNotFound);
      expect(h.tabCount, 0);
    });
  });

  group('refusals open nothing and ask nothing', () {
    test('a malformed link', () async {
      final h = await _harness();
      final outcome = await h.open('wavecrux://run?file=/x.vcd');
      expect(outcome.failure, WaveCruxLinkFailure.malformed);
      expect(outcome.parseRefusal, WaveCruxLinkRefusal.malformed);
      expect(h.asked, isEmpty);
      expect(h.tabCount, 0);
    });

    test('a relative path', () async {
      final h = await _harness();
      final outcome = await h.open('wavecrux://open?file=sim/dump.vcd');
      expect(outcome.failure, WaveCruxLinkFailure.pathRefused);
      expect(h.asked, isEmpty);
    });

    test('a missing file names the file', () async {
      final h = await _harness();
      final outcome = await h.open(_link(p.join(h.dir.path, 'gone.vcd')));
      expect(outcome.failure, WaveCruxLinkFailure.fileNotFound);
      expect(outcome.fileName, 'gone.vcd');
      expect(h.asked, isEmpty);
      expect(h.tabCount, 0);
    });

    test('a file that is not a waveform', () async {
      final h = await _harness();
      final script = p.join(h.dir.path, 'run.sh');
      File(script).writeAsStringSync('echo hi');
      final outcome = await h.open(_link(script));
      expect(outcome.failure, WaveCruxLinkFailure.notAWaveform);
      expect(outcome.fileName, 'run.sh');
      expect(h.asked, isEmpty);
      expect(h.tabCount, 0);
    });
  });

  group('signal', () {
    test('an exact name is added and selected', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await h.open(_link(path, signal: 'top.data'));
      expect(outcome.signalNotFound, isFalse);
      final tab = h.activeTab();
      expect(_shown(tab), contains('top.data'));
      expect(tab.read(selectedVariablesProvider), contains('top.data'));
      expect(h.root.read(selectedSignalProvider), isNotNull);
    });

    test('a unique tail resolves; an unknown name opens the file and says '
        'so', () async {
      final h = await _harness();
      final path = _copy(h);
      final tail = await h.open(_link(path, signal: 'clk'));
      expect(tail.signalNotFound, isFalse);
      expect(_shown(h.activeTab()), contains('top.clk'));

      final unknown = await h.open(_link(path, signal: 'top.nope'));
      expect(unknown.opened, isTrue);
      expect(unknown.signalNotFound, isTrue);
      expect(unknown.signal, 'top.nope');
    });

    testWidgets('the Values column has the value on the first frame, no dash', (
      tester,
    ) async {
      final h = (await tester.runAsync(_harness))!;
      final path = _copy(h);
      final outcome = (await tester.runAsync(
        () => h.open(_link(path, signal: 'top.data', t: '30ns')),
      ))!;
      expect(outcome.signalNotFound, isFalse);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: h.activeTab(),
          child: const MaterialApp(
            localizationsDelegates: L10N.localizationsDelegates,
            supportedLocales: L10N.supportedLocales,
            home: Scaffold(body: ValueColumnPanel()),
          ),
        ),
      );
      // The first frame the row is built, with no later pump to catch up.
      final row = tester.widget<ValueColumnRow>(find.byType(ValueColumnRow));
      expect(row.signalValue, isNotNull);
      expect(find.text('—'), findsNothing);

      // Let the provider scheduler's zero-length timer run before the test
      // ends.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 10));
    });

    test('a signal already in the view is selected, not added twice', () async {
      final h = await _harness();
      final path = _copy(h);
      await h.open(_link(path, signal: 'top.rst'));
      await h.open(_link(path, signal: 'top.rst'));
      expect(_shown(h.activeTab()).where((n) => n == 'top.rst'), hasLength(1));
    });
  });

  group("the organization's session template", () {
    // The template lists `top.clk` and turns the value column off. A tab a
    // link opens never does either on its own, so either one showing up is
    // the template.
    Future<_Harness> withTemplate() {
      final dir = Directory.systemTemp.createTempSync('wavecrux_link_org_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final template = File(p.join(dir.path, 'house.wavecrux'))
        ..writeAsStringSync(
          jsonEncode(<String, Object?>{
            'version': 1,
            'panels': <String, Object?>{'valueColumn': false},
            'signals': <Object?>[
              <String, Object?>{
                'kind': 'signal',
                'ref': 'stale',
                'path': 'top.clk',
                'name': 'clk',
              },
            ],
          }),
        );
      return _harness(
        extra: [
          orgSessionTemplateProvider.overrideWithValue(
            OrgResourceRef(
              resource: OrgShareResource.parse(template.path)!,
              locked: false,
            ),
          ),
        ],
      );
    }

    test('a link that opens a new tab gives it the template', () async {
      final h = await withTemplate();
      final outcome = await h.open(_link(_copy(h)));
      expect(outcome.openedTab, isTrue);
      final tab = h.activeTab();
      expect(_shown(tab), ['top.clk']);
      expect(tab.read(panelLayoutProvider).valueColumnVisible, isFalse);
      expect(
        tab.read(sessionProvider),
        isNull,
        reason: 'the tab stays unsaved: the template is not its session file',
      );
    });

    test(
      "the link's signal is added after the template, so it stays",
      () async {
        // The template replaces the signal list. Seeded after the link adds its
        // signal, it would drop the one row the link asked for.
        final h = await withTemplate();
        final outcome = await h.open(_link(_copy(h), signal: 'top.data'));
        expect(outcome.signalNotFound, isFalse);
        final tab = h.activeTab();
        expect(_shown(tab), ['top.clk', 'top.data']);
        expect(tab.read(selectedVariablesProvider), contains('top.data'));
        expect(tab.read(panelLayoutProvider).valueColumnVisible, isFalse);
      },
    );

    test('a link to a file already open in a tab does not replay the '
        'template', () async {
      final h = await withTemplate();
      final path = _copy(h);
      await h.open(_link(path));
      final tab = h.activeTab();
      tab
          .read(panelLayoutProvider.notifier)
          .setValueColumnVisible(visible: true);
      final again = await h.open(_link(path));
      expect(again.openedTab, isFalse);
      expect(_shown(tab), ['top.clk']);
      expect(tab.read(panelLayoutProvider).valueColumnVisible, isTrue);
    });
  });

  group('time', () {
    test('a time with a unit lands on its tick', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await h.open(_link(path, t: '0.04us'));
      expect(outcome.timeClamped, isFalse);
      expect(h.activeTab().read(cursorStateProvider).primaryCursorTime, 40);
    });

    test('a bare number is ticks', () async {
      final h = await _harness();
      final path = _copy(h);
      await h.open(_link(path, t: '70'));
      expect(h.activeTab().read(cursorStateProvider).primaryCursorTime, 70);
    });

    test('a time past the end clamps to the end and says so', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await h.open(_link(path, t: '5ms'));
      expect(outcome.timeClamped, isTrue);
      final source = h.activeTab().read(waveformSourceProvider).value!;
      expect(
        h.activeTab().read(cursorStateProvider).primaryCursorTime,
        source.endTime,
      );
    });

    test('a huge tick count clamps instead of overflowing', () async {
      final h = await _harness();
      final path = _copy(h);
      final outcome = await h.open(_link(path, t: '9' * 24));
      expect(outcome.timeClamped, isTrue);
    });

    test('a file with no timescale cannot place a time with a unit', () async {
      final h = await _harness();
      final path = p.join(h.dir.path, 'noscale.vcd');
      File(path).writeAsStringSync(
        File(_fixture).readAsStringSync().replaceFirst(
          r'$timescale 1 ns $end',
          '',
        ),
      );
      final outcome = await h.open(_link(path, t: '20ns'));
      expect(outcome.opened, isTrue);
      expect(outcome.timeNotPlaced, isTrue);
      final ticks = await h.open(_link(path, t: '20'));
      expect(ticks.timeNotPlaced, isFalse);
      expect(h.activeTab().read(cursorStateProvider).primaryCursorTime, 20);
    });
  });

  // The view a link with a time opens on. Every expected range is derived by
  // hand from the fixture and the rule in `linkViewRange`: the farther of the
  // 4th change before and the 4th change after the time, plus a quarter, on
  // each side; at least 32 ticks; a twentieth of the trace when there are no
  // changes to go by; left alone when wider than half the trace; moved inside
  // the trace when it runs off an end.
  group('view', () {
    test('a long trace with t near the start opens on a window around t, t '
        'centred, not on the whole trace', () async {
      final h = await _harness();
      final path = _longTrace(h);
      await h.open(_link(path, signal: 'top.tx', t: '200'));
      final tab = h.activeTab();
      expect(tab.read(cursorStateProvider).primaryCursorTime, 200);
      // The tab is new, so its canvas lays it out after the link is handled,
      // perhaps much later (behind the licence agreement on a first run),
      // with nothing watching the view meanwhile.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final view = _layOut(tab);
      // 4th change before 200 is 120, 4th after is 280: reach 80, so 100
      // ticks each side.
      expect(view.visibleStartTime, 100);
      expect(view.visibleEndTime, 300);
      expect(view.timeToPixel(200), closeTo(500, 1e-6));
      expect(view.visibleRange, lessThan(60000 ~/ 100));
    });

    test('a link to a file already open and laid out zooms at once', () async {
      final h = await _harness();
      final path = _longTrace(h);
      await h.open(_link(path));
      final fit = _layOut(h.activeTab());
      expect(fit.visibleStartTime, 0);
      expect(fit.visibleEndTime, 60000);

      await h.open(_link(path, signal: 'top.tx', t: '30010'));
      final view = h.activeTab().read(timeMapperProvider);
      // 4th change before 30010 is 29940, 4th after is 30080: reach 70, so
      // ceil(70 * 2.5) = 175 ticks, starting at 30010 - 87.
      expect(view.visibleStartTime, 29923);
      expect(view.visibleEndTime, 30098);
      expect(view.timeToPixel(30010), closeTo(500, 3));
    });

    test('a short trace keeps its zoom', () async {
      final h = await _harness();
      final path = _copy(h);
      // scalar_basics: clk changes every 10 ticks, 0 to 100. 4th change
      // before 40 is 0, 4th after is 80: reach 40, so 100 ticks, which is
      // the whole trace: more than half of it.
      await h.open(_link(path, signal: 'top.clk', t: '40'));
      final view = _layOut(h.activeTab());
      expect(view.visibleStartTime, 0);
      expect(view.visibleEndTime, 100);

      await h.open(_link(path, signal: 'top.clk', t: '60'));
      final again = h.activeTab().read(timeMapperProvider);
      expect(again.visibleStartTime, 0);
      expect(again.visibleEndTime, 100);
    });

    test('a trace less than twice the window keeps its zoom', () async {
      final h = await _harness();
      final path = _longTrace(h, end: 300);
      // 4th change before 150 is 80, 4th after is 220: reach 70, so
      // ceil(70 * 2.5) = 175 ticks, more than half of the 300-tick trace.
      // Then the second link reaches the tab already laid out.
      await h.open(_link(path, signal: 'top.tx', t: '150'));
      final view = _layOut(h.activeTab());
      expect(view.visibleStartTime, 0);
      expect(view.visibleEndTime, 300);

      await h.open(_link(path, signal: 'top.tx', t: '150'));
      final again = h.activeTab().read(timeMapperProvider);
      expect(again.visibleStartTime, 0);
      expect(again.visibleEndTime, 300);
    });

    test('t at the trace end clamps the window to the end', () async {
      final h = await _harness();
      final path = _longTrace(h);
      final outcome = await h.open(_link(path, signal: 'top.tx', t: '5ms'));
      expect(outcome.timeClamped, isTrue);
      final tab = h.activeTab();
      expect(tab.read(cursorStateProvider).primaryCursorTime, 60000);
      final view = _layOut(tab);
      // 4th change before 60000 is 59920 and none after: reach 80, so 200
      // ticks, moved left to end at 60000.
      expect(view.visibleStartTime, 59800);
      expect(view.visibleEndTime, 60000);
    });

    test('a link with no signal opens on a twentieth of the trace', () async {
      final h = await _harness();
      final path = _longTrace(h);
      await h.open(_link(path, t: '30000'));
      final view = _layOut(h.activeTab());
      // 60000 / 20 = 3000 ticks around 30000.
      expect(view.visibleStartTime, 28500);
      expect(view.visibleEndTime, 31500);
    });
  });

  group('inbox', () {
    test('holds links until ready, then handles them in turn', () async {
      final handled = <String>[];
      final inbox = WaveCruxLinkInbox((raw) async => handled.add(raw))
        ..add('a');
      await Future<void>.delayed(Duration.zero);
      expect(handled, isEmpty);
      inbox.markReady();
      await Future<void>.delayed(Duration.zero);
      expect(handled, ['a']);
    });

    test('keeps only the newest link while one is in progress', () async {
      final handled = <String>[];
      final gate = Completer<void>();
      WaveCruxLinkInbox((raw) async {
          handled.add(raw);
          if (raw == 'first') await gate.future;
        })
        ..markReady()
        ..add('first')
        ..add('second')
        ..add('third')
        ..add('fourth');
      await Future<void>.delayed(Duration.zero);
      expect(handled, ['first']);
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(handled, ['first', 'fourth']);
    });

    test('a handler that throws does not stop the next link', () async {
      final handled = <String>[];
      final inbox =
          WaveCruxLinkInbox((raw) async {
              handled.add(raw);
              throw StateError('boom');
            })
            ..markReady()
            ..add('a');
      await Future<void>.delayed(Duration.zero);
      inbox.add('b');
      await Future<void>.delayed(Duration.zero);
      expect(handled, ['a', 'b']);
    });
  });

  // The release plan's second measure: links opened through the URL handler.
  // One `link.opened` per link the handler finishes, with the link's form,
  // its outcome and whether the user was asked; never the path, the signal or
  // the time. The expected values are the fix request's vocabulary.
  group('link.opened', () {
    test('a new file confirmed and opened counts once, as confirmed', () async {
      final h = await _harness();
      final path = _copy(h);
      await h.open(_link(path));
      expect(h.telemetry.links, [
        {'form': 'file', 'outcome': 'opened', 'confirmed': true},
      ]);
    });

    test('a file opened before is not confirmed; the form follows the '
        'link', () async {
      final h = await _harness();
      final path = _copy(h);
      h.root.read(recentFiles.provider.notifier).markOpened(path);
      await h.open(_link(path, signal: 'top.clk', t: '20ns'));
      await h.open(_link(path, t: '30'));
      // An unknown signal still opens the file, and is still a signal link.
      await h.open(_link(path, signal: 'top.nope'));
      expect(h.telemetry.links, [
        {'form': 'signal', 'outcome': 'opened', 'confirmed': false},
        {'form': 'place', 'outcome': 'opened', 'confirmed': false},
        {'form': 'signal', 'outcome': 'opened', 'confirmed': false},
      ]);
    });

    test('a declined confirmation counts as declined', () async {
      final h = await _harness();
      final path = _copy(h);
      h.answer = false;
      await h.open(_link(path, signal: 'top.clk'));
      expect(h.telemetry.links, [
        {'form': 'signal', 'outcome': 'declined', 'confirmed': true},
      ]);
    });

    test('refusals count as refused, and never carry the link', () async {
      final h = await _harness();
      await h.open('wavecrux://run?file=/x.vcd');
      await h.open('wavecrux://open?file=sim/dump.vcd');
      await h.open(_link(p.join(h.dir.path, 'gone.vcd'), t: '5ns'));
      final script = p.join(h.dir.path, 'run.sh');
      File(script).writeAsStringSync('echo hi');
      await h.open(_link(script, signal: 'top.clk'));
      expect(h.telemetry.links, [
        {'form': 'invalid', 'outcome': 'refused', 'confirmed': false},
        {'form': 'file', 'outcome': 'refused', 'confirmed': false},
        {'form': 'place', 'outcome': 'refused', 'confirmed': false},
        {'form': 'signal', 'outcome': 'refused', 'confirmed': false},
      ]);
      for (final e in h.telemetry.events) {
        for (final v in e.properties.values) {
          if (v is! String) continue;
          expect(v, isNot(contains('/')));
          expect(v, isNot(contains('gone')));
          expect(v, isNot(contains('clk')));
        }
      }
    });

    test('a file swapped after the confirmation is refused, as '
        'confirmed', () async {
      final h = await _harness();
      final path = _copy(h);
      await openWaveCruxLink(
        h.root,
        _link(path),
        confirm: (asked) async {
          File(asked).deleteSync();
          return true;
        },
      );
      expect(h.telemetry.links, [
        {'form': 'file', 'outcome': 'refused', 'confirmed': true},
      ]);
    });

    test('a file that does not read counts as failed', () async {
      final h = await _harness();
      final path = _copy(h, _unreadable);
      final outcome = await h.open(_link(path));
      expect(outcome.failure, WaveCruxLinkFailure.loadFailed);
      expect(h.telemetry.links, [
        {'form': 'file', 'outcome': 'failed', 'confirmed': true},
      ]);
    });

    test('a link that never reaches the handler is not counted', () async {
      final h = await _harness();
      final path = _copy(h);
      h.root.read(recentFiles.provider.notifier).markOpened(path);
      final first = Completer<bool>();
      final inbox = WaveCruxLinkInbox(
        (raw) => openWaveCruxLink(
          h.root,
          raw,
          confirm: (_) =>
              first.isCompleted ? Future.syncValue(true) : first.future,
        ),
      )..add(_link(path));
      // Not ready: held, not handled.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(h.telemetry.links, isEmpty);

      // A burst while one link is in hand: only the newest is handled.
      final other = _copy(h, 'other.vcd');
      inbox
        ..add(_link(other))
        ..markReady()
        ..add(_link(path, signal: 'top.rst'))
        ..add(_link(path, t: '10'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      first.complete(true);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(h.telemetry.links, [
        {'form': 'file', 'outcome': 'opened', 'confirmed': true},
        {'form': 'place', 'outcome': 'opened', 'confirmed': false},
      ]);
    });
  });

  // The event follows the same gate as every other: nothing during the beta,
  // nothing without consent. The network is a client that records every
  // request, and the only way an event leaves the process is through it.
  group('link.opened sends nothing the gate does not allow', () {
    Future<({_Harness h, List<http.Request> requests})> gated(
      List<Override> gate,
    ) async {
      final requests = <http.Request>[];
      final h = await _harness(
        recordTelemetry: false,
        extra: [
          telemetryHttpClientProvider.overrideWithValue(
            MockClient((request) async {
              requests.add(request);
              return http.Response('{}', 202);
            }),
          ),
          ...gate,
        ],
      );
      return (h: h, requests: requests);
    }

    test('the gate opens in this fixture when nothing closes it', () async {
      // Guards the two tests below: they must fail for their reason only.
      final g = await gated([
        telemetryBetaPeriodProvider.overrideWithValue(false),
        telemetryPolicyProvider.overrideWithValue(TelemetryPolicy.allow),
      ]);
      expect(g.h.root.read(telemetryGateProvider), TelemetryGate.open);
      expect(
        g.h.root.read(telemetryServiceProvider),
        isA<LiveTelemetryService>(),
      );
    });

    test('during the beta, even under an allow policy', () async {
      final g = await gated([
        telemetryBetaPeriodProvider.overrideWithValue(true),
        telemetryPolicyProvider.overrideWithValue(TelemetryPolicy.allow),
      ]);
      final path = _copy(g.h);
      final outcome = await g.h.open(_link(path, signal: 'top.clk'));
      expect(outcome.opened, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(g.h.root.read(telemetryGateProvider), TelemetryGate.closed);
      expect(g.requests, isEmpty);
    });

    test('after the beta, without consent', () async {
      final g = await gated([
        telemetryBetaPeriodProvider.overrideWithValue(false),
      ]);
      final path = _copy(g.h);
      final outcome = await g.h.open(_link(path, signal: 'top.clk'));
      expect(outcome.opened, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        g.h.root.read(telemetryGateProvider),
        isNot(TelemetryGate.open),
      );
      expect(g.requests, isEmpty);
    });
  });
}

/// A per-tab source that opens the real VCD with the production streaming
/// reader, so the file the link names is the bytes that are parsed.
class _RealVcdSourceNotifier extends WaveformSourceNotifier {
  @override
  AsyncValue<WaveformDataSource?> build() =>
      const AsyncData<WaveformDataSource?>(null);

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    currentFilePath = path;
    // A reader failure on demand, for the handler's `loadFailed` path.
    if (p.basename(path) == _unreadable) {
      throw FileSystemException('cannot read', path);
    }
    final source = StreamingVcdService();
    await source.openFile(path);
    await source.streamEndedFuture;
    addTearDown(source.close);
    state = AsyncData(source);
  }
}
