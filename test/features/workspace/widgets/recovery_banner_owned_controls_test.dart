// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_ide_layout/crux_ide_layout.dart'
    show CruxButton, CruxButtonVariant, CruxIconButton;
import 'package:crux_ide_layout/crux_ide_layout_testing.dart';
import 'package:crux_material/crux_material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/device_class.dart';
import 'package:wavecrux/features/workspace/providers/startup_recovery_providers.dart';
import 'package:wavecrux/features/workspace/widgets/recovery_banner.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// The recovery banner's two actions are the owned `CruxButton`, and each
/// fires its own callback. The dismiss glyph is the owned `CruxIconButton`
/// without its tooltip: the strip sits above the Navigator's Overlay, where a
/// Tooltip cannot be built (`recovery_banner_test.dart` pins that).
void main() {
  Future<void> pump(
    WidgetTester tester, {
    required VoidCallback onResume,
    required VoidCallback onReset,
    Locale? locale,
  }) => tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: L10N.localizationsDelegates,
      supportedLocales: L10N.supportedLocales,
      home: Scaffold(
        body: RecoveryBanner(
          reason: StartupRecoveryReason.interrupted,
          deviceClass: DeviceClass.desktop,
          canResume: true,
          onResume: onResume,
          onReset: onReset,
          onDismiss: () {},
        ),
      ),
    ),
  );

  testWidgets('Resume and Reset are CruxButtons that fire their callbacks', (
    tester,
  ) async {
    var resumed = 0;
    var reset = 0;
    await pump(tester, onResume: () => resumed++, onReset: () => reset++);
    final l10n = L10N.of(tester.element(find.byType(RecoveryBanner)));

    expect(find.byType(CruxButton), findsNWidgets(2));
    expect(find.byType(TextButton), findsNothing);

    await tester.tap(findCruxButton(l10n.recoveryBannerResumeAction));
    await tester.pump();
    expect((resumed, reset), (1, 0));

    await tester.tap(findCruxButton(l10n.recoveryBannerResetAction));
    await tester.pump();
    expect((resumed, reset), (1, 1));
  });

  testWidgets('dismiss is a CruxIconButton with no tooltip, still named', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pump(tester, onResume: () {}, onReset: () {});
    final l10n = L10N.of(tester.element(find.byType(RecoveryBanner)));

    final dismiss = findCruxIconButton(l10n.recoveryBannerDismissLabel);
    expect(tester.widget<CruxIconButton>(dismiss).showTooltip, isFalse);
    expect(
      find.descendant(of: dismiss, matching: find.byType(Tooltip)),
      findsNothing,
    );
    expect(
      find.bySemanticsLabel(l10n.recoveryBannerDismissLabel),
      findsOneWidget,
    );
    semantics.dispose();
  });

  testWidgets('both actions take the neutral variant', (tester) async {
    await pump(tester, onResume: () {}, onReset: () {});
    final variants = tester
        .widgetList<CruxButton>(find.byType(CruxButton))
        .map((b) => b.variant)
        .toSet();
    expect(variants, {CruxButtonVariant.normal});
  });

  for (final locale in const [
    Locale('en'),
    Locale('zh', 'CN'),
    Locale('ja'),
    Locale('ko'),
  ]) {
    testWidgets('locale sweep: renders both actions in $locale', (
      tester,
    ) async {
      await pump(tester, onResume: () {}, onReset: () {}, locale: locale);
      expect(tester.takeException(), isNull);
      expect(find.byType(CruxButton), findsNWidgets(2));
    });
  }
}
