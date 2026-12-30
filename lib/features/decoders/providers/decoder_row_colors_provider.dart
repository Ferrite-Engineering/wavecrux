// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_material/crux_material.dart' show Color;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wavecrux/core/theme/wavecrux_colors.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/features/decoders/constants/transaction_lane_constants.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';

part 'decoder_row_colors_provider.g.dart';

/// The binding name a decoder row takes its color from when it has none of
/// its own.
const String decoderColorBindingName = 'data';

/// The signal a decoder row with no color of its own takes its color from:
/// the signal ref bound to one of [decoder]'s bindings, or null when none
/// qualifies.
///
/// The bindings are walked in a fixed order, [definition]'s required then
/// optional bindings, then any other binding of the instance by name, and
/// only bound ones (a non-empty ref) count:
///
/// 1. the binding named [decoderColorBindingName] (`data`);
/// 2. otherwise the first whose name ends in `data`, any case (`tdata`,
///    `tlp_data`, `hwdata`, `writedata`): the data line of a bus decoder;
/// 3. otherwise the only bound binding, when exactly one is bound (a UART on
///    one line, either `tx` or `rx`);
/// 4. otherwise none: a decoder on several lines, none of them data, has no
///    one signal whose color would be the right one, so its row keeps its
///    palette color.
String? decoderColorSourceRef(
  ActiveDecoder decoder,
  DecoderDefinition? definition,
) {
  final bindings = decoder.config.signalBindings;
  final order = <String>[
    if (definition != null) ...[
      for (final s in definition.requiredSignals) s.name,
      for (final s in definition.optionalSignals) s.name,
    ],
  ];
  final rest = bindings.keys.where((k) => !order.contains(k)).toList()..sort();
  order.addAll(rest);
  final bound = [
    for (final name in order)
      if ((bindings[name] ?? '').isNotEmpty) name,
  ];
  if (bound.contains(decoderColorBindingName)) {
    return bindings[decoderColorBindingName];
  }
  for (final name in bound) {
    if (name.toLowerCase().endsWith(decoderColorBindingName)) {
      return bindings[name];
    }
  }
  if (bound.length == 1) return bindings[bound.single];
  return null;
}

/// The color each of [decoders]' rows is drawn in, by instance id.
///
/// In order: the row's own color ([ActiveDecoder.argbColor]); else the color
/// of the first signal row in [entries] (display order, inside groups,
/// collapsed or not) that shows the decoder's [decoderColorSourceRef], as
/// that row draws it; else the row's palette color by its position,
/// [transactionLaneColorForIndex], which is what every decoder row had before
/// rows had a color.
///
/// [entries] is walked once, and only as far as it takes to find every
/// signal some decoder inherits from.
Map<String, Color> computeDecoderRowColors({
  required List<ActiveDecoder> decoders,
  required List<SignalEntry> entries,
  required DecoderDefinition? Function(String decoderId) definitionOf,
}) {
  final sourceOf = <String, String>{
    for (final d in decoders)
      if (d.argbColor == null)
        if (decoderColorSourceRef(d, definitionOf(d.decoderId))
            case final String ref)
          d.id: ref,
  };
  final wanted = sourceOf.values.toSet();
  final found = <String, Color>{};
  if (wanted.isNotEmpty) _findRowColors(entries, wanted, found);
  return {
    for (final (i, d) in decoders.indexed)
      d.id: switch (d.argbColor) {
        final int argb => Color(argb),
        null => found[sourceOf[d.id]] ?? transactionLaneColorForIndex(i),
      },
  };
}

/// Records in [found] the drawn color of the first row of each ref in
/// [wanted], depth first; returns true once every wanted ref is found.
bool _findRowColors(
  List<SignalEntry> entries,
  Set<String> wanted,
  Map<String, Color> found,
) {
  for (final entry in entries) {
    switch (entry.kind) {
      case SignalEntryKind.signal:
        final ref = entry.signalRef;
        if (ref != null && wanted.contains(ref) && !found.containsKey(ref)) {
          // As the canvas draws the row (`_materializeLanes`).
          found[ref] = entry.argbColor != null
              ? Color(entry.argbColor!)
              : WavecruxColors.signalGreen;
          if (found.length == wanted.length) return true;
        }
      case SignalEntryKind.group:
        if (_findRowColors(entry.children, wanted, found)) return true;
      case SignalEntryKind.separator:
      case SignalEntryKind.comment:
        break;
    }
  }
  return false;
}

/// The color of each active decoder's row in this tab, by instance id: the
/// one color the signal list's decoder row, the canvas transaction lane and
/// its blocks all draw it in. See [computeDecoderRowColors] for the rule.
///
/// Watches the signal rows as well as the decoders, so a row that inherits
/// follows a change to its signal's color at once.
@Riverpod(keepAlive: true)
Map<String, Color> decoderRowColors(Ref ref) {
  final decoders = ref.watch(activeDecodersProvider);
  if (decoders.isEmpty) return const {};
  return computeDecoderRowColors(
    decoders: decoders,
    entries: ref.watch(signalGroupsProvider).entries,
    definitionOf: DecoderRegistry.instance.getDefinition,
  );
}
