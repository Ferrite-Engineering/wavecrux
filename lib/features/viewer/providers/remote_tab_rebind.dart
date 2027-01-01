// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// Binding a remote tab's waveform again after its connection ended, or
/// after a launch that restored it as a placeholder.
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';

/// Where [rebindRemoteTab] took the tab's view from.
enum RemoteTabRebind {
  /// The tab still showed its view (the connection dropped under it): that
  /// view was kept.
  liveView,

  /// The tab was a placeholder and the workspace kept a sidecar for it: the
  /// saved view came back.
  sidecar,

  /// Neither: the waveform opened with a new view.
  fresh,
}

/// Binds [tab]'s waveform through [bind] and keeps what the user was
/// looking at.
///
/// [tab] is the tab's own container. [bind] puts an already connected
/// source into it, typically
/// `waveformSourceProvider.notifier.openRemote(() async => source, name)`;
/// the caller connects first, so a failure to reach the host never reaches
/// the session restore.
///
/// * The tab still holds a source (a dropped link, a stale view): its live
///   view is snapshotted and restored around the new source.
/// * It holds none and the workspace has a sidecar for it (a placeholder
///   restored at launch): the sidecar is restored around the new source.
/// * Otherwise [bind] runs alone and the tab gets a new view.
///
/// A sidecar that cannot be read falls through to the fresh bind, as the
/// local tab loader does.
Future<RemoteTabRebind> rebindRemoteTab(
  ProviderContainer tab,
  Future<void> Function() bind,
) async {
  final session = tab.read(sessionProvider.notifier);
  if (tab.read(waveformSourceProvider).value != null) {
    await session.restoreWithSource(session.snapshot(), bind);
    return RemoteTabRebind.liveView;
  }
  try {
    final sidecar = await tab
        .read(workspaceServiceProvider)
        .sidecarPathFor(tab.read(tabIdProvider).value);
    if (sidecar != null && File(sidecar).existsSync()) {
      final saved = await tab.read(sessionServiceProvider).loadSession(sidecar);
      await session.restoreWithSource(saved, bind);
      return RemoteTabRebind.sidecar;
    }
  } on Object {
    // No readable sidecar: bind with a new view below.
  }
  await bind();
  return RemoteTabRebind.fresh;
}
