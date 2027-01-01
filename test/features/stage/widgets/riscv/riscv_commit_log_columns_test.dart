// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The Commit Inspector's log on the suite's one table model: the shared
// column guards, sorting by each column, what a landing does to a sorted log,
// and the row's one announcement.

@TestOn('vm')
library;

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_table/crux_table.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/features/stage/providers/riscv_commit_column_layout_provider.dart';
import 'package:wavecrux/features/stage/providers/riscv_commit_landing_provider.dart';

import '../../../../helpers/crux_table_guards.dart';
import '../../../../helpers/generated_vcd_fixture.dart';
import '_riscv_commit_harness.dart';

Finder _header(RiscvCommitColumn column) =>
    find.byKey(cruxTableHeaderKey(kRiscvCommitTableId, column));

/// The "#" cells on screen, top to bottom.
List<String> _orders(WidgetTester tester) =>
    _cells(tester, RiscvCommitColumn.order);

/// The cells of [column] on screen, top to bottom.
List<String> _cells(WidgetTester tester, RiscvCommitColumn column) {
  final left = tester.getRect(_header(column)).left;
  final cells = find.descendant(
    of: find.byType(ListView),
    matching: find.byType(CruxTableCell),
  );
  final found = <(double, String)>[];
  for (var i = 0; i < cells.evaluate().length; i++) {
    final rect = tester.getRect(cells.at(i));
    if ((rect.left - left).abs() > 0.5) continue;
    found.add((rect.top, tester.widget<CruxTableCell>(cells.at(i)).text));
  }
  found.sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final entry in found) entry.$2];
}

void main() {
  late GeneratedVcdFixture fixture;

  setUpAll(() {
    fixture = GeneratedVcdFixture.load(cleanRvfiFixture);
  });

  cruxTableColumnGuards<RiscvCommitColumn>(
    tableId: kRiscvCommitTableId,
    providers: riscvCommitColumnLayout,
    // The first retirement's PC.
    secondColumnText: '0x8000_0000',
    headerHeight: 44,
    pump: (tester, {required locale, required overrides}) async {
      await pumpRiscvCommit(
        tester,
        fixture: fixture,
        instance: riscvCommitInstance(fixture),
        locale: locale,
        overrides: overrides,
      );
    },
  );

  testWidgets('the log opens in retirement order and reverses', (tester) async {
    await pumpRiscvCommit(
      tester,
      fixture: fixture,
      instance: riscvCommitInstance(fixture),
    );
    final opened = _orders(tester);
    expect(opened, hasLength(8));

    await tester.tap(_header(RiscvCommitColumn.order));
    await tester.pump();
    expect(_orders(tester), opened.reversed.toList());

    // A column sorts ascending on its first click.
    await tester.tap(_header(RiscvCommitColumn.pc));
    await tester.pump();
    expect(_orders(tester), opened);
  });

  testWidgets('instruction and effect sort by the text in the cell', (
    tester,
  ) async {
    await pumpRiscvCommit(
      tester,
      fixture: fixture,
      instance: riscvCommitInstance(fixture),
    );
    for (final column in [
      RiscvCommitColumn.instruction,
      RiscvCommitColumn.effect,
    ]) {
      final expected = _cells(tester, column)..sort();

      await tester.tap(_header(column));
      await tester.pump();
      expect(_cells(tester, column), expected);

      await tester.tap(_header(column));
      await tester.pump();
      expect(_cells(tester, column), expected.reversed.toList());
    }
  });

  testWidgets('a landing puts a sorted log back in retirement order', (
    tester,
  ) async {
    final container = await pumpRiscvCommit(
      tester,
      fixture: fixture,
      instance: riscvCommitInstance(fixture),
    );
    final opened = _orders(tester);
    await tester.tap(_header(RiscvCommitColumn.order));
    await tester.pump();

    container
        .read(riscvCommitLandingProvider.notifier)
        .record(
          streamId: CxpStreamCoordinate.riscvFormalTraceStepStreamId,
          sequenceIndex: 7,
          time: fixture.source.endTime,
          subId: 'ch0',
          order: 7,
          channelIndex: 0,
        );
    await tester.pumpAndSettle();

    expect(_orders(tester).last, opened.last);
    expect(
      tester
          .widget<CruxSortableHeaderCell>(_header(RiscvCommitColumn.order))
          .ascending,
      isTrue,
    );
  });

  testWidgets('a row is read as one sentence', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpRiscvCommit(
      tester,
      fixture: fixture,
      instance: riscvCommitInstance(fixture),
    );
    expect(
      find.bySemanticsLabel(RegExp('PC 0x8000_0000, addi t0')),
      findsOneWidget,
    );
    semantics.dispose();
  });
}
