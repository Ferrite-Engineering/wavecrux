// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_table/crux_table.dart';

/// The commit log's columns, left to right. Each name is part of the header
/// and divider keys (`riscvCommitTableHeader-<column>`,
/// `riscvCommitTableResize-<column>`) and of the saved widths.
enum RiscvCommitColumn { order, pc, instruction, effect }

/// The table's key prefix.
const String kRiscvCommitTableId = 'riscvCommitTable';

/// The `SharedPreferences` key holding the column widths.
const String kRiscvCommitColumnPrefsKey = 'wavecrux.riscvCommitLog.columns';

/// The columns with their default weights.
const CruxTableColumns<RiscvCommitColumn> riscvCommitColumns =
    CruxTableColumns<RiscvCommitColumn>(
      columns: RiscvCommitColumn.values,
      defaultWeights: <RiscvCommitColumn, double>{
        RiscvCommitColumn.order: 0.8,
        RiscvCommitColumn.pc: 1.8,
        RiscvCommitColumn.instruction: 2.7,
        RiscvCommitColumn.effect: 2.7,
      },
    );

/// The commit log's column widths, app-wide and remembered.
final CruxColumnLayoutProviders<RiscvCommitColumn> riscvCommitColumnLayout =
    CruxColumnLayoutProviders<RiscvCommitColumn>(
      columns: riscvCommitColumns,
      prefsKey: kRiscvCommitColumnPrefsKey,
      name: 'riscvCommitColumnLayout',
    );
