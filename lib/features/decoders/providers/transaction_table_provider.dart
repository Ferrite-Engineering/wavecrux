// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:meta/meta.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';

part 'transaction_table_provider.g.dart';

/// Columns the transaction table can be sorted by.
///
/// [field] is a decoder field column; [TransactionTableFilter.sortField] names
/// which one.
enum TransactionSortColumn {
  rowNumber,
  decoder,
  startTime,
  endTime,
  label,
  field,
}

/// Filter and sort state for [TransactionTablePanel].
@immutable
class TransactionTableFilter {
  const TransactionTableFilter({
    this.decoderIdFilter,
    this.searchQuery = '',
    this.sortColumn = TransactionSortColumn.rowNumber,
    this.sortAscending = true,
    this.sortField,
  });

  /// Only show transactions from this decoder instance ID, or null for all.
  final String? decoderIdFilter;

  /// Case-insensitive substring searched across [DecodedTransaction.label],
  /// the decoder display name, and all [DecodedTransaction.fields] values.
  final String searchQuery;

  final TransactionSortColumn sortColumn;
  final bool sortAscending;

  /// The decoder field key sorted by when [sortColumn] is
  /// [TransactionSortColumn.field]; null otherwise.
  final String? sortField;

  TransactionTableFilter copyWith({
    Object? decoderIdFilter = _kUnset,
    String? searchQuery,
    TransactionSortColumn? sortColumn,
    bool? sortAscending,
    Object? sortField = _kUnset,
  }) {
    return TransactionTableFilter(
      decoderIdFilter: identical(decoderIdFilter, _kUnset)
          ? this.decoderIdFilter
          : decoderIdFilter as String?,
      searchQuery: searchQuery ?? this.searchQuery,
      sortColumn: sortColumn ?? this.sortColumn,
      sortAscending: sortAscending ?? this.sortAscending,
      sortField: identical(sortField, _kUnset)
          ? this.sortField
          : sortField as String?,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TransactionTableFilter &&
        other.decoderIdFilter == decoderIdFilter &&
        other.searchQuery == searchQuery &&
        other.sortColumn == sortColumn &&
        other.sortAscending == sortAscending &&
        other.sortField == sortField;
  }

  @override
  int get hashCode => Object.hash(
    decoderIdFilter,
    searchQuery,
    sortColumn,
    sortAscending,
    sortField,
  );

  static const Object _kUnset = Object();
}

/// A [DecodedTransaction] enriched with decoder-instance context for display.
@immutable
class TableTransaction {
  const TableTransaction({
    required this.rowIndex,
    required this.decoderInstanceId,
    required this.decoderDisplayName,
    required this.transaction,
  });

  /// 1-based sequential number before any filter or sort is applied.
  final int rowIndex;

  /// The [ActiveDecoder.id] that produced this transaction.
  final String decoderInstanceId;

  /// Human-readable decoder name (from [DecoderDefinition.displayName]).
  final String decoderDisplayName;

  final DecodedTransaction transaction;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TableTransaction &&
        other.rowIndex == rowIndex &&
        other.decoderInstanceId == decoderInstanceId &&
        other.decoderDisplayName == decoderDisplayName &&
        other.transaction == transaction;
  }

  @override
  int get hashCode =>
      Object.hash(rowIndex, decoderInstanceId, decoderDisplayName, transaction);

  @override
  String toString() =>
      'TableTransaction(row: $rowIndex, decoder: $decoderDisplayName, '
      'label: "${transaction.label}")';
}

/// Manages the transaction table's filter, search, and sort state.
///
/// keepAlive so the filter persists when the panel is hidden and reshown.
@Riverpod(keepAlive: true)
class TransactionTableFilterNotifier extends _$TransactionTableFilterNotifier {
  @override
  TransactionTableFilter build() => const TransactionTableFilter();

  /// Sets the decoder instance ID filter. Pass `null` to show all decoders.
  void setDecoderFilter(String? decoderId) {
    state = state.copyWith(decoderIdFilter: decoderId);
  }

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  /// Changes the sort column.  If [column] is already the active sort column,
  /// the sort direction is reversed.  Otherwise it resets to ascending.
  ///
  /// A field column is chosen with [setSortField]; [column] here is one of
  /// the fixed columns, and choosing one clears any field.
  void setSortColumn(TransactionSortColumn column) {
    if (state.sortColumn == column) {
      state = state.copyWith(sortAscending: !state.sortAscending);
    } else {
      state = state.copyWith(
        sortColumn: column,
        sortAscending: true,
        sortField: null,
      );
    }
  }

  /// Sets both sort column and direction explicitly (a header activation).
  void setSortColumnAndDirection(
    TransactionSortColumn column, {
    required bool ascending,
  }) {
    state = state.copyWith(
      sortColumn: column,
      sortAscending: ascending,
      sortField: null,
    );
  }

  /// Sorts by the decoder field [key], in the direction given.
  void setSortField(String key, {required bool ascending}) {
    state = state.copyWith(
      sortColumn: TransactionSortColumn.field,
      sortAscending: ascending,
      sortField: key,
    );
  }

  void reset() => state = const TransactionTableFilter();
}

/// All transactions from all active decoders, flattened, filtered, and sorted
/// according to [TransactionTableFilterNotifier].
///
/// Recomputes whenever [activeDecodersProvider] state changes or the
/// filter state changes.
@riverpod
List<TableTransaction> filteredTransactions(Ref ref) {
  final decoders = ref.watch(activeDecodersProvider);
  final filter = ref.watch(transactionTableFilterProvider);

  // 1. Flatten all transactions with decoder context and 1-based row indices.
  var index = 1;
  final all = <TableTransaction>[];
  for (final decoder in decoders) {
    final definition = DecoderRegistry.instance.getDefinition(
      decoder.decoderId,
    );
    final baseName = definition?.displayName ?? decoder.decoderId;
    final displayName = decoder.instanceLabel(baseName);
    for (final tx in decoder.transactions) {
      all.add(
        TableTransaction(
          rowIndex: index++,
          decoderInstanceId: decoder.id,
          decoderDisplayName: displayName,
          transaction: tx,
        ),
      );
    }
  }

  // 2. Apply decoder instance filter.
  var rows = filter.decoderIdFilter != null
      ? all.where((t) => t.decoderInstanceId == filter.decoderIdFilter)
      : all;

  // 3. Apply search query across label, decoder name, and all field values.
  final query = filter.searchQuery.trim().toLowerCase();
  if (query.isNotEmpty) {
    rows = rows.where((t) {
      if (t.transaction.label.toLowerCase().contains(query)) return true;
      if (t.decoderDisplayName.toLowerCase().contains(query)) return true;
      return t.transaction.fields.values.any(
        (v) => v.toLowerCase().contains(query),
      );
    });
  }

  // 4. Sort. Equal keys keep their row-number order in either direction:
  //    `List.sort` is not stable past a few dozen elements, so the tie is
  //    broken explicitly, outside the direction.
  final field = filter.sortField ?? '';
  final sorted = rows.toList()
    ..sort((a, b) {
      final cmp = switch (filter.sortColumn) {
        TransactionSortColumn.rowNumber => a.rowIndex.compareTo(b.rowIndex),
        TransactionSortColumn.decoder => a.decoderDisplayName.compareTo(
          b.decoderDisplayName,
        ),
        TransactionSortColumn.startTime => a.transaction.startTime.compareTo(
          b.transaction.startTime,
        ),
        TransactionSortColumn.endTime => a.transaction.endTime.compareTo(
          b.transaction.endTime,
        ),
        TransactionSortColumn.label => a.transaction.label.compareTo(
          b.transaction.label,
        ),
        TransactionSortColumn.field => compareTransactionFieldValues(
          a.transaction.fields[field] ?? '',
          b.transaction.fields[field] ?? '',
        ),
      };
      if (cmp != 0) return filter.sortAscending ? cmp : -cmp;
      return a.rowIndex.compareTo(b.rowIndex);
    });

  return sorted;
}

/// Orders two decoder field values: numerically when both read as numbers,
/// a number before text, and text by code unit as the Label column sorts.
///
/// A number is a decimal (`12`, `-3`, `4.5`), `0x` hexadecimal or `0b`
/// binary value, surrounding spaces ignored. Decoders write addresses and
/// data as hex, so a string order would put `0x10` before `0x9`.
@visibleForTesting
int compareTransactionFieldValues(String a, String b) {
  final x = _fieldNumber(a);
  final y = _fieldNumber(b);
  if (x != null && y != null) {
    // Whole numbers compare exactly (a 64-bit bus word does not fit a
    // double, nor an int on the web); a fraction compares as a double.
    if (x is BigInt && y is BigInt) return x.compareTo(y);
    return _toDouble(x).compareTo(_toDouble(y));
  }
  if (x != null) return -1;
  if (y != null) return 1;
  return a.compareTo(b);
}

/// [value] as a [BigInt] when it is a whole number, a [double] when it is a
/// finite fraction, or null when it is not a number.
Object? _fieldNumber(String value) {
  final text = value.trim();
  if (text.isEmpty) return null;
  final lower = text.toLowerCase();
  if (lower.startsWith('0x') && text.length > 2) {
    return BigInt.tryParse(text.substring(2), radix: 16);
  }
  if (lower.startsWith('0b') && text.length > 2) {
    return BigInt.tryParse(text.substring(2), radix: 2);
  }
  final whole = BigInt.tryParse(text);
  if (whole != null) return whole;
  final fraction = double.tryParse(text);
  return fraction != null && fraction.isFinite ? fraction : null;
}

double _toDouble(Object number) =>
    number is BigInt ? number.toDouble() : number as double;
