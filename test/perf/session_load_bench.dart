// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Session load benchmark: how long a saved session's signals take to load,
// and the process's peak memory while they do.
//
// A session names a set of signals (its rows and every Stage binding); the
// viewer asks the source for all of them at once when the session opens. This
// bench opens the session's waveform, asks for every signal the session names
// the way the viewer does (one `loadSignal` call per signal, all in flight
// together), and reports the wall time and the peak resident set size.
//
// It is not part of the default suite's work: without PERF_SESSION it prints a
// line and passes. Usage:
//
//   PERF_SESSION=path/to/capture.Stage.wavecrux \
//   PERF_SESSION_MAX_SECONDS=5.2 PERF_SESSION_MAX_RSS_MB=2048 \
//     flutter test test/perf/session_load_bench.dart
//
// The waveform is the session's `sourceFilePath`, resolved against the
// session's folder. PERF_SESSION_MAX_SECONDS and PERF_SESSION_MAX_RSS_MB are
// optional gates; PERF_APPEND, when set, receives one JSON line per run.

// The bench's output is its printed summary.
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

void main() {
  test(
    'session load: every signal of a saved session, wall time and peak RSS',
    () async {
      final sessionPath = Platform.environment['PERF_SESSION'];
      if (sessionPath == null || sessionPath.isEmpty) {
        print('PERF_SESSION not set: skipping the session load benchmark.');
        return;
      }
      final sessionFile = File(sessionPath);
      if (!sessionFile.existsSync()) {
        print('PERF_SESSION file not present ($sessionPath): skipping.');
        return;
      }
      final session =
          jsonDecode(sessionFile.readAsStringSync()) as Map<String, dynamic>;
      final wavePath = p.join(
        p.dirname(sessionFile.absolute.path),
        session['sourceFilePath'] as String,
      );
      final refs = sessionSignalRefs(session);
      final label = Platform.environment['PERF_LABEL'] ?? 'session';

      final rssStart = ProcessInfo.currentRss;
      final provider = WellenProvider(openTimeout: const Duration(minutes: 10));
      final openSw = Stopwatch()..start();
      await provider.openFile(wavePath);
      openSw.stop();
      final rssAfterOpen = ProcessInfo.currentRss;

      final loadSw = Stopwatch()..start();
      await Future.wait([for (final r in refs) provider.loadSignal(r)]);
      loadSw.stop();
      final rssAfterLoad = ProcessInfo.currentRss;
      final peakRss = ProcessInfo.maxRss;

      var transitions = 0;
      for (final r in refs) {
        expect(provider.isSignalLoaded(r), isTrue, reason: 'ref $r loaded');
        transitions += provider.signalTransitionCount(r);
      }
      await provider.closeAndRelease();

      final loadSeconds = loadSw.elapsedMicroseconds / 1e6;
      final result = {
        'label': label,
        'signals': refs.length,
        'transitions': transitions,
        'open_ms': openSw.elapsedMilliseconds,
        'load_s': double.parse(loadSeconds.toStringAsFixed(2)),
        'rss_start_mb': _mb(rssStart),
        'rss_after_open_mb': _mb(rssAfterOpen),
        'rss_after_load_mb': _mb(rssAfterLoad),
        'peak_rss_mb': _mb(peakRss),
      };
      print('session load: ${jsonEncode(result)}');
      final append = Platform.environment['PERF_APPEND'];
      if (append != null && append.isNotEmpty) {
        File(append)
          ..createSync(recursive: true)
          ..writeAsStringSync('${jsonEncode(result)}\n', mode: FileMode.append);
      }

      final maxSeconds = double.tryParse(
        Platform.environment['PERF_SESSION_MAX_SECONDS'] ?? '',
      );
      if (maxSeconds != null) {
        expect(loadSeconds, lessThanOrEqualTo(maxSeconds));
      }
      final maxRssMb = int.tryParse(
        Platform.environment['PERF_SESSION_MAX_RSS_MB'] ?? '',
      );
      if (maxRssMb != null) {
        expect(_mb(peakRss), lessThanOrEqualTo(maxRssMb));
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}

/// Every distinct signal ref a saved session names: its rows, then each
/// Stage instance's bindings, in first-seen order.
List<String> sessionSignalRefs(Map<String, dynamic> session) {
  final refs = <String>{};
  for (final s in (session['signals'] as List? ?? const [])) {
    final ref = (s as Map)['ref'];
    if (ref is String && ref.isNotEmpty) refs.add(ref);
  }
  final stage = session['stage'] as Map?;
  for (final panel in (stage?['panels'] as List? ?? const [])) {
    for (final inst in ((panel as Map)['instances'] as List? ?? const [])) {
      final bindings = (inst as Map)['bindings'] as Map? ?? const {};
      for (final b in bindings.values) {
        final ref = (b as Map)['ref'];
        if (ref is String && ref.isNotEmpty) refs.add(ref);
      }
    }
  }
  return refs.toList();
}

int _mb(int bytes) => bytes ~/ (1024 * 1024);
