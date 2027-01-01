// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/services/remote_backend/server/backend_file_reader.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';
import 'package:wavecrux/services/waveform/window_read.dart';

/// The message a stream open fails with for a file that is not an FST
/// (`wellen_open_stream`).
const String _notFstReason = 'windowed reads need an FST file';

/// Opens [path] for the server: an FST through wellen's stream path
/// (windowed, batched reads; the global time table held once inside the
/// reader), anything else through the viewer path. `~` and `~/...` resolve
/// against the server's home directory. Throws [WaveformOpenException] with
/// the engine's reason.
Future<BackendFileReader> openBackendFile(String path) async {
  final resolved = resolveServerPath(path);
  final stream = WellenProvider();
  try {
    await stream.openStream(resolved);
    return StreamFileReader(stream);
  } on WaveformOpenException catch (e) {
    await stream.closeAndRelease();
    if (e.reason != _notFstReason) rethrow;
  }
  final viewer = WellenProvider();
  try {
    await viewer.openFile(resolved);
  } on Object {
    await viewer.closeAndRelease();
    rethrow;
  }
  return DataSourceFileReader(viewer, format: viewer.fileFormat);
}

/// [path] with a leading `~` resolved against `HOME`.
String resolveServerPath(String path) {
  final home = Platform.environment['HOME'] ?? '';
  if (home.isEmpty) return path;
  if (path == '~') return home;
  if (path.startsWith('~/')) return '$home${path.substring(1)}';
  return path;
}

/// An FST read through wellen's stream path.
class StreamFileReader implements BackendFileReader {
  StreamFileReader(this._provider);

  final WellenProvider _provider;

  @override
  String get format => 'FST';

  @override
  List<Scope> get rootScopes => _provider.rootScopes;

  @override
  int get startTime => _provider.startTime;

  @override
  int get endTime => _provider.endTime;

  @override
  Timescale? get timescale => _provider.timescale;

  @override
  String? get date => _provider.date;

  @override
  String? get version => _provider.version;

  @override
  Future<List<WindowRead>> read(
    List<String> refs,
    int start,
    int end, {
    required int maxChanges,
  }) => _provider.readWindow(refs, start, end, maxChanges: maxChanges);

  @override
  Future<void> close() => _provider.closeAndRelease();
}
