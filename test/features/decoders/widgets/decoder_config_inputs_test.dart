// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The Inspector's Inputs section, for a decoder that reads another decoder's
// output: which rows each input offers, the required-input rule on Add, and
// the preselection of the one row that fits.

import 'package:crux_dock/crux_dock.dart';
import 'package:crux_ide_layout/crux_ide_layout.dart'
    show CruxButton, CruxButtonVariant, CruxPopUpButton;
import 'package:crux_ide_layout/crux_ide_layout_testing.dart';
import 'package:crux_material/crux_material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/decoders/widgets/decoder_config_section.dart';
import 'package:wavecrux/features/decoders/widgets/decoder_list_entry.dart';
import 'package:wavecrux/features/viewer/providers/inspector_providers.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

import '../../../helpers/inspector_test_host.dart';

const _fields = [StreamField(name: 'value', type: StreamFieldType.u64)];

const _out = StreamOutputSpec(
  name: 'out',
  stream: 'test.counter',
  version: 1,
  fields: _fields,
);

const _producer = DecoderDefinition(
  id: 'ui_producer',
  displayName: 'Producer',
  description: 'Produces test.counter',
  requiredSignals: [],
  outputs: [_out],
);

const _other = DecoderDefinition(
  id: 'ui_other',
  displayName: 'Other',
  description: 'Produces a stream nothing here reads',
  requiredSignals: [],
  outputs: [
    StreamOutputSpec(
      name: 'out',
      stream: 'test.other',
      version: 1,
      fields: _fields,
    ),
  ],
);

const _relay = DecoderDefinition(
  id: 'ui_relay',
  displayName: 'Relay',
  description: 'Reads and produces test.counter',
  requiredSignals: [],
  inputs: [
    StreamInputSpec(
      name: 'in',
      stream: 'test.counter',
      version: 1,
      fields: _fields,
    ),
  ],
  outputs: [_out],
);

const _reader = DecoderDefinition(
  id: 'ui_reader',
  displayName: 'Reader',
  description: 'Reads test.counter on a (required) and b (optional)',
  requiredSignals: [],
  inputs: [
    StreamInputSpec(
      name: 'a',
      stream: 'test.counter',
      version: 1,
      displayName: 'Primary',
      fields: _fields,
    ),
    StreamInputSpec(
      name: 'b',
      stream: 'test.counter',
      version: 1,
      optional: true,
      fields: _fields,
    ),
  ],
);

DecoderInputRef _ref(String decoderId, int n) =>
    DecoderInputRef(decoderId: decoderId, instanceNumber: n, output: 'out');

L10N _l10n(WidgetTester tester) =>
    L10N.of(tester.element(find.byType(DecoderConfigSection)));

Finder _input(String name) => find.descendant(
  of: find.byKey(ValueKey<String>('decoderInput-$name')),
  matching: find.byType(CruxPopUpButton<DecoderInputRef?>),
);

CruxPopUpButton<DecoderInputRef?> _popUp(WidgetTester tester, String name) =>
    tester.widget<CruxPopUpButton<DecoderInputRef?>>(_input(name));

List<String> _labels(WidgetTester tester, String name) => [
  for (final item in _popUp(tester, name).items) item.label,
];

Finder get _apply => find.descendant(
  of: find.byType(CruxInspectorApplyBar),
  matching: find.byWidgetPredicate(
    (w) => w is CruxButton && w.variant == CruxButtonVariant.primary,
  ),
);

void _registerAll() => const [_producer, _other, _relay, _reader].forEach(
  registerInspectorTestDecoder,
);

void main() {
  testWidgets('an input lists only the compatible rows that do not read '
      'this decoder', (tester) async {
    _registerAll();
    final container = await pumpInspectorHost(tester);
    final n = container.read(activeDecodersProvider.notifier)
      ..addDecoder('ui_producer', const DecoderConfig(signalBindings: {}))
      ..addDecoder('ui_other', const DecoderConfig(signalBindings: {}));
    final relay1 = n.addDecoder(
      'ui_relay',
      DecoderConfig(
        signalBindings: const {},
        inputs: {'in': _ref('ui_producer', 1)},
      ),
    );
    n.addDecoder(
      'ui_relay',
      DecoderConfig(
        signalBindings: const {},
        inputs: {'in': _ref('ui_relay', 1)},
      ),
    );
    container
        .read(inspectedObjectProvider.notifier)
        .select(InspectedDecoder(relay1));
    await tester.pumpAndSettle();

    final l10n = _l10n(tester);
    expect(find.text(l10n.decoderConfigInputsSection), findsOneWidget);
    // A reader declares no signals: no Signal Bindings, no Auto-bind.
    expect(find.text(l10n.decoderConfigSignalBindingsSection), findsNothing);
    expect(findCruxButton(l10n.decoderConfigAutoBindButton), findsNothing);
    // Producer #1 only: Other #1 is another stream, Relay #1 is this
    // decoder, Relay #2 reads it. Required, so no None.
    expect(_labels(tester, 'in'), [l10n.decoderInstanceLabel('Producer', 1)]);
    expect(_popUp(tester, 'in').value, _ref('ui_producer', 1));
  });

  testWidgets('Add is refused until every required input is chosen', (
    tester,
  ) async {
    _registerAll();
    final container = await pumpInspectorHost(tester);
    container.read(activeDecodersProvider.notifier)
      ..addDecoder('ui_producer', const DecoderConfig(signalBindings: {}))
      ..addDecoder('ui_producer', const DecoderConfig(signalBindings: {}));
    await startNewDecoder(tester, container, _reader);
    final l10n = _l10n(tester);

    // Two producers fit, so nothing is preselected.
    expect(_popUp(tester, 'a').value, isNull);
    expect(_labels(tester, 'a'), [
      l10n.decoderInstanceLabel('Producer', 1),
      l10n.decoderInstanceLabel('Producer', 2),
    ]);
    // The optional input offers None first.
    expect(_labels(tester, 'b').first, l10n.decoderConfigInputNone);
    expect(find.text('Primary'), findsOneWidget);

    await tester.tap(_apply);
    await tester.pumpAndSettle();
    expect(find.text(l10n.decoderConfigInputRequiredError), findsOneWidget);
    expect(container.read(activeDecodersProvider), hasLength(2));

    _popUp(tester, 'a').onChanged!(_ref('ui_producer', 2));
    await tester.pumpAndSettle();
    await tester.tap(_apply);
    await tester.pumpAndSettle();
    final added = container.read(activeDecodersProvider).last;
    expect(added.decoderId, 'ui_reader');
    expect(added.config.inputs, {'a': _ref('ui_producer', 2)});
  });

  group('the row status line', () {
    final l10n = lookupL10N(const Locale('en'));
    ActiveDecoder reader(
      String decoderId,
      DecoderInputStatus status, [
      String? input,
    ]) => ActiveDecoder(
      id: 'decoder_0',
      decoderId: decoderId,
      instanceNumber: 1,
      config: const DecoderConfig(signalBindings: {}),
      inputStatus: status,
      inputStatusInput: input,
    );

    test('none and ok say nothing', () {
      for (final s in [DecoderInputStatus.none, DecoderInputStatus.ok]) {
        expect(decoderInputStatusLine(l10n, reader('x', s), _reader), isNull);
      }
    });

    test('every other status has its sentence; with several inputs the '
        'input is named, by its display name when it has one', () {
      expect(
        decoderInputStatusLine(
          l10n,
          reader('ui_relay', DecoderInputStatus.failed, 'in'),
          _relay,
        ),
        'Its input decoder stopped with an error, so nothing was decoded',
      );
      expect(
        decoderInputStatusLine(
          l10n,
          reader('ui_reader', DecoderInputStatus.unbound, 'a'),
          _reader,
        ),
        'Primary: No input decoder chosen',
      );
      expect(
        decoderInputStatusLine(
          l10n,
          reader('ui_reader', DecoderInputStatus.withheld, 'b'),
          _reader,
        ),
        'b: Its input decoder is not licensed on this seat',
      );
      final sentences = {
        for (final s in DecoderInputStatus.values)
          if (s != DecoderInputStatus.none && s != DecoderInputStatus.ok)
            decoderInputStatusLine(l10n, reader('ui_relay', s, 'in'), _relay),
      };
      expect(sentences, hasLength(DecoderInputStatus.values.length - 2));
    });
  });

  testWidgets('a required input with exactly one row that fits is '
      'preselected on a new decoder', (tester) async {
    _registerAll();
    final container = await pumpInspectorHost(tester);
    container.read(activeDecodersProvider.notifier)
      ..addDecoder('ui_producer', const DecoderConfig(signalBindings: {}))
      ..addDecoder('ui_other', const DecoderConfig(signalBindings: {}));
    await startNewDecoder(tester, container, _reader);

    expect(_popUp(tester, 'a').value, _ref('ui_producer', 1));
    // The optional input is left at None.
    expect(_popUp(tester, 'b').value, isNull);

    await tester.tap(_apply);
    await tester.pumpAndSettle();
    expect(container.read(activeDecodersProvider).last.config.inputs, {
      'a': _ref('ui_producer', 1),
    });
  });
}
