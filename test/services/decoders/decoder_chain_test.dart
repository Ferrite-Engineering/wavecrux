// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The chain rules: which input can read which output, the run order, loops,
// and the order records reach a reader. Expected values follow from the
// binding rules of the plugin ABI 1.4 header (`include/wavecrux_decoder.h`,
// "The host binds an input ...") and from the instances each test builds.

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/protocol_decoder.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/decoders/decoder_chain.dart';

const StreamFieldType _u64 = StreamFieldType.u64;

StreamOutputSpec _out(
  List<StreamField> fields, {
  String stream = 'test.counter',
  int version = 1,
}) => StreamOutputSpec(
  name: 'out',
  stream: stream,
  version: version,
  fields: fields,
);

StreamInputSpec _in(
  List<StreamField> fields, {
  String stream = 'test.counter',
  int version = 1,
}) => StreamInputSpec(
  name: 'in',
  stream: stream,
  version: version,
  fields: fields,
);

const _relay = DecoderDefinition(
  id: 'relay',
  displayName: 'Relay',
  description: 'Reads and produces test.counter',
  requiredSignals: [],
  inputs: [
    StreamInputSpec(
      name: 'in',
      stream: 'test.counter',
      version: 1,
      fields: [StreamField(name: 'value', type: StreamFieldType.u64)],
    ),
  ],
  outputs: [
    StreamOutputSpec(
      name: 'out',
      stream: 'test.counter',
      version: 1,
      fields: [StreamField(name: 'value', type: StreamFieldType.u64)],
    ),
  ],
);

const _source = DecoderDefinition(
  id: 'source',
  displayName: 'Source',
  description: 'Produces test.counter',
  requiredSignals: [],
  outputs: [
    StreamOutputSpec(
      name: 'out',
      stream: 'test.counter',
      version: 1,
      fields: [StreamField(name: 'value', type: StreamFieldType.u64)],
    ),
  ],
);

ProtocolDecoder _never(DecoderConfig _) => throw UnimplementedError();

ActiveDecoder _instance(
  String id,
  String decoderId,
  int n, {
  Map<String, DecoderInputRef> inputs = const {},
}) => ActiveDecoder(
  id: id,
  decoderId: decoderId,
  instanceNumber: n,
  config: DecoderConfig(signalBindings: const {}, inputs: inputs),
);

DecoderInputRef _ref(String decoderId, int n) =>
    DecoderInputRef(decoderId: decoderId, instanceNumber: n, output: 'out');

StreamRecord _rec(int start, int end, [List<Object?> values = const []]) =>
    StreamRecord(startFs: start, endFs: end, values: values);

void main() {
  final registry = DecoderRegistry.forTesting()
    ..register(_relay, _never)
    ..register(_source, _never);

  group('streamMismatch', () {
    test('equal stream, version and fields bind', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'value', type: _u64)]),
          _out(const [StreamField(name: 'value', type: _u64)]),
        ),
        isNull,
      );
    });

    test('a different stream or version is refused', () {
      const fields = [StreamField(name: 'value', type: _u64)];
      expect(
        streamMismatch(_in(fields), _out(fields, stream: 'test.other')),
        contains('stream `test.other`'),
      );
      expect(
        streamMismatch(_in(fields), _out(fields, version: 2)),
        contains('version 2'),
      );
    });

    test('a required input field missing from the output is refused', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'seq', type: _u64)]),
          _out(const [StreamField(name: 'value', type: _u64)]),
        ),
        'field `seq` is missing from the output',
      );
    });

    test('a field of another type is refused', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'seq', type: _u64)]),
          _out(const [StreamField(name: 'seq', type: StreamFieldType.string)]),
        ),
        'field `seq` is `string` in the output, `u64` in the input',
      );
    });

    test('a field with another unit is refused', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'len', type: _u64, unit: 'dword')]),
          _out(const [StreamField(name: 'len', type: _u64, unit: 'byte')]),
        ),
        'field `len` has unit `byte` in the output, `dword` in the input',
      );
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'len', type: _u64)]),
          _out(const [StreamField(name: 'len', type: _u64, unit: 'byte')]),
        ),
        isNotNull,
      );
    });

    test('an optional input field absent from the output binds and projects '
        'to null', () {
      final input = _in(const [
        StreamField(name: 'value', type: _u64),
        StreamField(name: 'note', type: StreamFieldType.string, optional: true),
      ]);
      final output = _out(const [StreamField(name: 'value', type: _u64)]);
      expect(streamMismatch(input, output), isNull);
      expect(
        projectAndSort(output, input, [
          _rec(0, 0, const [5]),
        ]).single.values,
        [5, null],
      );
    });

    test('an optional input field present with another type, or another '
        'unit, is refused', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'seq', type: _u64, optional: true)]),
          _out(const [StreamField(name: 'seq', type: StreamFieldType.i64)]),
        ),
        'field `seq` is `i64` in the output, `u64` in the input',
      );
      expect(
        streamMismatch(
          _in(const [
            StreamField(name: 'len', type: _u64, unit: 'byte', optional: true),
          ]),
          _out(const [StreamField(name: 'len', type: _u64, unit: 'dword')]),
        ),
        'field `len` has unit `dword` in the output, `byte` in the input',
      );
    });

    test('a required input field the output declares optional is refused', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'seq', type: _u64)]),
          _out(const [StreamField(name: 'seq', type: _u64, optional: true)]),
        ),
        'field `seq` is optional in the output but required by the input',
      );
    });

    test('extra output fields never matter', () {
      expect(
        streamMismatch(
          _in(const [StreamField(name: 'value', type: _u64)]),
          _out(const [
            StreamField(name: 'value', type: _u64),
            StreamField(name: 'extra', type: StreamFieldType.bytes),
          ]),
        ),
        isNull,
      );
    });
  });

  group('planDecodeRun', () {
    test('every producer runs before its reader; ties keep state order', () {
      // r2 reads r1 reads s; listed reader-first.
      final state = [
        _instance('r2', 'relay', 2, inputs: {'in': _ref('relay', 1)}),
        _instance('x', 'source', 9),
        _instance('r1', 'relay', 1, inputs: {'in': _ref('source', 1)}),
        _instance('s', 'source', 1),
      ];
      final plan = planDecodeRun(state, registry);
      expect([for (final d in plan.order) d.id], ['x', 's', 'r1', 'r2']);
      expect(plan.inLoop, isEmpty);
      expect(plan.inputs['r1']!.single.kind, ResolvedInputKind.bound);
      expect(plan.inputs['r1']!.single.producerId, 's');
    });

    test('a self-reference is a loop', () {
      final state = [
        _instance('r1', 'relay', 1, inputs: {'in': _ref('relay', 1)}),
      ];
      expect(planDecodeRun(state, registry).inLoop, {'r1'});
    });

    test('a 2-cycle and a 3-cycle are loops; their reader is not', () {
      final state = [
        _instance('a', 'relay', 1, inputs: {'in': _ref('relay', 2)}),
        _instance('b', 'relay', 2, inputs: {'in': _ref('relay', 1)}),
        _instance('c', 'relay', 3, inputs: {'in': _ref('relay', 5)}),
        _instance('d', 'relay', 4, inputs: {'in': _ref('relay', 3)}),
        _instance('e', 'relay', 5, inputs: {'in': _ref('relay', 4)}),
        _instance('f', 'relay', 6, inputs: {'in': _ref('relay', 1)}),
      ];
      final plan = planDecodeRun(state, registry);
      expect(plan.inLoop, {'a', 'b', 'c', 'd', 'e'});
      // The loop members first, then their reader.
      expect(plan.order.last.id, 'f');
    });

    test('an input naming no instance is unbound; one naming a held decoder '
        'is unavailable', () {
      final state = [
        _instance('r1', 'relay', 1, inputs: {'in': _ref('source', 4)}),
        _instance('r2', 'relay', 2, inputs: {'in': _ref('gone', 1)}),
      ];
      final plan = planDecodeRun(state, registry, held: {('gone', 1)});
      expect(plan.inputs['r1']!.single.kind, ResolvedInputKind.unbound);
      expect(plan.inputs['r2']!.single.kind, ResolvedInputKind.unavailable);
    });

    test('an output the producer no longer declares is incompatible', () {
      final state = [
        _instance('s', 'source', 1),
        _instance(
          'r1',
          'relay',
          1,
          inputs: {
            'in': const DecoderInputRef(
              decoderId: 'source',
              instanceNumber: 1,
              output: 'renamed',
            ),
          },
        ),
      ];
      final plan = planDecodeRun(state, registry);
      expect(plan.inputs['r1']!.single.kind, ResolvedInputKind.incompatible);
    });
  });

  group('compatibleInputs', () {
    test('lists matching outputs of other instances, never one that reads '
        'the reader', () {
      final state = [
        _instance('s', 'source', 1),
        _instance('r1', 'relay', 1, inputs: {'in': _ref('source', 1)}),
        _instance('r2', 'relay', 2, inputs: {'in': _ref('relay', 1)}),
      ];
      final candidates = compatibleInputs(
        definition: _relay,
        input: 'in',
        state: state,
        registry: registry,
        readerId: 'r1',
      );
      expect([for (final c in candidates) c.producer.id], ['s']);
    });
  });

  group('order of records', () {
    test('projectAndSort sorts by start then end, stable', () {
      final output = _out(const [StreamField(name: 'value', type: _u64)]);
      final input = _in(const [StreamField(name: 'value', type: _u64)]);
      final sorted = projectAndSort(output, input, [
        _rec(30, 30, const [1]),
        _rec(10, 20, const [2]),
        _rec(10, 15, const [3]),
        _rec(10, 15, const [4]),
      ]);
      expect([for (final r in sorted) r.values.single], [3, 4, 2, 1]);
    });

    test('mergeInputs orders by time and gives a tie to the lower input', () {
      final merged = mergeInputs(
        ['a', 'b'],
        {
          'b': [
            _rec(10, 10, const ['b10']),
            _rec(30, 30, const ['b30']),
          ],
          'a': [
            _rec(10, 10, const ['a10']),
            _rec(20, 20, const ['a20']),
          ],
        },
      );
      expect(
        [for (final (i, r) in merged) '$i:${r.values.single}'],
        ['0:a10', '1:b10', '0:a20', '1:b30'],
      );
    });

    test('compareU64 orders across 2^63', () {
      // -1 is 0xFFFF_FFFF_FFFF_FFFF and the most negative int is 2^63 as
      // u64: both above every non-negative int.
      const maxPositive = 0x7FFFFFFF;
      const top = -1;
      const twoTo63 = 1 << 63;
      expect(compareU64(maxPositive, top), -1);
      expect(compareU64(top, maxPositive), 1);
      expect(compareU64(twoTo63, top), -1);
      expect(compareU64(0, twoTo63), -1);
      expect(compareU64(5, 5), 0);
      expect(compareU64(4, 5), -1);
    });
  });
}
