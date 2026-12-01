// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_license/crux_license.dart';

/// The product name stamped in an export's educational-license mark.
///
/// A brand name, so it is the same in every locale and is not an ARB string.
const String kWaveCruxEduMarkProductName = 'WaveCrux';

/// The mark to stamp on an image exported under [status], or `null` when the
/// license is not educational.
///
/// Always English: an exported image travels to readers in any locale, so it
/// says the same thing everywhere.
///
/// For exports a person looks at (PNG, SVG). Never for data a tool reads
/// back: VCD, SAIF, CSV, JSON and session files stay exactly as written.
///
/// The status-bar chip's label and tooltip are not here: `CruxEduStatusChip`
/// reads the locale's set from `crux_license` itself.
String? waveCruxEduExportMark(CruxLicenseStatus status) =>
    cruxEduExportMark(status, kWaveCruxEduMarkProductName);
