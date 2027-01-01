// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Measures the remote backend from the client's side, headless: a server
// command on stdio (local, behind tool/perf/link_shaper.dart, or over ssh),
// a 1600-column viewport, N lanes. Prints each operation's time and bytes,
// and the client's peak RSS.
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

import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/bodies.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/transport/process_stdio_transport.dart';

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
  await for (final _ in remote.tiles(shown, level, tiles)) {
    parts++;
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
  stdout
    ..writeln('server resident bytes: ${status.header['resident']}')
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
