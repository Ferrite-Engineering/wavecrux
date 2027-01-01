// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:meta/meta.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';

/// One signal's part of a windowed read over `[start, end]` (both ends
/// included): the value in effect just before `start` and the changes inside
/// the window, in time order.
///
/// When the window holds more changes than the read's cap, [changes] is empty
/// and [overCap] is set; [total] is then the count read (an upper bound: a
/// repeated value is dropped only from the changes kept).
@immutable
class WindowRead {
  const WindowRead({
    required this.before,
    required this.changes,
    required this.total,
    required this.overCap,
  });

  /// The value just before the window, or null when the signal has none
  /// there (no change before the window's start).
  final String? before;

  /// The changes inside the window, with absolute times.
  final CompactChanges changes;

  /// The changes inside the window, counted past the cap.
  final int total;

  /// Whether the window held more changes than the read's cap.
  final bool overCap;
}
