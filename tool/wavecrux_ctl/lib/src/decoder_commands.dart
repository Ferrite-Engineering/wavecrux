// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'commands.dart';
import 'formatter.dart';

/// Reads repeated `name=value` options into a map, or stops with a usage
/// error naming the one that has no `=`.
Map<String, String> _pairs(
  WavecruxCommand command,
  String option,
  List<String> raw,
) {
  final out = <String, String>{};
  for (final pair in raw) {
    final eq = pair.indexOf('=');
    if (eq <= 0) {
      command.usageException('--$option takes name=value, not "$pair".');
    }
    out[pair.substring(0, eq)] = pair.substring(eq + 1);
  }
  return out;
}

/// The `--bind`, `--param` and `--prefix` options of `decoder-add` and
/// `decoder-config`.
void _addBindingOptions(WavecruxCommand command) {
  command.argParser
    ..addMultiOption(
      'bind',
      help: 'Bind a decoder input to a signal: name=signal_path. Repeat it.',
      valueHelp: 'name=path',
      splitCommas: false,
    )
    ..addMultiOption(
      'param',
      help: 'Set a decoder parameter: name=value. Repeat it.',
      valueHelp: 'name=value',
      splitCommas: false,
    )
    ..addOption(
      'prefix',
      help: 'The bus prefix auto-bind should pick when several fit.',
      valueHelp: 'prefix',
    )
    ..addMultiOption(
      'input',
      help:
          "Bind a decoder input to another decoder's output: "
          'name=instance[:output]. Repeat it. A bare instance binds the one '
          'input of a decoder that has one.',
      valueHelp: 'name=instance[:output]',
      splitCommas: false,
    );
}

/// The `--input` options: `name=instance[:output]` pairs as the `inputs`
/// object, and at most one bare instance as `input`.
Map<String, dynamic> _inputData(WavecruxCommand command, List<String> raw) {
  final inputs = <String, Object>{};
  String? bare;
  for (final value in raw) {
    final eq = value.indexOf('=');
    if (eq < 0) {
      if (bare != null) {
        command.usageException(
          '--input takes one bare instance; use name=instance for more.',
        );
      }
      bare = value;
      continue;
    }
    if (eq == 0) {
      command.usageException(
        '--input takes name=instance[:output], not "$value".',
      );
    }
    final name = value.substring(0, eq);
    final target = value.substring(eq + 1);
    final colon = target.indexOf(':');
    inputs[name] = colon < 0
        ? target
        : {
            'instance': target.substring(0, colon),
            'output': target.substring(colon + 1),
          };
  }
  return {if (inputs.isNotEmpty) 'inputs': inputs, 'input': ?bare};
}

Map<String, dynamic> _bindingData(WavecruxCommand command) {
  final args = command.argResults!;
  final bindings = _pairs(command, 'bind', args['bind'] as List<String>);
  final params = _pairs(command, 'param', args['param'] as List<String>);
  final prefix = args['prefix'] as String?;
  return {
    if (bindings.isNotEmpty) 'bindings': bindings,
    if (params.isNotEmpty) 'parameters': params,
    'prefix': ?prefix,
    ..._inputData(command, args['input'] as List<String>),
  };
}

// ── decoders ──────────────────────────────────────────────────────────────────

/// Lists the decoders WaveCrux can add and the ones in the active tab.
class DecodersCommand extends WavecruxCommand {
  DecodersCommand({required super.output, required super.factory});

  @override
  String get name => 'decoders';

  @override
  String get description =>
      'List the decoders in the active tab and the decoders that can be added.';

  @override
  Future<void> run() async {
    await withClient((client) async {
      final result = await client.call('wavecrux.listDecoders');
      emitResult(result, Formatter.formatDecoders);
    });
  }
}

// ── decoder-add ───────────────────────────────────────────────────────────────

/// Adds a decoder to the active tab.
class DecoderAddCommand extends WavecruxCommand {
  DecoderAddCommand({required super.output, required super.factory}) {
    _addBindingOptions(this);
    argParser.addFlag(
      'auto-bind',
      defaultsTo: true,
      help: 'Bind the inputs not given with --bind by name.',
    );
  }

  @override
  String get name => 'decoder-add';

  @override
  String get description =>
      'Add a decoder to the active tab and print what it bound.';

  @override
  String get invocation =>
      'wavecrux-ctl [options] decoder-add <decoder> [--bind name=path ...] '
      '[--input name=instance[:output] ...] [--param name=value ...] '
      '[--prefix <prefix>] [--no-auto-bind]';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.isEmpty) usageException('Expected a decoder id.');
    final data = {
      'decoder': rest.first,
      ..._bindingData(this),
      if (argResults!['auto-bind'] == false) 'auto_bind': false,
    };
    await withClient((client) async {
      final result = await client.call('wavecrux.addDecoder', data);
      emitResult(result, Formatter.formatDecoderBinding);
    });
  }
}

// ── decoder-config ────────────────────────────────────────────────────────────

/// Changes a decoder's bindings or parameters.
class DecoderConfigCommand extends WavecruxCommand {
  DecoderConfigCommand({required super.output, required super.factory}) {
    _addBindingOptions(this);
    argParser.addFlag(
      'auto-bind',
      help: 'Also bind any input still unbound by name.',
    );
  }

  @override
  String get name => 'decoder-config';

  @override
  String get description =>
      "Change a decoder's bindings or parameters and decode again.";

  @override
  String get invocation =>
      'wavecrux-ctl [options] decoder-config <instance> '
      '[--bind name=path ...] [--input name=instance[:output] ...] '
      '[--param name=value ...] [--auto-bind]';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.isEmpty) usageException('Expected a decoder instance id.');
    final data = {
      'instance': rest.first,
      ..._bindingData(this),
      if (argResults!['auto-bind'] == true) 'auto_bind': true,
    };
    await withClient((client) async {
      final result = await client.call('wavecrux.configureDecoder', data);
      emitResult(result, Formatter.formatDecoderBinding);
    });
  }
}

// ── decoder-remove ────────────────────────────────────────────────────────────

/// Removes a decoder from the active tab.
class DecoderRemoveCommand extends WavecruxCommand {
  DecoderRemoveCommand({required super.output, required super.factory});

  @override
  String get name => 'decoder-remove';

  @override
  String get description => 'Remove a decoder from the active tab.';

  @override
  String get invocation => 'wavecrux-ctl [options] decoder-remove <instance>';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.isEmpty) usageException('Expected a decoder instance id.');
    await withClient((client) async {
      final result = await client.call('wavecrux.removeDecoder', {
        'instance': rest.first,
      });
      emitResult(result, (r) => 'Removed: ${r['removed']}');
    });
  }
}

// ── transactions ──────────────────────────────────────────────────────────────

/// Prints a decoder's transactions in a tick range.
class TransactionsCommand extends WavecruxCommand {
  TransactionsCommand({required super.output, required super.factory}) {
    argParser
      ..addOption('from', help: 'First tick of the range.', valueHelp: 'tick')
      ..addOption(
        'to',
        help: 'End of the range, not included.',
        valueHelp: 'tick',
      )
      ..addOption(
        'limit',
        help: 'Transactions: default 200, at most 10000.',
        valueHelp: 'n',
      );
  }

  @override
  String get name => 'transactions';

  @override
  String get description =>
      "Print a decoder's transactions that start between two ticks.";

  @override
  String get invocation =>
      'wavecrux-ctl [options] transactions <instance> '
      '--from <tick> --to <tick> [--limit <n>]';

  @override
  Future<void> run() async {
    final rest = argResults!.rest;
    if (rest.isEmpty) usageException('Expected a decoder instance id.');
    final from = _tick('from');
    final to = _tick('to');
    final rawLimit = argResults!['limit'] as String?;
    int? limit;
    if (rawLimit != null) {
      limit = int.tryParse(rawLimit);
      if (limit == null) usageException('--limit must be a whole number.');
    }
    await withClient((client) async {
      final result = await client.call('wavecrux.getTransactions', {
        'instance': rest.first,
        'start': from,
        'end': to,
        'limit': ?limit,
      });
      emitResult(result, Formatter.formatTransactions);
    });
  }

  int _tick(String option) {
    final raw = argResults![option] as String?;
    if (raw == null) usageException('Expected --$option <tick>.');
    final tick = int.tryParse(raw);
    if (tick == null) {
      usageException('--$option must be an integer (simulation ticks).');
    }
    return tick;
  }
}
