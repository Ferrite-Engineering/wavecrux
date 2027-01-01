// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/services/links/wavecrux_link_handler.dart';

import '../../helpers/never_loaded_tab_harness.dart';

/// A link to a file whose tab is in the workspace but was never loaded (a tab
/// restored at launch, or one the crash guard held back) loads that tab as
/// File > Open's dedupe does: its sidecar when the workspace kept one, else a
/// new session offered the organization's session template, and only then
/// adds the link's signal. When the link brings such a tab to the front, the
/// deferred-load listener is already loading it, and the link waits for that
/// load: the tab is opened once.
///
/// Expected values: the sidecar and the template are written by the test
/// (`top.rst` with the cursor at 40, and `top.clk` with the value column off);
/// the fixture's signals are those of `scalar_basics.vcd`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String link(String file, {String? signal}) {
    final query = [
      'file=${Uri.encodeComponent(file)}',
      if (signal != null) 'signal=${Uri.encodeComponent(signal)}',
    ].join('&');
    return 'wavecrux://open?$query';
  }

  Future<NeverLoadedTabHarness> withTemplate() =>
      NeverLoadedTabHarness.create(orgTemplate: true);

  Future<WaveCruxLinkOutcome> open(NeverLoadedTabHarness h, String raw) =>
      openWaveCruxLink(h.root, raw, confirm: (_) async => true);

  group('a never-loaded tab that is already active', () {
    // Making an active tab active again changes nothing the deferred-load
    // listener sees, so the link loads the tab itself.
    test('with a sidecar comes back as its saved session, and the link adds '
        'its signal on top', () async {
      final h = await withTemplate();
      final path = h.copyFixture('dump.vcd');
      final id = await h.addUnloadedTab(path);
      h.writeSidecar(id, source: path, signal: 'top.rst', cursor: 40);

      final outcome = await open(h, link(path, signal: 'top.data'));

      expect(outcome.opened, isTrue);
      expect(outcome.openedTab, isFalse);
      expect(h.activeId, id);
      expect(h.shown(id), ['top.rst', 'top.data']);
      expect(h.cursor(id), 40);
      expect(
        h.tab(id).read(panelLayoutProvider).valueColumnVisible,
        isTrue,
        reason: 'a saved session is never laid over with the template',
      );
      expect(h.opens, [path]);
    });

    test('without a sidecar gets the template, and the link adds its signal '
        'on top', () async {
      final h = await withTemplate();
      final path = h.copyFixture('dump.vcd');
      final id = await h.addUnloadedTab(path);

      final outcome = await open(h, link(path, signal: 'top.data'));

      expect(outcome.opened, isTrue);
      expect(h.shown(id), ['top.clk', 'top.data']);
      expect(h.tab(id).read(panelLayoutProvider).valueColumnVisible, isFalse);
      expect(h.tab(id).read(sessionProvider), isNull);
      expect(h.opens, [path]);
    });
  });

  group('a restored tab the link brings to the front', () {
    // The focus makes the tab active, which starts the deferred-load
    // listener's load. The link must not start a second one on the same tab.
    test('with a sidecar is restored once, and the link adds its signal on '
        'top', () async {
      final h = await withTemplate();
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      h.writeSidecar(restored, source: path, signal: 'top.rst', cursor: 40);
      final other = h.copyFixture('other.vcd');
      await h.addLoadedTab(other);
      expect(h.activeId, isNot(restored));
      h.listenAsDeferredLoad({restored: path});

      final outcome = await open(h, link(path, signal: 'top.data'));
      await pumpEventQueue();

      expect(outcome.opened, isTrue);
      expect(h.activeId, restored);
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.workspace.asked, hasLength(1), reason: 'one load of the tab');
      expect(h.shown(restored), ['top.rst', 'top.data']);
      expect(h.cursor(restored), 40);
      expect(h.tabCount, 2);
    });

    test('without a sidecar gets the template once, and the link adds its '
        'signal on top', () async {
      final h = await withTemplate();
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      await h.addLoadedTab(h.copyFixture('other.vcd'));
      h.listenAsDeferredLoad({restored: path});

      final outcome = await open(h, link(path, signal: 'top.data'));
      await pumpEventQueue();

      expect(outcome.opened, isTrue);
      expect(h.root.read(activeTabIdProvider), restored);
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.workspace.asked, hasLength(1), reason: 'one load of the tab');
      expect(h.shown(restored), ['top.clk', 'top.data']);
    });

    test('a link that arrives while the listener is loading the tab waits '
        'for that load', () async {
      // The user clicked the tab a moment ago, and its load is still running
      // when the link comes in.
      final h = await withTemplate();
      final path = h.copyFixture('dump.vcd');
      final restored = await h.addUnloadedTab(path);
      h.writeSidecar(restored, source: path, signal: 'top.rst', cursor: 40);
      await h.addLoadedTab(h.copyFixture('other.vcd'));
      h.listenAsDeferredLoad({restored: path});
      final hold = h.workspace.hold = Completer<void>();
      h.root.read(activeTabIdProvider.notifier).activate(restored);
      await pumpEventQueue();
      expect(h.workspace.asked, [restored.value], reason: 'the load started');

      final pending = open(h, link(path, signal: 'top.data'));
      await pumpEventQueue();
      hold.complete();
      final outcome = await pending;
      await pumpEventQueue();

      expect(outcome.opened, isTrue);
      expect(h.workspace.asked, [restored.value], reason: 'and no other did');
      expect(h.opens.where((o) => o == path), hasLength(1));
      expect(h.workspace.asked, hasLength(1), reason: 'one load of the tab');
      expect(h.shown(restored), ['top.rst', 'top.data']);
      expect(h.cursor(restored), 40);
    });
  });
}
