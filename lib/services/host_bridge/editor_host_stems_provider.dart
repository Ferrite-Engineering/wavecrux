// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'editor_host_stems_provider.g.dart';

/// How many times the editor host has asked this build to open the Generate
/// RTL Stems dialog.
///
/// A counter rather than a flag so two requests in a row are two changes: the
/// viewer screen `ref.listen`s to it and opens the dialog on every change,
/// and a flag that stayed `true` after the first request would swallow the
/// second. The bridge cannot open the dialog itself, because opening a dialog
/// needs a `BuildContext` and the bridge lives at the root container; this is
/// the same split `editorHostSessionProvider` uses.
@Riverpod(keepAlive: true)
class EditorHostStemsDialogRequests extends _$EditorHostStemsDialogRequests {
  @override
  int build() => 0;

  /// Records one request from the host.
  void request() => state = state + 1;
}
