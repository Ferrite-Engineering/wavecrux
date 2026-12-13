// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';

/// How many of the linked signal's value changes, on each side of the link's
/// time, the view opens wide enough to show.
const int kLinkViewNeighbours = 4;

/// Room left past the outermost of those changes, as a share of the reach, so
/// none of them sits on the edge of the view.
const double kLinkViewMargin = 0.25;

/// The narrowest view a link opens on, in ticks: a signal that changes every
/// tick still gets a few dozen ticks of context around the cursor.
const int kLinkViewMinTicks = 32;

/// The share of the trace a link opens on when there are no changes to go by:
/// a link that names no signal, or a signal that never changes.
const int kLinkViewFallbackDivisor = 20;

/// A link's view is applied only when it is at least this many times narrower
/// than the whole trace. A wider view would gain less than that over the
/// whole-trace view, whose resolution is then already enough to read the
/// changes around the time, so the zoom is left as it is.
const int kLinkViewMinZoomGain = 2;

/// The tick range a `wavecrux://` link with a time opens the view on, with
/// [tick] in the middle, or null when the zoom should be left as it is.
///
/// The width comes from the data. With a loaded [signalRef], it is the
/// distance from [tick] to the farther of the [kLinkViewNeighbours]th value
/// change before it and the [kLinkViewNeighbours]th after it (fewer when the
/// signal has fewer), plus [kLinkViewMargin], on each side of [tick]: the
/// changes a reader needs to tell apart, and no more. With no signal, or none
/// of its changes on either side, it is a [kLinkViewFallbackDivisor]th of the
/// trace. Either way it is at least [kLinkViewMinTicks].
///
/// Null when that width is more than a [kLinkViewMinZoomGain]th of the trace
/// (`endTime - startTime`): the whole trace is short enough to read at that
/// resolution already. Null too for an empty trace.
///
/// A range that would run off either end of the trace is moved inside it,
/// keeping its width, so a time near an end is still shown, off centre.
///
/// Reads only [WaveformDataSource.prevTransition] and
/// [WaveformDataSource.nextTransition], at most [kLinkViewNeighbours] times
/// each: a binary search per call in the readers that keep a signal's changes
/// in memory.
({int start, int end})? linkViewRange({
  required int tick,
  required int startTime,
  required int endTime,
  WaveformDataSource? source,
  String? signalRef,
}) {
  final trace = endTime - startTime;
  if (trace <= 0) return null;
  final reach = source == null || signalRef == null
      ? 0
      : _neighbourReach(source, signalRef, tick);
  var span = reach > 0
      ? (2 * reach * (1 + kLinkViewMargin)).ceil()
      : trace ~/ kLinkViewFallbackDivisor;
  if (span < kLinkViewMinTicks) span = kLinkViewMinTicks;
  if (span * kLinkViewMinZoomGain > trace) return null;
  var start = tick - span ~/ 2;
  var end = start + span;
  if (start < startTime) {
    start = startTime;
    end = startTime + span;
  } else if (end > endTime) {
    end = endTime;
    start = endTime - span;
  }
  return (start: start, end: end);
}

/// The distance from [tick] to the farther of the [kLinkViewNeighbours]th
/// change before it and the [kLinkViewNeighbours]th change after it, or 0 when
/// [signalRef] has no change on either side (or is not loaded).
int _neighbourReach(WaveformDataSource source, String signalRef, int tick) {
  var before = tick;
  var after = tick;
  try {
    for (var i = 0; i < kLinkViewNeighbours; i++) {
      final change = source.prevTransition(signalRef, before);
      if (change == null || change.time >= before) break;
      before = change.time;
    }
    for (var i = 0; i < kLinkViewNeighbours; i++) {
      final change = source.nextTransition(signalRef, after);
      if (change == null || change.time <= after) break;
      after = change.time;
    }
  } on Object {
    // A reader that cannot answer leaves the width to the fallback.
  }
  final left = tick - before;
  final right = after - tick;
  return left > right ? left : right;
}
