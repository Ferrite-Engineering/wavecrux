// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Where a bit of a declared range sits in a value written most significant
// bit first. Expected positions are counted by hand from the declarations:
// in `[15:8]` the first character is bit 15, in `[0:7]` it is bit 0.

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';

void main() {
  group('VarIndexRange', () {
    test('a descending range: the first character is the left index', () {
      const r = VarIndexRange(15, 8);
      expect(r.width, 8);
      expect(r.positionOf(15), 0);
      expect(r.positionOf(12), 3);
      expect(r.positionOf(8), 7);
      expect(r.positionOf(7), isNull);
      expect(r.positionOf(16), isNull);
      expect(r.positionOf(3), isNull);
      expect(r.label, '[15:8]');
    });

    test('an ascending range: the first character is still the left '
        'index', () {
      const r = VarIndexRange(0, 7);
      expect(r.width, 8);
      expect(r.positionOf(0), 0);
      expect(r.positionOf(6), 6);
      expect(r.positionOf(7), 7);
      expect(r.positionOf(8), isNull);
      expect(r.positionOf(-1), isNull);
      expect(r.label, '[0:7]');
    });

    test('one bit declared on its own, and negative indices', () {
      const bit = VarIndexRange(3, 3);
      expect(bit.width, 1);
      expect(bit.positionOf(3), 0);
      expect(bit.positionOf(2), isNull);
      expect(bit.label, '[3]');
      const neg = VarIndexRange(1, -2);
      expect(neg.width, 4);
      expect(neg.positionOf(-2), 3);
      expect(neg.positionOf(-3), isNull);
    });

    test('equal by value', () {
      expect(const VarIndexRange(7, 0), const VarIndexRange(7, 0));
      expect(const VarIndexRange(7, 0), isNot(const VarIndexRange(0, 7)));
    });
  });

  group('varIndexRangeFromWasm', () {
    test('two whole numbers are a range; anything else is none', () {
      expect(
        varIndexRangeFromWasm(<double>[15, 8]),
        const VarIndexRange(15, 8),
      );
      expect(varIndexRangeFromWasm(<double>[0, 7]), const VarIndexRange(0, 7));
      expect(varIndexRangeFromWasm(<double>[]), isNull);
      expect(varIndexRangeFromWasm(<double>[3]), isNull);
      expect(varIndexRangeFromWasm(<double>[1.5, 0]), isNull);
      expect(varIndexRangeFromWasm(<double>[double.nan, 0]), isNull);
      expect(varIndexRangeFromWasm(<double>[1, 2, 3]), isNull);
    });
  });
}
