// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:meta/meta.dart';

/// The index range a vector is declared with: `[15:8]` is `msb` 15 and
/// `lsb` 8, an ascending `[0:7]` is `msb` 0 and `lsb` 7, and a bit declared
/// on its own (`q [3]`) is 3 and 3.
///
/// [msb] is the left index as declared, the one a value's first character
/// stands for: a waveform writes a vector most significant bit first, and in
/// Verilog the most significant bit is the left index of the declaration
/// whichever way the range runs (IEEE 1364). The reader (wellen) gives the range for
/// each variable that declares one; a variable that declares none has no
/// range, and a reader of it assumes `[width-1:0]`.
@immutable
class VarIndexRange {
  const VarIndexRange(this.msb, this.lsb);

  /// The left (most significant) index as declared.
  final int msb;

  /// The right (least significant) index as declared.
  final int lsb;

  /// The number of bits the range spans.
  int get width => (msb - lsb).abs() + 1;

  /// Whether [index] is one of the range's indices.
  bool contains(int index) =>
      msb >= lsb ? index <= msb && index >= lsb : index >= msb && index <= lsb;

  /// Where bit [index] is in a value written most significant bit first
  /// (0 for the first character), or null when the range does not hold it.
  int? positionOf(int index) => contains(index) ? (msb - index).abs() : null;

  /// The range as a declaration writes it: `[3]` for one bit, `[15:8]`.
  String get label => msb == lsb ? '[$msb]' : '[$msb:$lsb]';

  @override
  bool operator ==(Object other) =>
      other is VarIndexRange && other.msb == msb && other.lsb == lsb;

  @override
  int get hashCode => Object.hash(msb, lsb);

  @override
  String toString() => 'VarIndexRange$label';
}

/// The range the WebAssembly reader's `varIndex` gives (`[msb, lsb]` as
/// declared, empty when the declaration has none), or null for anything
/// that is not two whole numbers.
VarIndexRange? varIndexRangeFromWasm(List<double> index) {
  if (index.length != 2) return null;
  final [msb, lsb] = index;
  if (!msb.isFinite || !lsb.isFinite) return null;
  if (msb != msb.truncateToDouble() || lsb != lsb.truncateToDouble()) {
    return null;
  }
  return VarIndexRange(msb.toInt(), lsb.toInt());
}
