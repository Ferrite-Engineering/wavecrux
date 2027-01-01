// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/pattern_match.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/protocol/search_codec.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/read_queue.dart';
import 'package:wavecrux/services/remote_backend/server/search_merger.dart';
import 'package:wavecrux/services/remote_backend/transport/backend_transport.dart';
import 'package:wavecrux/services/signal_query/pattern_search_service.dart';
import 'package:wavecrux/services/value_format/analog_magnitude.dart';
import 'package:wavecrux/services/waveform/compact_changes.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';
import 'package:wavecrux/services/waveform/window_data_source.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

/// Opens a file for the server (the server resolves `~`; reads run with the
/// user's permissions).
typedef BackendFileOpener = Future<BackendFileReader> Function(String path);

/// A file's size and modification time (ms since the epoch), or null.
typedef BackendFileStat =
    Future<(int size, int mtimeMs)?> Function(String path);

/// One entry of a `list` reply.
typedef BackendDirEntry = ({String name, bool dir, int size, int mtimeMs});

/// Lists a directory for `list`: subdirectories and waveform files only.
typedef BackendDirLister = Future<List<BackendDirEntry>> Function(String dir);

/// The backend core: answers the protocol's requests (spec
/// `spec/remote-backend/protocol.md`) over one [BackendTransport], reading
/// files through [openFile]. One instance per connection; [serve] returns
/// when the connection ends, with every file closed.
///
/// Read-only: it writes no file. It sends no telemetry. It checks no
/// licence: the protocol and the server are open core.
class BackendServer {
  BackendServer({
    required this.transport,
    required this.openFile,
    this.product = 'wavecrux',
    this.memoryBudgetBytes = kDefaultMemoryBudgetBytes,
    this.compression = const [],
    this.stat,
    this.lister,
    this.log,
    this.chunks = kChunkCount,
    @visibleForTesting this.debugSkipSearchMerge = false,
  });

  /// The default residency budget: 1 GiB.
  static const int kDefaultMemoryBudgetBytes = 1 << 30;

  /// Chunks of a wide progressive pass.
  static const int kChunkCount = 32;

  /// The cap on one read behind a `range` (changes per signal per chunk).
  static const int kRangeReadCap = 64 * 1024 * 1024;

  final BackendTransport transport;
  final BackendFileOpener openFile;
  final String product;
  final int memoryBudgetBytes;
  final List<BodyCompression> compression;
  final BackendFileStat? stat;
  final BackendDirLister? lister;
  final void Function(String line)? log;

  /// Chunks of a wide pass; the tests lower it to cross chunk edges often.
  final int chunks;

  /// The broken variant of a chunked search that keeps each chunk's matches
  /// as they are (a test proves the oracle catches it).
  final bool debugSkipSearchMerge;

  BodyCompression? _z;
  final Map<int, _OpenFile> _files = {};
  int _nextFile = 1;
  final Set<int> _cancelled = {};
  late final _Residency _residency = _Residency(memoryBudgetBytes);

  /// The most change bytes the last whole-file `range` pass kept at once
  /// for residency (a test reads it to see the pass stop collecting past
  /// [memoryBudgetBytes]).
  @visibleForTesting
  int debugPeakCollectedBytes = 0;

  /// Serves until the connection ends; a framing error ends it too.
  Future<void> serve() async {
    final done = Completer<void>();
    final sub = transport.frames.listen(
      (payload) {
        final BackendFrame frame;
        try {
          frame = BackendFrame.decode(payload);
        } on BackendProtocolException catch (e) {
          log?.call('closing: $e');
          if (!done.isCompleted) done.complete();
          return;
        }
        unawaited(_handle(frame));
      },
      onError: (Object e) {
        log?.call('closing: $e');
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    await done.future;
    await sub.cancel();
    for (final f in _files.values) {
      await f.reader.close();
    }
    _files.clear();
    await transport.close();
  }

  Future<void> _handle(BackendFrame frame) async {
    final id = frame.header['id'];
    final op = frame.header['op'];
    if (id is! int || op is! String) {
      log?.call('a request without an id or op');
      return;
    }
    try {
      final reply = await _dispatch(id, op, frame.header);
      if (reply != null) _send(id, reply.$1, reply.$2);
    } on _Fail catch (f) {
      _sendError(id, f.code, f.message, changes: f.changes);
    } on WaveformOpenException catch (e) {
      _sendError(id, BackendErrorCode.openFailed, e.reason);
    } on BackendProtocolException catch (e) {
      _sendError(id, BackendErrorCode.badRequest, e.message);
    } on Object catch (e) {
      log?.call('request $id ($op) failed: $e');
      _sendError(id, BackendErrorCode.internal, '$e');
    } finally {
      _cancelled.remove(id);
    }
  }

  void _send(int id, Map<String, Object?> fields, [Uint8List? body]) {
    final header = <String, Object?>{'id': id, 'ok': true, ...fields};
    var b = body;
    final z = _z;
    if (b != null && z != null && b.length > kCompressAboveBytes) {
      b = z.compress(b);
      header['z'] = z.name;
    }
    transport.send(BackendFrame(header, b).encodePayload());
  }

  void _sendError(
    int id,
    BackendErrorCode code,
    String message, {
    int? changes,
  }) {
    transport.send(
      BackendFrame({
        'id': id,
        'ok': false,
        'error': {
          'code': code.wire,
          'message': message,
          'changes': ?changes,
        },
      }).encodePayload(),
    );
  }

  Future<(Map<String, Object?>, Uint8List?)?> _dispatch(
    int id,
    String op,
    Map<String, Object?> h,
  ) async {
    switch (op) {
      case BackendOp.hello:
        return _hello(h);
      case BackendOp.open:
        return await _open(h);
      case BackendOp.close:
        final f = _file(h);
        _files.remove(_int(h, 'file'));
        _residency.dropFile(f.id);
        await f.reader.close();
        return (const <String, Object?>{}, null);
      case BackendOp.hierarchy:
        // A 1.0 server answers the whole tree. A later minor may take a
        // scope root or a page here (listed in `caps` first); this one
        // ignores fields it does not know.
        return (
          const <String, Object?>{},
          encodeHierarchy(_file(h).reader.rootScopes),
        );
      case BackendOp.signal:
        return await _signal(h);
      case BackendOp.window:
        return await _window(h);
      case BackendOp.valuesAt:
        return await _valuesAt(h);
      case BackendOp.transition:
        return await _transition(h);
      case BackendOp.range:
        await _range(id, h);
        return null;
      case BackendOp.search:
        await _search(id, h);
        return null;
      case BackendOp.list:
        return await _list(h);
      case BackendOp.status:
        return (
          <String, Object?>{
            'resident': _residency.bytes,
            'budget': memoryBudgetBytes,
            'files': _files.length,
          },
          null,
        );
      case BackendOp.cancel:
        _cancelled.add(_int(h, 'target'));
        return (const <String, Object?>{}, null);
      case BackendOp.ping:
        return (const <String, Object?>{'pong': true}, null);
      default:
        throw _Fail(BackendErrorCode.unsupported, 'Unknown operation `$op`');
    }
  }

  (Map<String, Object?>, Uint8List?) _hello(Map<String, Object?> h) {
    final major = h['protocol'];
    if (major != kBackendProtocolMajor) {
      throw _Fail(
        BackendErrorCode.unsupported,
        'The client speaks protocol $major; this server speaks '
        '$kBackendProtocolMajor',
      );
    }
    final wanted = (h['z'] as List?)?.whereType<String>().toList() ?? const [];
    _z = null;
    for (final name in wanted) {
      if (name == 'none') break;
      final c = compression.where((c) => c.name == name).firstOrNull;
      if (c != null) {
        _z = c;
        break;
      }
    }
    return (
      <String, Object?>{
        'protocol': kBackendProtocolMajor,
        'minor': kBackendProtocolMinor,
        'product': product,
        'caps': [
          for (final op in BackendOp.served)
            if (op != BackendOp.list || lister != null) op,
        ],
        'z': _z?.name ?? 'none',
        'budget': memoryBudgetBytes,
      },
      null,
    );
  }

  Future<(Map<String, Object?>, Uint8List?)> _open(
    Map<String, Object?> h,
  ) async {
    final path = h['path'];
    if (path is! String || path.isEmpty) {
      throw const _Fail(BackendErrorCode.badRequest, 'open needs a path');
    }
    final reader = await openFile(path);
    final id = _nextFile++;
    _files[id] = _OpenFile(id, path, reader);
    var scopes = 0;
    var vars = 0;
    void count(Scope s) {
      scopes++;
      vars += s.variables.length;
      s.childScopes.forEach(count);
    }

    reader.rootScopes.forEach(count);
    final st = await stat?.call(path);
    final ts = reader.timescale;
    return (
      <String, Object?>{
        'file': id,
        'format': reader.format,
        'timescale': ts == null
            ? null
            : {'factor': ts.factor, 'unit': ts.unit.name},
        'start': reader.startTime,
        'end': reader.endTime,
        'date': reader.date,
        'version': reader.version,
        'scopes': scopes,
        'vars': vars,
        'size': st?.$1,
        'mtime': st?.$2,
      },
      null,
    );
  }

  /// Exact data for [refs] over `[start, end]`: from residency where a ref is
  /// resident, else one batched read.
  Future<List<WindowRead>> _exact(
    _OpenFile f,
    List<String> refs,
    int start,
    int end,
    int cap,
    ReadPriority priority,
  ) async {
    final out = List<WindowRead?>.filled(refs.length, null);
    final missing = <int>[];
    for (var i = 0; i < refs.length; i++) {
      final r = _residency.get(f.id, refs[i]);
      if (r == null) {
        missing.add(i);
        continue;
      }
      final from = r.lowerBoundGE(start);
      final to = r.lowerBoundGT(end);
      final n = to - from;
      out[i] = WindowRead(
        before: from > 0 ? r.valueAt(from - 1) : null,
        changes: n > cap ? CompactChanges.empty : sliceCompact(r, from, to),
        total: n,
        overCap: n > cap,
      );
    }
    if (missing.isNotEmpty) {
      final read = await f.queue.run(
        priority,
        () => f.reader.read(
          [for (final i in missing) refs[i]],
          start,
          end,
          maxChanges: cap,
        ),
      );
      for (var k = 0; k < missing.length; k++) {
        out[missing[k]] = read[k];
      }
    }
    return out.cast<WindowRead>();
  }

  Future<(Map<String, Object?>, Uint8List?)> _signal(
    Map<String, Object?> h,
  ) async {
    final f = _file(h);
    final refs = _refs(h);
    final cap = _int(h, 'max_changes');
    final reads = await _exact(
      f,
      refs,
      f.reader.startTime,
      f.reader.endTime,
      cap,
      ReadPriority.bulk,
    );
    for (var i = 0; i < refs.length; i++) {
      final r = reads[i];
      if (!r.overCap) _residency.put(f.id, refs[i], r.changes);
    }
    return (
      <String, Object?>{'refs': refs.length},
      packBodies([for (final r in reads) _changesBody(r)]),
    );
  }

  Future<(Map<String, Object?>, Uint8List?)> _window(
    Map<String, Object?> h,
  ) async {
    final f = _file(h);
    final refs = _refs(h);
    final start = _int(h, 'start');
    final end = _int(h, 'end');
    if (end < start) {
      throw const _Fail(BackendErrorCode.badRequest, 'end is before start');
    }
    final reads = await _exact(
      f,
      refs,
      start,
      end,
      _int(h, 'max_changes'),
      ReadPriority.bulk,
    );
    return (
      <String, Object?>{'refs': refs.length},
      packBodies([for (final r in reads) _changesBody(r)]),
    );
  }

  Uint8List _changesBody(WindowRead r) => encodeChanges(
    ChangesBody(
      before: r.before,
      changes: r.changes,
      total: r.total,
      overCap: r.overCap,
    ),
  );

  Future<(Map<String, Object?>, Uint8List?)> _valuesAt(
    Map<String, Object?> h,
  ) async {
    final f = _file(h);
    final refs = _refs(h);
    final t = _int(h, 'time');
    final reads = await _exact(f, refs, t, t, 1 << 30, ReadPriority.small);
    String? valueOf(WindowRead r) {
      final c = r.changes;
      return c.isEmpty ? r.before : c.valueAt(c.length - 1);
    }

    return (
      <String, Object?>{'values': reads.map(valueOf).toList()},
      null,
    );
  }

  /// The next change strictly after `time` (`dir: next`) or the last one
  /// strictly before it (`dir: prev`): from residency, else windowed reads
  /// walking away from `time`, each twice as wide as the last.
  Future<(Map<String, Object?>, Uint8List?)> _transition(
    Map<String, Object?> h,
  ) async {
    final f = _file(h);
    final ref = h['ref'];
    if (ref is! String) {
      throw const _Fail(BackendErrorCode.badRequest, 'transition needs a ref');
    }
    final t = _int(h, 'time');
    final next = switch (h['dir']) {
      'next' => true,
      'prev' => false,
      _ => throw const _Fail(
        BackendErrorCode.badRequest,
        'dir is next or prev',
      ),
    };
    final start = f.reader.startTime;
    final end = f.reader.endTime;
    const none = <String, Object?>{'found': false};
    (Map<String, Object?>, Uint8List?) found(int time, String value) =>
        (<String, Object?>{'found': true, 'time': time, 'value': value}, null);
    final resident = _residency.get(f.id, ref);
    if (resident != null) {
      if (next) {
        final i = resident.lowerBoundGT(t);
        return i < resident.length
            ? found(resident.timeAt(i), resident.valueAt(i))
            : (none, null);
      }
      final i = resident.lowerBoundGE(t) - 1;
      return i >= 0
          ? found(resident.timeAt(i), resident.valueAt(i))
          : (none, null);
    }
    var width = ((end - start) ~/ 1024).clamp(1, 1 << 62);
    if (next) {
      var from = t + 1;
      while (from <= end) {
        final to = (from + width - 1).clamp(from, end);
        final r = (await f.queue.run(
          ReadPriority.small,
          () => f.reader.read([ref], from, to, maxChanges: 1 << 30),
        ))[0];
        if (!r.changes.isEmpty) {
          return found(r.changes.timeAt(0), r.changes.valueAt(0));
        }
        from = to + 1;
        width *= 2;
      }
      return (none, null);
    }
    var to = t - 1;
    while (to >= start) {
      final from = (to - width + 1).clamp(start, to);
      final r = (await f.queue.run(
        ReadPriority.small,
        () => f.reader.read([ref], from, to, maxChanges: 1 << 30),
      ))[0];
      final c = r.changes;
      if (!c.isEmpty) {
        return found(c.timeAt(c.length - 1), c.valueAt(c.length - 1));
      }
      if (r.before == null) return (none, null);
      to = from - 1;
      width *= 2;
    }
    return (none, null);
  }

  /// Tiles at `level` (2^level ticks per column) for `refs`: one reply part
  /// per finished stretch, in time order; a wide span is read in [chunks]
  /// chunks whose edges fall on column edges, so each column's picks equal a
  /// single pass's. An analog lane's `magnitude` entry (protocol 1.1) names
  /// its reading, and its columns also keep their min and max by it.
  Future<void> _range(int id, Map<String, Object?> h) async {
    final f = _file(h);
    final refs = _refs(h);
    final level = _int(h, 'level');
    if (level > 62) {
      throw const _Fail(BackendErrorCode.badRequest, 'level is at most 62');
    }
    final tiles = ((h['tiles'] as List?) ?? const []).whereType<int>().toList()
      ..sort();
    if (tiles.isEmpty || tiles.first < 0) {
      throw const _Fail(BackendErrorCode.badRequest, 'range needs tiles');
    }
    // Analog lanes name the reading their min and max are taken by, one per
    // ref (null for a digital lane).
    final magnitudeField = h['magnitude'];
    final magnitudes = List<AnalogMagnitude?>.filled(refs.length, null);
    if (magnitudeField != null) {
      if (magnitudeField is! List || magnitudeField.length != refs.length) {
        throw const _Fail(
          BackendErrorCode.badRequest,
          'magnitude is a list with one entry per ref',
        );
      }
      for (var k = 0; k < refs.length; k++) {
        final w = magnitudeField[k];
        if (w == null) continue;
        magnitudes[k] =
            AnalogMagnitude.fromWire(w) ??
            (throw const _Fail(
              BackendErrorCode.badRequest,
              'magnitude is real or a built-in format',
            ));
      }
    }
    final tpc = 1 << level;
    final tileTicks = kTileColumns * tpc;
    final s = tiles.first * tileTicks;
    final e = (tiles.last + 1) * tileTicks - 1;
    final fileEnd = f.reader.endTime;
    final readEnd = e < fileEnd ? e : fileEnd;
    final builders = [
      for (final _ in refs)
        {for (final t in tiles) t: _TileBuilder(t, tileTicks, tpc)},
    ];
    var part = 0;
    void sendFinished(int upTo, {required bool last}) {
      final bodies = <Uint8List>[];
      for (var k = 0; k < refs.length; k++) {
        final done = [
          for (final b in builders[k].values)
            if (!b.sent && (last || b.end <= upTo)) b,
        ];
        for (final b in done) {
          b.sent = true;
          final w = ByteWriter()
            ..varint(k)
            ..bytes(encodeTile(b.build()));
          bodies.add(w.take());
        }
      }
      _send(id, {'part': part++, 'more': !last}, packBodies(bodies));
    }

    if (s > readEnd) {
      sendFinished(e, last: true);
      return;
    }
    final span = readEnd - s + 1;
    final fileSpan = fileEnd - f.reader.startTime + 1;
    final allResident = refs.every((r) => _residency.get(f.id, r) != null);
    final n = !allResident && span * 8 > fileSpan ? chunks : 1;
    // Chunk width in whole columns.
    final columns = (span + tpc - 1) ~/ tpc;
    final chunkTicks = ((columns + n - 1) ~/ n) * tpc;
    final wholeFile = s <= f.reader.startTime && readEnd >= fileEnd;
    // A whole-file pass keeps what it read so the lanes become resident,
    // but only while the running total fits the budget: past it the lists
    // are dropped at once, so the pass holds about one chunk, never the file.
    var collected = wholeFile && !allResident
        ? [for (final _ in refs) <CompactChanges>[]]
        : null;
    var collectedBytes = 0;
    debugPeakCollectedBytes = 0;
    final lastValue = List<String?>.filled(refs.length, null);
    for (var a = s; a <= readEnd; a += chunkTicks) {
      if (_cancelled.contains(id)) {
        throw const _Fail(BackendErrorCode.cancelled, 'Cancelled');
      }
      final b = (a + chunkTicks - 1) < readEnd ? a + chunkTicks - 1 : readEnd;
      final reads = await _exact(
        f,
        refs,
        a,
        b,
        kRangeReadCap,
        ReadPriority.range,
      );
      for (var k = 0; k < refs.length; k++) {
        final r = reads[k];
        if (r.overCap) {
          throw _Fail(
            BackendErrorCode.tooLarge,
            'Signal ${refs[k]} has ${r.total} changes in one part of the '
            'range',
            changes: r.total,
          );
        }
        _addChunk(builders[k], r, a, b, tpc, tileTicks, magnitudes[k]);
        final c = r.changes;
        lastValue[k] = c.isEmpty ? r.before : c.valueAt(c.length - 1);
        if (collected != null) {
          collected[k].add(r.changes);
          collectedBytes += _bytesOf(r.changes);
          if (collectedBytes > debugPeakCollectedBytes) {
            debugPeakCollectedBytes = collectedBytes;
          }
          if (collectedBytes > memoryBudgetBytes) {
            collected = null;
            collectedBytes = 0;
          }
        }
      }
      if (b < readEnd) sendFinished(b, last: false);
    }
    // Tiles past the file's end hold no change; each enters with the last
    // value.
    for (var k = 0; k < refs.length; k++) {
      for (final b in builders[k].values) {
        if (b.start > readEnd) b.entry = lastValue[k];
      }
    }
    if (collected != null) {
      for (var k = 0; k < refs.length; k++) {
        _residency.put(f.id, refs[k], _concat(collected[k]));
      }
    }
    sendFinished(e, last: true);
  }

  /// A pattern search over `[start, end)` that finds exactly the regions
  /// `PatternSearchService.search` finds over the whole range: from residency
  /// in one pass, else over a wide range in [chunks] chunks in search order,
  /// each searched over its exact data with the values at its start and the
  /// matches merged across chunk edges ([SearchMerger]). The closed matches
  /// go out in parts as they come; the last part says whether the scan
  /// finished (`complete`) or stopped past `limit`.
  Future<void> _search(int id, Map<String, Object?> h) async {
    final f = _file(h);
    final refs = _refs(h);
    final expression = decodePatternExpression(h['expr']);
    final paths = expression.signalPaths;
    final refSet = refs.toSet();
    if (refSet.length != refs.length ||
        refSet.length != paths.length ||
        !refs.every(paths.contains)) {
      throw const _Fail(
        BackendErrorCode.badRequest,
        'refs are the refs the expression names, once each',
      );
    }
    final start = _int(h, 'start');
    final end = _int(h, 'end');
    if (end < start) {
      throw const _Fail(BackendErrorCode.badRequest, 'end is before start');
    }
    final forward = switch (h['dir'] ?? 'next') {
      'next' => true,
      'prev' => false,
      _ => throw const _Fail(
        BackendErrorCode.badRequest,
        'dir is next or prev',
      ),
    };
    final merger = SearchMerger(
      forward: forward,
      limit: _int(h, 'limit'),
      debugSkipMerge: debugSkipSearchMerge,
    );
    var part = 0;
    void flush({required bool last}) {
      final closed = merger.takeClosed();
      final batches = <List<PatternMatch>>[
        for (var i = 0; i < closed.length; i += kSearchMatchesPerPart)
          closed.sublist(i, min(i + kSearchMatchesPerPart, closed.length)),
      ];
      if (last && batches.isEmpty) batches.add(const []);
      for (var i = 0; i < batches.length; i++) {
        final isLast = last && i == batches.length - 1;
        _send(id, {
          'part': part++,
          'more': !isLast,
          if (isLast) 'complete': !merger.overflowed,
        }, encodeMatches(batches[i], refs));
      }
    }

    if (end > start) {
      final fileEnd = f.reader.endTime;
      final fileSpan = fileEnd - f.reader.startTime + 1;
      // The last tick holding data; past the file's end every value holds.
      final dataEnd = min(end - 1, fileEnd);
      final span = dataEnd - start + 1;
      final allResident = refs.every((r) => _residency.get(f.id, r) != null);
      final n = !allResident && span > 0 && span * 8 > fileSpan ? chunks : 1;
      final edges = <int>[start];
      if (n > 1) {
        final width = (span + n - 1) ~/ n;
        for (var a = start + width; a <= dataEnd; a += width) {
          edges.add(a);
        }
      }
      edges.add(end);
      final count = edges.length - 1;
      for (var step = 0; step < count; step++) {
        if (_cancelled.contains(id)) {
          throw const _Fail(BackendErrorCode.cancelled, 'Cancelled');
        }
        final k = forward ? step : count - 1 - step;
        final a = edges[k];
        final b = edges[k + 1];
        // A chunk past the file's end reads the file's last tick, whose
        // values it holds.
        final reads = await _exact(
          f,
          refs,
          min(a, fileEnd),
          min(b - 1, fileEnd),
          kRangeReadCap,
          ReadPriority.bulk,
        );
        for (var i = 0; i < refs.length; i++) {
          if (reads[i].overCap) {
            throw _Fail(
              BackendErrorCode.tooLarge,
              'Signal ${refs[i]} has ${reads[i].total} changes in one part '
              'of the search',
              changes: reads[i].total,
            );
          }
        }
        final window = WindowDataSource(
          start: a,
          end: b - 1,
          data: {for (var i = 0; i < refs.length; i++) refs[i]: reads[i]},
        );
        final found = const PatternSearchService()
            .search(expression, window, a, b)
            .matches;
        merger.addChunk(found, a, b, last: step == count - 1);
        if (merger.overflowed) break;
        flush(last: false);
      }
    }
    merger.finish();
    flush(last: true);
  }

  Future<(Map<String, Object?>, Uint8List?)> _list(
    Map<String, Object?> h,
  ) async {
    final l = lister;
    if (l == null) {
      throw const _Fail(BackendErrorCode.unsupported, 'list is not served');
    }
    final dir = h['dir'];
    if (dir is! String) {
      throw const _Fail(BackendErrorCode.badRequest, 'list needs a dir');
    }
    final entries = await l(dir);
    return (
      <String, Object?>{
        'entries': [
          for (final e in entries)
            {'name': e.name, 'dir': e.dir, 'size': e.size, 'mtime': e.mtimeMs},
        ],
      },
      null,
    );
  }

  _OpenFile _file(Map<String, Object?> h) {
    final f = _files[h['file']];
    if (f == null) {
      throw const _Fail(BackendErrorCode.notFound, 'No such open file');
    }
    return f;
  }

  static List<String> _refs(Map<String, Object?> h) {
    final refs = h['refs'];
    if (refs is! List || refs.any((r) => r is! String)) {
      throw const _Fail(BackendErrorCode.badRequest, 'refs is a list of refs');
    }
    return refs.cast<String>();
  }

  static int _int(Map<String, Object?> h, String key) {
    final v = h[key];
    if (v is! int || v < 0) {
      throw _Fail(BackendErrorCode.badRequest, '$key is a whole number');
    }
    return v;
  }
}

/// Adds one chunk's exact data, `[a, b]` with the value before `a`, to the
/// tiles it overlaps: each tile's entry value, its picks and its complete
/// columns. With [magnitude] (an analog lane) each column also keeps its
/// smallest and largest value by it.
void _addChunk(
  Map<int, _TileBuilder> tiles,
  WindowRead r,
  int a,
  int b,
  int tpc,
  int tileTicks,
  AnalogMagnitude? magnitude,
) {
  final c = r.changes;
  for (final t in tiles.values) {
    if (t.start >= a && t.start <= b) {
      final i = c.lowerBoundGE(t.start);
      t.entry = i > 0 ? c.valueAt(i - 1) : r.before;
    }
  }
  if (c.isEmpty) return;
  final picks = decimateCompact(
    c,
    0,
    c.length,
    ticksPerColumn: tpc.toDouble(),
    magnitude: magnitude?.call,
  );
  // Complete columns: a column whose picks are all its changes.
  var i = 0;
  var p = 0;
  while (i < c.length) {
    final column = c.timeAt(i) ~/ tpc;
    var j = i;
    while (j < c.length && c.timeAt(j) ~/ tpc == column) {
      j++;
    }
    var q = p;
    while (q < picks.length && picks.timeAt(q) ~/ tpc == column) {
      q++;
    }
    final tile = tiles[column * tpc ~/ tileTicks];
    if (tile != null && q - p != j - i) tile.markIncomplete(column);
    i = j;
    p = q;
  }
  for (var k = 0; k < picks.length; k++) {
    final time = picks.timeAt(k);
    tiles[time ~/ tileTicks]?.add(time, picks.valueAt(k));
  }
}

int _bytesOf(CompactChanges c) => c.memoryBytes;

CompactChanges _concat(List<CompactChanges> parts) {
  final n = parts.fold<int>(0, (s, c) => s + c.length);
  if (n == 0) return CompactChanges.empty;
  final times = Uint64List(n);
  final offsets = Uint32List(n + 1);
  final values = BytesBuilder(copy: false);
  var at = 0;
  var bytes = 0;
  for (final c in parts) {
    for (var i = 0; i < c.length; i++) {
      times[at] = c.times[i];
      offsets[at] = bytes + c.valueStart(i);
      at++;
    }
    final len = c.valueByteLength;
    values.add(Uint8List.sublistView(c.valueBuf, 0, len));
    bytes += len;
  }
  offsets[n] = bytes;
  final buf = values.takeBytes();
  return compactFromOffsets(times, offsets, buf);
}

class _TileBuilder {
  _TileBuilder(this.index, int tileTicks, this.tpc)
    : start = index * tileTicks,
      end = (index + 1) * tileTicks - 1;

  final int index;
  final int start;
  final int end;
  final int tpc;
  String? entry;
  bool sent = false;
  final List<int> _times = [];
  final List<String> _values = [];
  final Uint8List _complete = Uint8List(kTileColumns ~/ 8)
    ..fillRange(0, kTileColumns ~/ 8, 0xFF);

  void add(int time, String value) {
    _times.add(time);
    _values.add(value);
  }

  void markIncomplete(int column) {
    final c = column - start ~/ tpc;
    _complete[c ~/ 8] &= ~(1 << (c % 8)) & 0xFF;
  }

  TileBody build() {
    final n = _times.length;
    final offsets = Uint32List(n + 1);
    final values = BytesBuilder();
    for (var i = 0; i < n; i++) {
      offsets[i] = values.length;
      values.add(_values[i].codeUnits);
    }
    offsets[n] = values.length;
    return TileBody(
      index: index,
      entry: entry,
      picks: n == 0
          ? CompactChanges.empty
          : CompactChanges(
              times: List<int>.of(_times),
              valueOffsets: offsets,
              valueBuf: values.takeBytes(),
            ),
      complete: _complete,
    );
  }
}

class _OpenFile {
  _OpenFile(this.id, this.path, this.reader);

  final int id;
  final String path;
  final BackendFileReader reader;

  /// The file's reads, the most urgent class first.
  final ReadQueue queue = ReadQueue();
}

/// Signals read over their whole range, held by bytes under a budget, least
/// recently used out first. A signal larger than the budget is never held.
class _Residency {
  _Residency(this.budget);

  final int budget;
  final LinkedHashMap<String, CompactChanges> _held = LinkedHashMap();
  int bytes = 0;

  static String _key(int file, String ref) => '$file:$ref';

  CompactChanges? get(int file, String ref) {
    final k = _key(file, ref);
    final c = _held.remove(k);
    if (c != null) _held[k] = c;
    return c;
  }

  void put(int file, String ref, CompactChanges c) {
    final size = _bytesOf(c);
    if (size > budget) return;
    final k = _key(file, ref);
    final old = _held.remove(k);
    if (old != null) bytes -= _bytesOf(old);
    while (bytes + size > budget && _held.isNotEmpty) {
      final first = _held.keys.first;
      bytes -= _bytesOf(_held.remove(first)!);
    }
    _held[k] = c;
    bytes += size;
  }

  void dropFile(int file) {
    final prefix = '$file:';
    _held.removeWhere((k, c) {
      if (!k.startsWith(prefix)) return false;
      bytes -= _bytesOf(c);
      return true;
    });
  }
}

class _Fail implements Exception {
  const _Fail(this.code, this.message, {this.changes});

  final BackendErrorCode code;
  final String message;
  final int? changes;
}
