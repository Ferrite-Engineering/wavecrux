// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_about_dialog/crux_about_dialog.dart'
    show kCruxFerriteSquareLogoAsset;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wavecrux/core/app_info/application_branding.dart';
import 'package:wavecrux/core/app_info/build_info_fallback.dart';

part 'application_branding_provider.g.dart';

/// Provides [ApplicationBranding] for the running WaveCrux build.
///
/// The open-core default exposes Ferrite Engineering identity. The
/// Pro overlay may override this provider for white-label
/// deployments that need a different company name, logo, or website URL.
///
/// Both logo paths are full asset-bundle keys, so they resolve in the Pro
/// overlay build too: the wide logo lives in this package, the square logo the
/// About banner shows ships in `crux_about_dialog`.
@Riverpod(keepAlive: true)
ApplicationBranding applicationBranding(Ref ref) {
  return ApplicationBranding(
    companyName: 'Ferrite Engineering',
    logoAsset: 'packages/wavecrux/assets/branding/ferrite_engineering_logo.png',
    logoSquareAsset: kCruxFerriteSquareLogoAsset,
    copyrightYear: resolveCopyrightYear(kBuildYear),
    websiteUrl: 'https://ferriteengineering.com',
  );
}
