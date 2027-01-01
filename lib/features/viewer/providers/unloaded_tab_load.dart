// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// Loading a tab that is in the workspace but whose waveform was never loaded.
///
/// A tab restored at launch is created without loading (only the active tab's
/// content goes live, so restored tabs do not all initialize at once), and the
/// crash guard can hold back even that one. Such a tab is loaded later, the
/// first time it is needed, and the load has to do two things in order: give
/// the tab back its own saved session when the workspace kept one (its
/// sidecar), and otherwise open the file as a new session, the one moment an
/// organization's session template may seed it.
///
/// Four places load such a tab, and each used to carry its own copy of that
/// order or skip it: the deferred-load listener in `app.dart` (a restored tab
/// becoming active), `_refreshFocusedExistingTab` in
/// `viewer_screen_file_io.dart` (File > Open, the command line or Open With
/// naming a never-loaded tab that is already active, which changes nothing
/// the listener can see), and a link or a cross-probe that focuses the tab
/// ([loadFocusedTab]). One function, so none can restore without the sidecar
/// or open without the seed.
///
/// ### One load per tab
///
/// Two of those can start on the same tab at the same moment. A link that
/// focuses a restored tab that was not active makes it active, which starts
/// the listener's load, and the link then needs the tab loaded before it adds
/// its signal. Two loads on one tab share its waveform notifier and tear down
/// each other's reader (the listener's comment in `app.dart` says what that
/// does), and either one can land after the link's signal and replace it. So
/// [loadUnloadedTab] keeps the load it started for each tab, and a second
/// call while it runs gets that same load back instead of starting another.
/// Whichever caller comes first starts it; the other waits for it.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/org_session_template_seed.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';

/// How [loadUnloadedTab] loaded a tab.
enum UnloadedTabLoad {
  /// The workspace kept a sidecar for the tab, and the tab is that saved
  /// session again.
  sidecar,

  /// The tab had no sidecar: its file was opened as a new session and offered
  /// the organization's session template.
  newSession,
}

/// The load [loadUnloadedTab] has running for each tab, keyed by the tab's
/// own container. An [Expando], as `org_session_template_seed.dart` keeps its
/// claim: private to this file, gone with the container, and nothing a widget
/// reads.
final Expando<Future<UnloadedTabLoad>> _running =
    Expando<Future<UnloadedTabLoad>>('unloaded tab load');

/// How long [loadFocusedTab] waits for another open that is already loading
/// the tab before it gives up waiting and lets its caller read whatever the
/// tab holds.
///
/// Generous on purpose: a large trace can take a while to parse, and giving up
/// early reports a failure for a file that was about to open. The bound is
/// only there so a load that never finishes cannot hold a link or a
/// cross-probe forever.
const Duration kFocusedTabLoadWait = Duration(minutes: 2);

/// Loads [tab], a tab already in the workspace whose waveform was never
/// loaded, from [path], and says how.
///
/// When the workspace keeps a sidecar for the tab, the sidecar is restored and
/// nothing else happens ([UnloadedTabLoad.sidecar]). Otherwise [path] is
/// opened as a new session and the tab is offered the organization's session
/// template ([seedOrgSessionTemplateLogging]), whose own guards still decide:
/// a failed open, a saved session or a tab already offered it seeds nothing
/// ([UnloadedTabLoad.newSession]).
///
/// A sidecar that cannot be found or read falls through to the plain open, as
/// every caller always did. An error from the open itself reaches the caller.
///
/// While a load this function started for [tab] is running, another call
/// returns that load rather than starting a second one (the library comment
/// says why), whatever [path] it names: a tab holds one file.
///
/// [tab] is the tab's own container; the tab id comes from it, so the sidecar
/// looked up is always this tab's.
Future<UnloadedTabLoad> loadUnloadedTab(ProviderContainer tab, String path) {
  final running = _running[tab];
  if (running != null) return running;
  late final Future<UnloadedTabLoad> load;
  load = () async {
    try {
      return await _load(tab, path);
    } finally {
      if (identical(_running[tab], load)) _running[tab] = null;
    }
  }();
  _running[tab] = load;
  return load;
}

/// The deferred-load listener's decision, for a restored tab that has just
/// become active: when [tab]'s waveform is neither loaded nor loading, starts
/// [loadUnloadedTab] on it from [path] and returns that load; otherwise starts
/// nothing and returns null.
///
/// `app.dart`'s `_ensureTabLoaded` calls this rather than checking and loading
/// on its own, and so does the test harness that stands in for the listener,
/// so the tests that prove a link or a cross-probe loads such a tab once meet
/// the listener's real decision, not a copy of it.
Future<UnloadedTabLoad>? startDeferredTabLoad(
  ProviderContainer tab,
  String path,
) {
  final source = tab.read(waveformSourceProvider);
  // Already loaded or loading: a tab opened through the normal open flow
  // loads itself, and a link's or a cross-probe's load is its own.
  if (source.isLoading || source.value != null) return null;
  return loadUnloadedTab(tab, path);
}

Future<UnloadedTabLoad> _load(ProviderContainer tab, String path) async {
  try {
    final sidecar = await tab
        .read(workspaceServiceProvider)
        .sidecarPathFor(tab.read(tabIdProvider).value);
    if (sidecar != null && File(sidecar).existsSync()) {
      await tab.read(sessionProvider.notifier).loadFromPath(sidecar);
      return UnloadedTabLoad.sidecar;
    }
  } on Object {
    // No sidecar to restore: open the file as a new session below.
  }
  await tab.read(waveformSourceProvider.notifier).openFile(path);
  // Reaching here means the sidecar branch did not return: this tab has a new
  // session.
  await seedOrgSessionTemplateLogging(tab);
  return UnloadedTabLoad.newSession;
}

/// Makes sure [tab], a tab already in the workspace that a link or a
/// cross-probe has just focused, is loaded from [path], without ever starting
/// a second load on a tab that something is already loading.
///
/// * A load [loadUnloadedTab] is running for the tab (the deferred-load
///   listener's, when the focus made a restored tab active): waits for it and
///   returns how it loaded the tab.
/// * Another open is loading the tab (the waveform source is loading): waits
///   for it to finish, at most [wait], and returns null.
/// * The tab has its waveform: returns null and touches nothing.
/// * Nothing is loading it and it has no waveform (a restored tab that was
///   already active, so the focus changed nothing the listener sees, or one
///   whose earlier load failed): loads it through [loadUnloadedTab], its
///   sidecar or else a new session offered the template, and returns how.
///
/// The listener may start its load a moment after this call starts its own;
/// it then gets this call's load back from [loadUnloadedTab], so the tab is
/// still loaded once.
Future<UnloadedTabLoad?> loadFocusedTab(
  ProviderContainer tab,
  String path, {
  Duration wait = kFocusedTabLoadWait,
}) async {
  final running = _running[tab];
  if (running != null) return await running;
  final source = tab.read(waveformSourceProvider);
  if (source.isLoading) {
    await _settled(tab, wait);
    return null;
  }
  if (source.value != null) return null;
  return await loadUnloadedTab(tab, path);
}

/// Completes once [tab]'s waveform source is no longer loading, or after
/// [wait].
Future<void> _settled(ProviderContainer tab, Duration wait) async {
  final done = Completer<void>();
  final sub = tab.listen<AsyncValue<WaveformDataSource?>>(
    waveformSourceProvider,
    (_, next) {
      if (!next.isLoading && !done.isCompleted) done.complete();
    },
  );
  try {
    if (!sub.read().isLoading) return;
    await done.future.timeout(wait, onTimeout: () {});
  } finally {
    sub.close();
  }
}
