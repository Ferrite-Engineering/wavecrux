// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_settings/crux_settings.dart';
import 'package:crux_table/crux_table.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/features/decoders/providers/transaction_table_provider.dart';

/// The transaction table's key prefix: `transactionTableHeader-<column>` and
/// `transactionTableResize-<column>`.
const String kTransactionTableId = 'transactionTable';

/// The column id of the decoder field [key]: `field:<key>`, so a field named
/// like a fixed column (`label`) is still its own column.
String transactionFieldColumnId(String key) => 'field:$key';

/// The decoder field key of a field column id, or null for a fixed column.
String? transactionFieldKeyOf(String columnId) =>
    columnId.startsWith('field:') ? columnId.substring(6) : null;

/// The fixed columns, left to right, by their sort-column names.
const List<TransactionSortColumn> kTransactionFixedColumns = [
  TransactionSortColumn.rowNumber,
  TransactionSortColumn.decoder,
  TransactionSortColumn.startTime,
  TransactionSortColumn.endTime,
  TransactionSortColumn.label,
];

/// Each fixed column's default weight. The label is the widest value a
/// decoder writes; `#` the narrowest.
const Map<TransactionSortColumn, double> _fixedWeights = {
  TransactionSortColumn.rowNumber: 0.8,
  TransactionSortColumn.decoder: 1.4,
  TransactionSortColumn.startTime: 1.2,
  TransactionSortColumn.endTime: 1.2,
  TransactionSortColumn.label: 3,
};

/// A decoder field column's default weight.
const double kTransactionFieldWeight = 1.2;

/// The table's columns for the decoder field keys [fieldKeys], in order:
/// the five fixed columns, then one per field.
///
/// Built at run time because the fields are whatever the active decoders
/// report; two sets built from the same keys are equal, so a rebuild keeps
/// the layout.
CruxTableColumns<String> transactionTableColumns(List<String> fieldKeys) {
  final fields = [for (final key in fieldKeys) transactionFieldColumnId(key)];
  return CruxTableColumns<String>(
    columns: [for (final c in kTransactionFixedColumns) c.name, ...fields],
    defaultWeights: {
      for (final c in kTransactionFixedColumns) c.name: _fixedWeights[c]!,
      for (final f in fields) f: kTransactionFieldWeight,
    },
  );
}

/// The key widths are kept under for the decoders [decoderIds] (decoder
/// type ids, such as `uart`): sorted, de-duplicated, joined by `+`.
///
/// One layout per decoder set: a UART table's columns are not an AXI one's,
/// and two UART instances share their columns.
String transactionColumnLayoutKey(Iterable<String> decoderIds) =>
    (decoderIds.toSet().toList()..sort()).join('+');

/// The `SharedPreferences` key holding the widths for layout key [key].
String transactionColumnPrefsKey(String key) => key.isEmpty
    ? 'wavecrux.transactionTable.columns'
    : 'wavecrux.transactionTable.columns.$key';

/// The preferences the widths are read from and saved to; null uses
/// `SharedPreferences.getInstance()`. Tests override it.
final transactionColumnPrefsProvider = Provider<SharedPreferences?>(
  (_) => null,
  name: 'transactionColumnPrefs',
);

/// The transaction table's column widths, per decoder set, app-wide.
///
/// The state maps a layout key ([transactionColumnLayoutKey]) to the weight of
/// each column by id. App-wide, not per tab, like every table on the shared
/// model: a width dragged in one tab is the width wanted in the next, and a
/// rebuild of the table keeps it. A decoder set's saved widths are read the
/// first time the table shows it ([ensureLoaded]) and saved once per drag,
/// when it ends, through `crux_table`'s codec under
/// [transactionColumnPrefsKey].
class TransactionColumnLayouts
    extends Notifier<Map<String, Map<String, double>>> {
  final Set<String> _requested = {};
  final Set<String> _touched = {};

  @override
  Map<String, Map<String, double>> build() => const {};

  /// The layout for [key] over [columns]: the stored weights, a column
  /// without one at its default.
  CruxColumnLayout<String> layoutFor(
    String key,
    CruxTableColumns<String> columns,
  ) => CruxColumnLayout<String>(columns, state[key] ?? const {});

  /// Reads [key]'s saved widths once, in the background. A drag that lands
  /// before the read finishes wins over it.
  void ensureLoaded(String key, CruxTableColumns<String> columns) {
    if (!_requested.add(key)) return;
    unawaited(_load(key, columns));
  }

  Future<void> _load(String key, CruxTableColumns<String> columns) async {
    CruxColumnLayout<String> loaded;
    try {
      loaded = await _service(key, columns).load();
    } on Object {
      // No preferences backend: the defaults apply to this session.
      return;
    }
    if (!ref.mounted || _touched.contains(key) || loaded.isDefault) return;
    state = {...state, key: loaded.weights};
  }

  /// The divider after [column] dragged by [dx] in a table [tableWidth]
  /// wide. Not saved until [commit].
  void resize(
    String key,
    CruxTableColumns<String> columns,
    String column,
    double dx,
    double tableWidth,
  ) {
    final next = layoutFor(key, columns).resize(column, dx, tableWidth);
    _touched.add(key);
    state = {
      ...state,
      key: {...?state[key], ...next.weights},
    };
  }

  /// Saves [key]'s widths over [columns].
  void commit(String key, CruxTableColumns<String> columns) =>
      unawaited(_save(key, layoutFor(key, columns)));

  /// Restores and saves the default widths for [key].
  void reset(String key, CruxTableColumns<String> columns) {
    _touched.add(key);
    state = {...state, key: columns.defaultWeights};
    unawaited(_save(key, columns.defaults));
  }

  Future<void> _save(String key, CruxColumnLayout<String> layout) async {
    try {
      await _service(key, layout.columns).save(layout);
    } on Object {
      // No preferences backend: the widths still apply to this session.
    }
  }

  SettingsService<CruxColumnLayout<String>> _service(
    String key,
    CruxTableColumns<String> columns,
  ) => SettingsService<CruxColumnLayout<String>>(
    CruxColumnLayoutCodec<String>(
      prefsKey: transactionColumnPrefsKey(key),
      columns: columns,
    ),
    prefsOverride: ref.read(transactionColumnPrefsProvider),
  );
}

/// See [TransactionColumnLayouts].
final transactionColumnLayoutsProvider =
    NotifierProvider<
      TransactionColumnLayouts,
      Map<String, Map<String, double>>
    >(TransactionColumnLayouts.new, name: 'transactionColumnLayouts');

/// What the header's dividers drive for one decoder set.
class TransactionColumnResizeController
    implements CruxColumnResizeController<String> {
  /// Creates the controller for [key] over [columns].
  TransactionColumnResizeController(this._layouts, this.key, this.columns);

  final TransactionColumnLayouts _layouts;

  /// The layout key.
  final String key;

  /// The columns being sized.
  final CruxTableColumns<String> columns;

  @override
  void resize(String column, double dx, double tableWidth) =>
      _layouts.resize(key, columns, column, dx, tableWidth);

  @override
  void commit() => _layouts.commit(key, columns);

  @override
  void reset() => _layouts.reset(key, columns);
}
