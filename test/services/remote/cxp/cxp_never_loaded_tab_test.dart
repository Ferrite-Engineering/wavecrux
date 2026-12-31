// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpHandlerResult;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';

import '../../../helpers/never_loaded_tab_harness.dart';

/// A "Debug in WaveCrux" hand-off (`request_highlight` with the trace as a
/// `source`, its suggested signals stashed by the `notify_selection` ahead of
/// it) naming a trace whose tab is in the workspace but was never loaded.
///
/// The tab is loaded as File > Open's dedupe loads it: its sidecar when the
/// workspace kept one (the user's saved session, whose rows stay as they
/// are), else a new session offered the organization's session template, and
/// then the suggested signals go on top of the template as they do on a new
/// tab. When the hand-off brings such a tab to the front, the deferred-load
/// listener is already loading it, and the hand-off waits for that load: the
/// trace is opened once.
///
/// Expected values: the sidecar and the template are written by the test
/// (`top.rst` with the cursor at 40, and `top.clk` with the value column off);
/// the fixture's signals are those of `scalar_basics.vcd`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final refProvider = Provider<Ref>((ref) => ref);

  /// The hand-off: the suggested signals, then the highlight.
  Future<CruxCxpHandlerResult> handOff(
    NeverLoadedTabHarness h,
    String path, {
    List<String> suggested = const ['top.data'],
  }) {
    h.root.read(cxpSuggestedSignalsProvider.notifier).set(suggested);
    return dispatchCxpHighlight(
      h.root.read(refProvider),
      ElementId(kind: ElementKind.source, path: path),
    );
  }

  group('a never-loaded tab that is already active', () {
    test('with a sidecar comes back as its saved session and keeps its '
        'rows', () async {
      final h = await NeverLoadedTabHarness.create(orgTemplate: true);
      final path = h.copyFixture('dump.vcd');
      final id = await h.addUnloadedTab(path);
      h.writeSidecar(id, source: path, signal: 'top.rst', cursor: 40);

      final result = await handOff(h, path);

      expect(result.honored, isTrue);
      expect(h.activeId, id);
      expect(h.shown(id), ['top.rst']);
      expect(h.cursor(id), 40);
      expect(h.tab(id).read(panelLayoutProvider).valueColumnVisible, isTrue);
      expect(h.opens, [path]);
      expect(
        h.root.read(cxpSuggestedSignalsProvider.notifier).take(),
        isEmpty,
        reason: "the hand-off's hints do not leak into a later one",
      );
    });

    test('without a sidecar gets the template, and the suggested signals go '
        'on top of it', () async {
      final h = await NeverLoadedTabHarness.create(orgTemplate: true);
      final path = h.copyFixture('dump.vcd');
      final id = await h.addUnloadedTab(path);

      final result = await handOff(h, path);

      expect(result.honored, isTrue);
      expect(h.shown(id), ['top.clk', 'top.data']);
      expect(h.tab(id).read(panelLayoutProvider).valueColumnVisible, isFalse);
      expect(h.opens, [path]);
    });
  });

  group('a restored tab the hand-off brings to the front', () {
    test('with a sidecar is restored once and keeps its rows', () async {
      final h = await NeverLoadedTabHarness.create(orgTemplate: true);
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      h.writeSidecar(restored, source: path, signal: 'top.rst', cursor: 40);
      await h.addLoadedTab(h.copyFixture('other.vcd'));
      expect(h.activeId, isNot(restored));
      h.listenAsDeferredLoad({restored: path});

      final result = await handOff(h, path);
      await pumpEventQueue();

      expect(result.honored, isTrue);
      expect(h.activeId, restored);
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.workspace.asked, hasLength(1), reason: 'one load of the tab');
      expect(h.shown(restored), ['top.rst']);
      expect(h.cursor(restored), 40);
    });

    test('without a sidecar gets the template once, and the suggested '
        'signals go on top of it', () async {
      final h = await NeverLoadedTabHarness.create(orgTemplate: true);
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      await h.addLoadedTab(h.copyFixture('other.vcd'));
      h.listenAsDeferredLoad({restored: path});

      final result = await handOff(h, path);
      await pumpEventQueue();

      expect(result.honored, isTrue);
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.workspace.asked, hasLength(1), reason: 'one load of the tab');
      expect(h.shown(restored), ['top.clk', 'top.data']);
    });

    test('a hand-off that arrives while the listener is loading the tab waits '
        'for that load', () async {
      final h = await NeverLoadedTabHarness.create(orgTemplate: true);
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      await h.addLoadedTab(h.copyFixture('other.vcd'));
      h.listenAsDeferredLoad({restored: path});
      final hold = h.workspace.hold = Completer<void>();
      h.root.read(activeTabIdProvider.notifier).activate(restored);
      await pumpEventQueue();
      expect(h.workspace.asked, [restored.value], reason: 'the load started');

      final pending = handOff(h, path);
      await pumpEventQueue();
      hold.complete();
      final result = await pending;
      await pumpEventQueue();

      expect(result.honored, isTrue);
      expect(h.workspace.asked, [restored.value], reason: 'and no other did');
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.shown(restored), ['top.clk', 'top.data']);
    });

    test("a hand-off that arrives while the listener's load is opening the "
        'file learns from that load that the tab is a new session', () async {
      // Past the sidecar lookup, the tab's source is loading. Waiting for the
      // source alone would not say whether the load gave the tab a new
      // session, and the template's row would then keep the suggested
      // signals off a tab they belong on.
      final h = await NeverLoadedTabHarness.create(orgTemplate: true);
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      await h.addLoadedTab(h.copyFixture('other.vcd'));
      h.listenAsDeferredLoad({restored: path});
      final hold = h.openGate.hold = Completer<void>();
      h.root.read(activeTabIdProvider.notifier).activate(restored);
      await pumpEventQueue();
      expect(
        h.tab(restored).read(waveformSourceProvider).isLoading,
        isTrue,
        reason: "the listener's load is opening the file",
      );

      final pending = handOff(h, path);
      await pumpEventQueue();
      hold.complete();
      final result = await pending;
      await pumpEventQueue();

      expect(result.honored, isTrue);
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.workspace.asked, hasLength(1), reason: 'one load of the tab');
      expect(h.shown(restored), ['top.clk', 'top.data']);
    });
  });
}
