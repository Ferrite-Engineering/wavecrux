// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Measures the remote backend from the client's side, headless: a server
// command on stdio (local, behind tool/perf/link_shaper.dart, or over ssh),
// a 1600-column viewport, N lanes. Prints each operation's time and bytes,
// and the client's peak RSS.
//
// The last three steps each run on a fresh connection (a fresh server, so
// nothing is resident) and take the path the viewer takes against that
// server: a pattern search on the server when it serves `search`, else the
// signals loaded whole and searched here; analog lanes as tiles with their
// min and max when the server is protocol 1.1 or later, else loaded whole;
// and a cursor value asked while one load per lane is queued. Run against
// an older server for the numbers before.
//
//   dart run tool/perf/remote_backend_bench.dart --file <dump> [--lanes 16] \
//       -- <server command...>
//
// Examples:
//   ... -- build/cli/bundle/bin/wavecrux serve --stdio
//   ... -- dart run tool/perf/link_shaper.dart --rtt-ms 50 --mbit 20 -- \
//          build/cli/bundle/bin/wavecrux serve --stdio
//   ... -- ssh -T -- <host> wavecrux-server --stdio
//
// The path is the file's path on the server's machine.

import 'dart:io';
import 'dart:math';

import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/models/pattern_expression.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/transport/process_stdio_transport.dart';
import 'package:wavecrux/services/signal_query/pattern_search_service.dart';
import 'package:wavecrux/services/value_format/analog_magnitude.dart';

const int _columns = 1600;

Future<void> main(List<String> argv) async {
  final sep = argv.indexOf('--');
  String? file;
  var lanes = 16;
  final opts = sep < 0 ? argv : argv.sublist(0, sep);
  for (var i = 0; i + 1 < opts.length; i += 2) {
    switch (opts[i]) {
      case '--file':
        file = opts[i + 1];
      case '--lanes':
        lanes = int.tryParse(opts[i + 1]) ?? lanes;
    }
  }
  if (sep < 0 || file == null || sep == argv.length - 1) {
    stderr.writeln(
      'Usage: remote_backend_bench.dart --file <path> [--lanes N] -- '
      '<server command...>',
    );
    exitCode = 64;
    return;
  }
  final command = argv.sublist(sep + 1);
  final sw = Stopwatch()..start();
  var last = 0;
  var lastBytes = 0;
  late BackendClient client;
  void report(String what, {String extra = ''}) {
    final now = sw.elapsedMilliseconds;
    final bytes = client.bytesReceived;
    stdout.writeln(
      '${what.padRight(34)} ${'${now - last} ms'.padLeft(10)} '
      '${'${bytes - lastBytes} B'.padLeft(14)}  $extra',
    );
    last = now;
    lastBytes = bytes;
  }

  final transport = await ProcessStdioTransport.start(command);
  client = BackendClient(transport, compression: const [RawDeflate()]);
  stdout.writeln('server: ${command.join(' ')}');
  stdout.writeln('file:   $file');
  last = sw.elapsedMilliseconds;
  report('connect (spawn, preamble)');
  final hello = await client.connect();
  report('hello', extra: hello.product);
  final remote = RemoteWaveformDataSource(client);
  await remote.openFile(file);
  report(
    'open + hierarchy',
    extra:
        '${remote.findVariables(const SignalFilter()).length} vars, '
        'end ${remote.endTime}',
  );
  final refs = <String>[];
  for (final v in remote.findVariables(const SignalFilter())) {
    if (!refs.contains(v.signalRef)) refs.add(v.signalRef);
    if (refs.length >= lanes + 1) break;
  }
  final shown = refs.take(lanes).toList();
  final span = max(1, remote.endTime - remote.startTime + 1);
  final level = max(0, (log(span / _columns) / ln2).floor());
  final tileTicks = kTileColumns * (1 << level);
  final tiles = [
    for (
      var i = remote.startTime ~/ tileTicks;
      i <= remote.endTime ~/ tileTicks;
      i++
    )
      i,
  ];
  var first = true;
  var parts = 0;
  // Kept changes per lane: the busiest lanes keep the most.
  final kept = List<int>.filled(shown.length, 0);
  await for (final (k, tile) in remote.tiles(shown, level, tiles)) {
    parts++;
    if (k < kept.length) kept[k] += tile.picks.length;
    if (first) {
      report('full range: first tile');
      first = false;
    }
  }
  report('full range: last tile (cold)', extra: '$parts tiles, level $level');
  await remote.tiles(shown, level, tiles).toList();
  report('full range again (resident)');
  if (refs.length > lanes) {
    await remote.tiles([refs[lanes]], level, tiles).toList();
    report('add one signal');
  }
  final mid = remote.startTime + span ~/ 2;
  await remote.valuesAtAsync(shown, mid);
  report('values at the middle');
  await remote.transitionAsync(shown.first, mid, next: true);
  report('next edge from the middle');
  final deepLevel = max(0, level - 10);
  final deepTile = mid ~/ (kTileColumns * (1 << deepLevel));
  await remote.tiles(shown, deepLevel, [deepTile]).toList();
  report('deep zoom, one tile', extra: 'level $deepLevel');
  try {
    await remote.loadSignals([shown.first]);
    report('load one signal whole (search)');
  } on Object catch (e) {
    report('load one signal whole (search)', extra: '$e');
  }
  final status = await client.request(BackendOp.status, {});
  final resident = status.header['resident'];

  // Fresh connections: nothing resident, the way a viewer meets a file.
  Future<(BackendClient, RemoteWaveformDataSource)> fresh() async {
    final t = await ProcessStdioTransport.start(command);
    final c = BackendClient(t, compression: const [RawDeflate()]);
    await c.connect();
    final r = RemoteWaveformDataSource(c);
    await r.openFile(file!);
    return (c, r);
  }

  final vars = {
    for (final v in remote.findVariables(const SignalFilter())) v.signalRef: v,
  };
  // The searches: a bus equal to its value at the middle, for the first
  // shown bus and for the busiest.
  final buses = [
    for (var k = 0; k < shown.length; k++)
      if ((vars[shown[k]]?.bitWidth ?? 1) > 1) k,
  ];
  final targets = <(String, String)>[
    if (buses.isNotEmpty) ('first bus', shown[buses.first]),
    if (buses.isNotEmpty)
      (
        'busiest bus',
        shown[buses.reduce((a, b) => kept[b] > kept[a] ? b : a)],
      ),
    if (buses.isEmpty) ('first lane', shown.first),
  ];
  for (final (label, target) in targets) {
    final midValue = (await remote.valuesAtAsync([target], mid)).first ?? '0';
    final literal = RegExp(r'^[01]+$').hasMatch(midValue) ? '0b$midValue' : '0';
    final expr = SignalCondition(
      signalPath: target,
      operator: ConditionOperator.eq,
      value: literal,
    );
    final (c, r) = await fresh();
    final at = sw.elapsedMilliseconds;
    final b0 = c.bytesReceived;
    var path = 'server';
    var found = '';
    try {
      if (r.servesSearch) {
        found =
            '${(await r.searchAsync(expr, r.startTime, r.endTime + 1)).matches.length}';
      } else {
        path = 'load whole + local';
        await r.loadSignals([target]);
        found =
            '${const PatternSearchService().search(expr, r, r.startTime, r.endTime + 1).matches.length}';
      }
    } on Object catch (e) {
      found = '$e';
    }
    stdout.writeln(
      '${'search $label ($path)'.padRight(34)} '
      '${'${sw.elapsedMilliseconds - at} ms'.padLeft(10)} '
      '${'${c.bytesReceived - b0} B'.padLeft(14)}  $found matches, '
      '${vars[target]?.bitWidth ?? 1} bits',
    );
    await c.close();
  }
  {
    final (c, r) = await fresh();
    final at = sw.elapsedMilliseconds;
    final b0 = c.bytesReceived;
    var path = 'tiles with min/max';
    if (r.drawsAnalog) {
      await r
          .tiles(
            shown,
            level,
            tiles,
            magnitudes: [
              for (final ref in shown) _magnitudeFor(vars[ref]),
            ],
          )
          .toList();
    } else {
      path = 'load whole';
      try {
        await r.loadSignals(shown);
      } on Object catch (e) {
        path = 'load whole: $e';
      }
    }
    stdout.writeln(
      '${'full range, analog lanes'.padRight(34)} '
      '${'${sw.elapsedMilliseconds - at} ms'.padLeft(10)} '
      '${'${c.bytesReceived - b0} B'.padLeft(14)}  $path',
    );
    await c.close();
  }
  {
    final (c, r) = await fresh();
    // One load per lane, each its own request, then a cursor value.
    final loads = [
      for (final ref in shown) r.loadSignal(ref).catchError((Object _) {}),
    ];
    final cursor = Stopwatch()..start();
    await r.valuesAtAsync(shown, mid + 1);
    final cursorMs = cursor.elapsedMilliseconds;
    await Future.wait(loads);
    stdout.writeln(
      '${'cursor value behind lane loads'.padRight(34)} '
      '${'$cursorMs ms'.padLeft(10)} '
      '${''.padLeft(14)}  loads done after ${cursor.elapsedMilliseconds} ms',
    );
    await c.close();
  }
  stdout
    ..writeln('server resident bytes: $resident')
    ..writeln('client bytes received: ${client.bytesReceived}')
    ..writeln(
      'client peak RSS: ${(ProcessInfo.maxRss / (1 << 20)).toStringAsFixed(1)} MiB',
    )
    ..writeln('server log (last lines):');
  await client.close();
  for (final line in transport.stderr) {
    stdout.writeln('  $line');
  }
}

/// How the bench draws [v] as an analog lane: a real signal by its value, a
/// bus as an unsigned number.
AnalogMagnitude _magnitudeFor(Variable? v) => (v?.isReal ?? false)
    ? const RealMagnitude()
    : FormatMagnitude(
        bitWidth: v?.bitWidth ?? 1,
        format: DisplayFormat.unsignedDecimal,
      );
