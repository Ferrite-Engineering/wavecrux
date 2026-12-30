// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
import 'package:wavecrux/core/license/wavecrux_license_badge_strings.dart';
import 'package:wavecrux/core/license/wavecrux_upgrade_dialog_strings.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/shared/widgets/wavecrux_feature_tier_badge.dart';
import 'package:wavecrux/shared/widgets/wavecrux_upgrade_dialog.dart';

/// The locked state of an item this seat's tier does not include, drawn where
/// the item would have been: WaveCrux's binding of the suite's one withheld
/// shape, `CruxWithheldNotice` in `crux_license`.
///
/// A session restore puts back what it saved, and some of that can be sold at
/// a tier this seat does not have: a session saved during the public beta, or
/// one edited by hand. The consumer that would run the item withholds it
/// (see `tierUnlockedProvider`), and this is what it draws instead, because a
/// withheld item that simply vanished, or that fell back to something plainer
/// without saying so, would read as a broken session.
///
/// It says the suite's withheld sentence (the item requires a tier, was left
/// out, and the rest stands), localized in `crux_license`, with
/// WaveCrux's own tier names from its upgrade-dialog binding. What this file
/// adds is WaveCrux's: the tier badge that records an impression
/// ([WaveCruxFeatureTierBadge]), the See pricing action of a build that can
/// sell, and the upgrade dialog that records the gate hit under
/// [gateFeatureId] when a row or chip is tapped ([WaveCruxUpgradeDialog]).
///
/// It is only ever drawn in place of the item, never as a replacement for it:
/// the item stays in the session, so the next save writes it back and an
/// upgrade brings it back.
class WaveCruxWithheldNotice extends StatelessWidget {
  /// Creates the notice for the item labelled [featureLabel], which needs
  /// [requiredTier].
  const WaveCruxWithheldNotice({
    required this.featureLabel,
    required this.requiredTier,
    required this.gateFeatureId,
    this.layout = CruxWithheldNoticeLayout.panel,
    super.key,
  });

  /// Localized label of the withheld item, as the surface it sits on names
  /// it.
  final String featureLabel;

  /// The tier that unlocks the item ([LicenseTier.pro] or
  /// [LicenseTier.enterprise]).
  final LicenseTier requiredTier;

  /// The closed id the upgrade dialog counts a tap under
  /// (`kWavecruxGateFeatureIds`): the same id as the picker that sells the
  /// item, because the item is the same whichever door the user reached it
  /// through.
  final String gateFeatureId;

  /// How much room the notice has.
  final CruxWithheldNoticeLayout layout;

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    return CruxWithheldNotice(
      featureName: featureLabel,
      requiredTier: requiredTier,
      badgeStrings: WaveCruxLicenseBadgeStrings(l10n),
      dialogStrings: WaveCruxUpgradeDialogStrings(
        l10n,
        MaterialLocalizations.of(context).okButtonLabel,
      ),
      layout: layout,
      onSeePricing: cruxSeePricingActionFor(context),
      onActivate: () => unawaited(
        WaveCruxUpgradeDialog.show(
          context,
          featureLabel: featureLabel,
          requiredTier: requiredTier,
          gateFeatureId: gateFeatureId,
        ),
      ),
      badgeBuilder: (tier) => WaveCruxFeatureTierBadge(requiredTier: tier),
    );
  }
}
