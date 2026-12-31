// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpHandlerResult;
import 'package:crux_material/crux_material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/core/router.dart' show rootScaffoldMessengerKey;
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/waveform/wellen_provider.dart';
import 'package:wavecrux/services/waveform_geom/time_mapper.dart';

import '../../../helpers/in_memory_workspace_service.dart';
import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// **The SimCrux → WaveCrux formal hand-off, end to end, from real traces.**
///
/// What SimCrux sends for a counterexample or a cover (CXP §9.9.3): one
/// `request_highlight` whose element is the trace as a `source`, with a
/// `formal.trace_step` coordinate naming the solver's step, and for an
/// equivalence trace the `formal.eqy.*` scope keys in the metadata. This
/// drives the production entry point, [dispatchCxpHighlight], over the real
/// workspace, tab container manager and the native reader the app opens files
/// with.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!requireWellenFfiLibrary('Formal counterexample hand-off')) return;

  final captured = p.join(
    Directory.current.path,
    'test',
    'fixtures',
    'formal',
    'captured',
  );
  final handshake = p.join(
    captured,
    'sby/handshake_imm/captured/prove_bug/engine_0/trace.vcd',
  );
  final eqy = p.join(
    captured,
    'eqy/captured/alu_fail/strategies/alu.z/sby/trace.vcd',
  );

  CxpStreamCoordinate formalStep(int k, {String? mode}) => CxpStreamCoordinate(
    streamId: CxpStreamCoordinate.formalTraceStepStreamId,
    sequenceIndex: k,
    attributes: <String, String>{
      CxpStreamCoordinate.formalVerdictAttribute: 'FAIL',
      CxpStreamCoordinate.formalPropertyKindAttribute: 'assert',
      CxpStreamCoordinate.formalModeAttribute: ?mode,
    },
  );

  testWidgets('a counterexample lands the cursor on the reported step and '
      'says so', (tester) async {
    final announced = _captureAnnouncements(tester);
    await _pumpMessenger(tester);
    final harness = await _handOff(
      tester,
      handshake,
      coordinate: formalStep(6),
    );
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, isNull);
    // Step 6 is the sample at time 60 (smt_step 6 in the file).
    expect(harness.cursorTime, 60);
    await tester.pump();
    expect(announced, ['Formal trace opened. Cursor at step 6.']);
  });

  testWidgets('a replayed fixture is labelled as one', (tester) async {
    final announced = _captureAnnouncements(tester);
    await _pumpMessenger(tester);
    await _handOff(tester, handshake, coordinate: formalStep(6, mode: 'demo'));
    await tester.pump();
    expect(announced, [
      'Formal trace opened from a replayed demo fixture. Cursor at step 6.',
    ]);
  });

  testWidgets('a step the trace cannot place is declined with a reason, the '
      'element still honoured', (tester) async {
    final announced = _captureAnnouncements(tester);
    await _pumpMessenger(tester);
    final dir = Directory.systemTemp.createTempSync('formal_handoff_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final uneven = File(p.join(dir.path, 'uneven.vcd'))
      ..writeAsStringSync(_unevenTrace);
    final harness = await _handOff(
      tester,
      uneven.path,
      coordinate: formalStep(1),
    );
    expect(harness.result.honored, isTrue, reason: 'the trace opened');
    expect(harness.result.reason, contains('not evenly spaced'));
    expect(harness.cursorTime, isNull);
    await tester.pump();
    const declined =
        'Formal trace opened. The step could not be placed on this trace, so '
        'the cursor did not move.';
    expect(announced, [declined]);
  });

  testWidgets('no coordinate (a multi-clock trace, whose producer omits it) '
      'opens the trace and moves nothing', (tester) async {
    final announced = _captureAnnouncements(tester);
    await _pumpMessenger(tester);
    final harness = await _handOff(tester, handshake);
    expect(harness.result, CruxCxpHandlerResult.ok);
    expect(harness.cursorTime, isNull);
    await tester.pump();
    expect(announced, isEmpty);
  });

  testWidgets('an EQY trace opens with the miter outputs first and gold and '
      'gate as a pair, at the failing step', (tester) async {
    final harness = await _handOff(
      tester,
      eqy,
      coordinate: formalStep(1),
      metadata: const <String, Object?>{
        cxpFormalEqyGoldScopeMetadataKey: 'gold',
        cxpFormalEqyGateScopeMetadataKey: 'gate',
        cxpFormalPropertyKindMetadataKey: 'assert',
      },
    );
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, isNull);
    expect(harness.cursorTime, 10);

    final entries = harness.tab.read(signalGroupsProvider).entries;
    final groups = [
      for (final e in entries)
        if (e.kind == SignalEntryKind.group) e.groupName,
    ];
    expect(groups, ['miter.gold', 'miter.gate']);
    final firstGroup = entries.indexWhere(
      (e) => e.kind == SignalEntryKind.group,
    );
    expect(firstGroup, 10, reason: 'the ten miter outputs come first');
    expect(
      entries.take(firstGroup).every((e) => e.signalPath!.contains('__po_z')),
      isTrue,
    );
  });

  testWidgets('without the EQY keys the same trace opens unarranged', (
    tester,
  ) async {
    final harness = await _handOff(tester, eqy, coordinate: formalStep(1));
    expect(harness.result.honored, isTrue);
    expect(
      harness.tab
          .read(signalGroupsProvider)
          .entries
          .where((e) => e.kind == SignalEntryKind.group),
      isEmpty,
    );
  });

  // SimCrux's "Cross-probe to > WaveCrux" sends the trace, its coordinate and
  // the `formal.` keys, and no list of signals to show ("Debug in WaveCrux"
  // sends one first). The tab it opened had the cursor on the failing step and
  // an empty canvas.
  testWidgets('a formal trace sent without signals to show opens with its '
      'signals on the canvas', (tester) async {
    final harness = await _handOff(
      tester,
      handshake,
      coordinate: formalStep(6),
      metadata: const <String, Object?>{
        cxpFormalPropertyKindMetadataKey: 'assert',
      },
    );
    expect(harness.result.honored, isTrue);
    expect(harness.cursorTime, 60);
    final paths = [
      for (final e in harness.tab.read(signalGroupsProvider).entries)
        e.signalPath,
    ];
    expect(paths, isNotEmpty, reason: 'the canvas is not empty');
    expect(paths, contains('handshake_imm.req'));
  });

  testWidgets('formal metadata alone, with no coordinate, also fills the '
      'canvas', (tester) async {
    final harness = await _handOff(
      tester,
      handshake,
      metadata: const <String, Object?>{
        cxpFormalPropertyKindMetadataKey: 'assert',
      },
    );
    expect(
      harness.tab.read(signalGroupsProvider).entries,
      isNotEmpty,
    );
  });

  testWidgets('a trace that is not formal is not filled in: it opens with an '
      'empty canvas as before', (tester) async {
    final harness = await _handOff(tester, handshake);
    expect(harness.tab.read(signalGroupsProvider).entries, isEmpty);
  });

  testWidgets('suggested signals are what a formal trace shows when it was '
      'sent with them, not everything', (tester) async {
    final harness = await _handOff(
      tester,
      handshake,
      coordinate: formalStep(6),
      suggested: const ['handshake_imm.req'],
    );
    final paths = [
      for (final e in harness.tab.read(signalGroupsProvider).entries)
        e.signalPath,
    ];
    expect(paths, ['handshake_imm.req']);
  });

  group("the organization's session template", () {
    // The template lists `handshake_imm.ack` and turns the value column off;
    // a tab a hand-off opens does neither on its own.
    late String template;
    setUp(() {
      final dir = Directory.systemTemp.createTempSync('cxp_org_template_');
      addTearDown(() => dir.deleteSync(recursive: true));
      template = p.join(dir.path, 'house.wavecrux');
      File(template).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'version': 1,
          'panels': <String, Object?>{'valueColumn': false},
          'signals': <Object?>[
            <String, Object?>{
              'kind': 'signal',
              'ref': 'stale',
              'path': 'handshake_imm.ack',
              'name': 'ack',
            },
          ],
        }),
      );
    });

    List<String?> shown(ProviderContainer tab) => [
      for (final e in tab.read(signalGroupsProvider).entries) e.signalPath,
    ];

    testWidgets('a hand-off that opens a new tab seeds it before its signals '
        'go in, so the signal it highlights stays', (tester) async {
      // The template replaces the signal list. Seeded after the hand-off adds
      // and selects its signal, it would drop the row the peer asked for.
      final harness = await _handOff(
        tester,
        handshake,
        suggested: const ['handshake_imm.req'],
        orgTemplate: template,
      );
      expect(harness.result.honored, isTrue);
      expect(shown(harness.tab), ['handshake_imm.ack', 'handshake_imm.req']);
      expect(
        harness.tab.read(selectedVariablesProvider),
        contains('handshake_imm.req'),
      );
      expect(
        harness.tab.read(panelLayoutProvider).valueColumnVisible,
        isFalse,
      );
    });

    testWidgets('a second hand-off into the tab it opened does not replay the '
        'template', (tester) async {
      final harness = await _handOff(
        tester,
        handshake,
        orgTemplate: template,
        beforeFollow: (tab) async {
          tab
              .read(panelLayoutProvider.notifier)
              .setValueColumnVisible(visible: true);
        },
        follow: _FollowUp(
          ElementId(kind: ElementKind.source, path: handshake),
          const <String, Object?>{},
        ),
      );
      expect(harness.openTabCount, 1);
      expect(shown(harness.tab), ['handshake_imm.ack']);
      expect(harness.tab.read(panelLayoutProvider).valueColumnVisible, isTrue);
    });
  });

  testWidgets('a cross-probe of a trace that is already open brings that tab '
      'forward and moves its cursor, with no second tab', (tester) async {
    final trace = ElementId(kind: ElementKind.source, path: handshake);
    late List<String?> before;
    final harness = await _handOff(
      tester,
      handshake,
      // "Debug in WaveCrux" first: the trace and the signals to show.
      suggested: const ['handshake_imm.*'],
      beforeFollow: (tab) async {
        before = [
          for (final e in tab.read(signalGroupsProvider).entries) e.signalPath,
        ];
      },
      // Then the cross-probe of the same row.
      follow: _FollowUp(trace, const <String, Object?>{
        cxpFormalPropertyKindMetadataKey: 'assert',
      }, formalStep(6)),
    );
    expect(harness.result.honored, isTrue);
    expect(harness.openTabCount, 1, reason: 'no duplicate tab');
    expect(harness.cursorTime, 60);
    expect(before, isNotEmpty);
    expect(
      [
        for (final e in harness.tab.read(signalGroupsProvider).entries)
          e.signalPath,
      ],
      before,
      reason: 'the tab keeps the signals it had',
    );
  });

  testWidgets('a second tab of another trace is still opened beside the '
      'first', (tester) async {
    final harness = await _handOff(
      tester,
      handshake,
      follow: _FollowUp(
        ElementId(kind: ElementKind.source, path: eqy),
        const <String, Object?>{},
        formalStep(1),
      ),
    );
    expect(harness.openTabCount, 2);
  });

  testWidgets('a tab the user arranged is not refilled by a second '
      'cross-probe', (tester) async {
    final trace = ElementId(kind: ElementKind.source, path: handshake);
    late int arranged;
    final harness = await _handOff(
      tester,
      handshake,
      coordinate: formalStep(6),
      beforeFollow: (tab) async {
        tab.read(signalGroupsProvider.notifier).removeSignal(0);
        arranged = tab.read(signalGroupsProvider).entries.length;
      },
      follow: _FollowUp(trace, const <String, Object?>{}, formalStep(6)),
    );
    expect(harness.openTabCount, 1);
    expect(harness.tab.read(signalGroupsProvider).entries, hasLength(arranged));
  });

  testWidgets('hints left unused by a hand-off into an open tab do not leak '
      'into the next trace opened', (tester) async {
    final trace = ElementId(kind: ElementKind.source, path: handshake);
    final harness = await _handOff(
      tester,
      handshake,
      coordinate: formalStep(6),
      follow: _FollowUp(trace, const <String, Object?>{}, formalStep(6)),
      // Hints stashed for the second request, which opens nothing new.
      suggestedBeforeFollow: const ['handshake_imm.req'],
    );
    expect(
      harness.stashedSuggestions,
      isEmpty,
      reason: 'the stash is emptied even when it was not used',
    );
  });

  // CXP §9.3.2: a signal highlight may carry `crux.time_ps`, and when it also
  // carries a coordinate the coordinate is the more specific request and wins
  // the cursor.
  const req = ElementId(kind: ElementKind.signal, path: 'handshake_imm.req');

  testWidgets('a signal highlight with a time moves the cursor to it in the '
      'real trace', (tester) async {
    await _pumpMessenger(tester);
    final harness = await _handOff(
      tester,
      handshake,
      follow: const _FollowUp(req, <String, Object?>{'crux.time_ps': 20000}),
    );
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, isNull);
    // The trace declares a 1 ns timescale: 20000 ps is the sample at 20.
    expect(harness.cursorTime, 20);
  });

  testWidgets('when a coordinate rides with the time, the coordinate wins the '
      'cursor', (tester) async {
    await _pumpMessenger(tester);
    final harness = await _handOff(
      tester,
      handshake,
      follow: _FollowUp(
        req,
        const <String, Object?>{'crux.time_ps': 20000},
        formalStep(6),
      ),
    );
    expect(harness.result.honored, isTrue);
    expect(harness.cursorTime, 60, reason: 'step 6 is the sample at time 60');
  });

  testWidgets('a coordinate that cannot be placed leaves the time where it '
      'put the cursor', (tester) async {
    await _pumpMessenger(tester);
    final dir = Directory.systemTemp.createTempSync('formal_time_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final uneven = File(p.join(dir.path, 'uneven.vcd'))
      ..writeAsStringSync(_unevenTrace);
    final harness = await _handOff(
      tester,
      uneven.path,
      follow: _FollowUp(
        const ElementId(kind: ElementKind.signal, path: 'top.data'),
        const <String, Object?>{'crux.time_ps': 25000},
        formalStep(1),
      ),
    );
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, contains('not evenly spaced'));
    expect(harness.cursorTime, 25);
  });

  testWidgets('a step beyond the visible range is scrolled into view, the '
      'zoom kept', (tester) async {
    await _pumpMessenger(tester);
    late TimeMapper before;
    final harness = await _handOff(
      tester,
      handshake,
      // The trace is open and zoomed to its first few ticks when the step
      // arrives: step 6 (time 60) is off-screen.
      beforeFollow: (tab) async {
        final source = tab.read(waveformSourceProvider).value!;
        tab.read(timeMapperProvider.notifier)
          ..initialize(
            startTime: source.startTime,
            endTime: source.endTime,
            viewportWidth: 100,
          )
          ..zoomIn(focalPixel: 0, factor: 10);
        before = tab.read(timeMapperProvider);
      },
      follow: _FollowUp(req, const <String, Object?>{}, formalStep(6)),
    );
    expect(before.visibleEndTime, lessThan(60), reason: 'off-screen at first');
    expect(harness.cursorTime, 60);
    final after = harness.tab.read(timeMapperProvider);
    expect(after.visibleStartTime, lessThanOrEqualTo(60));
    expect(after.visibleEndTime, greaterThanOrEqualTo(60));
    expect(
      after.visibleEndTime - after.visibleStartTime,
      before.visibleEndTime - before.visibleStartTime,
      reason: 'panning keeps the zoom',
    );
  });

  testWidgets('a property element is still declined: WaveCrux receives the '
      'trace, not the property', (tester) async {
    final harness = await _handOff(
      tester,
      handshake,
      element: const ElementId(
        kind: ElementKind.property,
        path: 'handshake_imm.sv:45',
      ),
      coordinate: formalStep(6),
    );
    expect(harness.result.honored, isFalse);
    expect(harness.result.reason, contains('does not handle'));
    expect(harness.result.reason, isNot(contains('handshake_imm')));
  });
}

/// What one hand-off produced.
class _Harness {
  _Harness(this.result, this.tab, this.root);

  final CruxCxpHandlerResult result;

  /// The app's root container.
  final ProviderContainer root;

  /// How many tabs are open.
  int get openTabCount => root.read(tabListProvider).length;

  /// What is stashed for the next trace to open.
  List<String> get stashedSuggestions =>
      root.read(cxpSuggestedSignalsProvider.notifier).take();

  /// The active tab's container after the hand-off.
  final ProviderContainer tab;

  /// The primary cursor in [tab]. Read through a subscription kept until the
  /// container goes, so the read schedules no disposal in the fake zone.
  int? get cursorTime =>
      tab.listen(cursorStateProvider, (_, _) {}).read().primaryCursorTime;
}

/// A second `request_highlight`, sent after the trace is open, whose reply
/// becomes the hand-off's result.
class _FollowUp {
  const _FollowUp(this.element, this.metadata, [this.coordinate]);

  final ElementId element;
  final Map<String, Object?> metadata;
  final CxpStreamCoordinate? coordinate;
}

/// Runs [dispatchCxpHighlight] for [element] (by default the trace at [path]
/// as a `source`), the request SimCrux sends. With [follow], then sends that
/// second request into the tab the first one opened.
Future<_Harness> _handOff(
  WidgetTester tester,
  String path, {
  ElementId? element,
  CxpStreamCoordinate? coordinate,
  Map<String, Object?> metadata = const <String, Object?>{},
  _FollowUp? follow,
  Future<void> Function(ProviderContainer tab)? beforeFollow,
  List<String> suggested = const <String>[],
  List<String> suggestedBeforeFollow = const <String>[],
  String? orgTemplate,
}) async {
  final tcm = TabContainerManager(
    extraTabOverrides: [
      waveformSourceProvider.overrideWith(_NativeTraceSourceNotifier.new),
    ],
  );
  final root = ProviderContainer(
    overrides: [
      productTelemetryConfig,
      ...testWorkspaceOverrides(),
      tabContainerManagerProvider.overrideWithValue(tcm),
      if (orgTemplate != null)
        orgSessionTemplateProvider.overrideWithValue(
          OrgResourceRef(
            resource: OrgShareResource.parse(orgTemplate)!,
            locked: false,
          ),
        ),
    ],
  );
  tcm.init(root);
  addTearDown(() {
    tcm.dispose();
    root.dispose();
  });
  final result = await tester.runAsync(() async {
    // What the `notify_selection` ahead of the highlight stashes.
    if (suggested.isNotEmpty) {
      root.read(cxpSuggestedSignalsProvider.notifier).set(suggested);
    }
    var result = await dispatchCxpHighlight(
      root.read(_refProvider),
      element ?? ElementId(kind: ElementKind.source, path: path),
      metadata,
      coordinate,
    );
    if (follow != null) {
      await beforeFollow?.call(
        tcm.containerFor(root.read(activeTabIdProvider)),
      );
      if (suggestedBeforeFollow.isNotEmpty) {
        root
            .read(cxpSuggestedSignalsProvider.notifier)
            .set(suggestedBeforeFollow);
      }
      result = await dispatchCxpHighlight(
        root.read(_refProvider),
        follow.element,
        follow.metadata,
        follow.coordinate,
      );
    }
    await root.wavecruxWorkspace.flushPendingSave();
    return result;
  });
  return _Harness(
    result!,
    tcm.containerFor(root.read(activeTabIdProvider)),
    root,
  );
}

/// Mounts the root messenger the inbound path localizes and announces
/// through. A plain Material theme has no Crux Desktop toast host, so the
/// message is announced directly, which is what the test listens for.
Future<void> _pumpMessenger(WidgetTester tester) => tester.pumpWidget(
  MaterialApp(
    scaffoldMessengerKey: rootScaffoldMessengerKey,
    localizationsDelegates: L10N.localizationsDelegates,
    supportedLocales: L10N.supportedLocales,
    home: const Scaffold(),
  ),
);

/// Every screen-reader announcement sent while the test runs.
List<String> _captureAnnouncements(WidgetTester tester) {
  final announced = <String>[];
  tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
    SystemChannels.accessibility,
    (message) async {
      if (message is Map && message['type'] == 'announce') {
        final data = message['data'];
        if (data is Map && data['message'] is String) {
          announced.add(data['message'] as String);
        }
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(
          SystemChannels.accessibility,
          null,
        ),
  );
  return announced;
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

/// A per-tab source notifier that opens the trace with the native reader the
/// app uses.
class _NativeTraceSourceNotifier extends WaveformSourceNotifier {
  @override
  AsyncValue<WaveformDataSource?> build() =>
      const AsyncData<WaveformDataSource?>(null);

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    currentFilePath = path;
    final source = WellenProvider();
    await source.openFile(path);
    addTearDown(source.close);
    state = AsyncData(source);
  }
}

const String _unevenTrace = r'''
$timescale 1ns $end
$scope module top $end
$var wire 4 a data $end
$upscope $end
$enddefinitions $end
#0
b0000 a
#10
b0001 a
#25
b0010 a
#40
b0011 a
''';
