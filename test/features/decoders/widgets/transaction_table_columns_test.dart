// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The transaction table on the suite's one table model. Before, it was a
// row-less DataTable header over a lazy list: header on `surface` in
// `titleSmall`, widths measured from the longest values, a sideways scroll
// for whatever did not fit, nothing resizable, the field columns unsortable
// and no tooltips. These pin the shared model's guards for it: the header
// and its tokens, a drag that moves header and rows together and saves per
// decoder set, a double-click that restores, no divider after the last
// column, columns that fit the pane, tooltips on truncated cells, and
// widths that survive a rebuild and a relaunch.

import 'dart:convert';

import 'package:crux_material/crux_material.dart';
import 'package:crux_table/crux_table.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/features/decoders/providers/transaction_column_layout_provider.dart';
import 'package:wavecrux/features/decoders/providers/transaction_table_provider.dart';
import 'package:wavecrux/features/decoders/widgets/transaction_table_body.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

const String _id = kTransactionTableId;

TableTransaction _row(int index, Map<String, String> fields) =>
    TableTransaction(
      rowIndex: index,
      decoderInstanceId: 'd1',
      decoderDisplayName: 'APB #1',
      transaction: DecodedTransaction(
        startTime: index * 10,
        endTime: index * 10 + 5,
        label: 'W 0x$index',
        fields: fields,
      ),
    );

class _Harness {
  final horizontal = ScrollController();
  final sortedFields = <(String, bool)>[];
  final show = ValueNotifier<bool>(true);
  List<String> fieldKeys = const ['address', 'data'];
  List<TableTransaction> rows = [
    for (var i = 1; i <= 3; i++) _row(i, {'address': '0x$i', 'data': '0xFF'}),
  ];
  TransactionTableFilter filter = const TransactionTableFilter();
}

Future<SharedPreferences> _prefs([Map<String, Object> values = const {}]) {
  SharedPreferences.setMockInitialValues(values);
  return SharedPreferences.getInstance();
}

Future<_Harness> _pump(
  WidgetTester tester,
  SharedPreferences prefs, {
  _Harness? harness,
  Size size = const Size(900, 400),
  Locale? locale,
}) async {
  final h = harness ?? _Harness();
  addTearDown(h.horizontal.dispose);
  addTearDown(h.show.dispose);
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        transactionColumnPrefsProvider.overrideWithValue(prefs),
      ],
      child: MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        locale: locale,
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: h.show,
            builder: (context, show, _) => !show
                ? const SizedBox.shrink()
                : TransactionTableBody(
                    rows: h.rows,
                    fieldKeys: h.fieldKeys,
                    filter: h.filter,
                    selectedRow: null,
                    horizontalScrollController: h.horizontal,
                    onSort: (_, {required ascending}) {},
                    onSortField: (key, {required ascending}) =>
                        h.sortedFields.add((key, ascending)),
                    onRowTap: (_) {},
                    columnLayoutKey: 'apb',
                  ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return h;
}

/// The divider after [column], by the shared `<table>Resize-<column>` key.
Finder _resize(String column) =>
    find.byKey(ValueKey<String>('${_id}Resize-$column'));

double _dividerRight(WidgetTester tester, String column) =>
    tester.getRect(_resize(column)).right;

/// The left edge of the body cell holding [text] in the first row.
double _cellLeft(WidgetTester tester, String text) => tester
    .getRect(
      find
          .ancestor(of: find.text(text).first, matching: find.byType(Expanded))
          .first,
    )
    .left;

Future<void> _settleDrag(WidgetTester tester) =>
    // Lets the divider's double-tap recognizer drop its countdown.
    tester.pump(const Duration(milliseconds: 100));

void main() {
  testWidgets('the header is the shared header, with its tokens', (
    tester,
  ) async {
    await _pump(tester, await _prefs());
    expect(find.byType(CruxTableHeader<String>), findsOneWidget);
    for (final column in const [
      'rowNumber',
      'decoder',
      'startTime',
      'endTime',
      'label',
      'field:address',
      'field:data',
    ]) {
      expect(find.byKey(cruxTableHeaderKey(_id, column)), findsOneWidget);
    }

    final context = tester.element(find.byType(CruxTableHeader<String>));
    final theme = Theme.of(context);
    final box = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byType(CruxTableHeader<String>),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    final decoration = box.decoration as BoxDecoration;
    expect(decoration.color, theme.colorScheme.surfaceContainerHighest);
    expect(decoration.border!.bottom.color, theme.colorScheme.outlineVariant);
    expect(
      tester.getSize(find.byType(CruxTableHeader<String>)).height,
      kCruxTableRowHeight,
    );
    final label = tester.widget<Text>(find.text('Start'));
    expect(label.style!.fontWeight, FontWeight.w600);
    expect(label.style!.color, theme.colorScheme.onSurfaceVariant);

    // Rows are 28 dp in bodySmall.
    final cell = tester.widget<Text>(find.text('APB #1').first);
    expect(cell.style!.fontSize, theme.textTheme.bodySmall!.fontSize);
    expect(
      tester
          .getSize(
            find
                .ancestor(
                  of: find.text('APB #1').first,
                  matching: find.byType(GestureDetector),
                )
                .first,
          )
          .height,
      kCruxTableRowHeight,
    );
  });

  testWidgets('no divider after the last column; it ends at the pane edge', (
    tester,
  ) async {
    await _pump(tester, await _prefs());
    expect(_resize('field:address'), findsOneWidget);
    expect(_resize('field:data'), findsNothing);
    expect(
      tester.getRect(find.byKey(cruxTableHeaderKey(_id, 'field:data'))).right,
      900,
    );
  });

  testWidgets('a drag moves the header and the rows together, then saves', (
    tester,
  ) async {
    final prefs = await _prefs();
    await _pump(tester, prefs);
    final before = _dividerRight(tester, 'decoder');
    expect(_cellLeft(tester, '10'), closeTo(before, 0.5));
    expect(prefs.getString(transactionColumnPrefsKey('apb')), isNull);

    await tester.drag(_resize('decoder'), const Offset(40, 0));
    await _settleDrag(tester);

    expect(_dividerRight(tester, 'decoder'), closeTo(before + 40, 0.5));
    expect(
      _cellLeft(tester, '10'),
      closeTo(before + 40, 0.5),
      reason: 'the Start cell of the first row moved with its header',
    );
    final saved =
        jsonDecode(prefs.getString(transactionColumnPrefsKey('apb'))!) as Map;
    expect(saved['decoder'], greaterThan(1.4));
    expect(saved['startTime'], lessThan(1.2));
    expect(saved['label'], 3.0, reason: 'only the two neighbours moved');
    expect(saved['field:data'], kTransactionFieldWeight);
  });

  testWidgets('a double-click on a divider restores and saves the defaults', (
    tester,
  ) async {
    final prefs = await _prefs();
    await _pump(tester, prefs);
    final before = _dividerRight(tester, 'decoder');
    await tester.drag(_resize('decoder'), const Offset(40, 0));
    await tester.pump();
    expect(_dividerRight(tester, 'decoder'), isNot(closeTo(before, 0.5)));

    await tester.tap(_resize('decoder'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(_resize('decoder'));
    await _settleDrag(tester);

    expect(_dividerRight(tester, 'decoder'), closeTo(before, 0.5));
    final saved =
        jsonDecode(prefs.getString(transactionColumnPrefsKey('apb'))!) as Map;
    expect(saved['decoder'], 1.4);
    expect(saved['startTime'], 1.2);
  });

  testWidgets('a decoder with many fields fits the pane, no overflow', (
    tester,
  ) async {
    final long = 'x' * 80;
    final keys = [for (var i = 0; i < 12; i++) 'f$i'];
    final h = _Harness()
      ..fieldKeys = keys
      ..rows = [
        for (var r = 1; r <= 3; r++)
          _row(r, {for (final k in keys) k: k == 'f0' ? long : '$r'}),
      ];
    await _pump(
      tester,
      await _prefs(),
      harness: h,
      size: const Size(1200, 400),
    );

    expect(tester.takeException(), isNull);
    expect(h.horizontal.position.maxScrollExtent, 0, reason: 'nothing scrolls');
    expect(
      tester.getRect(find.byKey(cruxTableHeaderKey(_id, 'field:f11'))).right,
      closeTo(1200, 0.01),
    );

    // The long value is cut short in its cell, and its tooltip has it whole.
    final cell = find.ancestor(
      of: find.text(long).first,
      matching: find.byType(CruxTableCell),
    );
    expect(tester.getSize(cell.first).width, lessThan(200));
    final tooltip = tester.widget<Tooltip>(
      find.ancestor(of: find.text(long).first, matching: find.byType(Tooltip)),
    );
    expect(tooltip.message, long);
    expect(tooltip.triggerMode, TooltipTriggerMode.manual);
  });

  testWidgets('a pane narrower than every column at its minimum scrolls', (
    tester,
  ) async {
    final keys = [for (var i = 0; i < 6; i++) 'f$i'];
    final h = _Harness()
      ..fieldKeys = keys
      ..rows = [
        _row(1, {for (final k in keys) k: '1'}),
      ];
    // Eleven columns at 56 px are 616 px; the pane is 400.
    await _pump(tester, await _prefs(), harness: h, size: const Size(400, 300));
    expect(tester.takeException(), isNull);
    expect(h.horizontal.position.maxScrollExtent, closeTo(216, 0.5));

    h.horizontal.jumpTo(h.horizontal.position.maxScrollExtent);
    await tester.pump();
    expect(
      tester.getRect(find.byKey(cruxTableHeaderKey(_id, 'field:f5'))).right,
      closeTo(400, 0.5),
      reason: 'the header scrolled with the rows',
    );
  });

  testWidgets('a field column sorts from its header', (tester) async {
    final h = await _pump(tester, await _prefs());
    await tester.tap(find.byKey(cruxTableHeaderKey(_id, 'field:address')));
    await tester.pump();
    expect(h.sortedFields, [('address', true)]);
  });

  testWidgets('widths survive a rebuild and come back after a relaunch', (
    tester,
  ) async {
    final prefs = await _prefs();
    final h = await _pump(tester, prefs);
    final before = _dividerRight(tester, 'decoder');
    await tester.drag(_resize('decoder'), const Offset(40, 0));
    await _settleDrag(tester);
    final dragged = _dividerRight(tester, 'decoder');
    expect(dragged, closeTo(before + 40, 0.5));

    // The panel closes and opens again: the table is built from scratch.
    h.show.value = false;
    await tester.pump();
    expect(_resize('decoder'), findsNothing);
    h.show.value = true;
    await tester.pumpAndSettle();
    expect(_dividerRight(tester, 'decoder'), closeTo(dragged, 0.5));

    // A new app (a fresh provider container) reads them from preferences.
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester, prefs);
    expect(_dividerRight(tester, 'decoder'), closeTo(dragged, 0.5));

    // Another decoder set keeps its own widths.
    expect(
      prefs.getString(transactionColumnPrefsKey('uart')),
      isNull,
      reason: 'saved under the APB set only',
    );
  });

  group('locale sweep', () {
    for (final locale in const [
      Locale('en'),
      Locale('zh', 'CN'),
      Locale('zh'),
      Locale('ja'),
      Locale('ko'),
    ]) {
      testWidgets('$locale renders the header, resizes and sorts', (
        tester,
      ) async {
        final h = await _pump(tester, await _prefs(), locale: locale);
        expect(find.byType(CruxTableHeader<String>), findsOneWidget);
        await tester.drag(_resize('decoder'), const Offset(30, 0));
        await _settleDrag(tester);
        await tester.tap(find.byKey(cruxTableHeaderKey(_id, 'field:data')));
        await tester.pump();
        expect(h.sortedFields, [('data', true)]);
        expect(tester.takeException(), isNull);
      });
    }
  });

  test('the layout key is the decoder set, order and repeats aside', () {
    expect(transactionColumnLayoutKey(['uart', 'apb', 'uart']), 'apb+uart');
    expect(transactionColumnPrefsKey('apb+uart'), endsWith('.apb+uart'));
    expect(transactionTableColumns(const ['label']).columns, [
      'rowNumber',
      'decoder',
      'startTime',
      'endTime',
      'label',
      'field:label',
    ], reason: 'a field named like a fixed column is its own column');
    expect(
      transactionTableColumns(const ['a', 'b']),
      transactionTableColumns(const ['a', 'b']),
    );
  });
}
