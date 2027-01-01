// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The `search` operation's request expression and reply body (spec
// `spec/remote-backend/protocol.md` §5 and §6.5).

import 'dart:convert';
import 'dart:typed_data';

import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/pattern_match.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';

/// The deepest expression a server reads; deeper is `bad_request`.
const int kMaxExpressionDepth = 64;

/// Matches per `search` reply part, so a part stays far below the frame
/// limit however wide the values are.
const int kSearchMatchesPerPart = 4096;

/// Comparison operators as they travel. Written out rather than taken from
/// the enum's names, so renaming an enum value never changes the wire.
const Map<ConditionOperator, String> _opWire = {
  ConditionOperator.eq: 'eq',
  ConditionOperator.neq: 'ne',
  ConditionOperator.gt: 'gt',
  ConditionOperator.lt: 'lt',
  ConditionOperator.gte: 'ge',
  ConditionOperator.lte: 'le',
  ConditionOperator.bitAnd: 'any',
  ConditionOperator.bitOr: 'all',
};

/// [expression] as the `expr` field of a `search` request: a condition is
/// `{"ref", "op", "value"}`, and `{"and": [a, b]}`, `{"or": [a, b]}`,
/// `{"not": e}` combine them. A condition's signal path is a signal ref.
Map<String, Object?> encodePatternExpression(PatternExpression expression) =>
    switch (expression) {
      SignalCondition(:final signalPath, :final operator, :final value) => {
        'ref': signalPath,
        'op': _opWire[operator],
        'value': value,
      },
      AndExpression(:final left, :final right) => {
        'and': [encodePatternExpression(left), encodePatternExpression(right)],
      },
      OrExpression(:final left, :final right) => {
        'or': [encodePatternExpression(left), encodePatternExpression(right)],
      },
      NotExpression(:final operand) => {
        'not': encodePatternExpression(operand),
      },
    };

/// The expression [encodePatternExpression] wrote. Throws
/// [BackendProtocolException] for anything else, including an expression
/// deeper than [kMaxExpressionDepth].
PatternExpression decodePatternExpression(Object? json) =>
    _decode(json, kMaxExpressionDepth);

PatternExpression _decode(Object? json, int depth) {
  if (depth <= 0) {
    throw const BackendProtocolException('The expression is nested too deep');
  }
  if (json is! Map) {
    throw const BackendProtocolException('An expression is an object');
  }
  if (json.containsKey('ref')) {
    final ref = json['ref'];
    final op = json['op'];
    final value = json['value'];
    final operator = _opWire.entries
        .where((e) => e.value == op)
        .firstOrNull
        ?.key;
    if (ref is! String || operator == null || value is! String) {
      throw const BackendProtocolException(
        'A condition needs a ref, an op and a value',
      );
    }
    return SignalCondition(signalPath: ref, operator: operator, value: value);
  }
  List<Object?> pair(String key) {
    final v = json[key];
    if (v is! List || v.length != 2) {
      throw BackendProtocolException('`$key` takes two expressions');
    }
    return v;
  }

  if (json.containsKey('and')) {
    final p = pair('and');
    return AndExpression(
      left: _decode(p[0], depth - 1),
      right: _decode(p[1], depth - 1),
    );
  }
  if (json.containsKey('or')) {
    final p = pair('or');
    return OrExpression(
      left: _decode(p[0], depth - 1),
      right: _decode(p[1], depth - 1),
    );
  }
  if (json.containsKey('not')) {
    return NotExpression(operand: _decode(json['not'], depth - 1));
  }
  throw const BackendProtocolException('An unknown expression');
}

/// A `search` reply part's body: for each match its time, its length and the
/// value of each of [refs] at its start, in [refs]' order.
Uint8List encodeMatches(List<PatternMatch> matches, List<String> refs) {
  final w = ByteWriter()..varint(matches.length);
  for (final m in matches) {
    w
      ..varint(m.time)
      ..varint(m.endTime - m.time);
    for (final r in refs) {
      w.block(utf8.encode(m.signalValues[r] ?? 'x'));
    }
  }
  return w.take();
}

/// The matches [encodeMatches] wrote.
List<PatternMatch> decodeMatches(Uint8List body, List<String> refs) {
  final r = ByteReader(body);
  final n = r.varint();
  return [
    for (var i = 0; i < n; i++) _match(r, refs),
  ];
}

PatternMatch _match(ByteReader r, List<String> refs) {
  final time = r.varint();
  final length = r.varint();
  return PatternMatch(
    time: time,
    endTime: time + length,
    signalValues: {
      for (final ref in refs) ref: utf8.decode(r.block()),
    },
  );
}
