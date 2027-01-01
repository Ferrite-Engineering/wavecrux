// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's decoder commands: `wavecrux.listDecoders`, `wavecrux.addDecoder`,
// `wavecrux.configureDecoder`, `wavecrux.removeDecoder` and
// `wavecrux.getTransactions`. Each acts on the active tab's decoder set
// through the same notifier the decoder Inspector and the transaction table
// use, binds with the same auto-bind heuristic, resolves parameters under the
// same organization precedence, and asks the same tier the decoder run asks.
// A part file, so the handlers keep the notifier's private access.

part of 'remote_control_notifier.dart';

/// `wavecrux.getTransactions`: transactions per reply when `limit` is not
/// given, as for `wavecrux.getTransitionsInWindow`.
const int kWcpTransactionsLimitDefault = 200;

/// `wavecrux.getTransactions`: the largest `limit`, as for
/// `wavecrux.getTransitionsInWindow`.
const int kWcpTransactionsLimitMax = 10000;

/// One page of a decoder instance's transactions in a half-open range.
typedef WcpTransactionsPage = ({
  List<DecodedTransaction> page,
  int total,
  bool truncated,
  bool sameTickSplit,
  int? nextFrom,
});

/// The transactions of [transactions] that start in `[start, end)`, in
/// order, at most [limit] of them.
///
/// A transaction belongs to the range its start time falls in, so two ranges
/// that meet at a tick return each transaction once. `total` counts every
/// transaction in the range; when some were left out, `truncated` is set and
/// `nextFrom` is the tick after the last start returned, to ask again from.
/// `sameTickSplit` says the limit fell among several transactions that start
/// at that last tick, so asking from `nextFrom` would skip the rest of them.
WcpTransactionsPage wcpTransactionsInRange(
  List<DecodedTransaction> transactions, {
  required int start,
  required int end,
  required int limit,
}) {
  final inRange = [
    for (final t in transactions)
      if (t.startTime >= start && t.startTime < end) t,
  ];
  final truncated = inRange.length > limit;
  final page = truncated ? inRange.sublist(0, limit) : inRange;
  return (
    page: page,
    total: inRange.length,
    truncated: truncated,
    sameTickSplit:
        truncated &&
        page.isNotEmpty &&
        inRange[limit].startTime == page.last.startTime,
    nextFrom: truncated && page.isNotEmpty ? page.last.startTime + 1 : null,
  );
}

/// [t] as `wavecrux.getTransactions` gives it: the columns of the
/// transaction table's export.
Map<String, Object?> wcpTransactionJson(DecodedTransaction t) => {
  'start': t.startTime,
  'end': t.endTime,
  'label': t.label,
  'is_error': t.isError,
  'error_message': t.errorMessage,
  'fields': t.fields,
};

extension _WcpDecoders on RemoteControlNotifier {
  /// The loaded source of [tab], or the "no waveform" error.
  WaveformDataSource _decoderSource(ProviderContainer tab) {
    final source = tab.read(waveformSourceProvider).value;
    if (source == null) {
      throw const WcpException('No waveform file loaded', code: 5);
    }
    return source;
  }

  /// Throws the licence refusal unless [tab]'s seat may use [definition]:
  /// the question [ActiveDecodersNotifier.decodeAll] asks before it runs a
  /// decoder.
  void _requireDecoderTier(
    ProviderContainer tab,
    DecoderDefinition definition,
  ) {
    final admitted = tierUnlocked(
      definition.requiredTier,
      beta: tab.read(betaPeriodProvider),
      tier: tab.read(licenseTierProvider),
    );
    if (admitted) return;
    final tierName = definition.requiredTier.featureEquivalent.englishName;
    throw WcpException(
      'The ${definition.displayName} decoder needs a $tierName license, and '
      'no license that admits it was found.',
      code: kWcpTierRequiredCode,
      arguments: const [kWcpTierRequired],
    );
  }

  /// The active decoder [data]'s `instance` names in [tab].
  ActiveDecoder _decoderInstance(
    ProviderContainer tab,
    Map<String, dynamic> data,
  ) {
    final id = data['instance'];
    if (id is! String || id.isEmpty) {
      throw const WcpException(
        '"instance" must be a decoder instance id',
        code: 3,
      );
    }
    for (final d in tab.read(activeDecodersProvider)) {
      if (d.id == id) return d;
    }
    throw WcpException('Decoder instance not found: $id', code: 6);
  }

  /// `wavecrux.listDecoders`: the decoders this build can add, and the
  /// instances in the active tab.
  Future<Map<String, dynamic>?> _handleListDecoders() async {
    final tab = _activeTab;
    return {
      'available': [
        for (final d in DecoderRegistry.instance.listDecoders())
          {
            'decoder': d.id,
            'name': d.displayName,
            'tier': d.requiredTier.name,
            'stacked_on': d.parentDecoderId,
            'inputs': [
              if (d.parentDecoderId case final parent?)
                {
                  'name': kParentInputName,
                  'transactions_of': parent,
                  'optional': false,
                },
              for (final i in d.inputs) i.toJson(),
            ],
            'outputs': [for (final o in d.outputs) o.toJson()],
            'required': [for (final s in d.requiredSignals) s.name],
            'optional': [for (final s in d.optionalSignals) s.name],
            'parameters': [
              for (final p in d.parameters)
                {
                  'name': p.name,
                  'type': p.type.name,
                  'default': p.defaultValue,
                  if (p.enumValues != null) 'values': p.enumValues,
                },
            ],
          },
      ],
      'instances': [
        for (final d in tab.read(activeDecodersProvider)) _instanceJson(tab, d),
      ],
    };
  }

  Map<String, dynamic> _instanceJson(ProviderContainer tab, ActiveDecoder d) {
    final definition = DecoderRegistry.instance.getDefinition(d.decoderId);
    final withheld =
        definition != null &&
        !tierUnlocked(
          definition.requiredTier,
          beta: tab.read(betaPeriodProvider),
          tier: tab.read(licenseTierProvider),
        );
    return {
      'instance': d.id,
      'decoder': d.decoderId,
      'label': d.instanceLabel(definition?.displayName ?? d.decoderId),
      'transaction_count': d.transactions.length,
      'withheld': withheld,
      if (definition != null && definition.hasInputs) ...{
        'inputs': {
          for (final name in definition.inputNames)
            name: switch (d.config.inputs[name]) {
              null => null,
              final ref => switch (instanceFor(
                ref,
                tab.read(activeDecodersProvider),
              )) {
                null => null,
                final producer => {
                  'instance': producer.id,
                  'output': ref.output,
                },
              },
            },
        },
        'input_status': d.inputStatus.wireName,
        'input_status_input': ?d.inputStatusInput,
      },
    };
  }

  /// `wavecrux.addDecoder`: adds a decoder of `decoder` to the active tab,
  /// bound by `bindings` (binding name to signal path) and, unless
  /// `auto_bind` is false, the auto-bind heuristic for the rest (`prefix`
  /// picks the bus when several fit), with `parameters` over the decoder's
  /// defaults. Runs the tab's decoders and answers with what bound.
  ///
  /// A decoder whose required bindings are not all bound is not added, as
  /// the Inspector's Add refuses it: the reply says `added: false` and names
  /// the `missing` ones.
  Future<Map<String, dynamic>?> _handleAddDecoder(
    Map<String, dynamic> data,
  ) async {
    final decoderId = data['decoder'];
    if (decoderId is! String || decoderId.isEmpty) {
      throw const WcpException('"decoder" must be a decoder id', code: 3);
    }
    final definition = DecoderRegistry.instance.getDefinition(decoderId);
    if (definition == null) {
      throw WcpException('Decoder not found: $decoderId', code: 6);
    }
    final tab = _activeTab;
    _requireDecoderTier(tab, definition);
    final source = _decoderSource(tab);
    final binding = _bindDecoder(
      tab,
      source,
      definition,
      data,
      base: const DecoderConfig(signalBindings: {}),
    );
    if (binding.missing.isNotEmpty || binding.missingInputs.isNotEmpty) {
      return {'added': false, 'instance': null, ...binding.toJson()};
    }
    final decoders = tab.read(activeDecodersProvider.notifier);
    final id = decoders.addDecoder(definition.id, binding.config);
    await decoders.decodeAll();
    return {
      'added': true,
      ..._instanceJson(tab, _decoderInstance(tab, {'instance': id})),
      ...binding.toJson(),
    };
  }

  /// `wavecrux.configureDecoder`: changes `instance`'s bindings and
  /// parameters (each given one replaces its value; the others are kept)
  /// and runs the tab's decoders again. A change that leaves a required
  /// binding unbound is not applied: `applied: false` and `missing`.
  Future<Map<String, dynamic>?> _handleConfigureDecoder(
    Map<String, dynamic> data,
  ) async {
    final tab = _activeTab;
    final instance = _decoderInstance(tab, data);
    final definition = DecoderRegistry.instance.getDefinition(
      instance.decoderId,
    );
    if (definition == null) {
      throw WcpException('Decoder not found: ${instance.decoderId}', code: 6);
    }
    _requireDecoderTier(tab, definition);
    final source = _decoderSource(tab);
    final binding = _bindDecoder(
      tab,
      source,
      definition,
      {'auto_bind': false, ...data},
      base: instance.config,
      readerId: instance.id,
    );
    if (binding.missing.isNotEmpty || binding.missingInputs.isNotEmpty) {
      return {
        'applied': false,
        ..._instanceJson(tab, instance),
        ...binding.toJson(),
      };
    }
    final decoders = tab.read(activeDecodersProvider.notifier)
      ..updateConfig(instance.id, binding.config);
    await decoders.decodeAll();
    return {
      'applied': true,
      ..._instanceJson(tab, _decoderInstance(tab, data)),
      ...binding.toJson(),
    };
  }

  /// `wavecrux.removeDecoder`: removes `instance` from the active tab, as
  /// its Remove in the signal list does.
  Future<Map<String, dynamic>?> _handleRemoveDecoder(
    Map<String, dynamic> data,
  ) async {
    final tab = _activeTab;
    final instance = _decoderInstance(tab, data);
    tab.read(activeDecodersProvider.notifier).removeDecoder(instance.id);
    return {'removed': instance.id};
  }

  /// `wavecrux.getTransactions`: `instance`'s transactions that start in the
  /// half-open range `[start, end)`, as the transaction table's export
  /// writes them, at most `limit` (default [kWcpTransactionsLimitDefault],
  /// at most [kWcpTransactionsLimitMax]); see [wcpTransactionsInRange].
  Future<Map<String, dynamic>?> _handleGetTransactions(
    Map<String, dynamic> data,
  ) async {
    final tab = _activeTab;
    final instance = _decoderInstance(tab, data);
    final start = data['start'];
    final end = data['end'];
    if (start is! int || end is! int || start < 0 || end < 0) {
      throw const WcpException(
        '"start" and "end" must be whole ticks, not negative',
        code: 3,
      );
    }
    if (start > end) {
      throw WcpException('"start" $start is after "end" $end', code: 3);
    }
    final limit = data['limit'] ?? kWcpTransactionsLimitDefault;
    if (limit is! int || limit < 1 || limit > kWcpTransactionsLimitMax) {
      throw const WcpException(
        '"limit" must be a whole number from 1 to $kWcpTransactionsLimitMax',
        code: 3,
      );
    }
    final definition = DecoderRegistry.instance.getDefinition(
      instance.decoderId,
    );
    if (definition != null) _requireDecoderTier(tab, definition);
    final source = tab.read(waveformSourceProvider).value;
    final range = wcpTransactionsInRange(
      instance.transactions,
      start: start,
      end: end,
      limit: limit,
    );
    return {
      ..._instanceJson(tab, instance),
      'timescale': source?.timescale?.displayString,
      'window': {'start': start, 'end': end},
      'limit': limit,
      'total': range.total,
      'returned': range.page.length,
      'truncated': range.truncated,
      'same_tick_split': range.sameTickSplit,
      'next_from': range.nextFrom,
      'transactions': [for (final t in range.page) wcpTransactionJson(t)],
    };
  }

  /// Resolves the bindings and parameters of an add or configure: [base]'s
  /// values, then [data]'s `bindings` and `parameters` over them, then (with
  /// `auto_bind`, the default) the auto-bind heuristic for whatever is still
  /// unbound. Every given name and value is checked first, so a bad one is
  /// an error and nothing changes.
  _WcpBinding _bindDecoder(
    ProviderContainer tab,
    WaveformDataSource source,
    DecoderDefinition definition,
    Map<String, dynamic> data, {
    required DecoderConfig base,
    String? readerId,
  }) {
    final rawBindings = data['bindings'] ?? const <String, dynamic>{};
    final rawParams = data['parameters'] ?? const <String, dynamic>{};
    final prefix = data['prefix'];
    final autoBind = data['auto_bind'] ?? true;
    if (rawBindings is! Map<String, dynamic>) {
      throw const WcpException(
        '"bindings" must map binding names to signal paths',
        code: 3,
      );
    }
    if (rawParams is! Map<String, dynamic>) {
      throw const WcpException(
        '"parameters" must map parameter names to values',
        code: 3,
      );
    }
    if (prefix != null && prefix is! String) {
      throw const WcpException('"prefix" must be a string', code: 3);
    }
    if (autoBind is! bool) {
      throw const WcpException('"auto_bind" must be true or false', code: 3);
    }

    final signals = [
      ...definition.requiredSignals,
      ...definition.optionalSignals,
    ];
    final index = WaveSignalIndex(source.rootScopes);
    const autoBinder = DecoderAutoBindService();

    // Parameters: the given ones checked against the definition, then each
    // resolved under the organization's rule (locked > given > policy
    // default > built-in), as the Inspector seeds a draft.
    final org = tab.read(orgDecoderSettingsProvider);
    final params = <String, dynamic>{};
    for (final name in rawParams.keys) {
      if (!definition.parameters.any((p) => p.name == name)) {
        throw WcpException(
          'The ${definition.displayName} decoder has no parameter "$name"',
          code: 3,
        );
      }
    }
    for (final p in definition.parameters) {
      final Object? raw = rawParams[p.name];
      final given = raw == null ? null : _parameterValue(p, raw);
      params[p.name] = org.resolve(
        definition.id,
        p.name,
        userValue: given ?? base.parameters[p.name],
        builtIn: p.defaultValue,
      );
    }

    // Bindings: [base]'s refs, then the given paths, each checked for a
    // binding of that name, a signal of that path and its width.
    final bindings = <String, String?>{
      for (final s in signals) s.name: base.signalBindings[s.name],
    };
    final how = <String, String>{
      for (final s in signals)
        if ((base.signalBindings[s.name] ?? '').isNotEmpty) s.name: 'kept',
    };
    for (final entry in rawBindings.entries) {
      final binding = signals.where((s) => s.name == entry.key).firstOrNull;
      if (binding == null) {
        throw WcpException(
          'The ${definition.displayName} decoder has no binding '
          '"${entry.key}"',
          code: 3,
        );
      }
      final path = entry.value;
      if (path is! String || path.isEmpty) {
        throw WcpException(
          'Binding "${entry.key}" must name a signal path',
          code: 3,
        );
      }
      final variable = index.resolve(path);
      if (variable == null) {
        throw WcpException('Item not found: $path', code: 6);
      }
      final width = autoBinder.expectedWidthFor(
        binding: binding,
        currentParameters: params,
        definition: definition,
      );
      if (width != null &&
          variable.bitWidth != null &&
          variable.bitWidth != width) {
        throw WcpException(
          'Binding "${entry.key}" takes a $width-bit signal; $path is '
          '${variable.bitWidth} bits wide',
          code: 3,
        );
      }
      bindings[entry.key] = variable.signalRef;
      how[entry.key] = 'given';
    }

    // Auto-bind, for what is still unbound: the heuristic the Inspector's
    // Auto-bind runs, over every signal of the file.
    final auto = <String, AutoBindCandidate>{};
    AutoBindResult? result;
    if (autoBind) {
      result = autoBinder.computeBindings(
        definition: definition,
        availableSignals: index.byPath,
        currentParameters: params,
        existingBindings: bindings,
        forcedPrefix: prefix as String?,
      );
      for (final entry in result.candidates.entries) {
        final candidate = entry.value;
        if ((bindings[entry.key] ?? '').isNotEmpty) continue;
        if (candidate.signalRef == null ||
            candidate.confidence == AutoBindConfidence.noMatch) {
          continue;
        }
        bindings[entry.key] = candidate.signalRef;
        how[entry.key] = 'auto';
        auto[entry.key] = candidate;
      }
    }

    final inputs = _bindInputs(
      tab,
      definition,
      data,
      base: base,
      readerId: readerId,
      autoBind: autoBind,
    );

    final config = DecoderConfig(
      signalBindings: <String, String>{
        for (final entry in bindings.entries)
          if ((entry.value ?? '').isNotEmpty) entry.key: entry.value!,
      },
      parameters: Map<String, dynamic>.unmodifiable(params),
      inputs: inputs.refs,
    );
    return _WcpBinding(
      config: config,
      inputRows: inputs.rows,
      missingInputs: inputs.missing,
      rows: [
        for (final s in signals)
          {
            'name': s.name,
            'required': definition.requiredSignals.contains(s),
            'signal': switch (config.signalBindings[s.name]) {
              null => null,
              final ref =>
                auto[s.name]?.fullPath ??
                    _pathOf(index, rawBindings[s.name]) ??
                    index.byRef[ref]?.fullPath ??
                    ref,
            },
            'how': how[s.name],
            if (auto[s.name] case final candidate?) ...{
              'confidence': candidate.confidence.name,
              'reason': candidate.matchReason,
            },
          },
      ],
      missing: [
        for (final s in definition.requiredSignals)
          if ((config.signalBindings[s.name] ?? '').isEmpty) s.name,
      ],
      detectedPrefix: result?.detectedPrefix,
      ambiguousPrefixes: result?.ambiguousPrefixes ?? const [],
    );
  }

  /// Resolves the inputs of an add or configure: [base]'s references, then
  /// [data]'s `inputs` (input name to an instance id, to
  /// `{"instance", "output"}`, or to null to unbind an optional input on a
  /// configure) or its `input` shorthand (the instance id, for a decoder with
  /// exactly one input), then, with [autoBind], each required input still
  /// unbound that exactly one active output can feed. Every given value is
  /// checked first, so a bad one is an error and nothing changes.
  ({
    Map<String, DecoderInputRef> refs,
    List<Map<String, dynamic>> rows,
    List<String> missing,
  })
  _bindInputs(
    ProviderContainer tab,
    DecoderDefinition definition,
    Map<String, dynamic> data, {
    required DecoderConfig base,
    required String? readerId,
    required bool autoBind,
  }) {
    final names = definition.inputNames;
    final state = tab.read(activeDecodersProvider);
    final rawInputs = data['inputs'] ?? const <String, dynamic>{};
    final shorthand = data['input'];
    if (rawInputs is! Map<String, dynamic>) {
      throw const WcpException(
        '"inputs" must map input names to decoder instance ids',
        code: 3,
      );
    }
    if (shorthand != null) {
      if (shorthand is! String || shorthand.isEmpty) {
        throw const WcpException(
          '"input" must be a decoder instance id',
          code: 3,
        );
      }
      if (names.length != 1) {
        throw WcpException(
          '"input" needs a decoder with exactly one input; the '
          '${definition.displayName} decoder has ${names.length}: use '
          '"inputs"',
          code: 3,
        );
      }
    }
    final given = <String, Object?>{
      ...rawInputs,
      if (shorthand is String) names.single: shorthand,
    };

    final refs = <String, DecoderInputRef>{
      for (final name in names)
        if (base.inputs.containsKey(name)) name: base.inputs[name]!,
    };
    final how = <String, String>{for (final name in refs.keys) name: 'kept'};
    final excluded = readerId == null
        ? const <String>{}
        : downstreamOf(readerId, state);
    for (final entry in given.entries) {
      final name = entry.key;
      if (!names.contains(name)) {
        throw WcpException(
          'The ${definition.displayName} decoder has no input "$name"',
          code: 3,
        );
      }
      final value = entry.value;
      if (value == null) {
        if (readerId == null || definition.isInputRequired(name)) {
          throw WcpException(
            'Input "$name" cannot be unbound: it is required, or the '
            'decoder is being added',
            code: 3,
          );
        }
        refs.remove(name);
        how[name] = 'given';
        continue;
      }
      final String instanceId;
      final Object? outputName;
      switch (value) {
        case final String id:
          instanceId = id;
          outputName = null;
        case {'instance': final String id}:
          instanceId = id;
          outputName = value['output'];
        default:
          throw WcpException(
            'Input "$name" must name a decoder instance id or '
            '{"instance", "output"}',
            code: 3,
          );
      }
      if (outputName != null && outputName is! String) {
        throw WcpException('Input "$name": "output" must be a name', code: 3);
      }
      final producer = state.where((d) => d.id == instanceId).firstOrNull;
      if (producer == null) {
        throw WcpException('Decoder instance not found: $instanceId', code: 6);
      }
      if (excluded.contains(producer.id)) {
        throw WcpException(
          'Binding input "$name" to $instanceId would make a loop',
          code: 3,
        );
      }
      refs[name] = _inputRefFor(
        definition,
        name,
        producer,
        outputName as String?,
      );
      how[name] = 'given';
    }

    if (autoBind) {
      for (final name in names) {
        if (refs.containsKey(name) || !definition.isInputRequired(name)) {
          continue;
        }
        final candidates = compatibleInputs(
          definition: definition,
          input: name,
          state: state,
          registry: DecoderRegistry.instance,
          readerId: readerId,
        );
        if (candidates.length != 1) continue;
        final (:producer, :output) = candidates.single;
        refs[name] = DecoderInputRef(
          decoderId: producer.decoderId,
          instanceNumber: producer.instanceNumber,
          output: output?.name,
        );
        how[name] = 'auto';
      }
    }

    return (
      refs: refs,
      rows: [
        for (final name in names)
          {
            'input': name,
            'instance': switch (refs[name]) {
              null => null,
              final ref => instanceFor(ref, state)?.id,
            },
            'output': refs[name]?.output,
            'how': how[name],
          },
      ],
      missing: [
        for (final name in names)
          if (definition.isInputRequired(name) && !refs.containsKey(name)) name,
      ],
    );
  }

  /// The reference for input [name] of [definition] read from [producer]:
  /// its transactions for the legacy `parent`, else its output [outputName],
  /// or its one compatible output when [outputName] is null. Errors (code 3)
  /// carry the first mismatch.
  DecoderInputRef _inputRefFor(
    DecoderDefinition definition,
    String name,
    ActiveDecoder producer,
    String? outputName,
  ) {
    if (name == kParentInputName && definition.parentDecoderId != null) {
      if (producer.decoderId != definition.parentDecoderId ||
          outputName != null) {
        throw WcpException(
          'Input "$name" reads the transactions of a '
          '${definition.parentDecoderId} decoder; ${producer.id} is a '
          '${producer.decoderId} decoder',
          code: 3,
        );
      }
      return DecoderInputRef(
        decoderId: producer.decoderId,
        instanceNumber: producer.instanceNumber,
      );
    }
    final spec = definition.inputNamed(name)!;
    final outputs =
        DecoderRegistry.instance.getDefinition(producer.decoderId)?.outputs ??
        const <StreamOutputSpec>[];
    final StreamOutputSpec output;
    if (outputName != null) {
      final named = outputs.where((o) => o.name == outputName).firstOrNull;
      if (named == null) {
        throw WcpException(
          'Decoder instance ${producer.id} has no output "$outputName"',
          code: 3,
        );
      }
      output = named;
    } else {
      final fits = [
        for (final o in outputs)
          if (streamMismatch(spec, o) == null) o,
      ];
      if (fits.length > 1) {
        throw WcpException(
          'Decoder instance ${producer.id} has several outputs input '
          '"$name" can read; name one with "output"',
          code: 3,
        );
      }
      if (fits.isEmpty) {
        throw WcpException(
          outputs.isEmpty
              ? 'Decoder instance ${producer.id} produces no stream'
              : 'Input "$name" cannot read ${producer.id}: '
                    '${streamMismatch(spec, outputs.first)}',
          code: 3,
        );
      }
      output = fits.single;
    }
    final mismatch = streamMismatch(spec, output);
    if (mismatch != null) {
      throw WcpException(
        'Input "$name" cannot read ${producer.id} output '
        '"${output.name}": $mismatch',
        code: 3,
      );
    }
    return DecoderInputRef(
      decoderId: producer.decoderId,
      instanceNumber: producer.instanceNumber,
      output: output.name,
    );
  }

  /// The full path of the given binding value [raw], when it names a signal.
  String? _pathOf(WaveSignalIndex index, Object? raw) =>
      raw is String ? index.resolve(raw)?.fullPath : null;

  /// [value] as a value of [p], or the error saying what [p] takes.
  ///
  /// A value written as text is read exactly (`"115200"` for a whole number,
  /// `"true"` for a switch, `1` for the choice `"1"`), so a command line can
  /// send every value as a string; nothing else is converted.
  Object _parameterValue(DecoderParameter p, Object value) {
    final read = switch (p.type) {
      DecoderParameterType.boolean => switch (value) {
        final bool b => b,
        'true' => true,
        'false' => false,
        _ => null,
      },
      DecoderParameterType.integer => switch (value) {
        final int i => i,
        final String s => int.tryParse(s),
        _ => null,
      },
      DecoderParameterType.string => value is String ? value : null,
      DecoderParameterType.enumeration => switch ('$value') {
        final s
            when (value is String || value is int) &&
                (p.enumValues?.contains(s) ?? value is String) =>
          s,
        _ => null,
      },
    };
    if (read != null) return read;
    final expected = switch (p.type) {
      DecoderParameterType.boolean => 'true or false',
      DecoderParameterType.integer => 'a whole number',
      DecoderParameterType.string => 'a string',
      DecoderParameterType.enumeration =>
        'one of ${(p.enumValues ?? const <String>[]).join(', ')}',
    };
    throw WcpException('Parameter "${p.name}" must be $expected', code: 3);
  }
}

/// What an add or configure bound: the config to apply, one row per binding
/// for the reply, and the required bindings left unbound.
class _WcpBinding {
  const _WcpBinding({
    required this.config,
    required this.rows,
    required this.missing,
    required this.detectedPrefix,
    required this.ambiguousPrefixes,
    this.inputRows = const [],
    this.missingInputs = const [],
  });

  final DecoderConfig config;
  final List<Map<String, dynamic>> rows;
  final List<String> missing;
  final String? detectedPrefix;
  final List<String> ambiguousPrefixes;

  /// One row per input: its producer instance and output, and how it bound.
  final List<Map<String, dynamic>> inputRows;

  /// The required inputs left unbound.
  final List<String> missingInputs;

  Map<String, dynamic> toJson() => {
    'bindings': rows,
    'missing': missing,
    'detected_prefix': detectedPrefix,
    'ambiguous_prefixes': ambiguousPrefixes,
    'parameters': config.parameters,
    if (inputRows.isNotEmpty) ...{
      'inputs': inputRows,
      'missing_inputs': missingInputs,
    },
  };
}
