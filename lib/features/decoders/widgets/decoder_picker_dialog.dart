// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/enums/decoder_category.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/decoders/l10n/decoder_strings.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/viewer/inspector_openers.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/decoder_chain.dart';
import 'package:wavecrux/services/tabs/active_tab_navigator.dart';
import 'package:wavecrux/shared/widgets/wavecrux_feature_tier_badge.dart';
import 'package:wavecrux/shared/widgets/wavecrux_upgrade_dialog.dart';

/// Modal dialog that lists all registered protocol decoders, grouped by
/// [DecoderCategory] in collapsible sections.
///
/// Each section header shows the localized category name, an icon, and the
/// count of decoders in that group. Categories render in
/// [DecoderCategory.values] declaration order — the fixed display order is
/// locale-independent and groups related protocols together (Serial → AMBA
/// → High-Speed → Test/Management → Ethernet → User Plugins → Custom).
///
/// Each decoder tile shows display name, description, required signal count,
/// and — for tier-gated entries — a [FeatureTierBadge] (PRO/ENT). Tapping an entry
/// routes through `FeatureGate.isAvailable`: when the active tier satisfies
/// the decoder's `requiredTier` (always true during the public-beta period —
/// see `kBetaPeriod`), the dialog closes and the tab's Inspector opens on a
/// new decoder of that type, held as a draft until its Add. Post-beta, an
/// unsatisfied tier surfaces an upgrade prompt instead.
class DecoderPickerDialog extends ConsumerWidget {
  const DecoderPickerDialog({
    required this.signalMap,
    this.autoBindOnSelect = false,
    super.key,
  });

  /// The signals the new decoder may bind: all of the tab's, or the user's
  /// selection for "Apply decoder to selection". Captured from the per-tab
  /// provider by the caller, so the picker offers exactly what was chosen.
  final Map<String, Variable> signalMap;

  /// When true, the new decoder's bindings are pre-filled by the auto-bind
  /// name heuristic against [signalMap]. Set by the signal tree's "Apply
  /// decoder to selection" flow, where [signalMap] is the user's selected
  /// subset and an eager best-guess mapping is the whole point of the
  /// gesture.
  final bool autoBindOnSelect;

  /// Opens [DecoderPickerDialog] as a modal dialog on the tab's own navigator
  /// ([ActiveTab.navigatorFor]), so it is built under the tab's one scope: it
  /// reads the tab's active decoders and starts the new decoder in the tab's
  /// Inspector. With no tab open it uses the root navigator.
  ///
  /// [signalMap] is read from the tab's providers by the caller.
  static Future<void> show(
    BuildContext context, {
    required Map<String, Variable> signalMap,
    bool autoBindOnSelect = false,
  }) {
    return showCruxDialog<void>(
      context: context,
      navigator: ActiveTab.navigatorFor(context),
      builder: (_) => DecoderPickerDialog(
        signalMap: signalMap,
        autoBindOnSelect: autoBindOnSelect,
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10N.of(context);
    // Stacked decoders (those declaring a `parentDecoderId`) are gated:
    // they appear in their own "Stacked Decoders" section only when at
    // least one instance of the parent decoder is currently active in
    // the tab. Until then the parent decoder isn't producing
    // transactions for them to consume, so listing the dependent
    // decoder under its own category section would be misleading.
    //
    // Read the active-decoder list once at build time. The dialog won't
    // refresh if the user activates a parent decoder while the picker
    // is open (uncommon — the parent decoder would have had to be
    // activated from outside the picker, e.g. via right-click on a
    // signal); the next open of the picker will pick up the new state.
    final active = ref.read(activeDecodersProvider);
    final activeDecoderIds = active.map((a) => a.decoderId).toSet();

    // A stream reader (a plugin decoder declaring `inputs`) is listed the
    // same way: only when some active instance has an output it can read.
    bool canFeed(DecoderDefinition def) => def.inputs.any(
      (input) => compatibleInputs(
        definition: def,
        input: input.name,
        state: active,
        registry: DecoderRegistry.instance,
      ).isNotEmpty,
    );

    final allByCategory = DecoderRegistry.instance.listByCategory();
    final regularByCategory = <DecoderCategory, List<DecoderDefinition>>{};
    final stackedAll = <DecoderDefinition>[];
    for (final entry in allByCategory.entries) {
      final regular = <DecoderDefinition>[];
      for (final def in entry.value) {
        if (def.parentDecoderId == null && def.inputs.isEmpty) {
          regular.add(def);
        } else {
          stackedAll.add(def);
        }
      }
      if (regular.isNotEmpty) {
        regularByCategory[entry.key] = regular;
      }
    }
    final stackedVisible = stackedAll
        .where(
          (d) => d.inputs.isNotEmpty
              ? canFeed(d)
              : activeDecoderIds.contains(d.parentDecoderId),
        )
        .toList();

    final grouped = regularByCategory;
    final currentTier = ref.watch(licenseTierProvider);
    // Read `betaPeriodProvider` and compute the gate at the call site
    // (see `_DecoderListTile._onTapDecoder`) instead of routing through
    // `FeatureGate.isAvailable`. `FeatureGate.isAvailable` short-circuits
    // on the compile-time `crux_license` `kBetaPeriod` constant — a
    // provider override does not flip that constant, so `FeatureGate`'s
    // short-circuit always wins during beta and the post-beta
    // upgrade-dialog path is unreachable from widget tests. Computing
    // the equivalent `beta || tier.featureEquivalent.index >=
    // required.index` expression directly preserves identical runtime
    // behavior (during beta both produce true; post-beta both compare
    // active tier vs required tier — the same `featureEquivalent`
    // mapping `FeatureGate` uses) while letting
    // `betaPeriodProvider.overrideWithValue(false)` flip the gate from
    // a test process.
    final beta = ref.watch(betaPeriodProvider);

    return CruxDialog(
      title: l10n.decoderPickerTitle,
      width: 480,
      scrollable: false,
      contentPadding: const EdgeInsets.only(bottom: 8),
      content: SizedBox(
        // Height grew from 360 → 520 when the RISC-V
        // instruction-trace decoder added a third populated category on
        // open core (Serial / AMBA / Instruction Trace). 360 dp left
        // expanded sections clipping siblings out of the ListView's
        // cacheExtent; 520 dp comfortably fits all three categories
        // collapsed plus one expanded.
        height: 520,
        child: grouped.isEmpty
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  l10n.decoderPickerEmptyState,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              )
            : ScrollConfiguration(
                // Adds mouse drag to the app's drag devices; it must not
                // replace them, or a finger cannot scroll the list on a
                // phone or tablet.
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: {
                    ...ScrollConfiguration.of(context).dragDevices,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.trackpad,
                  },
                ),
                // SingleChildScrollView + Column keeps all category sections
                // permanently in the widget tree. The previous ListView with
                // shrinkWrap: true could still unmount tiles whose y-position
                // exceeded viewport + cacheExtent once two categories were
                // expanded — the combined content height (~750 dp for three
                // populated open-core categories with 3-line decoder tiles)
                // exceeded the 520 dp SizedBox + the 250 dp default cacheExtent,
                // causing the third ExpansionTile to be garbage-collected.
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final entry in grouped.entries)
                        _DecoderCategorySection(
                          category: entry.key,
                          decoders: entry.value,
                          currentTier: currentTier,
                          beta: beta,
                          signalMap: signalMap,
                          autoBindOnSelect: autoBindOnSelect,
                        ),
                      if (stackedVisible.isNotEmpty)
                        _StackedDecodersSection(
                          decoders: stackedVisible,
                          currentTier: currentTier,
                          beta: beta,
                          signalMap: signalMap,
                          autoBindOnSelect: autoBindOnSelect,
                        ),
                    ],
                  ),
                ),
              ),
      ),
      actions: [
        CruxDialogAction(
          label: MaterialLocalizations.of(context).cancelButtonLabel,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}

/// One collapsible section in the decoder picker, rendering all decoders
/// in a single [DecoderCategory].
class _DecoderCategorySection extends StatelessWidget {
  const _DecoderCategorySection({
    required this.category,
    required this.decoders,
    required this.currentTier,
    required this.beta,
    required this.signalMap,
    required this.autoBindOnSelect,
  });

  final DecoderCategory category;
  final List<DecoderDefinition> decoders;
  final LicenseTier currentTier;
  final bool beta;
  final Map<String, Variable> signalMap;
  final bool autoBindOnSelect;

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    return ExpansionTile(
      key: ValueKey('decoder_category_${category.name}'),
      leading: Icon(_iconFor(category)),
      title: Text(
        l10n.pickerCategoryHeader(_labelFor(l10n, category), decoders.length),
      ),
      childrenPadding: EdgeInsets.zero,
      tilePadding: const EdgeInsets.symmetric(horizontal: 16),
      children: [
        for (final def in decoders)
          _DecoderListTile(
            definition: def,
            currentTier: currentTier,
            beta: beta,
            signalMap: signalMap,
            autoBindOnSelect: autoBindOnSelect,
          ),
      ],
    );
  }

  static IconData _iconFor(DecoderCategory category) => switch (category) {
    DecoderCategory.serial => Icons.cable,
    DecoderCategory.automotive => Icons.directions_car_outlined,
    DecoderCategory.amba => Icons.memory,
    DecoderCategory.highSpeed => Icons.speed,
    DecoderCategory.testManagement => Icons.bug_report_outlined,
    DecoderCategory.ethernet => Icons.lan_outlined,
    DecoderCategory.instructionTrace => Icons.code_outlined,
    DecoderCategory.userPlugin => Icons.extension_outlined,
    DecoderCategory.custom => Icons.category_outlined,
  };

  static String _labelFor(L10N l10n, DecoderCategory category) =>
      switch (category) {
        DecoderCategory.serial => l10n.decoderCategorySerial,
        DecoderCategory.automotive => l10n.decoderCategoryAutomotive,
        DecoderCategory.amba => l10n.decoderCategoryAmba,
        DecoderCategory.highSpeed => l10n.decoderCategoryHighSpeed,
        DecoderCategory.testManagement => l10n.decoderCategoryTestManagement,
        DecoderCategory.ethernet => l10n.decoderCategoryEthernet,
        DecoderCategory.instructionTrace =>
          l10n.decoderCategoryInstructionTrace,
        DecoderCategory.userPlugin => l10n.decoderCategoryUserPlugin,
        DecoderCategory.custom => l10n.decoderCategoryCustom,
      };
}

/// One decoder row. An insufficient-tier tap is counted as `tier.gate_hit` by
/// [WaveCruxUpgradeDialog.show], when the dialog opens. The allowed path stays
/// uninstrumented here: `decoder.opened` already counts it, from
/// `addDecoder`, which is the one seam every activation passes through.
class _DecoderListTile extends StatelessWidget {
  const _DecoderListTile({
    required this.definition,
    required this.currentTier,
    required this.beta,
    required this.signalMap,
    required this.autoBindOnSelect,
  });

  final DecoderDefinition definition;
  final LicenseTier currentTier;

  /// Public-beta short-circuit read from `betaPeriodProvider` by the
  /// parent `DecoderPickerDialog`. Combined with
  /// `FeatureGate.isAvailable` at the gate-check call site below so
  /// tests can flip the post-beta path by overriding
  /// `betaPeriodProvider` to `false`. See the parent for the full
  /// rationale.
  final bool beta;

  final Map<String, Variable> signalMap;

  /// Forwarded to the new decoder's draft: see
  /// [DecoderPickerDialog.autoBindOnSelect].
  final bool autoBindOnSelect;

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    final required = definition.requiredSignals;
    final optional = definition.optionalSignals;

    final signalSummary = [
      if (required.isNotEmpty)
        l10n.decoderPickerRequiredSignals(
          required.map((s) => s.name).join(', '),
        ),
      if (optional.isNotEmpty)
        l10n.decoderPickerOptionalSignals(
          optional.map((s) => s.name).join(', '),
        ),
    ].join('  ·  ');

    // For stacked decoders, look up the parent display name so the
    // "Stacks on <Parent>" badge reads naturally instead of carrying
    // the raw registry id.
    String? parentDisplayName;
    final parentId = definition.parentDecoderId;
    if (parentId != null) {
      final parentDef = DecoderRegistry.instance.getDefinition(parentId);
      parentDisplayName = parentDef == null
          ? parentId
          : DecoderStrings.decoderName(
              l10n,
              parentDef.id,
              parentDef.displayName,
            );
    }

    final description = DecoderStrings.decoderDescription(
      l10n,
      definition.id,
      definition.description,
    );

    // A two-line Crux Desktop row (40 px): the description ellipsizes on one
    // line and the full text, signal summary included, is the hover tooltip
    // (charter 1.11), where the old three-line row grew to fit it.
    return CruxListRow(
      title: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              DecoderStrings.decoderName(
                l10n,
                definition.id,
                definition.displayName,
              ),
            ),
          ),
          if (definition.requiredTier != LicenseTier.openCore &&
              definition.requiredTier != LicenseTier.edu) ...[
            const SizedBox(width: 8),
            WaveCruxFeatureTierBadge(requiredTier: definition.requiredTier),
          ],
          if (parentDisplayName != null) ...[
            const SizedBox(width: 8),
            _StacksOnBadge(label: l10n.decoderStacksOnBadge(parentDisplayName)),
          ],
          for (final stream in {
            for (final i in definition.inputs) i.stream,
          }) ...[
            const SizedBox(width: 8),
            _StacksOnBadge(label: l10n.decoderPickerReadsStream(stream)),
          ],
        ],
      ),
      subtitle: Tooltip(
        message: signalSummary.isEmpty
            ? description
            : '$description\n$signalSummary',
        child: Text(description),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _onTapDecoder(context),
    );
  }

  void _onTapDecoder(BuildContext context) {
    // Equivalent to `FeatureGate.isAvailable(definition.requiredTier,
    // currentTier) || beta`, but bypasses `FeatureGate.isAvailable`'s
    // compile-time `kBetaPeriod` short-circuit so tests can flip the
    // gate by overriding `betaPeriodProvider`. See the parent dialog's
    // `build` for the full rationale.
    final allowed =
        beta ||
        currentTier.featureEquivalent.index >= definition.requiredTier.index;
    if (allowed) {
      // The picker is built under the tab's scope: start the new decoder in
      // that container, read before the pop, and open the tab's Inspector on
      // it. The draft is held there until its Add.
      final tab = ProviderScope.containerOf(context, listen: false);
      final host = Navigator.of(context).context;
      Navigator.of(context).pop();
      startNewDecoderInInspector(
        host,
        tab,
        definition: definition,
        autoBind: autoBindOnSelect,
        autoBindSignals: signalsByFullPath(signalMap),
      );
    } else {
      _showUpgradeDialog(context);
    }
  }

  void _showUpgradeDialog(BuildContext context) {
    final l10n = L10N.of(context);
    // The suite's gate-denial convention, and so the one countable denial.
    // Unreachable during the beta by construction — the gate above
    // short-circuits to allow — which matches telemetry's own dark launch and
    // is not dead code to be "fixed". The dialog records the hit, and only
    // when it opens, so a repeated activation counts once.
    unawaited(
      WaveCruxUpgradeDialog.show(
        context,
        featureLabel: DecoderStrings.decoderName(
          l10n,
          definition.id,
          definition.displayName,
        ),
        requiredTier: definition.requiredTier,
        // One closed id for this call site, not `definition.id`: the
        // question is which locked *area* drives upgrade intent, and a
        // runtime-loaded plugin could not report an id we authored anyway.
        // NEVER the localized `featureLabel` above.
        gateFeatureId: 'decoder_pack',
      ),
    );
  }
}

/// Dedicated picker section for decoders that consume another decoder's
/// output ([DecoderDefinition.parentDecoderId] != null, or stream
/// [DecoderDefinition.inputs]). The parent `DecoderPickerDialog` filters
/// the global list and only forwards stacked decoders whose parent is
/// currently active, and stream readers some active output can feed, so this
/// widget
/// trusts its inputs and simply renders them in their own
/// `ExpansionTile`.
class _StackedDecodersSection extends StatelessWidget {
  const _StackedDecodersSection({
    required this.decoders,
    required this.currentTier,
    required this.beta,
    required this.signalMap,
    required this.autoBindOnSelect,
  });

  final List<DecoderDefinition> decoders;
  final LicenseTier currentTier;
  final bool beta;
  final Map<String, Variable> signalMap;
  final bool autoBindOnSelect;

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    return ExpansionTile(
      key: const ValueKey('decoder_category_stacked'),
      leading: const Icon(Icons.layers_outlined),
      title: Text(
        l10n.pickerCategoryHeader(
          l10n.decoderCategoryStacked,
          decoders.length,
        ),
      ),
      childrenPadding: EdgeInsets.zero,
      tilePadding: const EdgeInsets.symmetric(horizontal: 16),
      children: [
        for (final def in decoders)
          _DecoderListTile(
            definition: def,
            currentTier: currentTier,
            beta: beta,
            signalMap: signalMap,
            autoBindOnSelect: autoBindOnSelect,
          ),
      ],
    );
  }
}

/// Small inline badge ("Stacks on SPI", "Reads pcie.tlp") rendered next to
/// a stacked decoder's name in the picker. Uses the theme's secondary
/// container surface so it visually contrasts with `WaveCruxFeatureTierBadge`
/// (which uses the brand colour) — the two badges can coexist on the same
/// row without colour clash.
class _StacksOnBadge extends StatelessWidget {
  const _StacksOnBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: scheme.onSecondaryContainer,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
