// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// The headless `wavecrux` command line and its MCP server.
///
/// `wavecrux info|search|values|transitions|unknowns ... --json` writes one
/// document (`crux_mcp`'s envelope) and exits with the suite's code for its
/// outcome; `wavecrux mcp` serves the same five commands as tools over
/// stdio, each call running the command's own code, so a tool's text is byte
/// for byte what the command writes. No Flutter anywhere below this file:
/// `test/static/headless_cli_closure_test.dart` walks the imports.
library;

import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crux_mcp/crux_mcp.dart';
import 'package:wavecrux/headless/cli_version.dart';
import 'package:wavecrux/headless/wave_commands.dart';
import 'package:wavecrux/headless/wave_file_cache.dart';
import 'package:wavecrux/services/remote_backend/server/serve_stdio.dart';

/// The `instructions` paragraph `initialize` returns: when to call the
/// server, and to cite with links. The full text is `docs/agent/WAVECRUX.md`.
const String kWaveCruxMcpInstructions =
    'WaveCrux reads simulation waveforms (VCD, FST, GHW and others) without '
    're-running the simulation. Call info first for the timescale and time '
    'range, search to find full signal paths, transitions for every value '
    'change of a signal between two times, values for values at one time '
    'or at rising clock edges, and unknowns for every signal still x or z at '
    "a time. Times are ticks of the file's timescale. "
    'Cite each finding with the link in its location, which opens the '
    'signal at that time in WaveCrux for a person to check.';

/// The `--license-file` help of the open-core binary: its tools need no
/// license.
const String kWaveCruxOpenCoreLicenseHelp =
    'A license file for the tools that need one. The five tools of this '
    'binary are free and read none.';

/// What a person types to run the open-core binary.
const String kWaveCruxBinaryName = 'wavecrux';

/// The headless command line: `wavecrux <command> ...`.
class WaveCruxCli {
  /// A command line serving [commands], opening files through [cache].
  ///
  /// [telemetry] makes the `mcp` server's counter, once the server's
  /// arguments are read (so it may ask for [WaveCommandContext.licenseFile]);
  /// by default the one that sends under the consent the desktop app
  /// recorded (never when `CI` is set). [instructions] is the paragraph
  /// `initialize` returns and [licenseHelp] the `mcp --license-file` help:
  /// another edition serving more commands gives its own. [binaryName] is
  /// what a person types to run this binary: help, errors and `--version`
  /// say it, while the documents name [program]. [mapFailure]
  /// exists for the mutation proof only.
  WaveCruxCli({
    List<WaveCommand>? commands,
    WaveFileCache? cache,
    this.program = kWaveCruxProgram,
    this.binaryName = kWaveCruxBinaryName,
    this.instructions = kWaveCruxMcpInstructions,
    this.licenseHelp = kWaveCruxOpenCoreLicenseHelp,
    McpExitCodes? exitCodes,
    FutureOr<McpTelemetry?> Function()? telemetry,
    ReaderFailureMap mapFailure = classifyReaderFailure,
  }) : commands = List<WaveCommand>.unmodifiable(
         commands ?? openCoreWaveCommands(),
       ),
       exitCodes = exitCodes ?? McpExitCodes.suite,
       _telemetry = telemetry ?? waveCruxMcpTelemetry,
       commandContext = WaveCommandContext(
         cache: cache ?? WaveFileCache(),
         program: program,
         mapFailure: mapFailure,
       );

  /// The subcommands, which are also the server's tools, in listing order.
  final List<WaveCommand> commands;

  /// The program the documents name.
  final McpProgram program;

  /// The binary's own name, which help, errors and `--version` say.
  final String binaryName;

  /// The `instructions` paragraph the server's `initialize` returns.
  final String instructions;

  /// The help of `mcp --license-file`.
  final String licenseHelp;

  /// The exit code of each outcome.
  final McpExitCodes exitCodes;

  /// Where files are opened.
  final WaveCommandContext commandContext;

  final FutureOr<McpTelemetry?> Function() _telemetry;

  /// [command]'s usage line, run by this binary's name: the open core's
  /// commands spell theirs with `wavecrux`.
  String _invocation(WaveCommand command) {
    const core = '$kWaveCruxBinaryName ';
    final line = command.invocation;
    return line.startsWith(core)
        ? '$binaryName ${line.substring(core.length)}'
        : line;
  }

  WaveCommand? _command(String name) {
    for (final c in commands) {
      if (c.name == name) return c;
    }
    return null;
  }

  ArgParser _parserFor(WaveCommand command) {
    final parser = ArgParser()
      ..addFlag('json', negatable: false, help: 'Write the JSON document.')
      ..addFlag('help', abbr: 'h', negatable: false, help: 'This text.');
    command.addFlags(parser);
    return parser;
  }

  /// The document [command] writes for [args] (everything after the command
  /// name). The `--json` door and every tool call come through here.
  Future<McpDocument> document(String command, List<String> args) async {
    final c = _command(command);
    if (c == null) {
      return McpDocument.usage(
        tool: program,
        command: null,
        message: 'unknown command `$command`',
      );
    }
    try {
      final parsed = _parserFor(c).parse(args);
      return await c.run(commandContext, parsed);
    } on FormatException catch (e) {
      return McpDocument.usage(
        tool: program,
        command: c.name,
        message: e.message,
      );
    } on WaveUsageException catch (e) {
      return McpDocument.usage(
        tool: program,
        command: c.name,
        message: e.message,
      );
    }
  }

  /// Runs [argv] as the binary would: writes to [out] and [err], serves
  /// `mcp` on [input] and [output], and returns the exit code.
  Future<int> run(
    List<String> argv, {
    required StringSink out,
    required StringSink err,
    Stream<List<int>>? input,
    StreamSink<List<int>>? output,
  }) async {
    if (argv.isEmpty || argv.first == '--help' || argv.first == '-h') {
      (argv.isEmpty ? err : out).write(usage());
      return argv.isEmpty ? exitCodes.usageError : 0;
    }
    if (argv.first == '--version') {
      out.writeln('$binaryName ${program.version}');
      return 0;
    }
    final name = argv.first;
    final rest = argv.sublist(1);
    if (name == 'serve') {
      return await runServeCommand(
        rest,
        binaryName: binaryName,
        product: '$binaryName ${program.version}',
        out: out,
        err: err,
        usageError: exitCodes.usageError,
        input: input,
        output: output,
      );
    }
    if (name == 'mcp') {
      return await _serve(
        rest,
        out: out,
        err: err,
        input: input,
        output: output,
      );
    }
    final command = _command(name);
    if (command == null) {
      err
        ..writeln('$binaryName: unknown command `$name`')
        ..write(usage());
      return exitCodes.usageError;
    }
    if (rest.contains('--help') || rest.contains('-h')) {
      out
        ..writeln(command.summary)
        ..writeln()
        ..writeln('Usage: ${_invocation(command)}')
        ..writeln(_parserFor(command).usage);
      return 0;
    }
    final McpDocument doc;
    try {
      doc = await document(name, rest);
    } finally {
      await commandContext.cache.closeAll();
    }
    if (rest.contains('--json')) {
      out.write(doc.render());
    } else {
      final body = doc.body;
      if (body != null) {
        command.describe(body).forEach(out.writeln);
      }
      for (final d in doc.diagnostics) {
        err.writeln('${d.severity.name}: ${d.message}');
        if (d.fix != null) err.writeln('  fix: ${d.fix}');
      }
      if (doc.outcome == McpOutcome.usageError) {
        err.writeln('Usage: ${_invocation(command)}');
      }
    }
    return exitCodes.exitCodeFor(doc.outcome);
  }

  /// The top-level help.
  String usage() {
    final b = StringBuffer()
      ..writeln(
        '$binaryName ${program.version}: read waveforms from the '
        'command line, or serve them to an agent over MCP.',
      )
      ..writeln()
      ..writeln('Commands:');
    for (final c in commands) {
      b.writeln('  ${c.name.padRight(12)} ${c.summary}');
    }
    b
      ..writeln(
        '  ${'mcp'.padRight(12)} Serve these commands as MCP tools on stdio.',
      )
      ..writeln(
        '  ${'serve'.padRight(12)} Serve waveform files to a remote viewer '
        'on stdio (serve --stdio).',
      )
      ..writeln()
      ..writeln(
        'Add --json for the JSON document; `$binaryName <command> '
        "--help` for a command's flags.",
      );
    return b.toString();
  }

  /// The MCP server over these commands, its paths held inside [root].
  McpServer server({required String root, McpTelemetry? telemetry}) =>
      McpServer(
        program: program,
        instructions: instructions,
        tools: <McpTool>[for (final c in commands) c.tool],
        confinement: Confinement(root),
        telemetry: telemetry,
        runner: (call) async {
          commandContext.isCancelled = () => call.isCancelled;
          try {
            return McpCommandOutput.document(
              await document(call.tool.command, <String>[
                ...call.arguments.argv,
                '--json',
              ]),
            );
          } finally {
            commandContext.isCancelled = () => false;
          }
        },
      );

  Future<int> _serve(
    List<String> args, {
    required StringSink out,
    required StringSink err,
    Stream<List<int>>? input,
    StreamSink<List<int>>? output,
  }) async {
    final parser = ArgParser()
      ..addOption(
        'root',
        help: 'Every path a tool receives must be inside it.',
        valueHelp: 'dir',
        defaultsTo: Directory.current.path,
      )
      ..addOption('license-file', help: licenseHelp, valueHelp: 'path')
      ..addFlag('help', abbr: 'h', negatable: false, help: 'This text.');
    final ArgResults parsed;
    try {
      parsed = parser.parse(args);
    } on FormatException catch (e) {
      err
        ..writeln('$binaryName mcp: ${e.message}')
        ..writeln(parser.usage);
      return exitCodes.usageError;
    }
    if (parsed.flag('help')) {
      out
        ..writeln(
          'Serve ${commands.map((c) => c.name).join(', ')} as MCP tools: '
          'newline-delimited JSON-RPC on stdin and stdout.',
        )
        ..writeln()
        ..writeln(
          'Usage: $binaryName mcp [--root <dir>] '
          '[--license-file <path>]',
        )
        ..writeln(parser.usage);
      return 0;
    }
    if (parsed.rest.isNotEmpty) {
      err.writeln('$binaryName mcp: unexpected `${parsed.rest.first}`');
      return exitCodes.usageError;
    }
    final root = parsed.option('root')!;
    commandContext.licenseFile = parsed.option('license-file');
    final server = this.server(root: root, telemetry: await _telemetry());
    final problem = server.confinement.rootProblem();
    if (problem != null) {
      err.writeln('$binaryName mcp: $problem');
      return exitCodes.usageError;
    }
    try {
      await server.serve(input ?? stdin, output ?? stdout);
    } on Object catch (e) {
      // A broken stdin ends the session: the server has answered the
      // requests it already read. Say so and fail, never exit 0.
      err.writeln('$binaryName mcp: the input failed: $e');
      return exitCodes.engineError;
    } finally {
      await commandContext.cache.closeAll();
    }
    return 0;
  }
}

/// The `mcp.tool_call` counter of the open-core binary: sent only under the
/// consent the WaveCrux desktop app recorded on this machine, and never when
/// the `CI` environment variable is set.
McpTelemetry waveCruxMcpTelemetry() =>
    McpTelemetry.desktop(waveCruxHeadlessTelemetry());

/// The headless sender behind [waveCruxMcpTelemetry].
HeadlessTelemetry waveCruxHeadlessTelemetry() => HeadlessTelemetry(
  product: CruxTelemetryProduct.wavecrux,
  pro: false,
  appVersion: kWaveCruxCliVersion,
);
