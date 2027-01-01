// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/app_info/application_branding_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // crux-shared#102: the About banner showed an empty box where the Ferrite
  // logo belongs, because its errorBuilder hides a failed load. The About
  // dialog passes these keys to the banner as is, so load them straight from
  // the asset bundle.
  test('the About banner logo loads from the asset bundle', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final path = container.read(applicationBrandingProvider).logoSquareAsset;

    final data = await rootBundle.load(path);

    expect(data.lengthInBytes, greaterThan(0), reason: path);
  });

  test('the wide logo key loads from the asset bundle', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final path = container.read(applicationBrandingProvider).logoAsset;

    final data = await rootBundle.load(path);

    expect(data.lengthInBytes, greaterThan(0), reason: path);
  });
}
