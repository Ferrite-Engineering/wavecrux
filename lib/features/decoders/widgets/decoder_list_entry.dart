// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_license/crux_license.dart';
import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/license/tier_unlocked_provider.dart';
import 'package:wavecrux/core/mobile_metrics.dart';
import 'package:wavecrux/core/theme/wavecrux_colors.dart';
import 'package:wavecrux/core/theme/wavecrux_theme.dart';
import 'package:wavecrux/core/ui/menu_position.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/features/decoders/constants/transaction_lane_constants.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/decoders/providers/decoder_row_colors_provider.dart';
import 'package:wavecrux/features/decoders/providers/transaction_table_provider.dart';
import 'package:wavecrux/features/viewer/inspector_openers.dart';
import 'package:wavecrux/features/viewer/providers/inspector_providers.dart';
import 'package:wavecrux/features/viewer/widgets/signal_color_picker_dialog.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';
import 'package:wavecrux/shared/widgets/platform_context_menu.dart';
import 'package:wavecrux/shared/widgets/wavecrux_withheld_notice.dart';

/// The status line of a decoder row whose input left it empty, or null when
/// it has no inputs or its inputs are fine: the sentence for
/// [ActiveDecoder.inputStatus], prefixed with the input's name (its display
/// name, else its name) through `decoderInputStatusOnInput` when the decoder
/// declares more than one input.
String? decoderInputStatusLine(
  L10N l10n,
  ActiveDecoder decoder,
  DecoderDefinition? definition,
) {
  final sentence = switch (decoder.inputStatus) {
    DecoderInputStatus.none || DecoderInputStatus.ok => null,
    DecoderInputStatus.unbound => l10n.decoderInputStatusUnbound,
    DecoderInputStatus.unavailable => l10n.decoderInputStatusUnavailable,
    DecoderInputStatus.withheld => l10n.decoderInputStatusWithheld,
    DecoderInputStatus.failed => l10n.decoderInputStatusFailed,
    DecoderInputStatus.cycle => l10n.decoderInputStatusCycle,
    DecoderInputStatus.incompatible => l10n.decoderInputStatusIncompatible,
    DecoderInputStatus.tooLarge => l10n.decoderInputStatusTooLarge,
    DecoderInputStatus.loadFailed => l10n.decoderInputStatusLoadFailed,
  };
  if (sentence == null) return null;
  final input = decoder.inputStatusInput;
  if (definition == null || input == null) return sentence;
  if (definition.inputNames.length < 2) return sentence;
  final name = definition.inputNamed(input)?.displayName ?? input;
  return l10n.decoderInputStatusOnInput(name, sentence);
}

/// One row representing an active protocol decoder in the
/// [SignalListPanel]'s bottom band, vertically aligned with the
/// corresponding transaction lane painted on the [WaveformCanvas].
///
/// Replaces the per-lane decoder name label that used to be painted at the
/// left edge of each transaction lane on the canvas. Moving it here removes
/// the visual conflict where a transaction starting at t=0 rendered under
/// the label, and gives long-press / right-click a natural anchor for the
/// Configure / Remove actions.
///
/// Height matches [transactionLaneHeight] so this row + its sibling
/// transaction lane stay in sync as the user vertically scrolls.
///
/// A decoder that reads another decoder's output and was left empty by it
/// (no input chosen, its input stopped with an error, a loop) says why after
/// its label, in the same place: [decoderInputStatusLine].
///
/// A decoder this seat's tier does not include (a Pro decoder a restored
/// session brought back after the beta) is not run, so its lane is empty; the
/// row says why in place of its label, "“USB 2.0 #1” requires WaveCrux Pro.",
/// and a tap opens the upgrade dialog. Configure and Remove still work: the
/// decoder is the user's, and stays in the session until they remove it.
class DecoderListEntry extends ConsumerWidget {
  const DecoderListEntry({
    required this.decoder,
    required this.index,
    super.key,
  });

  /// The active decoder this row represents.
  final ActiveDecoder decoder;

  /// Position of [decoder] in [activeDecodersProvider]'s list: the palette
  /// color by position, [transactionLaneColorForIndex], for a frame where
  /// [decoderRowColorsProvider] has not caught up with the decoders.
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10N.of(context);
    final deviceClass = ref.watch(deviceClassProvider);
    final metrics = MobileMetrics.of(context, deviceClass);
    final colors =
        Theme.of(context).extension<WavecruxColorExtension>() ??
        const WavecruxColorExtension.dark();

    final definition = DecoderRegistry.instance.getDefinition(
      decoder.decoderId,
    );
    final baseName = definition?.displayName ?? decoder.decoderId;
    final displayName = l10n.decoderInstanceLabel(
      baseName,
      decoder.instanceNumber,
    );

    // The row's own color, its data signal's, or its palette color: the one
    // the canvas draws its transaction lane in.
    final laneColor = ref.watch(
      decoderRowColorsProvider.select(
        (colors) => colors[decoder.id] ?? transactionLaneColorForIndex(index),
      ),
    );
    final requiredTier = definition?.requiredTier ?? LicenseTier.openCore;
    final unlocked = ref.watch(tierUnlockedProvider(requiredTier));
    final inputStatus = decoderInputStatusLine(l10n, decoder, definition);

    return PlatformContextMenu(
      onContextMenu: (pos) => _showContextMenu(
        context,
        ref,
        pos,
        displayName: displayName,
        laneColor: laneColor,
      ),
      child: Container(
        // Subtle tint of the lane color so the row reads as belonging to
        // the matching transaction lane on the canvas. Mirrors the alpha
        // used by the canvas's transaction-lane background paint.
        color: laneColor.withValues(alpha: 0.06),
        height: transactionLaneHeight,
        child: Row(
          children: [
            // ── Color swatch (44 dp hit on touch, even though the swatch
            // itself is non-interactive: the surrounding hit area keeps
            // the decoder row visually consistent with the signal rows
            // above it without introducing a tap action that doesn't
            // exist for canvas transaction lanes).
            SizedBox(
              width: metrics.touchTarget,
              height: transactionLaneHeight,
              child: Center(
                child: Container(
                  width: metrics.colorSwatch,
                  height: metrics.colorSwatch,
                  decoration: BoxDecoration(
                    color: laneColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
            // ── Decoder instance label (e.g. "SPI #1"). Per
            // ARCHITECTURE.md §3.1.8.14 the truncated text pairs with a
            // tooltip (desktop hover) AND the long-press / right-click
            // context menu's path-header item below.
            Expanded(
              child: unlocked && inputStatus != null
                  ? _InputStatusLine(
                      displayName: displayName,
                      status: inputStatus,
                      color: laneColor,
                      fontSize: metrics.monoText,
                    )
                  : unlocked
                  ? Tooltip(
                      message: displayName,
                      waitDuration: const Duration(milliseconds: 600),
                      triggerMode: TooltipTriggerMode.manual,
                      child: Text(
                        displayName,
                        style: TextStyle(
                          fontFamily: WavecruxColors.monoFontFamily,
                          fontFamilyFallback:
                              WavecruxColors.monoFontFamilyFallback,
                          fontSize: metrics.monoText,
                          color: laneColor,
                          fontWeight: FontWeight.w600,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                  : WaveCruxWithheldNotice(
                      featureLabel: displayName,
                      requiredTier: requiredTier,
                      // The decoder picker's id: the same pack, reached
                      // through a restore instead of the picker.
                      gateFeatureId: 'decoder_pack',
                      layout: CruxWithheldNoticeLayout.row,
                    ),
            ),
            // ── Remove button (desktop only).
            //
            // The decoder row's intrinsic height is fixed at
            // [transactionLaneHeight] (28 dp) so it stays aligned with the
            // canvas transaction lane. On touch device classes the
            // 44 dp `touchTarget` floor (ARCHITECTURE.md §3.1.8.3) cannot
            // fit inside a 28 dp row. Rather than expand the lane (which
            // would propagate to the canvas + value column), the remove
            // affordance is gated to desktop where `touchTarget` = 28 dp.
            // On touch, removal happens via the long-press context menu
            // (Remove item) which the entire row dispatches via
            // [PlatformContextMenu] — no visible affordance lost, since
            // the canvas lane has no remove affordance either.
            if (!metrics.isTouch)
              Tooltip(
                message: l10n.decoderLaneRemove,
                triggerMode: TooltipTriggerMode.manual,
                child: Semantics(
                  button: true,
                  label: l10n.accessibilityRemoveSignal(displayName),
                  child: GestureDetector(
                    onTap: () => _removeDecoder(ref),
                    behavior: HitTestBehavior.translucent,
                    child: SizedBox(
                      width: metrics.touchTarget,
                      height: metrics.touchTarget,
                      child: Center(
                        child: Icon(
                          Icons.close,
                          size: metrics.iconSize * 0.7,
                          color: colors.timeRulerTick,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _showContextMenu(
    BuildContext context,
    WidgetRef ref,
    Offset position, {
    required String displayName,
    required Color laneColor,
  }) async {
    final l10n = L10N.of(context);
    final hasOwnColor = decoder.argbColor != null;

    final items = <PopupMenuEntry<_DecoderRowMenuAction>>[
      // Path-header item per ARCHITECTURE.md §3.1.8.14 — the truncated
      // row label is always revealed in full the moment the menu opens.
      PopupMenuItem<_DecoderRowMenuAction>(
        enabled: false,
        height: 28,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Text(
            displayName,
            style: TextStyle(
              fontFamily: WavecruxColors.monoFontFamily,
              fontFamilyFallback: WavecruxColors.monoFontFamilyFallback,
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            softWrap: true,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
      const PopupMenuDivider(),
      // ── Change color: the signal row's item, swatch and picker.
      PopupMenuItem<_DecoderRowMenuAction>(
        value: _DecoderRowMenuAction.changeColor,
        child: Row(
          children: [
            Container(
              width: 12,
              height: 12,
              margin: const EdgeInsets.only(right: 8),
              decoration: BoxDecoration(
                color: laneColor,
                shape: BoxShape.circle,
              ),
            ),
            Text(
              l10n.signalListChangeColor,
              style: const TextStyle(fontSize: 13),
            ),
          ],
        ),
      ),
      // ── Reset color: back to the data signal's color (or the palette's).
      // Only while the row has a color of its own; otherwise there is
      // nothing to reset.
      if (hasOwnColor)
        PopupMenuItem<_DecoderRowMenuAction>(
          value: _DecoderRowMenuAction.resetColor,
          child: Row(
            children: [
              Icon(
                Icons.format_color_reset_outlined,
                size: 13,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                l10n.decoderLaneResetColor,
                style: const TextStyle(fontSize: 13),
              ),
            ],
          ),
        ),
      PopupMenuItem<_DecoderRowMenuAction>(
        value: _DecoderRowMenuAction.configure,
        child: Row(
          children: [
            Icon(
              Icons.settings_outlined,
              size: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Text(
              l10n.decoderLaneConfigure,
              style: const TextStyle(fontSize: 13),
            ),
          ],
        ),
      ),
      PopupMenuItem<_DecoderRowMenuAction>(
        value: _DecoderRowMenuAction.remove,
        child: Row(
          children: [
            Icon(
              Icons.close,
              size: 13,
              color: Theme.of(context).colorScheme.error,
            ),
            const SizedBox(width: 6),
            Text(l10n.decoderLaneRemove, style: const TextStyle(fontSize: 13)),
          ],
        ),
      ),
    ];

    final menuPosition = rootMenuPositionForPoint(context, position);
    if (menuPosition == null) return;
    final result = await showRootMenu<_DecoderRowMenuAction>(
      context: context,
      position: menuPosition,
      items: items,
    );
    if (!context.mounted) return;
    switch (result) {
      case _DecoderRowMenuAction.changeColor:
        final picked = await SignalColorPickerDialog.show(
          context,
          laneColor,
          title: l10n.decoderColorPickerTitle,
        );
        if (picked != null && context.mounted) {
          ref
              .read(activeDecodersProvider.notifier)
              .setColor(decoder.id, picked.toARGB32());
        }
      case _DecoderRowMenuAction.resetColor:
        ref.read(activeDecodersProvider.notifier).setColor(decoder.id, null);
      case _DecoderRowMenuAction.configure:
        _configureDecoder(context);
      case _DecoderRowMenuAction.remove:
        _removeDecoder(ref);
      case null:
        break;
    }
  }

  /// Opens the decoder in this tab's Inspector, with focus. The row is
  /// mounted inside the tab's provider scope, so the container found here is
  /// the tab's.
  void _configureDecoder(BuildContext context) {
    if (DecoderRegistry.instance.getDefinition(decoder.decoderId) == null) {
      return;
    }
    openWaveCruxInspector(
      context,
      ProviderScope.containerOf(context, listen: false),
      InspectedDecoder(decoder.id),
    );
  }

  void _removeDecoder(WidgetRef ref) {
    // Mirror the transaction-table behavior: if this decoder is the
    // active filter, clear the filter so the table doesn't end up showing
    // "no transactions" when the user wasn't expecting it.
    final filter = ref.read(transactionTableFilterProvider);
    if (filter.decoderIdFilter == decoder.id) {
      ref.read(transactionTableFilterProvider.notifier).setDecoderFilter(null);
    }
    ref.read(activeDecodersProvider.notifier).removeDecoder(decoder.id);
  }
}

enum _DecoderRowMenuAction { changeColor, resetColor, configure, remove }

/// One row in the [SignalListPanel]'s decoder band for a session decoder this
/// build cannot load: a Pro decoder in the Open Core viewer, or one from a
/// plugin that is missing or failed to load.
///
/// It has no definition, so it is named by its id and instance number, and
/// says "not available in this build" where a decoder's label would be. Its
/// lane on the canvas is left blank (no factory, nothing to decode); the row
/// keeps the band aligned with it at [transactionLaneHeight]. The entry is
/// still the user's and is written back on save, so the only action is
/// Remove, which drops it from the session (desktop close button, or the
/// long-press / right-click menu).
class HeldDecoderListEntry extends ConsumerWidget {
  const HeldDecoderListEntry({
    required this.decoder,
    required this.index,
    super.key,
  });

  /// The held entry, exactly as the session stored it.
  final PersistedDecoder decoder;

  /// Position of [decoder] in [heldDecodersProvider]'s list.
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10N.of(context);
    final theme = Theme.of(context);
    final deviceClass = ref.watch(deviceClassProvider);
    final metrics = MobileMetrics.of(context, deviceClass);
    final muted = theme.colorScheme.onSurfaceVariant;

    final label = l10n.decoderInstanceLabel(
      decoder.decoderId,
      decoder.instanceNumber,
    );
    final note = l10n.decoderNotAvailableInBuild;

    return PlatformContextMenu(
      onContextMenu: (pos) => _showContextMenu(context, ref, pos, label),
      child: Semantics(
        label: '$label, $note',
        excludeSemantics: true,
        child: SizedBox(
          height: transactionLaneHeight,
          child: Row(
            children: [
              // Outline where an active decoder has its lane-colour swatch:
              // there is no lane colour, because there is no lane content.
              SizedBox(
                width: metrics.touchTarget,
                height: transactionLaneHeight,
                child: Center(
                  child: Container(
                    width: metrics.colorSwatch,
                    height: metrics.colorSwatch,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: muted),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Tooltip(
                  message: l10n.decoderNotAvailableTooltip(label),
                  waitDuration: const Duration(milliseconds: 600),
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: label,
                          style: TextStyle(
                            fontFamily: WavecruxColors.monoFontFamily,
                            fontFamilyFallback:
                                WavecruxColors.monoFontFamilyFallback,
                            fontSize: metrics.monoText,
                          ),
                        ),
                        const TextSpan(text: '  '),
                        TextSpan(
                          text: note,
                          style: const TextStyle(fontStyle: FontStyle.italic),
                        ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: muted),
                  ),
                ),
              ),
              if (!metrics.isTouch)
                Tooltip(
                  message: l10n.decoderLaneRemove,
                  triggerMode: TooltipTriggerMode.manual,
                  child: GestureDetector(
                    onTap: () => _remove(ref),
                    behavior: HitTestBehavior.translucent,
                    child: SizedBox(
                      width: metrics.touchTarget,
                      height: metrics.touchTarget,
                      child: Center(
                        child: Icon(
                          Icons.close,
                          size: metrics.iconSize * 0.7,
                          color: muted,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showContextMenu(
    BuildContext context,
    WidgetRef ref,
    Offset position,
    String label,
  ) async {
    final l10n = L10N.of(context);
    final menuPosition = rootMenuPositionForPoint(context, position);
    if (menuPosition == null) return;
    final remove = await showRootMenu<bool>(
      context: context,
      position: menuPosition,
      items: [
        PopupMenuItem<bool>(
          enabled: false,
          height: 28,
          child: Text(
            label,
            style: TextStyle(
              fontFamily: WavecruxColors.monoFontFamily,
              fontFamilyFallback: WavecruxColors.monoFontFamilyFallback,
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem<bool>(
          value: true,
          child: Text(
            l10n.decoderLaneRemove,
            style: const TextStyle(fontSize: 13),
          ),
        ),
      ],
    );
    if ((remove ?? false) && context.mounted) _remove(ref);
  }

  void _remove(WidgetRef ref) =>
      ref.read(activeDecodersProvider.notifier).removeHeldDecoder(index);
}

/// The row label followed by why the decoder shows nothing, in the muted
/// colour the withheld notice uses; the whole sentence in its tooltip.
class _InputStatusLine extends StatelessWidget {
  const _InputStatusLine({
    required this.displayName,
    required this.status,
    required this.color,
    required this.fontSize,
  });

  final String displayName;
  final String status;
  final Color color;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Tooltip(
      message: status,
      waitDuration: const Duration(milliseconds: 600),
      triggerMode: TooltipTriggerMode.manual,
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: displayName,
              style: TextStyle(
                fontFamily: WavecruxColors.monoFontFamily,
                fontFamilyFallback: WavecruxColors.monoFontFamilyFallback,
                fontSize: fontSize,
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
            TextSpan(
              text: '  $status',
              style: TextStyle(fontSize: fontSize, color: muted),
            ),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
