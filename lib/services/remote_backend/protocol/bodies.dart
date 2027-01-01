// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Binary bodies of the remote backend (spec/remote-backend/protocol.md §5):
// the hierarchy, change lists and tiles. Integers are unsigned LEB128
// varints, encoded with arithmetic rather than shifts so the webview build
// (where bit operations are 32-bit) reads the same 64-bit times.

import 'dart:convert';
import 'dart:typed_data';

import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/var_index_range.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';

/// Appends varints and bytes to a growing buffer.
class ByteWriter {
  final BytesBuilder _b = BytesBuilder();

  void varint(int v) {
    if (v < 0) throw ArgumentError.value(v, 'v', 'a varint is unsigned');
    var rest = v;
    while (rest >= 0x80) {
      _b.addByte((rest % 0x80) | 0x80);
      rest = rest ~/ 0x80;
    }
    _b.addByte(rest);
  }

  void bytes(List<int> data) => _b.add(data);

  /// [data] preceded by its length.
  void block(List<int> data) {
    varint(data.length);
    _b.add(data);
  }

  Uint8List take() => _b.takeBytes();
}

/// Reads what [ByteWriter] wrote; throws [BackendProtocolException] past the
/// end.
class ByteReader {
  ByteReader(this._d);

  final Uint8List _d;
  int _at = 0;

  bool get atEnd => _at >= _d.length;

  int varint() {
    var value = 0;
    var scale = 1;
    for (var i = 0; i < 10; i++) {
      if (_at >= _d.length) {
        throw const BackendProtocolException('A body ended inside a number');
      }
      final b = _d[_at++];
      value += (b & 0x7F) * scale;
      if (b < 0x80) return value;
      scale *= 0x80;
    }
    throw const BackendProtocolException('A body holds an overlong number');
  }

  Uint8List bytes(int n) {
    if (n < 0 || _at + n > _d.length) {
      throw const BackendProtocolException('A body ended early');
    }
    final out = Uint8List.sublistView(_d, _at, _at + n);
    _at += n;
    return out;
  }

  Uint8List block() => bytes(varint());
}

/// Several bodies in one, each preceded by its length: a reply carries one
/// per requested ref, in request order.
Uint8List packBodies(Iterable<Uint8List> bodies) {
  final w = ByteWriter();
  bodies.forEach(w.block);
  return w.take();
}

/// The bodies [packBodies] packed.
List<Uint8List> unpackBodies(Uint8List packed) {
  final r = ByteReader(packed);
  return [for (; !r.atEnd;) r.block()];
}

// ── hierarchy ────────────────────────────────────────────────────────────────

/// The hierarchy body: a string table, the scopes in depth-first order with
/// their parent, and the variables in their scopes' order. Enum values travel
/// by name, so a later build that adds a value still reads an older body.
Uint8List encodeHierarchy(List<Scope> roots) {
  final strings = <String, int>{};
  int s(String v) => strings.putIfAbsent(v, () => strings.length);
  final scopes = <List<int>>[];
  final vars = <List<int>>[];
  void visit(Scope scope, int parent) {
    final index = scopes.length;
    scopes.add([parent + 1, s(scope.name), s(scope.type.name), s(scope.path)]);
    for (final v in scope.variables) {
      final width = v.bitWidth;
      vars.add([
        index,
        s(v.name),
        s(v.varType.name),
        s(v.direction.name),
        // 0 for no width, else the width plus one.
        (width ?? -1) + 1,
        s(v.signalRef),
        s(v.scopePath),
        // The declared range: 0 for none, else 1 then msb and lsb.
        if (v.indexRange case final range?) ...[
          1,
          _zigzag(range.msb),
          _zigzag(range.lsb),
        ] else
          0,
      ]);
    }
    for (final c in scope.childScopes) {
      visit(c, index);
    }
  }

  for (final r in roots) {
    visit(r, -1);
  }
  final w = ByteWriter()
    ..varint(1) // body version
    ..varint(strings.length);
  for (final str in strings.keys) {
    w.block(utf8.encode(str));
  }
  w.varint(scopes.length);
  for (final fields in scopes) {
    fields.forEach(w.varint);
  }
  w.varint(vars.length);
  for (final fields in vars) {
    fields.forEach(w.varint);
  }
  return w.take();
}

/// The root scopes [encodeHierarchy] encoded.
List<Scope> decodeHierarchy(Uint8List body) {
  final r = ByteReader(body);
  if (r.varint() != 1) {
    throw const BackendProtocolException('An unknown hierarchy body version');
  }
  final strings = List<String>.generate(
    r.varint(),
    (_) => utf8.decode(r.block()),
  );
  String s(int i) {
    if (i >= strings.length) {
      throw const BackendProtocolException('A string index past the table');
    }
    return strings[i];
  }

  final scopeCount = r.varint();
  final parents = List<int>.filled(scopeCount, -1);
  final names = List<String>.filled(scopeCount, '');
  final types = List<ScopeType>.filled(scopeCount, ScopeType.module);
  final paths = List<String>.filled(scopeCount, '');
  for (var i = 0; i < scopeCount; i++) {
    parents[i] = r.varint() - 1;
    names[i] = s(r.varint());
    types[i] = _byName(ScopeType.values, s(r.varint()), ScopeType.module);
    paths[i] = s(r.varint());
    if (parents[i] >= i) {
      throw const BackendProtocolException('A scope before its parent');
    }
  }
  final varsOf = List<List<Variable>>.generate(scopeCount, (_) => []);
  final varCount = r.varint();
  for (var i = 0; i < varCount; i++) {
    final scope = r.varint();
    if (scope >= scopeCount) {
      throw const BackendProtocolException('A variable outside every scope');
    }
    final name = s(r.varint());
    final type = _byName(VarType.values, s(r.varint()), VarType.wire);
    final dir = _byName(
      VarDirection.values,
      s(r.varint()),
      VarDirection.unknown,
    );
    final width = r.varint();
    final signalRef = s(r.varint());
    final scopePath = s(r.varint());
    final indexRange = r.varint() == 0
        ? null
        : VarIndexRange(_unzigzag(r.varint()), _unzigzag(r.varint()));
    varsOf[scope].add(
      Variable(
        name: name,
        varType: type,
        direction: dir,
        signalRef: signalRef,
        scopePath: scopePath,
        bitWidth: width == 0 ? null : width - 1,
        indexRange: indexRange,
      ),
    );
  }
  final children = List<List<int>>.generate(scopeCount, (_) => []);
  final roots = <int>[];
  for (var i = 0; i < scopeCount; i++) {
    (parents[i] < 0 ? roots : children[parents[i]]).add(i);
  }
  Scope build(int i) => Scope(
    name: names[i],
    type: types[i],
    path: paths[i],
    childScopes: [for (final c in children[i]) build(c)],
    variables: varsOf[i],
  );
  return [for (final i in roots) build(i)];
}

/// A declared index may be negative, and a varint is unsigned.
int _zigzag(int v) => v >= 0 ? 2 * v : -2 * v - 1;

int _unzigzag(int v) => v.isEven ? v ~/ 2 : -(v ~/ 2) - 1;

T _byName<T extends Enum>(List<T> values, String name, T fallback) {
  for (final v in values) {
    if (v.name == name) return v;
  }
  return fallback;
}

// ── change lists ─────────────────────────────────────────────────────────────

/// One signal's exact data over a span: its value before the span, its
/// changes in it, and, past a cap, only their count.
class ChangesBody {
  const ChangesBody({
    required this.before,
    required this.changes,
    this.total,
    this.overCap = false,
    this.overFrame = false,
  }) : assert(!overFrame || overCap, 'over the frame is over the cap');

  final String? before;
  final CompactChanges changes;

  /// The changes in the span, counted past the cap (defaults to the count
  /// kept).
  final int? total;
  final bool overCap;

  /// Set with [overCap] when the changes are within the request's cap but
  /// their data is larger than one frame (spec §2): the body carries only
  /// the count, as past the cap.
  final bool overFrame;

  int get changeCount => total ?? changes.length;
}

/// The changes body: flags, the value before, the count, delta-coded times,
/// value lengths, then the value bytes back to back.
Uint8List encodeChanges(ChangesBody b) {
  final c = b.changes;
  final w = ByteWriter()
    ..varint(
      (b.before != null ? 1 : 0) | (b.overCap ? 2 : 0) | (b.overFrame ? 4 : 0),
    );
  if (b.before != null) w.block(latin1.encode(b.before!));
  w
    ..varint(b.changeCount)
    ..varint(c.length);
  var prev = 0;
  for (var i = 0; i < c.length; i++) {
    final t = c.times[i];
    w.varint(t - prev);
    prev = t;
  }
  for (var i = 0; i < c.length; i++) {
    w.varint(c.valueEnd(i) - c.valueStart(i));
  }
  w.bytes(Uint8List.sublistView(c.valueBuf, 0, c.valueByteLength));
  return w.take();
}

/// The data [encodeChanges] encoded, adopted as a [CompactChanges].
ChangesBody decodeChanges(Uint8List body) {
  final r = ByteReader(body);
  final flags = r.varint();
  final before = flags & 1 != 0 ? latin1.decode(r.block()) : null;
  final total = r.varint();
  final n = r.varint();
  final times = List<int>.filled(n, 0);
  var t = 0;
  for (var i = 0; i < n; i++) {
    t += r.varint();
    times[i] = t;
  }
  final offsets = Uint32List(n + 1);
  var at = 0;
  for (var i = 0; i < n; i++) {
    offsets[i] = at;
    at += r.varint();
  }
  offsets[n] = at;
  final values = Uint8List.fromList(r.bytes(at));
  return ChangesBody(
    before: before,
    changes: compactFromOffsets(times, offsets, values),
    total: total,
    overCap: flags & 2 != 0,
    // Bit 2 means something only with bit 1.
    overFrame: flags & 6 == 6,
  );
}

// ── tiles ────────────────────────────────────────────────────────────────────

/// Columns per tile.
const int kTileColumns = 1024;

/// One tile of a signal at a level: the changes `decimateChanges` keeps for
/// `kTileColumns` columns of `2^level` ticks, from tick
/// `index * kTileColumns * 2^level`, and which columns kept every change.
class TileBody {
  TileBody({
    required this.index,
    required this.entry,
    required this.picks,
    required this.complete,
  }) : assert(complete.length == kTileColumns ~/ 8, 'one bit per column');

  final int index;

  /// The value in effect just before the tile's first tick, or null.
  final String? entry;

  /// The kept changes, with absolute times.
  final CompactChanges picks;

  /// One bit per column, least significant bit of byte 0 first: set when the
  /// column kept every change it holds.
  final Uint8List complete;

  bool isComplete(int column) =>
      complete[column ~/ 8] & (1 << (column % 8)) != 0;
}

Uint8List encodeTile(TileBody t) {
  final w = ByteWriter()..varint(t.index);
  final changes = encodeChanges(ChangesBody(before: t.entry, changes: t.picks));
  w
    ..block(changes)
    ..bytes(t.complete);
  return w.take();
}

TileBody decodeTile(Uint8List body) {
  final r = ByteReader(body);
  final index = r.varint();
  final c = decodeChanges(r.block());
  return TileBody(
    index: index,
    entry: c.before,
    picks: c.changes,
    complete: Uint8List.fromList(r.bytes(kTileColumns ~/ 8)),
  );
}
