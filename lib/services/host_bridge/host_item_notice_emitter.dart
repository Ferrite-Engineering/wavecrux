// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart' show CxpMessage;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/tab_id.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/tabs/active_tab_container.dart';

/// Tells the editor host when signals are added to or removed from the
/// viewer: the `crux.item_added` and `crux.item_removed` notices
/// ([HostBridgeItemNotice]) behind the extension's `onDidAddSignal` and
/// `onDidRemoveSignal`, and the displayed list its viewer state reports.
///
/// It watches the active tab's displayed rows (`signalGroupsProvider`, per
/// tab, so re-bound when the active tab changes, as the selection emitter's
/// cursor listen is) and compares them by row id: a row that appears is
/// added, a row that goes is removed, whoever did it. A reorder, a rename or
/// a colour change moves no row in or out and says nothing. A row with no
/// path (a session saved before rows carried one) is not reported, because
/// its signal handle is not a name the host could use.
class HostItemNoticeEmitter {
  /// Creates the emitter. [post] is the bridge's outbound sink.
  HostItemNoticeEmitter({
    required Ref ref,
    required void Function(CxpMessage message) post,
  }) : _ref = ref,
       _post = post;

  final Ref _ref;
  final void Function(CxpMessage message) _post;

  ProviderSubscription<TabId>? _activeTabSub;
  ProviderSubscription<SignalGroup>? _rowsSub;

  /// The rows last reported, row id to path, in display order.
  Map<String, String> _rows = const <String, String>{};
  bool _started = false;
  bool _disposed = false;

  /// Starts watching. Idempotent.
  void start() {
    if (_started || _disposed) return;
    _started = true;
    _activeTabSub = _ref.container.listen<TabId>(
      activeTabIdProvider,
      (_, _) => _bindActiveTab(),
    );
    _bindActiveTab();
  }

  /// Stops watching. Safe to call repeatedly.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activeTabSub?.close();
    _activeTabSub = null;
    _rowsSub?.close();
    _rowsSub = null;
  }

  void _bindActiveTab() {
    _rowsSub?.close();
    final tab = activeTabContainer(_ref);
    void onRows(SignalGroup? _, SignalGroup next) => _report(next);
    _rowsSub = tab != null
        ? tab.listen<SignalGroup>(signalGroupsProvider, onRows)
        : _ref.listen<SignalGroup>(signalGroupsProvider, onRows);
    // Another tab shows other rows: what it shows now, against what the last
    // tab showed, is the change the host sees.
    _report(
      tab != null
          ? tab.read(signalGroupsProvider)
          : _ref.read(signalGroupsProvider),
    );
  }

  void _report(SignalGroup group) {
    if (_disposed) return;
    final rows = <String, String>{};
    _collect(group.entries, rows);
    final added = <String>[
      for (final entry in rows.entries)
        if (!_rows.containsKey(entry.key)) entry.value,
    ];
    final removed = <String>[
      for (final entry in _rows.entries)
        if (!rows.containsKey(entry.key)) entry.value,
    ];
    _rows = rows;
    if (added.isEmpty && removed.isEmpty) return;
    final displayed = rows.length > kHostBridgeMaxItemNoticePaths
        ? null
        : List<String>.unmodifiable(rows.values);
    if (removed.isNotEmpty) _post(_notice(removed, displayed, added: false));
    if (added.isNotEmpty) _post(_notice(added, displayed, added: true));
  }

  static HostBridgeItemNotice _notice(
    List<String> paths,
    List<String>? displayed, {
    required bool added,
  }) => HostBridgeItemNotice(
    added: added,
    paths: paths.length > kHostBridgeMaxItemNoticePaths
        ? paths.sublist(0, kHostBridgeMaxItemNoticePaths)
        : paths,
    count: paths.length,
    displayed: displayed,
  );

  static void _collect(List<SignalEntry> entries, Map<String, String> out) {
    for (final entry in entries) {
      if (entry.kind == SignalEntryKind.signal) {
        final path = entry.signalPath;
        if (path != null && path.isNotEmpty) out[entry.id] = path;
      } else if (entry.kind == SignalEntryKind.group) {
        _collect(entry.children, out);
      }
    }
  }
}
