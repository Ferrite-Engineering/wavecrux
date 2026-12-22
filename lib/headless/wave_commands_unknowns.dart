// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// `unknowns`, the fifth open-core command: a part of `wave_commands.dart`,
// so it shares that library's private flag helpers, as the other four do.

part of 'wave_commands.dart';

/// `wavecrux unknowns <file> --at <t>`: every signal with an x or z in any
/// bit at one time, grouped by scope.
class UnknownsCommand extends WaveCommand {
  /// The command; [isUnknown] exists for the mutation proof only.
  UnknownsCommand({
    this.isUnknown = isUnknownValue,
    this.scanBudget = kUnknownsScanBudget,
  });

  /// Whether a recorded value is unknown.
  final UnknownValueTest isUnknown;

  /// The most signals one call reads ([kUnknownsScanBudget]); a test passes
  /// a small one.
  final int scanBudget;

  @override
  String get name => 'unknowns';

  @override
  String get summary =>
      'Signals with an x or z in any bit at one time, grouped by scope.';

  @override
  String get invocation =>
      'wavecrux unknowns <file> --at <t> [--scope <path>] [--limit <n>] '
      '[--json]';

  @override
  late final McpTool tool = McpTool(
    name: 'unknowns',
    description:
        'Signals with an x or z in any bit at one time, grouped by scope, '
        'with the tick each took that value. Use it to find what is still '
        'unknown after reset. Each signal carries a link that opens it in '
        'WaveCrux at that time.',
    fields: const <McpField>[
      McpField('file', kind: McpFieldKind.path),
      McpField(
        'at',
        kind: McpFieldKind.time,
        flag: '--at',
        description: 'A tick, or a time such as 10us.',
      ),
      McpField(
        'scope',
        kind: McpFieldKind.text,
        flag: '--scope',
        description: 'Only signals under this scope path.',
      ),
      McpField(
        'limit',
        kind: McpFieldKind.integer,
        flag: '--limit',
        description: 'Signals, default 500, at most 5000.',
        minimum: 1,
      ),
    ],
    required: const <String>['file', 'at'],
  );

  @override
  void addFlags(ArgParser parser) {
    parser
      ..addOption(
        'at',
        help: 'A tick, or a time such as 10us.',
        valueHelp: 't',
      )
      ..addOption(
        'scope',
        help: 'Only signals in this scope and the scopes below it.',
        valueHelp: 'path',
      );
    _addLimit(parser, 'Signals: default 500, at most 5000.');
  }

  @override
  Future<McpDocument> run(WaveCommandContext context, ArgResults args) async {
    final file = _onePositional(args, 'waveform file');
    final at = args.option('at');
    if (at == null) throw const WaveUsageException('give --at');
    final scopePath = args.option('scope');
    final limit = _limit(
      args,
      fallback: kUnknownsLimitDefault,
      max: kUnknownsLimitMax,
    );
    final (wave, failed) = await openWaveForCommand(context, name, file);
    if (failed != null) return failed;
    final source = wave!.source;
    final time = parseTicks(at, source.timescale, flag: '--at');

    return await guardWaveCommand(context, name, file, () async {
      var scopes = source.rootScopes;
      if (scopePath != null) {
        final scope = findScope(scopes, scopePath);
        if (scope == null) {
          return McpDocument(
            tool: context.program,
            command: name,
            outcome: McpOutcome.inputError,
            engines: const <McpEngine>[kWellenEngine],
            diagnostics: <McpDiagnostic>[
              McpDiagnostic.error(
                'scope.not_found',
                'no scope `$scopePath` in `$file`',
                fix:
                    'give a scope path as `wavecrux info` or the signal paths '
                    'of `wavecrux search` show it',
                location: McpPlaceLocation(
                  file: file,
                  time: McpTime.ticks(time),
                ),
              ),
            ],
          );
        }
        scopes = <Scope>[scope];
      }
      final answer = await unknownsAt(
        source,
        scopes,
        time: time,
        limit: limit,
        isUnknown: isUnknown,
        scanBudget: scanBudget,
        isCancelled: context.isCancelled,
      );
      final diagnostics = <McpDiagnostic>[
        if (!answer.complete && !context.isCancelled())
          McpDiagnostic.warning(
            'unknowns.scan_budget',
            'stopped after reading ${answer.scanned} signals; total counts '
                'the unknowns among those, and the rest of the file was not '
                'read',
            fix: 'narrow the walk with --scope',
          ),
      ];
      final groups = <Map<String, Object?>>[];
      String? currentScope;
      List<Map<String, Object?>>? currentSignals;
      for (final u in answer.returned) {
        final v = u.variable;
        if (v.scopePath != currentScope) {
          currentScope = v.scopePath;
          currentSignals = <Map<String, Object?>>[];
          groups.add(<String, Object?>{
            'scope': currentScope,
            'signals': currentSignals,
          });
        }
        final (location, linkWarning) = waveSignalLocation(
          file,
          v.fullPath,
          time,
        );
        if (linkWarning != null) diagnostics.add(linkWarning);
        currentSignals!.add(<String, Object?>{
          'path': v.fullPath,
          'bitWidth': v.bitWidth,
          'value': u.value,
          'since': u.since,
          'location': location,
        });
      }
      return McpDocument(
        tool: context.program,
        command: name,
        outcome: McpOutcome.completed,
        engines: const <McpEngine>[kWellenEngine],
        body: <String, Object?>{
          'time': answer.time,
          'total': answer.total,
          'truncated': answer.truncated,
          'scopes': groups,
        },
        diagnostics: diagnostics,
      );
    });
  }

  @override
  List<String> describe(Map<String, Object?> body) {
    final groups = (body['scopes']! as List<Object?>)
        .cast<Map<String, Object?>>();
    final listed = groups.fold<int>(
      0,
      (n, g) => n + (g['signals']! as List<Object?>).length,
    );
    String since(Object? tick) =>
        tick == null ? 'nothing recorded' : 'since tick $tick';
    final time = body['time'];
    final cut =
        '$listed of ${body['total']} unknown at tick $time; narrow with '
        '--scope or raise --limit';
    return <String>[
      for (final g in groups) ...<String>[
        '${g['scope']}',
        for (final s
            in (g['signals']! as List<Object?>).cast<Map<String, Object?>>())
          '  ${s['path']}  ${s['value']}  ${since(s['since'])}',
      ],
      if (body['truncated'] == true)
        cut
      else
        '${body['total']} unknown at tick $time',
    ];
  }
}
