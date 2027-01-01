// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/enums/device_class.dart';
import 'package:wavecrux/domain/models/workspace.dart';

/// Decision returned by [planWorkspaceRestore] — which tabs should be
/// re-opened in the workspace, and which (if any) should be parked in
/// [otherTabsFromLastSessionProvider] for one-tap reopening from the
/// empty-canvas state.
class WorkspaceRestorePlan {
  const WorkspaceRestorePlan({
    required this.tabsToOpen,
    required this.otherTabs,
  });

  /// Tabs that should be opened immediately as workspace tabs.
  final List<WorkspaceTab> tabsToOpen;

  /// Tabs that should be exposed to the empty-canvas state for one-tap
  /// reopening, surfaced under "Other tabs from your last session".
  final List<WorkspaceTab> otherTabs;
}

/// Computes the restore plan for [surviving] (the tabs whose files still
/// exist on disk) under the given device class and workspace metadata.
///
/// Phone single-tab fallback (ARCHITECTURE.md §3.1.4): on
/// [DeviceClass.phone] / [DeviceClass.phoneLandscape] with more than one
/// surviving tab, returns the most recently active tab as the only
/// [tabsToOpen] entry and parks the rest in [otherTabs]. Tablet and desktop
/// classes restore every surviving tab unconditionally.
///
/// Pure Dart — no Flutter imports, no Riverpod refs. This keeps the
/// device-class branching decision in one easily-unit-testable place; the
/// `_restoreFromWorkspace` glue in `app.dart` is just an adapter that wires
/// providers into this function.
WorkspaceRestorePlan planWorkspaceRestore({
  required DeviceClass deviceClass,
  required List<WorkspaceTab> surviving,
  required TabId? activeTabId,
  required PaneId activePaneId,
}) {
  final isPhone = deviceClass.isPhoneClass;
  if (!isPhone || surviving.length <= 1) {
    return WorkspaceRestorePlan(
      tabsToOpen: List<WorkspaceTab>.unmodifiable(surviving),
      otherTabs: const <WorkspaceTab>[],
    );
  }

  WorkspaceTab? primary;
  if (activeTabId != null) {
    for (final t in surviving) {
      if (t.id == activeTabId) {
        primary = t;
        break;
      }
    }
  }
  primary ??= surviving.first;

  final others = <WorkspaceTab>[];
  for (final t in surviving) {
    if (t.id != primary.id) others.add(t);
  }
  return WorkspaceRestorePlan(
    tabsToOpen: List<WorkspaceTab>.unmodifiable([primary]),
    otherTabs: List<WorkspaceTab>.unmodifiable(others),
  );
}

/// The persisted tabs that survive a launch, and the local paths dropped
/// because their files are gone.
typedef SurvivingTabs = ({List<WorkspaceTab> surviving, List<String> dropped});

/// Picks the persisted [tabs] that come back at launch.
///
/// Nothing survives when [restoreEnabled] is false. Otherwise a local tab
/// survives when [fileExists] says its file is still there, and its path is
/// listed in `dropped` when it is not. A remote tab (no local path, a
/// `payload.remote` location) survives only when [remoteAvailable] is true,
/// that is in a build whose remote backend can reconnect it; it comes back
/// as a placeholder and nothing connects at startup. A tab bound to neither
/// is closed, as before.
///
/// Pure Dart, like [planWorkspaceRestore]: the file test is injected.
SurvivingTabs selectSurvivingTabs(
  List<WorkspaceTab> tabs, {
  required bool restoreEnabled,
  required bool remoteAvailable,
  required bool Function(String path) fileExists,
}) {
  final surviving = <WorkspaceTab>[];
  final dropped = <String>[];
  if (!restoreEnabled) return (surviving: surviving, dropped: dropped);
  for (final t in tabs) {
    final path = t.filePath;
    if (path == null) {
      if (remoteAvailable && t.payload.remote != null) surviving.add(t);
      continue;
    }
    if (fileExists(path)) {
      surviving.add(t);
    } else {
      dropped.add(path);
    }
  }
  return (surviving: surviving, dropped: dropped);
}
