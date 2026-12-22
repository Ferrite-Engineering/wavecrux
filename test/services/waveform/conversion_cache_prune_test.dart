// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The app-cache conversions (LXT/LXT2 and FSDB) are bounded: without
// eviction, `<appCache>/legacy_conversions/` grows for the life of the
// install.

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/services/waveform/fsdb_conversion_service.dart';
import 'package:wavecrux/services/waveform/lxt2fst_cache.dart';

void main() {
  late Directory tempRoot;
  late Directory appCache;
  late Directory conversions;
  final longAgo = DateTime(2026, 1, 2);

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('conversion-prune-test-');
    appCache = Directory(p.join(tempRoot.path, 'app-cache'))..createSync();
    conversions = Directory(p.join(appCache.path, 'legacy_conversions'))
      ..createSync();
  });

  tearDown(() {
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  });

  void age(File file, DateTime when) => file.setLastModifiedSync(when);

  /// An LXT/LXT2 conversion entry: `<name>.fst` plus its sidecar, [bytes]
  /// in the FST, both last modified at [used].
  File lxtEntry(String name, int bytes, DateTime used) {
    final fst = File(p.join(conversions.path, '$name.fst'))
      ..writeAsBytesSync(List<int>.filled(bytes, 7));
    final sidecar = File('${fst.path}${Lxt2FstCache.sidecarSuffix}')
      ..writeAsStringSync('{}');
    age(fst, used);
    age(sidecar, used);
    return fst;
  }

  /// An FSDB conversion directory `fsdb/<name>/` holding [bytes].
  Directory fsdbEntry(String name, int bytes, DateTime used) {
    final dir = Directory(p.join(conversions.path, 'fsdb', name))
      ..createSync(recursive: true);
    final fst = File(p.join(dir.path, 'run.fst'))
      ..writeAsBytesSync(List<int>.filled(bytes, 7));
    final sidecar = File(p.join(dir.path, 'run.fsdbcache.json'))
      ..writeAsStringSync('{}');
    age(fst, used);
    age(sidecar, used);
    return dir;
  }

  group('pruneConversionCache', () {
    test('evicts least recently used entries until under the bound', () {
      final oldest = lxtEntry('a', 400, longAgo);
      final older = fsdbEntry('b', 400, longAgo.add(const Duration(days: 1)));
      final newer = lxtEntry('c', 400, longAgo.add(const Duration(days: 2)));
      final newest = fsdbEntry('d', 400, longAgo.add(const Duration(days: 3)));

      final evicted = pruneConversionCache(conversions, maxBytes: 900);

      expect(evicted, 2);
      expect(oldest.existsSync(), isFalse);
      expect(
        File('${oldest.path}${Lxt2FstCache.sidecarSuffix}').existsSync(),
        isFalse,
        reason: 'an entry goes with its sidecar',
      );
      expect(older.existsSync(), isFalse);
      expect(newer.existsSync(), isTrue);
      expect(newest.existsSync(), isTrue);
    });

    test('does nothing while the cache is within the bound', () {
      final a = lxtEntry('a', 100, longAgo);
      final b = fsdbEntry('b', 100, longAgo);
      expect(pruneConversionCache(conversions, maxBytes: 1000), 0);
      expect(a.existsSync(), isTrue);
      expect(b.existsSync(), isTrue);
    });

    test('never evicts a kept entry or one used in the last ten minutes', () {
      final now = DateTime(2026, 12, 22, 12);
      final kept = lxtEntry('kept', 1000, longAgo);
      final inUse = fsdbEntry(
        'in-use',
        1000,
        now.subtract(const Duration(minutes: 2)),
      );
      final stale = lxtEntry('stale', 1000, longAgo);

      pruneConversionCache(
        conversions,
        maxBytes: 10,
        keep: {kept.path},
        now: now,
      );

      expect(kept.existsSync(), isTrue);
      expect(inUse.existsSync(), isTrue);
      expect(stale.existsSync(), isFalse);
    });

    test('leaves anything it does not recognize alone', () {
      final foreign = Directory(p.join(conversions.path, 'other'))
        ..createSync();
      final inside = File(p.join(foreign.path, 'big.bin'))
        ..writeAsBytesSync(List<int>.filled(5000, 1));
      age(inside, longAgo);
      lxtEntry('a', 100, longAgo);

      pruneConversionCache(conversions, maxBytes: 10);

      expect(inside.existsSync(), isTrue);
    });
  });

  group('Lxt2FstCache', () {
    String writeSource(String name) {
      final dir = Directory(p.join(tempRoot.path, 'src'))..createSync();
      final file = File(p.join(dir.path, name))..writeAsBytesSync([1, 2, 3]);
      // A sibling .fst WaveCrux did not write routes to the app cache.
      File(
        p.join(dir.path, '${p.basenameWithoutExtension(name)}.fst'),
      ).writeAsStringSync("the user's own file");
      return file.path;
    }

    test('a conversion recorded in the app cache prunes older ones', () async {
      final stale = lxtEntry('stale', 600, longAgo);
      final cache = Lxt2FstCache(
        appCacheDirResolver: () async => appCache,
        cacheMaxBytes: 500,
      );
      final source = writeSource('run.lxt2');
      final decision = await cache.resolve(source);
      expect(decision.isSibling, isFalse);

      await cache.claim(sourcePath: source, fstPath: decision.fstPath);
      File(decision.fstPath).writeAsBytesSync(List<int>.filled(400, 9));
      await cache.recordSuccess(sourcePath: source, fstPath: decision.fstPath);

      expect(stale.existsSync(), isFalse);
      expect(File(decision.fstPath).existsSync(), isTrue);
    });

    test('a cache hit in the app cache refreshes its recency', () async {
      final cache = Lxt2FstCache(appCacheDirResolver: () async => appCache);
      final source = writeSource('hit.lxt2');
      final first = await cache.resolve(source);
      File(first.fstPath).writeAsBytesSync(const [0]);
      await cache.recordSuccess(sourcePath: source, fstPath: first.fstPath);
      final sidecar = File('${first.fstPath}${Lxt2FstCache.sidecarSuffix}');
      age(sidecar, longAgo);

      final again = await cache.resolve(source);

      expect(again.fromCache, isTrue);
      expect(sidecar.lastModifiedSync().isAfter(longAgo), isTrue);
    });
  });

  group('FsdbConversionService', () {
    Future<ProcessResult> tools(String exe, List<String> args) async {
      if (exe == '/fake/vcd2fst') {
        await File(args[1]).writeAsBytes(List<int>.filled(400, 3));
      }
      return ProcessResult(1, 0, 'vcd-output', '');
    }

    String writeFsdb() {
      final dir = Directory(p.join(tempRoot.path, 'sim'))..createSync();
      final fsdb = File(p.join(dir.path, 'top.fsdb'))..writeAsStringSync('x');
      File(p.join(dir.path, 'top.fst')).writeAsStringSync('not ours');
      return fsdb.path;
    }

    FsdbConversionService service({int maxBytes = kConversionCacheMaxBytes}) =>
        FsdbConversionService(
          processRunner: tools,
          executableLocator: (name) => '/fake/$name',
          appCacheDirResolver: () async => appCache,
          cacheMaxBytes: maxBytes,
        );

    test('a conversion into the app cache prunes older ones', () async {
      final stale = fsdbEntry('stale', 600, longAgo);
      final fsdb = writeFsdb();

      final result = await service(maxBytes: 500).convertFsdbToFst(fsdb);

      expect(p.isWithin(appCache.path, result), isTrue, reason: result);
      expect(File(result).existsSync(), isTrue);
      expect(stale.existsSync(), isFalse);
    });

    test('a cache hit in the app cache refreshes its recency', () async {
      final fsdb = writeFsdb();
      final result = await service().convertFsdbToFst(fsdb);
      final sidecar = File(
        p.join(p.dirname(result), 'top${FsdbConversionService.sidecarSuffix}'),
      );
      age(sidecar, longAgo);

      expect(await service().getCachedFst(fsdb), result);
      expect(sidecar.lastModifiedSync().isAfter(longAgo), isTrue);
    });
  });
}
