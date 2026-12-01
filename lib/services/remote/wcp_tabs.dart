// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's view of the workspace's tabs, extracted from
// remote_control_notifier.dart: the `tabs` list `wavecrux.getState` returns,
// so a script can find the id `wavecrux.setActiveTab` takes, and the wait a
// viewport command makes for the active tab's file and canvas. A part file,
// so the handlers keep the notifier's private access.

part of 'remote_control_notifier.dart';

/// How long a viewport command waits for the active tab's waveform to open
/// and be laid out in a pane, in all.
const Duration _kViewportWait = Duration(seconds: 2);

extension _WcpTabs on RemoteControlNotifier {
  /// `wavecrux.getState`'s `tabs`: every tab of the workspace in order, with
  /// its `tab_id`, the `pane_id` that hosts it, its waveform `file` (null for
  /// a tab without one) and whether it is the `active` tab, the one WCP
  /// commands act on.
  List<Map<String, dynamic>> _tabsJson() {
    final workspace = _root.read(workspaceProvider).value;
    if (workspace == null) return const <Map<String, dynamic>>[];
    final active = workspace.activeTabId;
    return [
      for (final tab in workspace.tabs)
        {
          'tab_id': tab.id.value,
          'pane_id': tab.paneId.value,
          'file': tab.payload.filePath,
          'active': tab.id == active,
        },
    ];
  }

  /// Throws unless a viewport command on [tab] can take effect: a waveform
  /// must be loaded and laid out in a pane. Without this the command would be
  /// acknowledged and change nothing.
  ///
  /// A tab restored with the workspace opens its file only when it is first
  /// activated, and the canvas initializes the time mapper a frame or more
  /// after the source arrives. So a command sent straight after
  /// `wavecrux.setActiveTab` or `load` waits, within [_kViewportWait] in
  /// all, first for a file the tab is opening and then for the layout.
  /// 'No waveform file loaded' means the tab has no file, its file failed to
  /// open, or it was still opening when the time ran out.
  Future<void> _requireViewport(ProviderContainer tab) async {
    final deadline = DateTime.now().add(_kViewportWait);
    final expected = _expectedFilePath(tab);
    while (tab.read(waveformSourceProvider).value == null) {
      final source = tab.read(waveformSourceProvider);
      final opening =
          expected != null &&
          (source.isLoading || !source.hasError) &&
          DateTime.now().isBefore(deadline);
      if (!opening) {
        throw const WcpException('No waveform file loaded', code: 5);
      }
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    bool laidOut() => tab.read(timeMapperProvider.notifier).isLaidOut;
    while (!laidOut() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    if (!laidOut()) {
      throw const WcpException(
        'The waveform is not displayed in a pane yet, so the viewport '
        'cannot change',
        code: 5,
      );
    }
  }

  /// The file [tab] shows or is opening: the one its source opened, else
  /// the one the workspace records for the active tab (a restored tab that
  /// has not opened it yet). Null when there is none to wait for.
  String? _expectedFilePath(ProviderContainer tab) {
    final opened = tab.read(waveformSourceProvider.notifier).currentFilePath;
    if (opened != null && opened.isNotEmpty) return opened;
    final workspace = _root.read(workspaceProvider).value;
    if (workspace == null) return null;
    final activeId = _root.read(activeTabIdProvider);
    for (final t in workspace.tabs) {
      if (t.id == activeId) {
        final path = t.payload.filePath;
        return path == null || path.isEmpty ? null : path;
      }
    }
    return null;
  }
}
