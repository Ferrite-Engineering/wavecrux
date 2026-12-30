// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/models/stage_widget_slot.dart';
import 'package:wavecrux/features/stage/widgets/primitives/bus_readout_stage_widget.dart';
import 'package:wavecrux/features/stage/widgets/primitives/seven_segment_stage_widget.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// Seven-segment display pins of the board widgets, named as the boards'
/// constraint files name them.
///
/// The Digilent Basys 3 and Nexys A7 multiplex their digits: one shared
/// cathode bus `seg[6:0]` (CA..CG, bit 0 = segment a), a shared decimal
/// point `dp`, and one anode enable per digit `an[N-1:0]` (an[0] = the
/// rightmost digit), all active low. Each board shows them as three chips
/// (`seg`, `dp`, `an`) next to the display; every digit slot reads them
/// through [StageWidgetSlot.siblingPins]. Bound together, `seg` and `an`
/// take precedence over the digit slots' own 4-bit values.
///
/// The Terasic DE10-Lite drives each digit from its own active-low
/// cathode bus `HEX0[7:0]`..`HEX5[7:0]` (bit 7 = decimal point); its digit
/// slots accept that bus, or a 4-bit digit value.
abstract final class SevenSegmentBoardPins {
  /// Slot holding the shared cathode bus.
  static const String seg = 'seg';

  /// Slot holding the shared decimal point.
  static const String dp = 'dp';

  /// Slot holding the anode enables.
  static const String an = 'an';

  /// The pins a multiplexed digit slot reads from its siblings.
  static const Map<String, String> muxSiblingPins = {
    SevenSegmentStageWidget.muxSegPin: seg,
    SevenSegmentStageWidget.muxDpPin: dp,
    SevenSegmentStageWidget.muxAnPin: an,
  };

  /// Child configuration of multiplexed digit [index] (active-low pins).
  static Map<String, Object?> muxDigitConfiguration(int index) => {
    SevenSegmentStageWidget.configMuxDigit: index,
    SevenSegmentStageWidget.configCathodeActiveHigh: false,
  };

  /// Child configuration of a DE10-Lite digit: a 7- or 8-bit binding is
  /// the digit's active-low cathode bus.
  static const Map<String, Object?> cathodeDigitConfiguration = {
    SevenSegmentStageWidget.configValueAcceptsCathodes: true,
    SevenSegmentStageWidget.configCathodeActiveHigh: false,
  };

  /// The three chip slots, laid out along a row (or a column when
  /// [vertical]) inside the normalized rectangle given.
  static List<StageWidgetSlot> chipSlots({
    required double x,
    required double y,
    required double width,
    required double height,
    bool vertical = false,
  }) {
    // All three chips show the raw pin value. An LED would light on a 1,
    // which on these active-low boards is the decimal point being off.
    const chips = [
      (seg, 'SEG', BusReadoutStageWidget.widgetId),
      (dp, 'DP', BusReadoutStageWidget.widgetId),
      (an, 'AN', BusReadoutStageWidget.widgetId),
    ];
    final cellW = vertical ? width : width / chips.length;
    final cellH = vertical ? height / chips.length : height;
    return [
      for (var i = 0; i < chips.length; i++)
        StageWidgetSlot(
          name: chips[i].$1,
          childWidgetId: chips[i].$3,
          x: (vertical ? x : x + cellW * i) + cellW * 0.08,
          y: (vertical ? y + cellH * i : y) + cellH * 0.06,
          width: cellW * 0.84,
          height: cellH * 0.88,
          label: chips[i].$2,
        ),
    ];
  }

  // Binding descriptions shown in the bindings pane. Raw strings in the
  // widget definitions (pure Dart, no context), resolved to the active
  // locale by [resolveDescription].
  static const String _segHelp = '__seven_segment_seg_help__';
  static const String _dpHelp = '__seven_segment_dp_help__';
  static const String _anHelp = '__seven_segment_an_help__';
  static const String _muxDigitHelp = '__seven_segment_mux_digit_help__:';
  static const String _cathodeDigitHelp = '__seven_segment_hex_digit_help__:';

  /// The raw binding description of [slot] on a multiplexed board, or null
  /// when the slot is not part of the display.
  static String? muxDescription(StageWidgetSlot slot) {
    switch (slot.name) {
      case seg:
        return _segHelp;
      case dp:
        return _dpHelp;
      case an:
        return _anHelp;
    }
    if (slot.siblingPins != null) return '$_muxDigitHelp${slot.label}';
    return null;
  }

  /// The raw binding description of a DE10-Lite digit slot.
  static String cathodeDigitDescription(StageWidgetSlot slot) =>
      '$_cathodeDigitHelp${slot.label ?? slot.name}';

  /// [raw] in the active locale when it is one of this file's
  /// descriptions, else null.
  static String? resolveDescription(String raw, L10N l10n) {
    if (raw == _segHelp) return l10n.stageBoardSegPinHelp;
    if (raw == _dpHelp) return l10n.stageBoardDpPinHelp;
    if (raw == _anHelp) return l10n.stageBoardAnPinHelp;
    if (raw.startsWith(_muxDigitHelp)) {
      return l10n.stageBoardMuxDigitHelp(raw.substring(_muxDigitHelp.length));
    }
    if (raw.startsWith(_cathodeDigitHelp)) {
      return l10n.stageBoardCathodeDigitHelp(
        raw.substring(_cathodeDigitHelp.length),
      );
    }
    return null;
  }
}
