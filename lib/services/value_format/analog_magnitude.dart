// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:meta/meta.dart';
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/models/q_format_config.dart';
import 'package:wavecrux/services/value_format/value_format_service.dart';

/// Parses a real literal for the analog renderer: NaN for `x`/`z`, `nan`
/// and anything unparseable, drawn as a gap.
double realMagnitudeOf(String rawValue) {
  final s = rawValue.trim().toLowerCase();
  if (s.isEmpty || s == 'x' || s == 'z' || s == 'nan') return double.nan;
  return double.tryParse(s) ?? double.nan;
}

/// How an analog lane turns a raw value into the number it plots, in a form
/// that can cross the wire: the remote backend's server builds the min and
/// max of each tile column with it (`range`'s `magnitude`).
///
/// Only the built-in readings have one: a real signal's own value, and a
/// digital bus read through a built-in [DisplayFormat] (with its fixed-point
/// settings for [DisplayFormat.fixedPointQ]). A lane bound to a custom
/// translator has none; the viewer loads such a lane whole.
@immutable
sealed class AnalogMagnitude {
  const AnalogMagnitude();

  /// The magnitude a `range` request names, or null when [wire] is not one.
  static AnalogMagnitude? fromWire(Object? wire) {
    if (wire is! Map) return null;
    switch (wire['kind']) {
      case 'real':
        return const RealMagnitude();
      case 'format':
        final bits = wire['bits'];
        final format = DisplayFormat.values.asNameMap()[wire['format']];
        if (bits is! int || bits < 0 || format == null) return null;
        final q = wire['q'];
        return FormatMagnitude(
          bitWidth: bits,
          format: format,
          q: format == DisplayFormat.fixedPointQ && q is Map
              ? QFormatConfig.fromMap(q.cast<String, Object?>())
              : null,
        );
    }
    return null;
  }

  /// The wire form [fromWire] reads back.
  Map<String, Object?> toWire();

  /// Tells tiles built with one magnitude from tiles built with another.
  String get key;

  /// The number [rawValue] plots as; NaN is a gap.
  double call(String rawValue);

  @override
  bool operator ==(Object other) =>
      other is AnalogMagnitude && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'AnalogMagnitude($key)';
}

/// A real signal: its values are numbers already.
final class RealMagnitude extends AnalogMagnitude {
  const RealMagnitude();

  @override
  Map<String, Object?> toWire() => const {'kind': 'real'};

  @override
  String get key => 'real';

  @override
  double call(String rawValue) => realMagnitudeOf(rawValue);
}

/// A digital bus read as a number through a built-in [format]
/// (`ValueFormatService.numericValue`).
final class FormatMagnitude extends AnalogMagnitude {
  const FormatMagnitude({
    required this.bitWidth,
    required this.format,
    this.q,
  });

  final int bitWidth;
  final DisplayFormat format;

  /// The fixed-point settings, for [DisplayFormat.fixedPointQ] only.
  final QFormatConfig? q;

  static const ValueFormatService _formatter = ValueFormatService();

  @override
  Map<String, Object?> toWire() => {
    'kind': 'format',
    'bits': bitWidth,
    'format': format.name,
    if (q != null) 'q': q!.toMap(),
  };

  @override
  String get key {
    final c = q;
    return c == null
        ? '${format.name}/$bitWidth'
        : '${format.name}/$bitWidth/${c.m}.${c.n}${c.signed ? 's' : 'u'}';
  }

  @override
  double call(String rawValue) =>
      _formatter.numericValue(rawValue, bitWidth, format, q?.toMap());
}
