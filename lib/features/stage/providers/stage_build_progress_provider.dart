// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'stage_build_progress_provider.g.dart';

/// Where a Stage widget's state build is.
enum StageBuildPhase {
  /// Nothing is being built: the widget shows its state.
  idle,

  /// The widget is building its state in steps (see
  /// [StageBuildProgressNotifier.begin]).
  building,

  /// The user cancelled the build; the widget waits for Retry.
  cancelled,
}

/// One Stage instance's state-build progress: [done] of [total] steps.
@immutable
class StageBuildProgress {
  const StageBuildProgress({
    required this.phase,
    this.done = 0,
    this.total = 0,
  });

  /// No build in progress.
  const StageBuildProgress.idle() : this(phase: StageBuildPhase.idle);

  final StageBuildPhase phase;

  /// Steps finished (for a framebuffer, pixel-clock changes walked).
  final int done;

  /// Steps the build needs, or 0 when not known.
  final int total;

  /// [done] over [total], clamped to 0..1, or null when [total] is unknown.
  double? get fraction => total > 0 ? (done / total).clamp(0.0, 1.0) : null;

  @override
  bool operator ==(Object other) =>
      other is StageBuildProgress &&
      other.phase == phase &&
      other.done == done &&
      other.total == total;

  @override
  int get hashCode => Object.hash(phase, done, total);

  @override
  String toString() => 'StageBuildProgress($phase, $done/$total)';
}

/// Handed to a widget's state build by [StageBuildProgressNotifier.begin].
/// The build checks [isCancelled] between steps and stops when it is set.
class StageBuildCancelToken {
  bool _cancelled = false;

  /// Whether the user cancelled this build (or a newer build replaced it).
  bool get isCancelled => _cancelled;

  void _cancel() => _cancelled = true;
}

/// The seam between a Stage widget that builds its state in steps (a
/// framebuffer walking every pixel-clock edge from the start of the trace)
/// and the Stage tile, which draws the progress overlay with Cancel and
/// Retry for it.
///
/// The widget calls [begin] when a build too long for one frame starts,
/// [report] after each step and [finish] at the end, and checks its token's
/// [StageBuildCancelToken.isCancelled] between steps. The tile watches the
/// state, and its Cancel and Retry call [cancel] and [retry]. Retry runs the
/// `onRetry` the widget passed to [begin].
///
/// One per Stage instance id, per tab (overridden in the tab's container like
/// the rest of the Stage providers).
@riverpod
class StageBuildProgressNotifier extends _$StageBuildProgressNotifier {
  StageBuildCancelToken? _token;
  VoidCallback? _onRetry;

  @override
  StageBuildProgress build(String instanceId) {
    ref.onDispose(() => _token?._cancel());
    return const StageBuildProgress.idle();
  }

  /// Starts a build of [total] steps and returns its token. A build still
  /// running is cancelled first. [onRetry] is called when the user picks
  /// Retry after cancelling.
  StageBuildCancelToken begin({
    required int total,
    required VoidCallback onRetry,
  }) {
    _token?._cancel();
    final token = StageBuildCancelToken();
    _token = token;
    _onRetry = onRetry;
    state = StageBuildProgress(
      phase: StageBuildPhase.building,
      total: total,
    );
    return token;
  }

  /// Records [done] steps of [token]'s build. Ignored once the build was
  /// cancelled or replaced.
  void report(StageBuildCancelToken token, int done) {
    if (!ref.mounted || !identical(token, _token) || token.isCancelled) return;
    state = StageBuildProgress(
      phase: StageBuildPhase.building,
      done: done,
      total: state.total,
    );
  }

  /// Ends [token]'s build. Ignored once the build was cancelled or replaced.
  void finish(StageBuildCancelToken token) {
    if (!ref.mounted || !identical(token, _token) || token.isCancelled) return;
    _token = null;
    state = const StageBuildProgress.idle();
  }

  /// Cancels the running build: its token reports cancelled and the tile
  /// shows Retry. Does nothing when no build is running.
  void cancel() {
    final token = _token;
    if (token == null || state.phase != StageBuildPhase.building) return;
    token._cancel();
    state = StageBuildProgress(
      phase: StageBuildPhase.cancelled,
      done: state.done,
      total: state.total,
    );
  }

  /// Leaves the cancelled state and asks the widget to build again.
  void retry() {
    if (state.phase != StageBuildPhase.cancelled) return;
    _token = null;
    state = const StageBuildProgress.idle();
    _onRetry?.call();
  }
}
