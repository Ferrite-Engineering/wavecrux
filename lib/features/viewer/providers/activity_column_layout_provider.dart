// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_table/crux_table.dart';

/// The switching activity table's columns, left to right. Each name is part
/// of the header and divider keys (`activityTableHeader-<column>`,
/// `activityTableResize-<column>`) and of the saved widths.
enum ActivityColumn {
  signal,
  transitions,
  toggleRate,
  clock,
  frequency,
  dutyCycle,
}

/// The table's key prefix.
const String kActivityTableId = 'activityTable';

/// The `SharedPreferences` key holding the column widths.
const String kActivityColumnPrefsKey = 'wavecrux.activityReport.columns';

/// The columns with their default weights.
const CruxTableColumns<ActivityColumn> activityColumns =
    CruxTableColumns<ActivityColumn>(
      columns: ActivityColumn.values,
      defaultWeights: <ActivityColumn, double>{
        ActivityColumn.signal: 3,
        ActivityColumn.transitions: 2,
        ActivityColumn.toggleRate: 2,
        ActivityColumn.clock: 1,
        ActivityColumn.frequency: 2,
        ActivityColumn.dutyCycle: 2,
      },
    );

/// The table's column widths, app-wide and remembered.
final CruxColumnLayoutProviders<ActivityColumn> activityColumnLayout =
    CruxColumnLayoutProviders<ActivityColumn>(
      columns: activityColumns,
      prefsKey: kActivityColumnPrefsKey,
      name: 'activityColumnLayout',
    );
