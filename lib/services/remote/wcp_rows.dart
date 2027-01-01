// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's row commands: `wavecrux.moveItems`, `wavecrux.renameItem` and
// `wavecrux.setItemHeight`. Each changes the active tab's signal list through
// `SignalGroupsNotifier`, the notifier the signal list's own drag, name and
// lane resize write to, and names rows as every row command does
// ("Row addressing" in wcp_displayed_items.dart). A part file, so the
// handlers keep the notifier's private access.

part of 'remote_control_notifier.dart';

extension _WcpRows on RemoteControlNotifier {
  /// The signal row [id] names in [tab], anywhere in the tree, with whether
  /// it sits at the top of the list. Throws "not found" (6) for an unknown
  /// id and a bad argument (3) for a marker.
  ({SignalEntry row, bool topLevel}) _signalRowOf(
    ProviderContainer tab,
    int id,
  ) {
    final item = _registry.byId(id);
    if (item == null) throw WcpException('Item not found: $id', code: 6);
    if (item.type != _kTypeVariable) {
      throw WcpException('Item $id is a marker, not a signal row', code: 3);
    }
    final entries = tab.read(signalGroupsProvider).entries;
    for (final e in entries) {
      if (e.kind == SignalEntryKind.signal && e.id == item.key) {
        return (row: e, topLevel: true);
      }
    }
    for (final e in _signalEntries(entries)) {
      if (e.id == item.key) return (row: e, topLevel: false);
    }
    throw WcpException('Item not in viewer: $id', code: 6);
  }

  /// Refuses a command on the decoder row [instance] names: the signal list
  /// has no such action for a decoder row, which keeps its place below the
  /// signal rows, its decoder's name and the transaction lane's height.
  /// An unknown instance is "not found" (6), as for every row command.
  Never _refuseDecoderRow(
    ProviderContainer tab,
    String instance,
    String action,
  ) {
    _decoderInstance(tab, {'instance': instance});
    throw WcpException(
      'A decoder row cannot be $action; $instance keeps its place below the '
      "signal rows, its decoder's name and the transaction lane's height",
      code: 3,
    );
  }

  /// `wavecrux.moveItems`: moves the signal rows `ids` (item ids) to
  /// `index`, together and in the order given, as dragging them in the
  /// signal list does.
  ///
  /// `index` counts the rows at the top of the list (signal rows, group
  /// headers, separators and comments, not the rows inside a group and not
  /// decoder rows, which always follow them) once the moved rows are taken
  /// out: 0 is the top, and the count of the rest is the bottom. A row inside
  /// a group is not moved, as the signal list moves only top-level rows.
  /// Replies with every signal row's item id in the order now shown.
  Future<Map<String, dynamic>?> _handleMoveItems(
    Map<String, dynamic> data,
  ) async {
    if (data.containsKey('instance') || data.containsKey('instances')) {
      throw const WcpException(
        'Decoder rows cannot be moved; they keep their place below the '
        'signal rows',
        code: 3,
      );
    }
    final rawIds = data['ids'];
    if (rawIds is! List || rawIds.isEmpty || rawIds.any((i) => i is! int)) {
      throw const WcpException('"ids" must be a list of item ids', code: 3);
    }
    final ids = rawIds.cast<int>();
    if (ids.toSet().length != ids.length) {
      throw const WcpException('"ids" names an item twice', code: 3);
    }
    final index = data['index'];
    if (index is! int) {
      throw const WcpException('"index" must be a whole number', code: 3);
    }
    final tab = _activeTab;
    _syncRegistryWithDisplayedState(tab);
    final rowIds = <String>[];
    for (final id in ids) {
      final (:row, :topLevel) = _signalRowOf(tab, id);
      if (!topLevel) {
        throw WcpException(
          'Item $id is inside a group; the signal list moves top-level rows '
          'only',
          code: 3,
        );
      }
      rowIds.add(row.id);
    }
    final rest = tab.read(signalGroupsProvider).entries.length - ids.length;
    if (index < 0 || index > rest) {
      throw WcpException('"index" must be from 0 to $rest', code: 3);
    }
    final moved = tab
        .read(signalGroupsProvider.notifier)
        .moveSignalsById(rowIds, index);
    if (!moved) throw const WcpException('The rows did not move', code: 4);
    return {'ids': _displayOrder(tab)};
  }

  /// Every signal row's item id, top to bottom, groups flattened.
  List<int> _displayOrder(ProviderContainer tab) {
    _syncRegistryWithDisplayedState(tab);
    return [
      for (final row in _signalEntries(tab.read(signalGroupsProvider).entries))
        ?_registry.idFor(row.id),
    ];
  }

  /// `wavecrux.renameItem`: the name the signal list shows for one signal
  /// row (`id`), anywhere in the list; `name` null gives it back its
  /// signal's own name. A decoder row (`instance`) is refused.
  Future<Map<String, dynamic>?> _handleRenameItem(
    Map<String, dynamic> data,
  ) async {
    final rowRef = _rowRefOf(data);
    if (!data.containsKey('name')) {
      throw const WcpException(
        '"name" is required: the new name, or null for the signal\'s own',
        code: 3,
      );
    }
    final raw = data['name'];
    if (raw != null && (raw is! String || raw.trim().isEmpty)) {
      throw const WcpException(
        '"name" must be a name that is not blank, or null',
        code: 3,
      );
    }
    final tab = _activeTab;
    final id = switch (rowRef) {
      _DecoderRowRef(:final instance) => _refuseDecoderRow(
        tab,
        instance,
        'renamed',
      ),
      _ItemRowRef(:final id) => id,
    };
    _syncRegistryWithDisplayedState(tab);
    final (:row, topLevel: _) = _signalRowOf(tab, id);
    final name = raw is String ? raw.trim() : _signalNameOf(tab, row);
    tab.read(signalGroupsProvider.notifier).setSignalAliasById(row.id, name);
    return {'id': id, 'name': name};
  }

  /// The name a new row for [row]'s signal is given: its variable's own name
  /// (`addSignal` uses `Variable.name`), else the last part of its path.
  String _signalNameOf(ProviderContainer tab, SignalEntry row) {
    final path = row.signalPath;
    final source = tab.read(waveformSourceProvider).value;
    final variables =
        source?.findVariables(const SignalFilter()) ?? const <Variable>[];
    for (final v in variables) {
      if (path != null ? v.fullPath == path : v.signalRef == row.signalRef) {
        return v.name;
      }
    }
    if (path != null) return path.split('.').last;
    return row.displayName ?? row.signalRef ?? row.id;
  }

  /// `wavecrux.setItemHeight`: one signal row's lane `height` (`id`),
  /// anywhere in the list, in logical pixels from [kMinLaneHeight] to
  /// [kMaxLaneHeight], the range a drag on the row's edge stays in. A
  /// decoder row (`instance`) is refused.
  Future<Map<String, dynamic>?> _handleSetItemHeight(
    Map<String, dynamic> data,
  ) async {
    final rowRef = _rowRefOf(data);
    final raw = data['height'];
    if (raw is! num ||
        !raw.isFinite ||
        raw < kMinLaneHeight ||
        raw > kMaxLaneHeight) {
      throw WcpException(
        '"height" must be from ${kMinLaneHeight.toInt()} to '
        '${kMaxLaneHeight.toInt()} pixels',
        code: 3,
      );
    }
    final tab = _activeTab;
    final id = switch (rowRef) {
      _DecoderRowRef(:final instance) => _refuseDecoderRow(
        tab,
        instance,
        'resized',
      ),
      _ItemRowRef(:final id) => id,
    };
    _syncRegistryWithDisplayedState(tab);
    final (:row, topLevel: _) = _signalRowOf(tab, id);
    final height = raw.toDouble();
    tab.read(signalGroupsProvider.notifier).setLaneHeightById(row.id, height);
    return {'id': id, 'height': height};
  }
}
