// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's `load`, extracted from remote_control_notifier.dart: a waveform file
// opens in the active tab, a `.wavecrux` session opens in a new tab as
// File > Open does, and a file that is refused leaves the workspace as it
// was. A part file, so the handlers keep the notifier's private access.

part of 'remote_control_notifier.dart';

extension _WcpLoad on RemoteControlNotifier {
  /// `load`: [data]'s `source` is a waveform file or a `.wavecrux` session.
  ///
  /// A refused file is an error reply, and the tab the command acted on is
  /// left as it was: the file it showed, its signals, cursors, markers and
  /// decoders. A tab opened for the command is closed again.
  Future<Map<String, dynamic>?> _handleLoad(Map<String, dynamic> data) async {
    final source = data['source'];
    if (source is! String || source.isEmpty) {
      throw const WcpException('"source" must be a non-empty string', code: 3);
    }
    if (SessionService.isSessionFilePath(source)) {
      final waveform = await _loadSession(source);
      // A session brings its rows' saved ids, which can be ids the registry
      // already gave to another session's rows.
      _syncRegistryWithDisplayedState(_activeTab);
      _server?.broadcastEvent('waveforms_loaded', {'source': waveform});
      return null;
    }
    await _loadWaveform(source);
    _syncRegistryWithDisplayedState(_activeTab);
    _server?.broadcastEvent('waveforms_loaded', {'source': source});
    return null;
  }

  /// Opens the waveform [path] in the active tab, or in a new tab when the
  /// workspace has none (see [_tabForLoad]).
  ///
  /// The organization's session template is not offered here, even to a new
  /// tab: the controller owns the item list a WCP session reads back, and rows
  /// it never added would change what `get_item_list` answers.
  Future<void> _loadWaveform(String path) async {
    final (tab, openedTab) = await _tabForLoad(path);
    final notifier = tab.read(waveformSourceProvider.notifier);
    // The tab's whole state, as Duplicate Tab captures it, so a refused file
    // can be undone. Only a tab that shows a file has anything to restore.
    final before =
        tab.read(waveformSourceProvider).value != null &&
            notifier.currentFilePath != null
        ? tab.read(sessionProvider.notifier).snapshot()
        : null;
    await notifier.openFile(path);
    final after = tab.read(waveformSourceProvider);
    if (after is! AsyncError) return;
    if (openedTab != null) {
      await _root.wavecruxWorkspace.closeTab(openedTab);
    } else if (before != null) {
      await tab.read(sessionProvider.notifier).restoreFromState(before);
    } else {
      await notifier.close();
    }
    throw WcpException('File load failed: ${after.error}', code: 4);
  }

  /// Opens the session [path] in a new tab and makes it the active one, as
  /// File > Open does, and returns the path of the waveform it opened (null
  /// for a session without one).
  ///
  /// The session is read before any tab is touched, so a file that is not a
  /// session is refused with the workspace unchanged. A session whose
  /// waveform does not open is refused too: its tab is closed and the tab
  /// that was active before is active again.
  Future<String?> _loadSession(String path) async {
    final root = _root;
    final workspace = root.read(workspaceProvider).value;
    if (workspace == null) {
      throw const WcpException('Workspace not yet hydrated', code: 5);
    }
    try {
      await root.read(sessionServiceProvider).loadSession(path);
    } on SessionLoadException catch (e) {
      throw WcpException('Session load failed: ${e.reason}', code: 4);
    }
    final previous = workspace.tabs.isEmpty
        ? null
        : root.read(activeTabIdProvider);
    final tabId = await root.wavecruxWorkspace.openSession(path);
    final tab = root.read(tabContainerManagerProvider).containerFor(tabId);
    String? refusal;
    try {
      await tab.read(sessionProvider.notifier).loadFromPath(path);
      final loaded = tab.read(waveformSourceProvider);
      if (loaded is AsyncError) {
        refusal =
            'Session load failed: its waveform did not open: '
            '${loaded.error}';
      }
    } on SessionLoadException catch (e) {
      refusal = 'Session load failed: ${e.reason}';
    }
    if (refusal != null) {
      await root.wavecruxWorkspace.closeTab(tabId);
      final tabs = root.read(workspaceProvider).value?.tabs ?? const [];
      if (previous != null && tabs.any((t) => t.id == previous)) {
        await root.read(workspaceProvider.notifier).setActiveTab(previous);
      }
      throw WcpException(refusal, code: 4);
    }
    final filePath = tab.read(waveformSourceProvider.notifier).currentFilePath;
    await root.wavecruxWorkspace.updateTab(
      tabId,
      displayName: filePath != null
          ? p.basename(filePath)
          : p.basenameWithoutExtension(path),
      filePath: filePath,
      sessionFilePath: path,
    );
    return filePath;
  }

  /// The tab a `load` lands in: the active tab, or a new one opened for
  /// [source] when the workspace has no tab at all, with its id. With no tab
  /// open the active id is a synthetic fallback that no pane displays, so a
  /// file loaded there is never laid out and the viewport commands that
  /// follow have nothing to act on.
  Future<(ProviderContainer, TabId?)> _tabForLoad(String source) async {
    final root = _root;
    final workspace = root.read(workspaceProvider).value;
    if (workspace == null || workspace.tabs.isNotEmpty) {
      return (_activeTab, null);
    }
    final tabId = await root.wavecruxWorkspace.openFile(source);
    return (root.read(tabContainerManagerProvider).containerFor(tabId), tabId);
  }
}
