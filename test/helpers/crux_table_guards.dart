// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The column-layout guards every table on the shared model carries (UI
// consistency charter, tables), written once for the tables whose columns are
// an enum with app-wide widths.

import 'dart:convert';

import 'package:crux_material/crux_material.dart';
import 'package:crux_table/crux_table.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Pumps the table under test in [locale] with [overrides] on its scope, and
/// leaves it settled with at least one row.
typedef PumpTable =
    Future<void> Function(
      WidgetTester tester, {
      required Locale locale,
      required List<Override> overrides,
    });

/// Declares the guards for the table [tableId] over [providers].
///
/// [secondColumnText] is the text the first row shows in the second column.
/// [rowHeight] is the header's height.
void cruxTableColumnGuards<C extends Enum>({
  required String tableId,
  required CruxColumnLayoutProviders<C> providers,
  required String secondColumnText,
  required PumpTable pump,
  double headerHeight = kCruxTableRowHeight,
}) {
  final columns = providers.columns.columns;
  final prefsKey = providers.codec.prefsKey;

  Finder header() => find.byType(CruxTableHeader<C>);
  Finder cell(C column) => find.byKey(cruxTableHeaderKey(tableId, column));
  Finder divider(C column) =>
      find.byKey(ValueKey<String>('${tableId}Resize-${column.name}'));
  Rect secondCell(WidgetTester tester) => tester.getRect(
    find.widgetWithText(CruxTableCell, secondColumnText).first,
  );

  Future<void> start(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
    List<Override> overrides = const [],
    Map<String, Object> stored = const {},
  }) async {
    SharedPreferences.setMockInitialValues(stored);
    await pump(tester, locale: locale, overrides: overrides);
  }

  Future<Map<String, Object?>> saved() async {
    final prefs = await SharedPreferences.getInstance();
    return jsonDecode(prefs.getString(prefsKey)!) as Map<String, Object?>;
  }

  Future<void> drag(WidgetTester tester, C column, double dx) async {
    await tester.drag(divider(column), Offset(dx, 0));
    // Lets the divider's double-tap recognizer drop its countdown.
    await tester.pump(const Duration(milliseconds: 100));
  }

  group('$tableId columns', () {
    testWidgets('the header is the shared header, with its tokens', (
      tester,
    ) async {
      await start(tester);
      expect(header(), findsOneWidget);
      expect(tester.getSize(header()).height, headerHeight);
      final theme = Theme.of(tester.element(header()));
      final box = tester.widget<DecoratedBox>(
        find
            .descendant(of: header(), matching: find.byType(DecoratedBox))
            .first,
      );
      final decoration = box.decoration as BoxDecoration;
      expect(decoration.color, theme.colorScheme.surfaceContainerHighest);
      expect(decoration.border!.bottom.color, theme.colorScheme.outlineVariant);
      for (final column in columns) {
        final text = find.descendant(
          of: cell(column),
          matching: find.byType(Text),
        );
        final style = tester.widget<Text>(text).style!;
        expect(style.fontSize, theme.textTheme.labelMedium!.fontSize);
        expect(style.fontWeight, FontWeight.w600);
        expect(style.color, theme.colorScheme.onSurfaceVariant);
        // The label has the cell less its padding and, when sorted, the
        // arrow.
        final sorted = tester
            .widget<CruxSortableHeaderCell>(cell(column))
            .sorted;
        expect(
          tester.renderObject<RenderParagraph>(text).constraints.maxWidth,
          closeTo(
            tester.getSize(cell(column)).width - 16 - (sorted ? 18 : 0),
            0.5,
          ),
          reason: column.name,
        );
      }
    });

    testWidgets('no divider after the last column, which ends at the edge; '
        'dividers are not in semantics', (tester) async {
      await start(tester);
      expect(divider(columns.last), findsNothing);
      expect(
        tester.getRect(cell(columns.last)).right,
        closeTo(tester.getRect(header()).right, 0.5),
      );
      for (final column in columns.take(columns.length - 1)) {
        expect(
          find.descendant(
            of: divider(column),
            matching: find.byType(ExcludeSemantics),
          ),
          findsOneWidget,
        );
      }
    });

    testWidgets('a drag moves the header and the rows together, then saves', (
      tester,
    ) async {
      await start(tester);
      final before = tester.getRect(divider(columns.first)).right;
      expect(secondCell(tester).left, closeTo(before, 0.5));

      await drag(tester, columns.first, 30);

      expect(
        tester.getRect(divider(columns.first)).right,
        closeTo(before + 30, 0.5),
      );
      expect(secondCell(tester).left, closeTo(before + 30, 0.5));
      final weights = await saved();
      expect(
        weights[columns.first.name],
        greaterThan(providers.columns.defaultWeights[columns.first]!),
      );
      expect(
        weights[columns.last.name],
        providers.columns.defaultWeights[columns.last],
      );
    });

    testWidgets('a double-click restores and saves the defaults', (
      tester,
    ) async {
      await start(tester);
      final before = tester.getRect(divider(columns.first)).right;
      await drag(tester, columns.first, 30);
      await tester.tap(divider(columns.first));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(divider(columns.first));
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        tester.getRect(divider(columns.first)).right,
        closeTo(before, 0.5),
      );
      expect(
        (await saved())[columns.first.name],
        providers.columns.defaultWeights[columns.first],
      );
    });

    testWidgets('the widths loaded at launch draw the first frame', (
      tester,
    ) async {
      await start(tester);
      final defaultRight = tester.getRect(divider(columns.first)).right;
      await tester.pumpWidget(const SizedBox.shrink());

      final stored = {
        prefsKey: jsonEncode({
          columns.first.name:
              providers.columns.defaultWeights[columns.first]! * 2,
        }),
      };
      SharedPreferences.setMockInitialValues(stored);
      final loaded = await providers.load();
      await start(
        tester,
        stored: stored,
        overrides: [providers.launchOverride(loaded)],
      );
      expect(
        tester.getRect(divider(columns.first)).right,
        greaterThan(defaultRight + 10),
      );
    });

    for (final locale in const [
      Locale('en'),
      Locale('zh', 'CN'),
      Locale('zh'),
      Locale('ja'),
      Locale('ko'),
    ]) {
      testWidgets('$locale renders, resizes and sorts', (tester) async {
        await start(tester, locale: locale);
        await drag(tester, columns.first, 20);
        await tester.tap(cell(columns.last));
        await tester.pump();
        expect(
          tester.widget<CruxSortableHeaderCell>(cell(columns.last)).sorted,
          isTrue,
        );
        expect(tester.takeException(), isNull);
      });
    }
  });
}
