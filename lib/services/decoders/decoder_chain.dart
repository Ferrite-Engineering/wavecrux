// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Decoder chains: which instance reads which, in what order they run, whether
// an input can read an output, and the order records reach a reader. Pure
// Dart, no Flutter and no FFI, so every rule here is tested on its own and
// compiles for web (no 64-bit integer literals).

import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';

/// How one input of one instance resolved for a run.
enum ResolvedInputKind {
  /// Bound to an active instance whose output (or, for `parent`, whose
  /// transactions) the input can read.
  bound,

  /// Not bound, or bound to an instance that no longer exists.
  unbound,

  /// Bound to a decoder held from the session that this build cannot run.
  unavailable,

  /// Bound to an active instance that no longer declares a matching output.
  incompatible,
}

/// One input of one instance, resolved against the run's instances.
class ResolvedInput {
  /// Creates a resolution.
  const ResolvedInput({
    required this.name,
    required this.kind,
    this.producerId,
    this.output,
  });

  /// The input's name.
  final String name;

  /// How it resolved.
  final ResolvedInputKind kind;

  /// The producing instance's runtime id, for [ResolvedInputKind.bound] and
  /// [ResolvedInputKind.incompatible].
  final String? producerId;

  /// The producer's output, for a bound stream input; null for `parent`.
  final StreamOutputSpec? output;
}

/// The plan of one decode run.
class DecoderRunPlan {
  /// Creates a plan.
  const DecoderRunPlan({
    required this.order,
    required this.inputs,
    required this.inLoop,
  });

  /// Every instance, in an order where each bound input's producer comes
  /// before its reader. Instances in a loop come first; they do not run.
  final List<ActiveDecoder> order;

  /// Each instance's inputs in declaration order, keyed by runtime id. An
  /// instance whose decoder has no inputs has an empty list.
  final Map<String, List<ResolvedInput>> inputs;

  /// The runtime ids of the instances whose inputs form a loop.
  final Set<String> inLoop;
}

/// The instance in [state] that [ref] names, or null.
ActiveDecoder? instanceFor(DecoderInputRef ref, List<ActiveDecoder> state) {
  for (final d in state) {
    if (ref.names(d.decoderId, d.instanceNumber)) return d;
  }
  return null;
}

/// How [input] of [definition] resolves when it names [producer] (null when
/// the reference names no active instance): bound, or incompatible with the
/// producer's current outputs.
ResolvedInput resolveInput({
  required DecoderDefinition definition,
  required String input,
  required DecoderInputRef? ref,
  required List<ActiveDecoder> state,
  required DecoderRegistry registry,
  Set<(String, int)> held = const {},
}) {
  if (ref == null) {
    return ResolvedInput(name: input, kind: ResolvedInputKind.unbound);
  }
  final producer = instanceFor(ref, state);
  if (producer == null) {
    return ResolvedInput(
      name: input,
      kind: held.contains((ref.decoderId, ref.instanceNumber))
          ? ResolvedInputKind.unavailable
          : ResolvedInputKind.unbound,
    );
  }
  if (input == kParentInputName && definition.parentDecoderId != null) {
    return ResolvedInput(
      name: input,
      kind:
          producer.decoderId == definition.parentDecoderId && ref.output == null
          ? ResolvedInputKind.bound
          : ResolvedInputKind.incompatible,
      producerId: producer.id,
    );
  }
  final spec = definition.inputNamed(input);
  final producerDef = registry.getDefinition(producer.decoderId);
  final outputName = ref.output;
  final output = (outputName == null || producerDef == null)
      ? null
      : producerDef.outputNamed(outputName);
  if (spec == null || output == null || streamMismatch(spec, output) != null) {
    return ResolvedInput(
      name: input,
      kind: ResolvedInputKind.incompatible,
      producerId: producer.id,
    );
  }
  return ResolvedInput(
    name: input,
    kind: ResolvedInputKind.bound,
    producerId: producer.id,
    output: output,
  );
}

/// The run plan: instances in an order where every bound input's producer
/// comes first (Kahn's algorithm, ties in [state] order), the resolved
/// producer of each input, and the instances in a loop.
///
/// [held] names the decoders held from the session that this build cannot
/// instantiate, as `(decoderId, instanceNumber)`; an input bound to one
/// resolves as [ResolvedInputKind.unavailable].
DecoderRunPlan planDecodeRun(
  List<ActiveDecoder> state,
  DecoderRegistry registry, {
  Set<(String, int)> held = const {},
}) {
  final inputs = <String, List<ResolvedInput>>{};
  // Producers each instance reads from (any found producer, compatible or
  // not: a loop is a loop whatever the types say).
  final producersOf = <String, Set<String>>{};
  for (final d in state) {
    final def = registry.getDefinition(d.decoderId);
    final resolved = <ResolvedInput>[
      if (def != null)
        for (final name in def.inputNames)
          resolveInput(
            definition: def,
            input: name,
            ref: d.config.inputs[name],
            state: state,
            registry: registry,
            held: held,
          ),
    ];
    inputs[d.id] = resolved;
    producersOf[d.id] = {
      for (final r in resolved)
        if (r.producerId != null) r.producerId!,
    };
  }

  // Loops: an instance that reads itself, or reaches itself through others.
  final inLoop = <String>{};
  for (final d in state) {
    if (producersOf[d.id]!.contains(d.id)) {
      inLoop.add(d.id);
      continue;
    }
    if (_reaches(d.id, producersOf)) inLoop.add(d.id);
  }

  // Kahn over the rest, the loop members placed first and their edges
  // ignored, so whatever reads from a loop still gets an order.
  final order = <ActiveDecoder>[
    for (final d in state)
      if (inLoop.contains(d.id)) d,
  ];
  final remaining = [
    for (final d in state)
      if (!inLoop.contains(d.id)) d,
  ];
  final placed = {...inLoop};
  while (remaining.isNotEmpty) {
    final next = remaining.indexWhere(
      (d) => producersOf[d.id]!.every(placed.contains),
    );
    // Every remaining instance has a producer outside [placed]: only a loop
    // does that, and loops were placed already. Defensive: keep state order.
    final index = next < 0 ? 0 : next;
    final d = remaining.removeAt(index);
    order.add(d);
    placed.add(d.id);
  }
  return DecoderRunPlan(order: order, inputs: inputs, inLoop: inLoop);
}

/// Whether [start] reaches itself through its producers, not counting a
/// direct self-reference (checked on its own by [planDecodeRun]).
bool _reaches(String start, Map<String, Set<String>> producersOf) {
  final seen = <String>{};
  final stack = <String>[
    for (final p in producersOf[start] ?? const <String>{})
      if (p != start) p,
  ];
  while (stack.isNotEmpty) {
    final n = stack.removeLast();
    if (n == start) return true;
    if (!seen.add(n)) continue;
    stack.addAll(producersOf[n] ?? const <String>{});
  }
  return false;
}

/// The runtime ids of [id] and every instance that reads from it, directly
/// or through others. Binding any of them as [id]'s producer would make a
/// loop.
Set<String> downstreamOf(String id, List<ActiveDecoder> state) {
  final out = <String>{id};
  var grew = true;
  while (grew) {
    grew = false;
    for (final d in state) {
      if (out.contains(d.id)) continue;
      final readsFromSet = d.config.inputs.values.any((ref) {
        final p = instanceFor(ref, state);
        return p != null && out.contains(p.id);
      });
      if (readsFromSet) {
        out.add(d.id);
        grew = true;
      }
    }
  }
  return out;
}

/// An output an input could be bound to: [producer]'s [output], or its
/// transactions for a legacy `parent` input ([output] null).
typedef InputCandidate = ({ActiveDecoder producer, StreamOutputSpec? output});

/// The outputs of the other instances in [state] that [input] of
/// [definition] can read, in [state] order and then output order. With
/// [readerId] (an existing instance), instances that read from it are left
/// out, so no candidate makes a loop.
List<InputCandidate> compatibleInputs({
  required DecoderDefinition definition,
  required String input,
  required List<ActiveDecoder> state,
  required DecoderRegistry registry,
  String? readerId,
}) {
  final excluded = readerId == null
      ? const <String>{}
      : downstreamOf(readerId, state);
  final candidates = <InputCandidate>[];
  final spec = definition.inputNamed(input);
  final legacy =
      input == kParentInputName && definition.parentDecoderId != null;
  for (final d in state) {
    if (excluded.contains(d.id)) continue;
    if (legacy) {
      if (d.decoderId == definition.parentDecoderId) {
        candidates.add((producer: d, output: null));
      }
      continue;
    }
    if (spec == null) continue;
    final def = registry.getDefinition(d.decoderId);
    if (def == null) continue;
    for (final o in def.outputs) {
      if (streamMismatch(spec, o) == null) {
        candidates.add((producer: d, output: o));
      }
    }
  }
  return candidates;
}

/// Null when [input] can read [output], else the first mismatch, in the
/// input's field order:
///
/// 1. a field present in the output must have the same type and unit there,
///    whether or not either side declares it optional;
/// 2. a field the input requires must be present in the output and not
///    optional there;
/// 3. an optional input field absent from the output is allowed (delivered as
///    absent).
String? streamMismatch(StreamInputSpec input, StreamOutputSpec output) {
  if (input.stream != output.stream || input.version != output.version) {
    return 'the output is stream `${output.stream}` version '
        '${output.version}; the input reads `${input.stream}` version '
        '${input.version}';
  }
  for (final field in input.fields) {
    final produced = _fieldNamed(output.fields, field.name);
    if (produced != null) {
      if (produced.type != field.type) {
        return 'field `${field.name}` is `${produced.type.manifestName}` in '
            'the output, `${field.type.manifestName}` in the input';
      }
      if (produced.unit != field.unit) {
        return 'field `${field.name}` has unit `${produced.unit ?? 'none'}` '
            'in the output, `${field.unit ?? 'none'}` in the input';
      }
    }
    if (!field.optional) {
      if (produced == null) {
        return 'field `${field.name}` is missing from the output';
      }
      if (produced.optional) {
        return 'field `${field.name}` is optional in the output but '
            'required by the input';
      }
    }
  }
  return null;
}

StreamField? _fieldNamed(List<StreamField> fields, String name) {
  for (final f in fields) {
    if (f.name == name) return f;
  }
  return null;
}

/// [records] (one output's, in drain order) projected to [input]'s fields
/// by name, sorted by (startFs, endFs) unsigned, stable.
///
/// A field of [input] absent from [output] (allowed only when optional) is
/// null in every record.
List<StreamRecord> projectAndSort(
  StreamOutputSpec output,
  StreamInputSpec input,
  List<StreamRecord> records,
) {
  final indices = [
    for (final f in input.fields)
      output.fields.indexWhere((o) => o.name == f.name),
  ];
  final projected = [
    for (var i = 0; i < records.length; i++)
      (
        i,
        StreamRecord(
          startFs: records[i].startFs,
          endFs: records[i].endFs,
          isError: records[i].isError,
          values: List<Object?>.unmodifiable([
            for (final index in indices) _valueAt(records[i].values, index),
          ]),
        ),
      ),
  ]..sort((a, b) => _compareRecords(a.$2, b.$2, a.$1, b.$1));
  return [for (final (_, r) in projected) r];
}

/// [values] at [index], or null for a field the output does not have.
Object? _valueAt(List<Object?> values, int index) =>
    index < 0 || index >= values.length ? null : values[index];

/// The inputs merged into host order: by (startFs, endFs) unsigned, a tie
/// going to the lower input index ([inputOrder] is manifest order). Each
/// input's own list is taken as already in host order. Inputs absent from
/// [inputs] contribute nothing.
List<(int input, StreamRecord record)> mergeInputs(
  List<String> inputOrder,
  Map<String, List<StreamRecord>> inputs,
) {
  final all =
      <(int, int, StreamRecord)>[
        for (var i = 0; i < inputOrder.length; i++)
          for (final (pos, r) in (inputs[inputOrder[i]] ?? const []).indexed)
            (i, pos, r),
      ]..sort((a, b) {
        final byTime = compareU64(a.$3.startFs, b.$3.startFs);
        if (byTime != 0) return byTime;
        final byEnd = compareU64(a.$3.endFs, b.$3.endFs);
        if (byEnd != 0) return byEnd;
        final byInput = a.$1.compareTo(b.$1);
        if (byInput != 0) return byInput;
        return a.$2.compareTo(b.$2);
      });
  return [for (final (input, _, record) in all) (input, record)];
}

int _compareRecords(StreamRecord a, StreamRecord b, int ia, int ib) {
  final byStart = compareU64(a.startFs, b.startFs);
  if (byStart != 0) return byStart;
  final byEnd = compareU64(a.endFs, b.endFs);
  if (byEnd != 0) return byEnd;
  return ia.compareTo(ib);
}

/// Unsigned 64-bit comparison of two Dart ints: a negative int is a u64 at
/// or above 2^63, so it sorts after every non-negative one.
int compareU64(int a, int b) {
  if (a == b) return 0;
  final aHigh = a < 0;
  final bHigh = b < 0;
  if (aHigh != bHigh) return aHigh ? 1 : -1;
  return a < b ? -1 : 1;
}
