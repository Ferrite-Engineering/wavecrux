// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/remote_backend/server/backend_server.dart';
import 'package:wavecrux/services/remote_backend/server/open_backend_file_io.dart';
import 'package:wavecrux/services/remote_backend/transport/process_stdio_transport.dart';

/// The file name endings `list` shows besides directories.
const List<String> kListedWaveformEndings = [
  '.vcd',
  '.vcd.gz',
  '.fst',
  '.ghw',
];

/// `<binary> serve --stdio`: the remote backend on stdin and stdout, logs on
/// [err]. Returns the exit code: 0 when the client closed the connection.
Future<int> runServeCommand(
  List<String> args, {
  required String binaryName,
  required String product,
  required StringSink out,
  required StringSink err,
  required int usageError,
  Stream<List<int>>? input,
  StreamSink<List<int>>? output,
}) async {
  final parser = ArgParser()
    ..addFlag(
      'stdio',
      negatable: false,
      help: 'Serve the protocol on stdin and stdout (the only transport).',
    )
    ..addOption(
      'memory-budget-mb',
      help: 'Memory for signals held whole between requests.',
      valueHelp: 'MiB',
      defaultsTo: '${BackendServer.kDefaultMemoryBudgetBytes >> 20}',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'This text.');
  final ArgResults parsed;
  try {
    parsed = parser.parse(args);
  } on FormatException catch (e) {
    err
      ..writeln('$binaryName serve: ${e.message}')
      ..writeln(parser.usage);
    return usageError;
  }
  if (parsed.flag('help')) {
    out
      ..writeln(
        'Serve waveform files to a viewer over stdio: the remote backend '
        'protocol, read-only.',
      )
      ..writeln()
      ..writeln('Usage: $binaryName serve --stdio [--memory-budget-mb <MiB>]')
      ..writeln(parser.usage);
    return 0;
  }
  final budget = int.tryParse(parsed.option('memory-budget-mb') ?? '');
  if (!parsed.flag('stdio') || budget == null || budget < 1) {
    err.writeln(
      '$binaryName serve: --stdio is required and --memory-budget-mb is a '
      'positive number',
    );
    return usageError;
  }
  final transport = StdioServerTransport(
    input ?? stdin,
    output ?? stdout,
  );
  final server = BackendServer(
    transport: transport,
    openFile: (path) => _openLogged(path, err),
    product: product,
    memoryBudgetBytes: budget << 20,
    compression: const [RawDeflate()],
    stat: _stat,
    lister: listWaveformDirectory,
    log: err.writeln,
  );
  await server.serve();
  return 0;
}

/// Opens [path] and logs what the open cost: its time and the growth of the
/// server's resident memory, which for an FST is mostly the file's global
/// time table (wellen reads it whole at open; it is the number that decides
/// whether a time-dense dump fits the host).
Future<BackendFileReader> _openLogged(String path, StringSink err) async {
  final rss = ProcessInfo.currentRss;
  final sw = Stopwatch()..start();
  final reader = await openBackendFile(path);
  final grew = (ProcessInfo.currentRss - rss) / (1 << 20);
  err.writeln(
    'open ${reader.format} in ${sw.elapsedMilliseconds} ms, resident memory '
    '+${grew.toStringAsFixed(1)} MiB (time table and hierarchy)',
  );
  return reader;
}

Future<(int, int)?> _stat(String path) async {
  try {
    final s = File(resolveServerPath(path)).statSync();
    if (s.type == FileSystemEntityType.notFound) return null;
    return (s.size, s.modified.millisecondsSinceEpoch);
  } on FileSystemException {
    return null;
  }
}

/// [dir]'s subdirectories and waveform files, sorted by name (hidden entries
/// left out).
Future<List<BackendDirEntry>> listWaveformDirectory(String dir) async {
  final out = <BackendDirEntry>[];
  await for (final e in Directory(resolveServerPath(dir)).list()) {
    final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (name.startsWith('.')) continue;
    final s = e.statSync();
    final isDir = s.type == FileSystemEntityType.directory;
    final lower = name.toLowerCase();
    if (!isDir && !kListedWaveformEndings.any(lower.endsWith)) continue;
    out.add((
      name: name,
      dir: isDir,
      size: isDir ? 0 : s.size,
      mtimeMs: s.modified.millisecondsSinceEpoch,
    ));
  }
  out.sort((a, b) => a.name.compareTo(b.name));
  return out;
}
