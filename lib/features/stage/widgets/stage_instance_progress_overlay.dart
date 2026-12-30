// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_ide_layout/crux_ide_layout.dart'
    show CruxButton, announceCrux;
import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/features/stage/providers/stage_build_progress_provider.dart';
import 'package:wavecrux/features/stage/providers/stage_signal_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// What the overlay over one Stage instance shows.
enum StageOverlayPhase {
  /// Nothing: the widget is ready.
  none,

  /// Some of the instance's bound signals are still loading.
  loading,

  /// The user cancelled the loads; Retry starts them again.
  loadCancelled,

  /// The widget is building its state ([StageBuildProgressNotifier]).
  building,

  /// The user cancelled the build; Retry starts it again.
  buildCancelled,
}

/// The overlay a Stage tile draws over its widget while the widget waits
/// for its bound signals or builds its state, with a determinate progress
/// bar and Cancel, and after Cancel the cancelled state with Retry.
///
/// - **Loading.** While any signal bound to [instance] has not settled a
///   load, it shows "loaded of bound" from [stageLoadedSignalsProvider] and
///   the source. Cancel stops those loads
///   ([StageLoadedSignals.cancel]); Retry loads them again.
/// - **Building.** While the widget reports a state build through
///   [stageBuildProgressProvider], it shows the build's percentage. Cancel
///   stops the build at its next step; Retry asks the widget to build again.
///
/// Each change of phase is announced with [announceCrux], and Cancel and
/// Retry are [CruxButton]s, so both reach a keyboard and a screen reader.
/// Watching every bound signal here also starts any load a renderer did not
/// ask for, so the count always finishes.
class StageInstanceProgressOverlay extends ConsumerStatefulWidget {
  const StageInstanceProgressOverlay({
    required this.instance,
    required this.widgetName,
    super.key,
  });

  final StageInstance instance;

  /// The widget's display name, for the announcements.
  final String widgetName;

  @override
  ConsumerState<StageInstanceProgressOverlay> createState() =>
      _StageInstanceProgressOverlayState();
}

class _StageInstanceProgressOverlayState
    extends ConsumerState<StageInstanceProgressOverlay> {
  StageOverlayPhase _announced = StageOverlayPhase.none;

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    final instance = widget.instance;
    final build = ref.watch(stageBuildProgressProvider(instance.id));
    final source = ref.watch(waveformSourceProvider).value;

    var loaded = 0;
    var total = 0;
    var pending = const <String>{};
    var cancelled = const <String>{};
    if (source != null) {
      final bindings = [
        for (final b in instance.signalBindings.values)
          if (b.signalRef.isNotEmpty) b,
      ];
      for (final b in bindings) {
        ref.watch(stageBoundSignalProvider(b));
      }
      final settled = ref.watch(stageLoadedSignalsProvider);
      final loader = ref.read(stageLoadedSignalsProvider.notifier);
      final refs = {for (final b in bindings) b.signalRef};
      total = refs.length;
      loaded = refs.where(source.isSignalLoaded).length;
      pending = {
        for (final r in refs)
          if (!source.isSignalLoaded(r) && !settled.contains(r)) r,
      };
      cancelled = {
        for (final r in refs)
          if (!source.isSignalLoaded(r) && loader.isCancelled(r)) r,
      };
    }

    final phase = cancelled.isNotEmpty
        ? StageOverlayPhase.loadCancelled
        : pending.isNotEmpty
        ? StageOverlayPhase.loading
        : build.phase == StageBuildPhase.cancelled
        ? StageOverlayPhase.buildCancelled
        : build.phase == StageBuildPhase.building
        ? StageOverlayPhase.building
        : StageOverlayPhase.none;
    _announceIfChanged(phase, l10n);

    final loader = ref.read(stageLoadedSignalsProvider.notifier);
    final progress = ref.read(stageBuildProgressProvider(instance.id).notifier);
    return switch (phase) {
      StageOverlayPhase.none => const SizedBox.shrink(),
      StageOverlayPhase.loading => _OverlayCard(
        key: const ValueKey('stageOverlay:loading'),
        message: l10n.stageOverlayLoadingSignals(loaded, total),
        fraction: total == 0 ? null : loaded / total,
        actionLabel: l10n.stageOverlayCancel,
        onAction: () => loader.cancel(pending),
      ),
      StageOverlayPhase.loadCancelled => _OverlayCard(
        key: const ValueKey('stageOverlay:loadCancelled'),
        message: l10n.stageOverlayLoadCancelled,
        actionLabel: l10n.stageOverlayRetry,
        onAction: () => loader.retry(cancelled),
      ),
      StageOverlayPhase.building => _OverlayCard(
        key: const ValueKey('stageOverlay:building'),
        message: l10n.stageOverlayBuilding(
          ((build.fraction ?? 0) * 100).floor(),
        ),
        fraction: build.fraction,
        actionLabel: l10n.stageOverlayCancel,
        onAction: progress.cancel,
      ),
      StageOverlayPhase.buildCancelled => _OverlayCard(
        key: const ValueKey('stageOverlay:buildCancelled'),
        message: l10n.stageOverlayBuildCancelled,
        actionLabel: l10n.stageOverlayRetry,
        onAction: progress.retry,
      ),
    };
  }

  /// Speaks a change of [phase] once, after the frame: entering a phase
  /// names it, and leaving the overlay says the widget is ready.
  void _announceIfChanged(StageOverlayPhase phase, L10N l10n) {
    final before = _announced;
    if (phase == before) return;
    _announced = phase;
    final name = widget.widgetName;
    final message = switch (phase) {
      StageOverlayPhase.none => l10n.stageOverlayAnnounceReady(name),
      StageOverlayPhase.loading => l10n.stageOverlayAnnounceLoading(name),
      StageOverlayPhase.building => l10n.stageOverlayAnnounceBuilding(name),
      StageOverlayPhase.loadCancelled ||
      StageOverlayPhase.buildCancelled => l10n.stageOverlayAnnounceCancelled(
        name,
      ),
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      announceCrux(context, message);
    });
  }
}

/// The scrim, message, optional determinate bar and one button.
class _OverlayCard extends StatelessWidget {
  const _OverlayCard({
    required this.message,
    required this.actionLabel,
    required this.onAction,
    this.fraction,
    super.key,
  });

  final String message;
  final double? fraction;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bar = fraction;
    return ColoredBox(
      color: theme.colorScheme.surface.withValues(alpha: 0.85),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(8),
          // Tiles can be small (a single LED); scale the content down rather
          // than overflow it.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  message,
                  style: theme.textTheme.bodySmall,
                  textAlign: TextAlign.center,
                ),
                if (bar != null) ...[
                  const SizedBox(height: 6),
                  SizedBox(
                    width: 140,
                    child: LinearProgressIndicator(
                      value: bar.clamp(0.0, 1.0),
                      minHeight: 4,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                CruxButton(
                  label: actionLabel,
                  onPressed: onAction,
                  dense: true,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
