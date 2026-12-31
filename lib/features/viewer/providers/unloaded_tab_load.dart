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
/// Two places load such a tab, and before this file each carried its own copy
/// of that order: the deferred-load listener in `app.dart` (a restored tab
/// becoming active) and `_refreshFocusedExistingTab` in
/// `viewer_screen_file_io.dart` (File > Open, the command line or Open With
/// naming a never-loaded tab that is already active, which changes nothing
/// the listener can see). One function, so neither can restore without the
/// sidecar or open without the seed.
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/org_session_template_seed.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';

/// Loads [tab], a tab already in the workspace whose waveform was never
/// loaded, from [path].
///
/// When the workspace keeps a sidecar for the tab, the sidecar is restored and
/// nothing else happens. Otherwise [path] is opened as a new session and the
/// tab is offered the organization's session template
/// ([seedOrgSessionTemplateLogging]), whose own guards still decide: a failed
/// open, a saved session or a tab already offered it seeds nothing.
///
/// A sidecar that cannot be found or read falls through to the plain open, as
/// both callers always did. An error from the open itself reaches the caller.
///
/// [tab] is the tab's own container; the tab id comes from it, so the sidecar
/// looked up is always this tab's.
Future<void> loadUnloadedTab(ProviderContainer tab, String path) async {
  try {
    final sidecar = await tab
        .read(workspaceServiceProvider)
        .sidecarPathFor(tab.read(tabIdProvider).value);
    if (sidecar != null && File(sidecar).existsSync()) {
      await tab.read(sessionProvider.notifier).loadFromPath(sidecar);
      return;
    }
  } on Object {
    // No sidecar to restore: open the file as a new session below.
  }
  await tab.read(waveformSourceProvider.notifier).openFile(path);
  // Reaching here means the sidecar branch did not return: this tab has a new
  // session.
  await seedOrgSessionTemplateLogging(tab);
}
