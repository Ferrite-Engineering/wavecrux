// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_license/crux_license.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/license/wavecrux_edu_notice_strings.dart';

CruxLicenseStatus _status(LicenseTier tier) => CruxLicenseStatus(
  activation: CruxLicenseActivation.active,
  grant: LicenseGrant(
    issuerId: kEduLicenseIssuerId,
    tier: tier,
    products: CruxProduct.values.toSet(),
    licenseId: 'lic-1',
    email: 'student@example.edu',
    expiry: DateTime.utc(2027, 8, 2, 12),
  ),
);

void main() {
  // The chip's label and tooltip come from crux_license's own localized set
  // (status_bar_test.dart checks what each locale shows); only the export
  // mark, which names the product, is WaveCrux's.
  group('waveCruxEduExportMark', () {
    test('marks an educational license, in English and WaveCrux’s name', () {
      expect(
        waveCruxEduExportMark(_status(LicenseTier.edu)),
        'Made with WaveCrux Educational · Non-commercial use only',
      );
    });

    test('is null for open core, Pro and Enterprise', () {
      expect(waveCruxEduExportMark(CruxLicenseStatus.openCore), isNull);
      expect(waveCruxEduExportMark(_status(LicenseTier.pro)), isNull);
      expect(waveCruxEduExportMark(_status(LicenseTier.enterprise)), isNull);
    });
  });
}
