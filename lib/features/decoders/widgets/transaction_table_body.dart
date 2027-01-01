// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:math' as math;

import 'package:crux_material/crux_material.dart';
import 'package:crux_table/crux_table.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/utils/speakable_text.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/features/decoders/providers/transaction_column_layout_provider.dart';
import 'package:wavecrux/features/decoders/providers/transaction_table_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// How one transaction row is painted: its fill (null leaves the pane's
/// surface), its text colour (null keeps the theme's body text, which is
/// `onSurface`) and the keyboard ring round it (null for none).
typedef TransactionRowPaint = ({Color? fill, Color? text, Color? ring});

/// The paint of a row that is [selected], the keyboard's [current] row, or a
/// decoder [error], under [scheme].
///
/// The standard theme tints: the primary container at 45 % for the selected
/// row, the error container at 35 % for an error row, and the primary colour
/// at 24 % over either for the keyboard's row.
///
/// Under [highContrast] the container colours run the other way from the
/// rows' text (light on dark, dark on light), so those tints would drop the
/// text to about 6:1 on dark (3.7:1 for a selected keyboard row). Instead:
///
/// - the selected row is inverted: `onSurface` fill under `surface` text, the
///   most contrast the scheme has;
/// - the keyboard's row gets a 2 px ring in its own text colour, not a tint;
/// - an error row keeps the surface, and its error icon marks it.
TransactionRowPaint transactionRowPaint(
  ColorScheme scheme, {
  required bool highContrast,
  required bool selected,
  required bool current,
  required bool error,
}) {
  if (highContrast) {
    final text = selected ? scheme.surface : scheme.onSurface;
    return (
      fill: selected ? scheme.onSurface : null,
      text: text,
      ring: current ? text : null,
    );
  }
  final Color? base;
  // crux-hc: guarded, the highContrast branch above returns first.
  if (selected) {
    base = scheme.primaryContainer.withValues(alpha: 0.45);
  } else if (error) {
    base = scheme.errorContainer.withValues(alpha: 0.35);
  } else {
    base = null;
  }
  // The keyboard's row: a stronger primary tint over whatever the row
  // already shows, so it reads as focused on selected and error rows.
  return (
    fill: !current
        ? base
        : Color.alphaBlend(
            scheme.primary.withValues(alpha: 0.24),
            base ?? scheme.surface,
          ),
    text: null,
    ring: null,
  );
}

/// The transaction table's column headers and rows, on the suite's shared
/// table model (`crux_table`).
///
/// **The columns fit the pane.** `#`, Decoder, Start, End, Label and one
/// column per decoder field share the pane's width by weight, with a divider
/// after every column but the last: drag it to trade width with the next
/// column, double-click it to restore the defaults. The widths are kept per
/// decoder set ([transactionColumnLayoutsProvider]). Every text cell shows its
/// full value on hover, so a narrow column is still readable. Only a pane
/// narrower than every column at its minimum width scrolls sideways, header
/// and rows together.
///
/// **Every column sorts.** Click a header to sort by it, click again to
/// reverse; the sorted header says which way as its spoken value.
///
/// **The rows are one keyboard control.** The rows hold no focus nodes of
/// their own. The whole body is one Tab stop, after the sortable column
/// headers: Up and Down move between rows, Home and End go to the first and
/// last, Page Up and Page Down move a screenful, Left and Right scroll the
/// columns sideways when the pane is narrower than the table, and Enter or
/// Space does what a click does: select the transaction and move the primary
/// cursor and the view to its start.
///
/// **Each row is one sentence.** The row number cell carries the row's
/// semantics (number, decoder, start to end, label, and the error when the
/// decoder flagged one) and the other cells are excluded, so a screen reader
/// hears the row once instead of as loose values. The label is converted with
/// [speakableText]: decoders write arrows into labels (`R 0x08 → 0xFF`), and
/// those labels are pinned by fixture snapshots, so the arrow is turned into
/// a word here, where it is spoken, rather than where it is produced.
///
/// **Only the rows on screen are built.** Decoders run over the whole trace,
/// so a UART capture alone can be tens of thousands of transactions. The rows
/// are a fixed-extent lazy list, and a row's position is its index times the
/// row height, so moving the keyboard to any row, the last of twenty thousand
/// included, scrolls straight to it.
///
/// Each row is one gesture detector, so the whole row stays clickable
/// without putting a focus node in every cell.
///
/// **High contrast draws no tints.** The rows' text is the surface's
/// (`onSurface`), and the high-contrast scheme turns the container colours
/// the other way (light on dark, dark on light), so a container tint under
/// that text loses contrast. See [transactionRowPaint].
class TransactionTableBody extends ConsumerStatefulWidget {
  const TransactionTableBody({
    required this.rows,
    required this.fieldKeys,
    required this.filter,
    required this.selectedRow,
    required this.horizontalScrollController,
    required this.onSort,
    required this.onRowTap,
    this.onSortField,
    this.columnLayoutKey = '',
    super.key,
  });

  /// The rows to show, already filtered and sorted.
  final List<TableTransaction> rows;

  /// The dynamic field columns after the fixed ones.
  final List<String> fieldKeys;

  /// The sort state the headers show.
  final TransactionTableFilter filter;

  /// Currently selected `(transaction, decoderInstanceId)` or null.
  final (Object, String)? selectedRow;

  /// Horizontal scroll of the table, owned by the panel.
  final ScrollController horizontalScrollController;

  /// Called when a fixed column's header is activated.
  final void Function(TransactionSortColumn, {required bool ascending}) onSort;

  /// Called when a decoder field column's header is activated, with the
  /// field key. Null leaves the field columns unsortable.
  final void Function(String key, {required bool ascending})? onSortField;

  /// Called when a row is clicked or activated from the keyboard.
  final ValueChanged<TableTransaction> onRowTap;

  /// Which decoder set's widths the columns use
  /// ([transactionColumnLayoutKey]).
  final String columnLayoutKey;

  @override
  ConsumerState<TransactionTableBody> createState() =>
      _TransactionTableBodyState();
}

class _TransactionTableBodyState extends ConsumerState<TransactionTableBody> {
  final _verticalScrollController = ScrollController();
  final FocusNode _rowsFocus = FocusNode(debugLabel: 'Transaction rows');

  /// The row the keyboard is on, and where it was last found.
  TableTransaction? _current;
  int _currentIndex = 0;

  late CruxTableColumns<String> _columns = transactionTableColumns(
    widget.fieldKeys,
  );

  static const double _horizontalStep = 48;
  static const double _rowHeight = kCruxTableRowHeight;

  @override
  void initState() {
    super.initState();
    _rowsFocus.addListener(_onFocusChanged);
    _loadWidths();
  }

  @override
  void didUpdateWidget(TransactionTableBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final columns = transactionTableColumns(widget.fieldKeys);
    final columnsChanged = columns != _columns;
    if (columnsChanged) _columns = columns;
    if (columnsChanged || oldWidget.columnLayoutKey != widget.columnLayoutKey) {
      _loadWidths();
    }
    if (identical(oldWidget.rows, widget.rows)) return;
    final rows = widget.rows;
    if (rows.isEmpty) return;
    final found = _current == null ? -1 : rows.indexOf(_current!);
    _currentIndex = found != -1
        ? found
        : _currentIndex.clamp(0, rows.length - 1);
    _current = rows[_currentIndex];
  }

  void _loadWidths() => ref
      .read(transactionColumnLayoutsProvider.notifier)
      .ensureLoaded(widget.columnLayoutKey, _columns);

  @override
  void dispose() {
    _rowsFocus
      ..removeListener(_onFocusChanged)
      ..dispose();
    _verticalScrollController.dispose();
    super.dispose();
  }

  bool get _rowsFocused => _rowsFocus.hasPrimaryFocus;

  void _onFocusChanged() {
    if (!mounted) return;
    setState(() {});
    if (_rowsFocused) _reveal(_currentIndex);
  }

  // ── rows and keys ─────────────────────────────────────────────────────────

  void _setCurrent(int index) {
    final rows = widget.rows;
    if (rows.isEmpty) return;
    setState(() {
      _currentIndex = index.clamp(0, rows.length - 1);
      _current = rows[_currentIndex];
    });
  }

  void _moveTo(int index) {
    _setCurrent(index);
    _reveal(_currentIndex);
  }

  void _focusRow(int index) {
    _setCurrent(index);
    _rowsFocus.requestFocus();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // A sortable header inside the table has focus; its keys are its own.
    if (!node.hasPrimaryFocus || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final rows = widget.rows;
    if (rows.isEmpty) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final index = _currentIndex.clamp(0, rows.length - 1);
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveTo(index + 1);
    } else if (key == LogicalKeyboardKey.arrowUp) {
      _moveTo(index - 1);
    } else if (key == LogicalKeyboardKey.home) {
      _moveTo(0);
    } else if (key == LogicalKeyboardKey.end) {
      _moveTo(rows.length - 1);
    } else if (key == LogicalKeyboardKey.pageDown) {
      _moveTo(index + _pageRows);
    } else if (key == LogicalKeyboardKey.pageUp) {
      _moveTo(index - _pageRows);
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      _scrollSideways(
        key == LogicalKeyboardKey.arrowRight
            ? _horizontalStep
            : -_horizontalStep,
      );
    } else if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      // A held Enter must not re-run the jump once per auto-repeat.
      if (event is KeyDownEvent) {
        _setCurrent(index);
        widget.onRowTap(rows[index]);
      }
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Height the rows have below the header.
  double? get _rowsViewport {
    if (!_verticalScrollController.hasClients) return null;
    return _verticalScrollController.position.viewportDimension;
  }

  int get _pageRows {
    final viewport = _rowsViewport;
    if (viewport == null) return 1;
    return math.max(1, (viewport / _rowHeight).floor() - 1);
  }

  /// Scrolls the least distance that brings row [index] fully into view.
  void _reveal(int index) {
    final viewport = _rowsViewport;
    if (viewport == null) return;
    final position = _verticalScrollController.position;
    final top = index * _rowHeight;
    final bottom = top + _rowHeight;
    final double target;
    if (top < position.pixels) {
      target = top;
    } else if (bottom > position.pixels + viewport) {
      target = bottom - viewport;
    } else {
      return;
    }
    _verticalScrollController.jumpTo(
      target.clamp(position.minScrollExtent, position.maxScrollExtent),
    );
  }

  void _scrollSideways(double delta) {
    final controller = widget.horizontalScrollController;
    if (!controller.hasClients) return;
    final position = controller.position;
    controller.jumpTo(
      (position.pixels + delta).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }

  // ── header ────────────────────────────────────────────────────────────────

  String _headerLabel(L10N l10n, String column) =>
      transactionFieldKeyOf(column) ??
      switch (TransactionSortColumn.values.byName(column)) {
        TransactionSortColumn.rowNumber => l10n.transactionTableColumnIndex,
        TransactionSortColumn.decoder => l10n.transactionTableColumnDecoder,
        TransactionSortColumn.startTime => l10n.transactionTableColumnStartTime,
        TransactionSortColumn.endTime => l10n.transactionTableColumnEndTime,
        TransactionSortColumn.label => l10n.transactionTableColumnLabel,
        TransactionSortColumn.field => column,
      };

  bool _isSorted(String column) {
    final filter = widget.filter;
    final field = transactionFieldKeyOf(column);
    if (field != null) {
      return filter.sortColumn == TransactionSortColumn.field &&
          filter.sortField == field;
    }
    return filter.sortColumn.name == column;
  }

  void _sortBy(String column) {
    final ascending = !_isSorted(column) || !widget.filter.sortAscending;
    final field = transactionFieldKeyOf(column);
    if (field != null) {
      widget.onSortField?.call(field, ascending: ascending);
    } else {
      widget.onSort(
        TransactionSortColumn.values.byName(column),
        ascending: ascending,
      );
    }
  }

  Widget _headerCell(BuildContext context, L10N l10n, String column) {
    final sorted = _isSorted(column);
    final ascending = widget.filter.sortAscending;
    final label = _headerLabel(l10n, column);
    final cell = CruxSortableHeaderCell(
      key: cruxTableHeaderKey(kTransactionTableId, column),
      label: label,
      sorted: sorted,
      ascending: ascending,
      semanticsValue: !sorted
          ? null
          : ascending
          ? l10n.transactionTableSortedAscending
          : l10n.transactionTableSortedDescending,
      onTap: () => _sortBy(column),
    );
    // A field column without a sort callback is a plain label.
    if (transactionFieldKeyOf(column) != null && widget.onSortField == null) {
      return ExcludeFocus(child: cell);
    }
    return cell;
  }

  // ── build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10N.of(context);
    final words = SpeakableGlyphWords.of(l10n);
    final isDesktop = switch (theme.platform) {
      TargetPlatform.macOS ||
      TargetPlatform.windows ||
      TargetPlatform.linux => true,
      TargetPlatform.android ||
      TargetPlatform.iOS ||
      TargetPlatform.fuchsia => false,
    };

    ref.watch(transactionColumnLayoutsProvider);
    final layouts = ref.read(transactionColumnLayoutsProvider.notifier);
    final key = widget.columnLayoutKey;
    final columns = _columns;
    final layout = layouts.layoutFor(key, columns);
    final controller = TransactionColumnResizeController(
      layouts,
      key,
      columns,
    );

    final dataStyle = theme.textTheme.bodySmall!;
    final divider = BorderSide(
      color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
    );

    final header = CruxTableHeader<String>(
      tableId: kTransactionTableId,
      layout: layout,
      controller: controller,
      cellBuilder: (context, column) => _headerCell(context, l10n, column),
    );

    final rows = MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Scrollbar(
        controller: _verticalScrollController,
        thumbVisibility: true,
        child: ListView.builder(
          controller: _verticalScrollController,
          itemExtent: _rowHeight,
          itemCount: widget.rows.length,
          itemBuilder: (context, index) => _buildRow(
            index,
            theme,
            l10n,
            words,
            layout: layout,
            divider: divider,
            dataStyle: dataStyle,
          ),
        ),
      ),
    );

    // Below every column at its minimum the table keeps that width and the
    // pane scrolls it, header and rows in the one scroll view.
    final floor = columns.columns.length * columns.minColumnWidth;

    return FocusTraversalGroup(
      policy: _HeadersBeforeRows(_rowsFocus),
      child: Semantics(
        // Spoken once, as focus enters the table: nothing else says the rows
        // move with the arrow keys. Touch screen readers swipe instead.
        container: isDesktop,
        explicitChildNodes: true,
        label: isDesktop ? l10n.transactionTableKeyboardHint : null,
        child: Focus(
          focusNode: _rowsFocus,
          // The current row announces itself; a node for the whole table
          // would be a second, nameless focus.
          includeSemantics: false,
          onKeyEvent: _onKeyEvent,
          child: LayoutBuilder(
            builder: (context, constraints) => Scrollbar(
              controller: widget.horizontalScrollController,
              thumbVisibility: true,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                controller: widget.horizontalScrollController,
                child: SizedBox(
                  width: math.max(floor, constraints.maxWidth),
                  height: constraints.maxHeight,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      header,
                      Expanded(child: rows),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The label's hover text: the full label and, for an error row with a
  /// reason, the decoder's reason on a second line.
  ///
  /// The reason is already in the row's spoken label, so the tooltip stays out
  /// of semantics.
  static String _labelTooltip(DecodedTransaction tx) {
    final message = tx.errorMessage;
    if (!tx.isError || message == null || message.isEmpty) return tx.label;
    return '${tx.label}\n$message';
  }

  Widget _buildRow(
    int index,
    ThemeData theme,
    L10N l10n,
    SpeakableGlyphWords words, {
    required CruxColumnLayout<String> layout,
    required BorderSide divider,
    required TextStyle dataStyle,
  }) {
    final row = widget.rows[index];
    final tx = row.transaction;
    final isSelected =
        widget.selectedRow != null &&
        widget.selectedRow!.$1 == tx &&
        widget.selectedRow!.$2 == row.decoderInstanceId;
    final isCurrent = _rowsFocused && index == _currentIndex;

    final label = speakableText(tx.label, words);
    final message = tx.errorMessage;
    final spoken = !tx.isError
        ? l10n.transactionTableRowSpoken(
            '${row.rowIndex}',
            row.decoderDisplayName,
            '${tx.startTime}',
            '${tx.endTime}',
            label,
          )
        : message == null || message.isEmpty
        ? l10n.transactionTableRowSpokenError(
            '${row.rowIndex}',
            row.decoderDisplayName,
            '${tx.startTime}',
            '${tx.endTime}',
            label,
          )
        : l10n.transactionTableRowSpokenErrorMessage(
            '${row.rowIndex}',
            row.decoderDisplayName,
            '${tx.startTime}',
            '${tx.endTime}',
            label,
            speakableText(message, words),
          );

    final paint = transactionRowPaint(
      theme.colorScheme,
      highContrast: MediaQuery.highContrastOf(context),
      selected: isSelected,
      current: isCurrent,
      error: tx.isError,
    );
    final rowText = paint.text;
    final style = rowText == null
        ? dataStyle
        : dataStyle.copyWith(color: rowText);
    final ring = paint.ring;

    int flex(TransactionSortColumn column) => layout.flexOf(column.name);

    Widget text(String value, {String? tooltip}) => Tooltip(
      message: tooltip ?? value,
      triggerMode: TooltipTriggerMode.manual,
      child: Text(value, overflow: TextOverflow.ellipsis, style: style),
    );

    final cells = <Widget>[
      // The row's one semantics node and focus action.
      Expanded(
        flex: flex(TransactionSortColumn.rowNumber),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: kCruxTableCellPadding,
          ),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Semantics(
              container: true,
              button: true,
              selected: isSelected,
              label: spoken,
              focusable: true,
              focused: isCurrent,
              onFocus: theme.platform == TargetPlatform.iOS
                  ? null
                  : () => _focusRow(index),
              onTap: () {
                _setCurrent(index);
                widget.onRowTap(row);
              },
              child: ExcludeSemantics(child: text('${row.rowIndex}')),
            ),
          ),
        ),
      ),
      CruxTableCell(
        text: row.decoderDisplayName,
        flex: flex(TransactionSortColumn.decoder),
        style: style,
      ),
      CruxTableCell(
        text: '${tx.startTime}',
        flex: flex(TransactionSortColumn.startTime),
        style: style,
      ),
      CruxTableCell(
        text: '${tx.endTime}',
        flex: flex(TransactionSortColumn.endTime),
        style: style,
      ),
      Expanded(
        flex: flex(TransactionSortColumn.label),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: kCruxTableCellPadding,
          ),
          child: ExcludeSemantics(
            child: Tooltip(
              message: _labelTooltip(tx),
              triggerMode: TooltipTriggerMode.manual,
              child: Row(
                children: [
                  if (tx.isError)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Icon(
                        Icons.error_outline,
                        size: 14,
                        color: theme.colorScheme.error,
                      ),
                    ),
                  Flexible(
                    child: Text(
                      tx.label,
                      overflow: TextOverflow.ellipsis,
                      style: style,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      for (final key in widget.fieldKeys)
        CruxTableCell(
          text: tx.fields[key] ?? '',
          flex: layout.flexOf(transactionFieldColumnId(key)),
          style: style,
        ),
    ];

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // The row-number cell already carries the row's tap action.
      excludeFromSemantics: true,
      onTap: () {
        _setCurrent(index);
        widget.onRowTap(row);
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: paint.fill,
          border: ring == null
              ? Border(bottom: divider)
              : Border.all(color: ring, width: 2),
        ),
        child: DefaultTextStyle(
          style: style,
          softWrap: false,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          child: Row(children: cells),
        ),
      ),
    );
  }
}

/// Reading order for the table, with the rows' single Tab stop after every
/// sortable header.
///
/// The rows' focus node spans the whole table, headers included, so plain
/// reading order cannot tell it from the first header: both start at the
/// table's top-left corner.
class _HeadersBeforeRows extends ReadingOrderTraversalPolicy {
  _HeadersBeforeRows(this.rows);

  final FocusNode rows;

  @override
  Iterable<FocusNode> sortDescendants(
    Iterable<FocusNode> descendants,
    FocusNode currentNode,
  ) {
    final sorted = super.sortDescendants(descendants, currentNode).toList();
    if (sorted.remove(rows)) sorted.add(rows);
    return sorted;
  }
}
