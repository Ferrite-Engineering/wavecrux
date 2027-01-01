// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/interfaces/compound_stage_widget.dart';
import 'package:wavecrux/domain/interfaces/stage_auto_bind_service.dart';
import 'package:wavecrux/domain/interfaces/stage_widget.dart';
import 'package:wavecrux/domain/models/board_auto_bind_candidate.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/stage_widget_slot.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/auto_bind/auto_bind_text.dart';
import 'package:wavecrux/services/stage/stage_slot_family.dart';

/// Common-synonym table for board slot names.
///
/// Used by the alias tier when direct matching fails. Each canonical
/// slot prefix maps to the alternative names that real designs commonly
/// use. Matches are case-insensitive on the leaf signal name.
const Map<String, List<String>> _knownAliases = {
  // LEDs / lights
  'led': ['leds', 'ld', 'light', 'lights'],
  'ld': ['led', 'leds'],
  'ledr': ['led', 'leds', 'red_led'],
  'ledg': ['led', 'leds', 'green_led'],

  // Switches / DIP / slide
  'sw': ['sws', 'switch', 'dip', 'slide_switch'],
  'switch': ['sw', 'sws'],

  // Buttons / keys
  'btn': ['key', 'button', 'push'],
  'key': ['btn', 'button', 'push'],

  // Seven-segment digits / hex displays. `seg` is the shared cathode bus
  // of a multiplexed display (Basys 3, Nexys A7), not a decoded digit, so
  // it is not an alias of the digit slots.
  'digit': ['hex', 'sevenseg'],
  'hex': ['digit', 'sevenseg'],
  'seg': ['segs', 'segments', 'cathodes', 'seg_n'],
  'an': ['anode', 'anodes', 'an_n', 'sevenseg_an'],
  'dp': ['dot', 'dp_n'],
};

/// Width each seven-segment display pin accepts, by slot name: a cathode
/// bus of 7 bits (8 with the decimal point), at least two anode enables, a
/// 1-bit decimal point. A signal of another width is never offered for the
/// pin, so a decoded 4-bit `seg` or a multi-bit `dp` stays unbound rather
/// than drawing the wrong segments.
const Map<String, (int, int)> _pinWidths = {
  'seg': (7, 8),
  'an': (2, 8),
  'dp': (1, 1),
};

/// True when [v] carries one bit (a VCD `wire` with no width is one bit).
bool _isOneBit(Variable v) => (v.bitWidth ?? 1) == 1;

/// Computes a best-guess auto-binding of every slot on a compound
/// board widget against the signals available in the loaded waveform.
///
/// The algorithm walks these tiers per family / slot:
///
/// - **Vector fan-out** (strongest) — find a vector signal whose
///   bitWidth equals the family's size and whose leaf name is the
///   family's prefix or a known alias, alone or after an underscore
///   (`gpio_leds`), never a name that merely ends in it (`threshold`,
///   `irq_enabled`). Every member of the
///   family is bound to the matching bit of the vector. This is
///   what makes "drop one signal, bind 16 LEDs" feel magic.
/// - **Per-bit** — one 1-bit signal per family member (`led0`, `led[0]`).
/// - **Narrow fan-out** — for a family of one-bit slots
///   ([oneBitChildWidgetIds]) only: a matching vector narrower than the
///   family fans out over the low members (`led0`..`led3` take
///   `led[3:0]` on a 16-LED board) and the rest stay unbound. Names match
///   as in the vector fan-out tier. A single one-bit signal named exactly
///   like the family (`led`) drives `led0` alone.
/// - **Partial per-bit** — when only some members have their own 1-bit
///   signal (`led0`..`led3` on a 16-LED board), those members take it and
///   the rest go on to the tiers below.
/// - **Exact / alias** — one signal matched directly or via the
///   alias table. Used for individual-bit signal layouts and for
///   non-family slots like `btnC`.
/// - **Fuzzy** — Levenshtein distance ≤ 2 against the slot name.
/// - **No match** — slot is left unbound; the user can still drag the
///   signal manually.
///
/// A one-bit slot never takes a multi-bit signal without a bit index in
/// the exact, alias or fuzzy tiers: the LED would show only bit 0 of it.
/// A member of a family never takes, in those tiers, a signal named for
/// another member of it (the family's name or an alias, an optional `_`,
/// then another index, or the bracketed `led[1]`): `led4` is one edit from
/// `led0`, and bound to it LED 4 would mirror LED 0.
///
/// Pure Dart, no Flutter imports. The UI layer
/// ([BoardAutoBindPreviewDialog]) sits on top of this.
///
/// This is the first of the two open-core [StageAutoBindService]
/// implementations, and the one the bindings pane resolves for every
/// [CompoundStageWidget] — [autoBind] is a thin adapter that unpacks the
/// widget's slots and delegates to the unchanged [computeBindings], so the
/// board matching behavior is identical to what it was before the interface
/// existed.
class BoardAutoBindService implements StageAutoBindService {
  const BoardAutoBindService();

  /// The child primitives that show one bit: `LedStageWidget.widgetId` and
  /// `ToggleSwitchStageWidget.widgetId` (kept as strings, this service is
  /// pure Dart; a test pins them to the widgets' ids). A slot rendering one
  /// of these binds a one-bit signal or one bit of a vector, never a whole
  /// vector.
  static const Set<String> oneBitChildWidgetIds = {'led', 'toggle_switch'};

  static bool _isOneBitSlot(StageWidgetSlot slot) =>
      !slot.isMultiPin && oneBitChildWidgetIds.contains(slot.childWidgetId);

  /// Interface adapter. Non-compound widgets have no slots to match, so they
  /// get an empty result rather than a wrong one — a non-compound widget
  /// reaching this implementation means the resolver was bypassed.
  @override
  BoardAutoBindResult autoBind({
    required StageWidget widget,
    required Map<String, Variable> availableSignals,
    Map<String, StageSignalBinding> existingBindings = const {},
    Map<String, Object?> configuration = const {},
  }) {
    if (widget is! CompoundStageWidget) {
      return const BoardAutoBindResult(candidates: {});
    }
    return computeBindings(
      slots: widget.slots,
      availableSignals: availableSignals,
      existingBindings: existingBindings,
    );
  }

  /// Computes auto-bind candidates for every slot in [slots] given the
  /// signals available in [availableSignals] and any [existingBindings]
  /// the user has already created. Existing manual bindings are
  /// preserved as passthrough candidates with a `manually bound` reason.
  BoardAutoBindResult computeBindings({
    required List<StageWidgetSlot> slots,
    required Map<String, Variable> availableSignals,
    Map<String, StageSignalBinding> existingBindings = const {},
  }) {
    final variablesByRef = <String, Variable>{
      for (final v in availableSignals.values) v.signalRef: v,
    };
    final candidates = <String, BoardAutoBindCandidate>{};

    // Honor manual bindings as passthroughs.
    for (final slot in slots) {
      final existing = existingBindings[slot.name];
      if (existing != null && variablesByRef.containsKey(existing.signalRef)) {
        candidates[slot.name] = BoardAutoBindCandidate(
          confidence: BoardAutoBindConfidence.exactMatch,
          matchReason: 'manually bound',
          binding: existing,
        );
      }
    }

    final variables = availableSignals.values.toList();

    // ── Family-aware tiers ──────────────────────────────────────────
    final families = StageSlotFamilyResolver.groupFamilies(slots);
    final consumedSlots = <String>{};

    for (final family in families.values) {
      // Skip singletons — they're handled by the per-slot tier below.
      if (family.size <= 1) continue;
      // Skip families where every member is already manually bound.
      final allBound = family.members.every(
        (m) => candidates.containsKey(m.slot.name),
      );
      if (allBound) {
        for (final m in family.members) {
          consumedSlots.add(m.slot.name);
        }
        continue;
      }

      // Vector fan-out match.
      final vectorMatch = _vectorMatchForFamily(
        family.prefix,
        (width) => width == family.size,
        variables,
      );
      if (vectorMatch != null) {
        for (final m in family.members) {
          // Skip slots that already have a manual binding — don't
          // overwrite the user's choice.
          if (candidates.containsKey(m.slot.name)) {
            consumedSlots.add(m.slot.name);
            continue;
          }
          candidates[m.slot.name] = BoardAutoBindCandidate(
            confidence: BoardAutoBindConfidence.vectorFanOut,
            matchReason:
                "vector match: '${vectorMatch.name}' is "
                '${family.size} bits wide; bit ${m.index - family.minIndex} '
                "→ slot '${m.slot.name}'",
            binding: StageSignalBinding(
              signalRef: vectorMatch.signalRef,
              bitIndex: m.index - family.minIndex,
            ),
            familyPrefix: family.prefix,
          );
          consumedSlots.add(m.slot.name);
        }
        continue;
      }

      // Per-bit match: find one 1-bit signal per family member
      // (e.g. led0/led1/.../led15 OR led[0]/led[1]/...).
      final perBitMatches = _perBitMatchesForFamily(
        family.prefix,
        family.members.map((m) => m.index).toList(),
        variables,
      );
      if (perBitMatches.length == family.size) {
        for (final m in family.members) {
          if (!candidates.containsKey(m.slot.name)) {
            candidates[m.slot.name] = _perBitCandidate(
              perBitMatches[m.index]!,
              m.slot.name,
            );
          }
          consumedSlots.add(m.slot.name);
        }
        continue;
      }

      // Narrow fan-out: a vector narrower than a family of one-bit slots
      // drives its low members; the rest have no bit to show and stay
      // unbound rather than falling through to a name match that would
      // bind them to the whole vector. A single one-bit signal named
      // exactly like the family (`led`) is the one-bit case: it drives
      // the lowest member only, rather than every member by a fuzzy match.
      if (family.members.every((m) => _isOneBitSlot(m.slot))) {
        final narrow =
            _vectorMatchForFamily(
              family.prefix,
              (width) => width > 1 && width < family.size,
              variables,
            ) ??
            _oneBitMatchForFamily(family.prefix, variables);
        if (narrow != null) {
          final width = narrow.bitWidth ?? 1;
          final bits = width == 1 ? 'bit' : 'bits';
          for (final m in family.members) {
            consumedSlots.add(m.slot.name);
            if (candidates.containsKey(m.slot.name)) continue;
            final bit = m.index - family.minIndex;
            candidates[m.slot.name] = bit < width
                ? BoardAutoBindCandidate(
                    confidence: BoardAutoBindConfidence.vectorFanOut,
                    matchReason:
                        "vector match: '${narrow.name}' is $width $bits "
                        "wide; bit $bit → slot '${m.slot.name}'",
                    binding: StageSignalBinding(
                      signalRef: narrow.signalRef,
                      bitIndex: width == 1 ? null : bit,
                    ),
                    familyPrefix: family.prefix,
                  )
                : BoardAutoBindCandidate(
                    confidence: BoardAutoBindConfidence.noMatch,
                    matchReason:
                        "'${narrow.name}' is $width $bits wide; no bit for "
                        "slot '${m.slot.name}'",
                  );
          }
          continue;
        }
      }

      // Partial per-bit: the members that have their own one-bit signal
      // take it. The rest fall through to the per-slot tier, where no
      // member takes a signal named for another member, so they stay
      // unbound rather than mirroring a neighbour (`led4` is one edit
      // from `led0`).
      for (final m in family.members) {
        final matched = perBitMatches[m.index];
        if (matched == null || candidates.containsKey(m.slot.name)) continue;
        candidates[m.slot.name] = _perBitCandidate(matched, m.slot.name);
        consumedSlots.add(m.slot.name);
      }
      // Fall through to per-slot tier for individual fuzzy / alias /
      // no-match handling on the slots that the family-level tiers
      // could not resolve.
    }

    // ── Per-slot tier ───────────────────────────────────────────────
    final oneBitVariables = [
      for (final v in variables)
        if (_isOneBit(v)) v,
    ];
    for (final slot in slots) {
      if (candidates.containsKey(slot.name)) continue;
      var pool = _isOneBitSlot(slot) ? oneBitVariables : variables;
      // A family member never takes a signal named for another member of
      // its family: `led1`, `led_1`, `led[1]` or `ld1` is LED 1's, never
      // `led0`'s, however few edits apart the names are.
      final parsed = StageSlotFamilyResolver.parseName(slot.name);
      final family = parsed == null ? null : families[parsed.prefix];
      if (parsed != null && family != null && family.size > 1) {
        final names = _familyNames(family.prefix);
        pool = [
          for (final v in pool)
            if (!_namesOtherMember(v.name, names, parsed.index)) v,
        ];
      }
      candidates[slot.name] = _matchSingleSlot(slot.name, pool);
    }

    return BoardAutoBindResult(candidates: candidates);
  }

  /// The family's own names: [prefix] and its known aliases, lowercased.
  static Set<String> _familyNames(String prefix) {
    final lowerPrefix = prefix.toLowerCase();
    return {
      lowerPrefix,
      for (final a in _knownAliases[lowerPrefix] ?? const <String>[])
        a.toLowerCase(),
    };
  }

  /// What follows a family name in a member's signal name: an optional
  /// `_` and an index (`led1`, `led_1`), or a bracketed index (`led[1]`).
  static final RegExp _memberSuffix = RegExp(r'^(?:_?(\d+)|\[(\d+)\])$');

  /// True when the signal name [leaf] reads as a member of the family
  /// [names] (its prefix and aliases, lowercased) other than [index]: one
  /// of the names followed by a different index (`led1`, `led_1`,
  /// `led[1]`, `ld1` for index 0). The same index (`led_0`, `ld0`) is not
  /// another member.
  static bool _namesOtherMember(String leaf, Set<String> names, int index) {
    final lower = leaf.toLowerCase();
    for (final name in names) {
      if (!lower.startsWith(name)) continue;
      final m = _memberSuffix.firstMatch(lower.substring(name.length));
      if (m == null) continue;
      if (int.tryParse(m.group(1) ?? m.group(2)!) != index) return true;
    }
    return false;
  }

  /// The per-bit tier's candidate: [matched] is the one-bit signal named
  /// for the family member [slotName].
  static BoardAutoBindCandidate _perBitCandidate(
    Variable matched,
    String slotName,
  ) => BoardAutoBindCandidate(
    confidence: BoardAutoBindConfidence.exactMatch,
    matchReason: "per-bit match: '${matched.name}' → slot '$slotName'",
    binding: StageSignalBinding(signalRef: matched.signalRef),
  );

  /// Returns a vector signal whose bitWidth [acceptsWidth] and whose leaf
  /// name matches [prefix] (case-insensitive, plus the known alias table):
  /// the name itself (`leds`) or the name after an underscore
  /// (`gpio_leds`). A leaf that merely ends in the name is no match: it
  /// would take internal vectors such as `threshold` (ends in `ld`) or
  /// `irq_enabled` (ends in `led`). Ranked by [_ranksAbove].
  Variable? _vectorMatchForFamily(
    String prefix,
    bool Function(int width) acceptsWidth,
    List<Variable> variables,
  ) {
    final names = _familyNames(prefix);

    Variable? best;
    for (final v in variables) {
      final width = v.bitWidth;
      if (width == null || !acceptsWidth(width)) continue;
      final leaf = v.name.toLowerCase();
      if (!names.any((cand) => leaf == cand || leaf.endsWith('_$cand'))) {
        continue;
      }
      if (best == null || _ranksAbove(v, best, names)) best = v;
    }
    return best;
  }

  /// Returns a one-bit signal whose leaf name is exactly [prefix] or one of
  /// its known aliases (a design with a single `led` output), ranked as
  /// [_vectorMatchForFamily] ranks vectors. A suffix match such as
  /// `status_led` is not enough for a one-bit signal.
  Variable? _oneBitMatchForFamily(String prefix, List<Variable> variables) {
    final names = _familyNames(prefix);
    Variable? best;
    for (final v in variables) {
      if (!_isOneBit(v) || !names.contains(v.name.toLowerCase())) continue;
      if (best == null || _ranksAbove(v, best, names)) best = v;
    }
    return best;
  }

  /// The order of [_vectorMatchForFamily]: a leaf that is one of the
  /// family's [names] (`led`, `leds`) over one that only ends in it
  /// (`debug_led`), then wider, then a shorter leaf name, then fewer scope
  /// levels above it (`tb_basys3.led` over `tb_basys3.dut.led`), then the
  /// full path that sorts first, so the choice never depends on the order
  /// of the signals. Compares names and scope paths only:
  /// [Variable.signalRef] is an opaque handle.
  static bool _ranksAbove(Variable v, Variable best, Set<String> names) {
    final exact = names.contains(v.name.toLowerCase());
    final bestExact = names.contains(best.name.toLowerCase());
    if (exact != bestExact) return exact;
    final width = v.bitWidth ?? 1;
    final bestWidth = best.bitWidth ?? 1;
    if (width != bestWidth) return width > bestWidth;
    if (v.name.length != best.name.length) {
      return v.name.length < best.name.length;
    }
    final depth = _scopeDepth(v);
    final bestDepth = _scopeDepth(best);
    if (depth != bestDepth) return depth < bestDepth;
    return v.fullPath.compareTo(best.fullPath) < 0;
  }

  /// The number of scopes above [v]: 0 at the root, 1 for `tb.led`.
  static int _scopeDepth(Variable v) =>
      v.scopePath.isEmpty ? 0 : '.'.allMatches(v.scopePath).length + 1;

  /// Looks for one 1-bit signal per requested [indices] under [prefix]
  /// (e.g. led0, led1, led[0], led[1], …). Returns a map from index
  /// to matched [Variable]; missing indices are simply absent.
  Map<int, Variable> _perBitMatchesForFamily(
    String prefix,
    List<int> indices,
    List<Variable> variables,
  ) {
    final lowerPrefix = prefix.toLowerCase();
    final result = <int, Variable>{};
    for (final i in indices) {
      Variable? hit;
      for (final v in variables) {
        if (v.bitWidth != 1) continue;
        final leaf = v.name.toLowerCase();
        if (leaf == '$lowerPrefix$i' || leaf == '$lowerPrefix[$i]') {
          hit = v;
          break;
        }
      }
      if (hit != null) result[i] = hit;
    }
    return result;
  }

  BoardAutoBindCandidate _matchSingleSlot(
    String slotName,
    List<Variable> allVariables,
  ) {
    final lowerSlot = slotName.toLowerCase();
    final widths = _pinWidths[lowerSlot];
    final variables = widths == null
        ? allVariables
        : [
            for (final v in allVariables)
              if ((v.bitWidth ?? 1) >= widths.$1 &&
                  (v.bitWidth ?? 1) <= widths.$2)
                v,
          ];

    // Exact / case-insensitive match on the leaf name.
    for (final v in variables) {
      if (v.name.toLowerCase() == lowerSlot) {
        return BoardAutoBindCandidate(
          confidence: BoardAutoBindConfidence.exactMatch,
          matchReason: "leaf name '${v.name}' matches '$slotName'",
          binding: StageSignalBinding(signalRef: v.signalRef),
        );
      }
    }

    // Alias match.
    final aliases = _knownAliases[lowerSlot] ?? const <String>[];
    for (final alias in aliases) {
      final lowerAlias = alias.toLowerCase();
      for (final v in variables) {
        if (v.name.toLowerCase() == lowerAlias) {
          return BoardAutoBindCandidate(
            confidence: BoardAutoBindConfidence.knownAlias,
            matchReason: "matched alias '$alias' for slot '$slotName'",
            binding: StageSignalBinding(signalRef: v.signalRef),
          );
        }
      }
    }

    // Fuzzy match. A name of n characters tolerates at most n - 2 edits
    // (and never more than 2): two edits turn any two-letter name into any
    // other, so `dp` would otherwise take `an` or `sw`.
    final maxDistance = (lowerSlot.length - 2).clamp(0, 2);
    Variable? best;
    var bestDistance = 3;
    for (final v in variables) {
      final distance = AutoBindText.levenshtein(
        lowerSlot,
        v.name.toLowerCase(),
      );
      if (distance < bestDistance && distance > 0 && distance <= maxDistance) {
        bestDistance = distance;
        best = v;
      }
    }
    if (best != null) {
      return BoardAutoBindCandidate(
        confidence: BoardAutoBindConfidence.fuzzyMatch,
        matchReason:
            "fuzzy match: '${best.name}' is $bestDistance edit(s) "
            "from '$slotName'",
        binding: StageSignalBinding(signalRef: best.signalRef),
      );
    }

    return BoardAutoBindCandidate(
      confidence: BoardAutoBindConfidence.noMatch,
      matchReason: "no plausible signal for slot '$slotName'",
    );
  }
}
