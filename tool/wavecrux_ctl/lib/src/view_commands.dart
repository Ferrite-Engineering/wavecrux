// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'commands.dart';

/// [path] as an absolute path against this process's working directory:
/// WaveCrux takes only absolute paths, and resolves nothing against its own.
String _absolute(String path) => File(path).absolute.path;

/// The whole-number value of [option], or null when it was not given.
int? _intOption(WavecruxCommand command, String option) {
  final raw = command.argResults![option] as String?;
  if (raw == null) return null;
  final value = int.tryParse(raw);
  if (value == null) {
    command.usageException('--$option must be a whole number.');
  }
  return value;
}

// ── move ──────────────────────────────────────────────────────────────────────

/// Moves signal rows to a position in the signal list.
class MoveCommand extends WavecruxCommand {
  MoveCommand({required super.output, required super.factory}) {
    argParser.addOption(
      'to',
      help:
          'Where the rows go among the top-level rows left once they are '
          'taken out: 0 is the top.',
      valueHelp: 'index',
    );
  }

  @override
  String get name => 'move';

  @override
  String get description =>
      'Move signal rows, together and in the order given, to a position in '
      'the signal list.';

  @override
  String get invocation =>
      'wavecrux-ctl [options] move <signal_path> [...] --to <index>';

  @override
  Future<void> run() async {
    final paths = argResults!.rest;
    if (paths.isEmpty) usageException('Expected at least one signal path.');
    final index = _intOption(this, 'to');
    if (index == null) usageException('Expected --to <index>.');
    await withClient((client) async {
      final ids = [for (final path in paths) await itemIdFor(client, path)];
      final result = await client.call('wavecrux.moveItems', {
        'ids': ids,
        'index': index,
      });
      emitResult(result, (_) => 'Moved ${paths.length} row(s) to $index.');
    });
  }
}

// ── rename ────────────────────────────────────────────────────────────────────

/// Sets the name a signal row shows, or gives it back its signal's own.
class RenameCommand extends WavecruxCommand {
  RenameCommand({required super.output, required super.factory}) {
    argParser.addFlag(
      'reset',
      negatable: false,
      help: "Give the row back its signal's own name.",
    );
  }

  @override
  String get name => 'rename';

  @override
  String get description =>
      "Set the name a signal row shows, or with --reset its signal's own.";

  @override
  String get invocation =>
      'wavecrux-ctl [options] rename <signal_path> <name>\n'
      '       wavecrux-ctl [options] rename <signal_path> --reset';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    final reset = argResults!['reset'] as bool;
    if (rest.length != (reset ? 1 : 2)) {
      usageException(
        'Expected: rename <signal_path> <name>, or rename <signal_path> '
        '--reset',
      );
    }
    await withClient((client) async {
      final id = await itemIdFor(client, rest[0]);
      final result = await client.call('wavecrux.renameItem', {
        'id': id,
        'name': reset ? null : rest[1],
      });
      emitResult(result, (r) => 'Renamed ${rest[0]}: ${r['name']}');
    });
  }
}

// ── height ────────────────────────────────────────────────────────────────────

/// Sets a signal row's lane height.
class HeightCommand extends WavecruxCommand {
  HeightCommand({required super.output, required super.factory});

  @override
  String get name => 'height';

  @override
  String get description =>
      "Set a signal row's lane height in pixels, from 16 to 200.";

  @override
  String get invocation =>
      'wavecrux-ctl [options] height <signal_path> <pixels>';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.length != 2) {
      usageException('Expected: height <signal_path> <pixels>');
    }
    final height = num.tryParse(rest[1]);
    if (height == null) usageException('The height must be a number.');
    await withClient((client) async {
      final id = await itemIdFor(client, rest[0]);
      final result = await client.call('wavecrux.setItemHeight', {
        'id': id,
        'height': height,
      });
      emitResult(result, (r) => 'Height of ${rest[0]}: ${r['height']}');
    });
  }
}

// ── export-image ──────────────────────────────────────────────────────────────

/// Writes the active tab's waveform as a PNG or SVG, as File > Export Waveform… does.
class ExportImageCommand extends WavecruxCommand {
  ExportImageCommand({required super.output, required super.factory}) {
    argParser
      ..addOption(
        'format',
        allowed: ['png', 'svg'],
        help: 'png or svg; by default the file extension says.',
      )
      ..addOption(
        'width',
        help:
            'Width in pixels (PNG, up to 3 times the view) or user units '
            '(SVG, 320 to 16384).',
        valueHelp: 'n',
      )
      ..addOption('from', help: 'First tick of the range.', valueHelp: 'tick')
      ..addOption('to', help: 'End of the range.', valueHelp: 'tick')
      ..addFlag(
        'annotations',
        defaultsTo: true,
        help: 'Draw the annotations shown in the view.',
      )
      ..addFlag(
        'overwrite',
        negatable: false,
        help: 'Replace the file if it exists.',
      );
  }

  @override
  String get name => 'export-image';

  @override
  String get description =>
      'Export the waveform as a PNG or SVG image, as File > Export Waveform… does: the '
      'view, or a range with --from and --to.';

  @override
  String get invocation =>
      'wavecrux-ctl [options] export-image <file.png|file.svg> '
      '[--width <n>] [--from <tick> --to <tick>] [--no-annotations] '
      '[--overwrite]';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.length != 1) usageException('Expected one file path.');
    final width = _intOption(this, 'width');
    final from = _intOption(this, 'from');
    final to = _intOption(this, 'to');
    if ((from == null) != (to == null)) {
      usageException('Give both --from and --to, or neither.');
    }
    final format = argResults!['format'] as String?;
    final data = <String, dynamic>{
      'path': _absolute(rest.first),
      'format': ?format,
      'width': ?width,
      if (from != null) 'range': {'start': from, 'end': to},
      if (argResults!['annotations'] == false) 'annotations': false,
      if (argResults!['overwrite'] == true) 'overwrite': true,
    };
    await withClient((client) async {
      final result = await client.call('wavecrux.exportImage', data);
      emitResult(
        result,
        (r) => 'Exported: ${r['path']} (${r['width']} x ${r['height']})',
      );
    });
  }
}

// ── save-session ──────────────────────────────────────────────────────────────

/// Saves the active tab's session, as File > Save Session As… does.
class SaveSessionCommand extends WavecruxCommand {
  SaveSessionCommand({required super.output, required super.factory}) {
    argParser.addFlag(
      'overwrite',
      negatable: false,
      help: 'Replace the file if it exists.',
    );
  }

  @override
  String get name => 'save-session';

  @override
  String get description =>
      "Save the active tab's session to a .wavecrux file, as File > Save "
      'Session As… does.';

  @override
  String get invocation =>
      'wavecrux-ctl [options] save-session <file.wavecrux> [--overwrite]';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.length != 1) usageException('Expected one file path.');
    await withClient((client) async {
      final result = await client.call('wavecrux.saveSession', {
        'path': _absolute(rest.first),
        if (argResults!['overwrite'] == true) 'overwrite': true,
      });
      emitResult(result, (r) => 'Saved: ${r['path']}');
    });
  }
}
