// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import 'client.dart';
import 'commands.dart';
import 'decoder_commands.dart';
import 'version.dart';
import 'view_commands.dart';

/// Command runner for `wavecrux-ctl`.
///
/// Registers all subcommands and global options (`--host`, `--port`,
/// `--json`, `--version`).
class WavecruxCtlRunner extends CommandRunner<void> {
  WavecruxCtlRunner({IOSink? output, WcpClientFactory? clientFactory})
    : _out = output ?? stdout,
      super(
        'wavecrux-ctl',
        'Control a running WaveCrux instance via its remote control API.',
      ) {
    final out = _out;
    final factory = clientFactory ?? (h, p) => WcpClient(host: h, port: p);

    argParser
      ..addOption(
        'host',
        abbr: 'H',
        defaultsTo: 'localhost',
        help: 'WaveCrux host address.',
      )
      ..addOption(
        'port',
        abbr: 'p',
        defaultsTo: '${WcpClient.defaultPort}',
        help: 'WaveCrux remote control port.',
      )
      ..addFlag(
        'json',
        abbr: 'j',
        negatable: false,
        help: 'Output raw JSON instead of formatted text.',
      )
      ..addFlag(
        'version',
        negatable: false,
        help: 'Print the wavecrux-ctl version and exit.',
      );

    addCommand(LoadCommand(output: out, factory: factory));
    addCommand(AddCommand(output: out, factory: factory));
    addCommand(RemoveCommand(output: out, factory: factory));
    addCommand(ColorCommand(output: out, factory: factory));
    addCommand(CursorCommand(output: out, factory: factory));
    addCommand(MarkerCommand(output: out, factory: factory));
    addCommand(ZoomCommand(output: out, factory: factory));
    addCommand(FitCommand(output: out, factory: factory));
    addCommand(SignalsCommand(output: out, factory: factory));
    addCommand(ValueCommand(output: out, factory: factory));
    addCommand(TransitionsCommand(output: out, factory: factory));
    addCommand(HierarchyCommand(output: out, factory: factory));
    addCommand(StatusCommand(output: out, factory: factory));
    addCommand(DecodersCommand(output: out, factory: factory));
    addCommand(DecoderAddCommand(output: out, factory: factory));
    addCommand(DecoderConfigCommand(output: out, factory: factory));
    addCommand(DecoderRemoveCommand(output: out, factory: factory));
    addCommand(TransactionsCommand(output: out, factory: factory));
    addCommand(MoveCommand(output: out, factory: factory));
    addCommand(RenameCommand(output: out, factory: factory));
    addCommand(HeightCommand(output: out, factory: factory));
    addCommand(ExportImageCommand(output: out, factory: factory));
    addCommand(SaveSessionCommand(output: out, factory: factory));
  }

  final IOSink _out;

  /// Answers `--version` before any subcommand runs, so it needs no running
  /// WaveCrux and opens no connection.
  @override
  Future<void> runCommand(ArgResults topLevelResults) async {
    if (topLevelResults['version'] == true) {
      _out.writeln('wavecrux-ctl $kWavecruxCtlVersion');
      return;
    }
    return super.runCommand(topLevelResults);
  }
}
