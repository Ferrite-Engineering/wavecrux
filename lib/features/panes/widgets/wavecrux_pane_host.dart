// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_window_chrome/crux_window_chrome.dart';
import 'package:crux_workspace/crux_workspace.dart' as crux;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/mobile_metrics.dart';
import 'package:wavecrux/domain/enums/device_class.dart';
import 'package:wavecrux/domain/models/fold_state.dart';
import 'package:wavecrux/domain/models/pane_id.dart';
import 'package:wavecrux/domain/models/wavecrux_tab_payload.dart';
import 'package:wavecrux/features/diagnostics/providers/diagnostics_providers.dart';
import 'package:wavecrux/features/diagnostics/widgets/pane_render_stats_popover.dart';
import 'package:wavecrux/features/diagnostics/widgets/tab_diagnostics_drawer.dart';
import 'package:wavecrux/features/panes/providers/split_pane_allowed_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/tabs/wavecrux_viewer_tab_bar_strings.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/panes/pane_container_manager.dart';
import 'package:wavecrux/services/tabs/active_tab_navigator.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';
import 'package:wavecrux/shared/layouts/fold_layout.dart';
import 'package:wavecrux/shared/layouts/fold_local_crease.dart';
import 'package:wavecrux/shared/layouts/fold_state_provider.dart';
import 'package:wavecrux/shared/platform/reveal_tab_file.dart';
import 'package:wavecrux/shared/widgets/lazy_indexed_stack.dart';

/// WaveCrux adapter over the cross-suite [`crux.PaneHost`].
///
/// Wires the generic package pane host with WaveCrux's product-specific
/// behaviour via the package's additive seams:
/// - `stackBuilder` → [LazyIndexedStack] (one-at-a-time GPU surface init,
///   avoiding the Windows/Intel driver crash).
/// - `splitLayoutBuilder` → [_FoldAwarePaneRow] (the shared resizable split, locked on a hinge).
/// - `paneTrailingActionsBuilder` → the Pane Render Stats `i`-icon + the
///   split-pane-right button (preserving the `paneRenderStatsAnchor_<paneId>`
///   / `tabBarSplitPaneRightButton` keys).
/// - `contextMenuItems` → Duplicate Tab + Tab Diagnostics entries.
/// - `tabContainerFor` / `paneContainerFor` → WaveCrux's wrapper managers so
///   per-tab autosave arming and per-pane render-stats setup still run.
/// - sizing / leading-inset / chevron / device-gating seams.
class WaveCruxPaneHost extends ConsumerWidget {
  const WaveCruxPaneHost({required this.tabContentBuilder, super.key});

  /// Builds the per-tab content (toolbar + IdeLayout + status bar) for the
  /// supplied [`crux.WorkspaceTab`]. Invoked inside the per-tab
  /// [UncontrolledProviderScope] supplied by the package pane host.
  final Widget Function(
    BuildContext context,
    crux.WorkspaceTab<WaveCruxTabPayload> tab,
  )
  tabContentBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final deviceClass = ref.watch(deviceClassProvider);
    final metrics = MobileMetrics.of(context, deviceClass);
    final l10n = L10N.of(context);
    final tcm = ref.read(tabContainerManagerProvider);
    final pcm = ref.read(paneContainerManagerProvider);

    final showTabBars =
        deviceClass != DeviceClass.phone &&
        deviceClass != DeviceClass.phoneLandscape;
    final enableSplitPane = _splitAllowed(
      context,
      deviceClass,
      foldable: ref.watch(hasHingeProvider),
    );

    return crux.PaneHost<WaveCruxTabPayload>(
      provider: workspaceProvider,
      tabContentBuilder: tabContentBuilder,
      tabContainerFor: tcm.containerFor,
      paneContainerFor: pcm.containerFor,
      // Each tab on its own navigator, so a dialog that reads the tab's
      // providers is built under the tab's one scope (`ActiveTab.navigatorFor`).
      tabNavigators: ref.read(tabNavigatorsProvider),
      // Never rendered: ViewerScreen branches on the empty workspace before
      // mounting the pane host, so the workspace here always has tabs.
      emptyCanvasContent: const SizedBox.shrink(),
      // No `defaultPayloadBuilder`: WaveCrux intentionally omits the tab-bar
      // "+" new-tab button. A blank tab is a dead-end — opening a file always
      // spawns a fresh tab rather than filling a
      // placeholder, and a blank tab exposes no in-tab affordance to load
      // anything. Streaming/duplicate flows still create placeholder tabs via
      // `WaveCruxWorkspaceNotifier.newTab` directly.
      strings: WaveCruxViewerTabBarStrings(l10n),
      sizing: crux.ViewerTabBarSizing(
        barHeight: metrics.toolbarHeight,
        iconSize: metrics.iconSize,
      ),
      tabBarLeadingInset: windowChromeLeftResizeEdge,
      autoHideScrollChevrons: true,
      showTabBars: showTabBars,
      enableSplitPane: enableSplitPane,
      // Browser-style whole-chip drag (no handle icon) + a leading insertion
      // drop slot, matching the pre-consolidation tab strip.
      useDragHandle: false,
      // Hover/long-press tooltip surfaces the full file path (the chip label
      // itself is the truncated display name); a remote tab shows host:path.
      tabTooltipBuilder: (tab) =>
          tab.payload.filePath ??
          tab.payload.remote?.display ??
          tab.displayName,
      // Two waveform files with the same name in different folders get a
      // muted folder suffix on their chips; the tab bar only calls this for
      // tabs whose labels collide. Placeholder/streaming tabs have no path
      // and simply get no suffix.
      tabFilePath: (tab) => tab.payload.filePath,
      // The active pane uses a full-strength primary border so the focused
      // pane is unmistakable; the inactive pane keeps a faint at-rest divider
      // rather than vanishing entirely. Two refinements:
      //
      // - Issue #46: when un-split (a single pane), there is no other pane to
      //   disambiguate, so the active-pane indicator communicates nothing and
      //   is suppressed entirely — a fully transparent border, matching VS Code
      //   and JetBrains. The 3 dp width is retained (transparent) so the
      //   content geometry is identical whether split or not: opening a second
      //   pane never shifts the canvas.
      //
      // - Issue #45: the border width is locked at 3 dp for BOTH the active and
      //   inactive states. `Border.all` paints inside the widget bounds, so the
      //   old 3↔1 width swap on focus change consumed 2 dp of content per side
      //   and visibly squeezed the waveform canvas and signal tree on every
      //   focus switch. Only the colour changes now; the content area is fixed.
      paneBorderBuilder: (context, {required isActive, required isSplit}) {
        final colorScheme = Theme.of(context).colorScheme;
        if (!isSplit) {
          return Border.all(color: Colors.transparent, width: 3);
        }
        return Border.all(
          color: isActive
              ? colorScheme.primary
              : colorScheme.outlineVariant.withValues(alpha: 0.5),
          width: 3,
        );
      },
      stackBuilder: (index, children) =>
          LazyIndexedStack(index: index, children: children),
      splitLayoutBuilder: (context, panes) =>
          _FoldAwarePaneRow(children: panes),
      paneTrailingActionsBuilder: (context, paneId) =>
          _PaneTrailingActions(paneId: paneId, metrics: metrics),
      // The shared menu (path header, Reveal, the close block), with
      // Duplicate Tab and Tab Diagnostics below it.
      onRevealTab: revealTabFile,
      contextMenuItems: (tab) => _extraMenuItems(context, ref, tab),
    );
  }

  /// Whether the current device class supports split-pane — the shared
  /// [isSplitPaneAllowed] rule, measured against this host's window width.
  static bool _splitAllowed(
    BuildContext context,
    DeviceClass deviceClass, {
    required bool foldable,
  }) => isSplitPaneAllowed(
    deviceClass,
    MediaQuery.sizeOf(context).width,
    foldable: foldable,
  );

  /// WaveCrux's entries below the shared tab menu: Duplicate Tab, then Tab
  /// Diagnostics when diagnostics are available on this device.
  List<PopupMenuEntry<Object>> _extraMenuItems(
    BuildContext context,
    WidgetRef ref,
    crux.WorkspaceTab<WaveCruxTabPayload> tab,
  ) {
    final l10n = L10N.of(context);
    final deviceClass = ref.read(deviceClassProvider);
    final tabDiagnosticsAvailable =
        deviceClass != DeviceClass.phone &&
        deviceClass != DeviceClass.phoneLandscape &&
        ref.read(diagnosticsEnabledProvider);
    return [
      PopupMenuItem<Object>(
        onTap: () => unawaited(_duplicateTab(ref, tab)),
        child: Text(l10n.tabContextMenuDuplicateTab),
      ),
      if (tabDiagnosticsAvailable)
        PopupMenuItem<Object>(
          onTap: () {
            ref.read(activeTabIdProvider.notifier).activate(tab.id);
            unawaited(TabDiagnosticsDrawer.open(context));
          },
          child: Text(l10n.tabContextMenuTabDiagnostics),
        ),
    ];
  }

  /// Duplicates [tab]: a placeholder tab clones to a fresh placeholder; a
  /// remote tab clones to a new remote placeholder on the same host and path
  /// (it connects when the user reconnects it, never here); a file-backed
  /// tab re-opens the same file in a new tab and replays the source tab's
  /// session snapshot (signals, cursors, markers, zoom, panels).
  Future<void> _duplicateTab(
    WidgetRef ref,
    crux.WorkspaceTab<WaveCruxTabPayload> tab,
  ) async {
    final notifier = ref.wavecruxWorkspace;
    final filePath = tab.payload.filePath;
    final remote = tab.payload.remote;
    if (filePath == null && remote != null) {
      await notifier.openRemote(remote, paneId: tab.paneId);
      return;
    }
    if (filePath == null) {
      await notifier.newTab(displayName: tab.displayName, paneId: tab.paneId);
      return;
    }
    final tcm = ref.read(tabContainerManagerProvider);
    final sourceSession = tcm
        .containerFor(tab.id)
        .read(sessionProvider.notifier)
        .snapshot();
    final newTabId = await notifier.openFile(
      filePath,
      displayName: tab.displayName,
      paneId: tab.paneId,
    );
    await tcm
        .containerFor(newTabId)
        .read(sessionProvider.notifier)
        .restoreFromState(sourceSession);
  }
}

/// Per-pane trailing affordances rendered after the tab bar's "+" button:
/// the Pane Render Stats `i`-icon and the split-pane-right
/// button. Both preserve their original [ValueKey]s so existing widget /
/// integration tests keep finding them.
class _PaneTrailingActions extends ConsumerWidget {
  const _PaneTrailingActions({required this.paneId, required this.metrics});

  final PaneId paneId;
  final MobileMetrics metrics;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10N.of(context);
    final deviceClass = ref.watch(deviceClassProvider);
    final tabDiagnosticsAvailable =
        deviceClass != DeviceClass.phone &&
        deviceClass != DeviceClass.phoneLandscape &&
        ref.watch(diagnosticsEnabledProvider);

    final workspace = ref.watch(workspaceProvider).value;
    final paneTabCount =
        workspace?.tabs.where((t) => t.paneId == paneId).length ?? 0;
    final canSplit =
        workspace != null &&
        workspace.panes.length == 1 &&
        WaveCruxPaneHost._splitAllowed(
          context,
          deviceClass,
          foldable: ref.watch(hasHingeProvider),
        ) &&
        paneTabCount >= 2;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (tabDiagnosticsAvailable)
          Builder(
            builder: (anchorContext) => SizedBox(
              width: metrics.toolbarButton,
              height: metrics.toolbarHeight,
              child: CruxIconButton(
                key: ValueKey('paneRenderStatsAnchor_${paneId.value}'),
                iconSize: metrics.iconSize,
                tooltip: l10n.paneRenderStatsAnchorTooltip,
                onPressed: () => PaneRenderStatsPopover.showAnchoredTo(
                  anchorContext,
                  paneId: paneId,
                ),
                icon: const Icon(Icons.info_outline),
              ),
            ),
          ),
        if (canSplit)
          SizedBox(
            width: metrics.toolbarButton,
            height: metrics.toolbarHeight,
            child: CruxIconButton(
              key: const ValueKey('tabBarSplitPaneRightButton'),
              iconSize: metrics.iconSize,
              tooltip: l10n.tabBarSplitPaneRightTooltip,
              onPressed: () => unawaited(_splitAndMoveRightmost(ref)),
              icon: const Icon(Icons.vertical_split),
            ),
          ),
      ],
    );
  }

  /// Creates a second pane and moves the rightmost tab of this pane into it,
  /// so the new pane is never empty. The destination pane becomes active and
  /// the moved tab is selected.
  Future<void> _splitAndMoveRightmost(WidgetRef ref) async {
    final notifier = ref.wavecruxWorkspace;
    final workspace = ref.read(workspaceProvider).value;
    if (workspace == null) return;
    final paneTabs = workspace.tabs.where((t) => t.paneId == paneId).toList();
    if (paneTabs.length < 2) return;
    final rightmost = paneTabs.last;
    // Read before the awaits: the split rebuilds this pane's chrome.
    final activeTab = ref.read(activeTabIdProvider.notifier);
    final newPaneId = await notifier.splitPane();
    await notifier.moveTabToPane(rightmost.id, newPaneId);
    activeTab.activate(rightmost.id);
  }
}

/// The shared drag-resizable split row, with the one WaveCrux addition: a
/// half-folded foldable held like a book puts one pane on each page, the
/// crease band becomes the gap and the divider cannot be dragged off it.
/// The widget tree is the same either way, so a posture change re-lays the
/// panes out without remounting them. No hinge: `crease` is always null and
/// this is the plain row, its ratio the workspace's `splitFraction`.
class _FoldAwarePaneRow extends ConsumerWidget {
  const _FoldAwarePaneRow({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fraction = ref.watch(
      workspaceProvider.select((ws) => ws.value?.splitFraction),
    );
    return FoldLocalCrease(
      posture: FoldPosture.book,
      builder: (context, crease) => crux.CruxResizablePaneRow(
        fraction: fraction,
        onFractionChanged: (next) => unawaited(
          ref.read(workspaceProvider.notifier).setSplitFraction(next),
        ),
        lockedLayout: (totalWidth) {
          final book = bookSplit(crease, totalWidth);
          if (book == null) return null;
          return crux.CruxLockedPaneSplit(
            startWidth: book.leftWidth,
            gap: book.gap,
            endWidth: book.rightWidth,
          );
        },
        children: children,
      ),
    );
  }
}
