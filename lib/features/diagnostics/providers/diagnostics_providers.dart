// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';

part 'diagnostics_providers.g.dart';

/// Whether the build mode alone turns the diagnostics surfaces on: true in
/// debug and profile builds, false in release.
///
/// A provider rather than a bare `kReleaseMode` check so a test, which
/// always runs in debug mode, can take the release path.
@Riverpod(keepAlive: true)
bool diagnosticsForcedByBuildMode(Ref ref) => !kReleaseMode;

/// Whether the diagnostics surfaces (Tab Diagnostics drawer, App Diagnostics
/// dialog, Pane Render Stats popover) are currently accessible.
///
/// Always in debug and profile builds, where someone is investigating the
/// app itself. In a release build, only once the user turns on Settings >
/// General > Enable diagnostics, which is off by default: the same
/// release-build opt-in LintCrux, NetCrux and SimCrux have. While the
/// settings are still loading the answer is false.
///
/// Toolbar / menu / command-palette / drawer entries gate visibility on
/// this provider rather than checking `kDebugMode` directly so the rule
/// lives in one place (see `docs/ARCHITECTURE.md` §8.8).
@Riverpod(keepAlive: true)
bool diagnosticsEnabled(Ref ref) {
  if (ref.watch(diagnosticsForcedByBuildModeProvider)) return true;
  return ref.watch(appSettingsProvider).value?.diagnosticsEnabled ?? false;
}
