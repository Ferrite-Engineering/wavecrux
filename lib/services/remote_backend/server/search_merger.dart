// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/models/pattern_match.dart';

/// Joins the matches of a search run one chunk at a time into what one run
/// over the whole range finds (design §5.4).
///
/// `PatternSearchService.search` closes a region still true at its range's
/// end and opens one already true at its start, so a region true across a
/// chunk edge comes back as two matches, the second starting at the edge: a
/// match start that does not exist in one run. The merger holds a chunk's
/// match that ends at the chunk's end back and, when the next chunk's first
/// match starts at the edge, merges the two (the earlier match's time and
/// values, the later one's end), across as many chunks as the region spans.
///
/// Forward ([forward] true) the chunks arrive in ascending time order and
/// [closed] holds matches ascending; backward, the chunks arrive in
/// descending order and [closed] holds matches descending, the mirror.
/// A match counts against [limit] only once it is closed; past the limit
/// [overflowed] is set and no more matches are kept.
///
/// Decision code: [debugSkipMerge] is the broken variant the tests run (via
/// `BackendServer.debugSkipSearchMerge`) to prove the oracle catches it.
class SearchMerger {
  SearchMerger({
    required this.forward,
    required this.limit,
    this.debugSkipMerge = false,
  });

  final bool forward;
  final int limit;
  final bool debugSkipMerge;

  /// The closed matches not yet taken by [takeClosed], in search order.
  final List<PatternMatch> _closed = [];
  int _closedCount = 0;
  PatternMatch? _held;

  /// Whether a match past [limit] was closed: the scan may stop.
  bool overflowed = false;

  /// Adds the matches (ascending) of the chunk `[a, b)`. [last] says no
  /// chunk follows in search order.
  void addChunk(
    List<PatternMatch> matches,
    int a,
    int b, {
    required bool last,
  }) {
    if (overflowed) return;
    final ms = List<PatternMatch>.of(matches);
    if (forward) {
      final held = _held;
      _held = null;
      if (held != null) {
        if (!debugSkipMerge && ms.isNotEmpty && ms.first.time == a) {
          ms[0] = PatternMatch(
            time: held.time,
            endTime: ms.first.endTime,
            signalValues: held.signalValues,
          );
        } else {
          _close(held);
        }
      }
      for (var i = 0; i < ms.length; i++) {
        final m = ms[i];
        if (i == ms.length - 1 && !last && m.endTime == b) {
          _held = m;
        } else {
          _close(m);
        }
      }
      return;
    }
    final held = _held;
    _held = null;
    if (held != null) {
      if (!debugSkipMerge && ms.isNotEmpty && ms.last.endTime == b) {
        ms[ms.length - 1] = PatternMatch(
          time: ms.last.time,
          endTime: held.endTime,
          signalValues: ms.last.signalValues,
        );
      } else {
        _close(held);
      }
    }
    for (var i = ms.length - 1; i >= 0; i--) {
      final m = ms[i];
      if (i == 0 && !last && m.time == a) {
        _held = m;
      } else {
        _close(m);
      }
    }
  }

  /// Closes a match still held (the scan ended).
  void finish() {
    final held = _held;
    _held = null;
    if (held != null) _close(held);
  }

  void _close(PatternMatch m) {
    if (overflowed) return;
    if (_closedCount >= limit) {
      overflowed = true;
      return;
    }
    _closedCount++;
    _closed.add(m);
  }

  /// The matches closed since the last call, in search order.
  List<PatternMatch> takeClosed() {
    final out = List<PatternMatch>.of(_closed);
    _closed.clear();
    return out;
  }
}
