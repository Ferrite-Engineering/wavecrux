// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/platform_utils.dart';
import 'package:wavecrux/domain/models/workspace.dart';

/// What a build that reaches waveforms on other hosts supplies to the
/// viewer: the Open Remote Waveform flow and the placeholder a remote tab
/// shows while it has no live connection.
///
/// The open core defines the seam and ships no implementation; a build with
/// a remote backend overrides [remoteWaveformHandlerProvider] and applies its
/// own licence gate inside both methods.
abstract class RemoteWaveformHandler {
  /// Const constructor for subclasses.
  const RemoteWaveformHandler();

  /// Runs Open Remote Waveform: asks for a host and a path, connects, and
  /// opens the file in a new tab.
  Future<void> open(BuildContext context);

  /// The in-flow banner above a remote tab's waveform area. It is built
  /// inside [tab]'s own provider scope, draws nothing while the tab's remote
  /// source is live, and otherwise names the file and offers Reconnect. The
  /// viewer only asks for it when `tab.payload.remote` is set.
  Widget tabBanner(WorkspaceTab tab);
}

/// The remote backend's handler, or null in a build without one (the open
/// core). The dispatcher and the viewer read it; nothing else should.
final remoteWaveformHandlerProvider = Provider<RemoteWaveformHandler?>(
  (ref) => null,
  name: 'remoteWaveformHandlerProvider',
);

/// Whether Open Remote Waveform is offered in this build's menus and
/// palette: on a desktop host only, since the remote backend runs its
/// transport as a local process.
///
/// Like the other Pro actions it is listed in the open core with its tier
/// badge, and firing it there names the tier it needs. Web and mobile hosts
/// never list it.
final remoteWaveformAvailableProvider = Provider<bool>(
  (ref) => !kIsWeb && !isMobileHostPlatform,
  name: 'remoteWaveformAvailableProvider',
);
