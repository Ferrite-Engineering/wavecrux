// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The WCP view of what a tab displays, extracted from
// remote_control_notifier.dart: the item registry that gives each displayed
// row and marker its integer id, its sync with the tab's rows and markers,
// and the colour names `set_item_color` accepts. A part file, so the members
// stay private to the notifier that owns them.

part of 'remote_control_notifier.dart';

// ── Private registry helpers ──────────────────────────────────────────────────

/// Item type labels reported by `get_item_info`, matching the upstream WCP
/// reference implementation's capitalization.
const String _kTypeVariable = 'Variable';
const String _kTypeMarker = 'Marker';

/// Registry key prefix for marker items.
const String _kMarkerRefPrefix = 'marker:';

/// Colour names `set_item_color` accepts besides hex, keyed lower case: the
/// CSS basic colours plus the other everyday names WCP clients send.
const Map<String, int> _kNamedColors = {
  'black': 0xFF000000,
  'white': 0xFFFFFFFF,
  'gray': 0xFF808080,
  'grey': 0xFF808080,
  'silver': 0xFFC0C0C0,
  'red': 0xFFFF0000,
  'maroon': 0xFF800000,
  'green': 0xFF00FF00,
  'lime': 0xFF00FF00,
  'olive': 0xFF808000,
  'blue': 0xFF0000FF,
  'navy': 0xFF000080,
  'yellow': 0xFFFFFF00,
  'orange': 0xFFFFA500,
  'purple': 0xFF800080,
  'violet': 0xFFEE82EE,
  'pink': 0xFFFFC0CB,
  'magenta': 0xFFFF00FF,
  'fuchsia': 0xFFFF00FF,
  'cyan': 0xFF00FFFF,
  'aqua': 0xFF00FFFF,
  'teal': 0xFF008080,
  'brown': 0xFFA52A2A,
};

class _WcpItem {
  const _WcpItem({
    required this.id,
    required this.name,
    required this.path,
    required this.key,
    required this.type,
  });

  final int id;
  final String name;
  final String path;

  /// What this item is in the tab: a variable's [SignalEntry.id], so each
  /// displayed row is its own item even when one signal is shown twice, or
  /// `marker:<letter>` for a marker.
  final String key;

  /// [_kTypeVariable] or [_kTypeMarker].
  final String type;
}

/// Assigns stable monotonic integer IDs to all displayed items visible over
/// WCP (`DisplayedItemRef` in the upstream spec), one per displayed row. IDs
/// are never reused: an item that is removed and re-added receives a fresh
/// id.
class _DisplayedItemRegistry {
  int _nextId = 1;
  final Map<int, _WcpItem> _byId = {};
  final Map<String, int> _byKey = {};

  _WcpItem register(
    String key,
    String name,
    String path, {
    required String type,
  }) {
    final existingId = _byKey[key];
    if (existingId != null) return _byId[existingId]!;
    final id = _nextId++;
    final item = _WcpItem(
      id: id,
      name: name,
      path: path,
      key: key,
      type: type,
    );
    _byId[id] = item;
    _byKey[key] = id;
    return item;
  }

  _WcpItem? byId(int id) => _byId[id];

  int? idFor(String key) => _byKey[key];

  bool remove(int id) {
    final item = _byId.remove(id);
    if (item == null) return false;
    _byKey.remove(item.key);
    return true;
  }

  List<_WcpItem> get allItems => List.unmodifiable(_byId.values);

  void clear() {
    _byId.clear();
    _byKey.clear();
  }
}

extension _WcpDisplayedItems on RemoteControlNotifier {
  /// Reconciles the item registry with [tab]'s real displayed state, so
  /// `get_item_list` and `get_item_info` describe what the user actually
  /// sees: signals added through the UI receive ids on first enumeration,
  /// registry entries whose row or marker is no longer displayed are
  /// dropped, and an entry whose row now shows another signal is dropped and
  /// registered again under a fresh id. Ids stay monotonic and are never
  /// reused, so a removed-then-re-added item gets a fresh id.
  ///
  /// The last case is a session opened over another one: a session carries
  /// its rows' ids, so the rows of a second session can reuse the first
  /// one's ids, and the items kept the first session's names and paths.
  /// A row's identity is its path ([SignalEntry.signalPath], or its
  /// signal's path for a row saved before paths were stored), so a renamed
  /// row keeps its id.
  void _syncRegistryWithDisplayedState(ProviderContainer tab) {
    final rows = _signalEntries(tab.read(signalGroupsProvider).entries);
    final markers = tab.read(markerStateProvider).markers;
    final live = <String>{
      for (final row in rows) row.id,
      for (final name in markers.keys) '$_kMarkerRefPrefix$name',
    };
    for (final item in _registry.allItems) {
      if (!live.contains(item.key)) _registry.remove(item.id);
    }

    // Every variable by signal ref, built only when a row needs one: an
    // alias shares its ref with the signals it aliases.
    Map<String, List<Variable>>? byRef;
    Variable? variableOf(SignalEntry row) {
      final ref = row.signalRef;
      if (ref == null) return null;
      byRef ??= () {
        final source = tab.read(waveformSourceProvider).value;
        final map = <String, List<Variable>>{};
        for (final v
            in source?.findVariables(const SignalFilter()) ??
                const <Variable>[]) {
          (map[v.signalRef] ??= <Variable>[]).add(v);
        }
        return map;
      }();
      final candidates = byRef![ref];
      if (candidates == null) return null;
      for (final v in candidates) {
        if (v.fullPath == row.signalPath) return v;
      }
      return candidates.first;
    }

    for (final row in rows) {
      final existingId = _registry.idFor(row.id);
      Variable? match;
      var resolved = false;
      if (existingId != null) {
        var path = row.signalPath;
        if (path == null) {
          match = variableOf(row);
          resolved = true;
          path = match?.fullPath ?? row.signalRef ?? row.id;
        }
        if (_registry.byId(existingId)!.path == path) continue;
        _registry.remove(existingId);
      }
      if (!resolved) match = variableOf(row);
      _registry.register(
        row.id,
        match?.name ?? row.displayName ?? row.signalRef ?? row.id,
        row.signalPath ?? match?.fullPath ?? row.signalRef ?? row.id,
        type: _kTypeVariable,
      );
    }
    for (final name in markers.keys) {
      final ref = '$_kMarkerRefPrefix$name';
      if (_registry.idFor(ref) == null) {
        _registry.register(ref, name, ref, type: _kTypeMarker);
      }
    }
  }
}
