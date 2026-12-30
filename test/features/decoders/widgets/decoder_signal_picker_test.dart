// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_a11y/crux_a11y_testing.dart' show AnnouncementRecorder;
import 'package:crux_material/crux_material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/signal_binding.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/decoders/widgets/decoder_config_section.dart';
import 'package:wavecrux/features/decoders/widgets/decoder_signal_picker_dialog.dart';
import 'package:wavecrux/features/viewer/providers/inspector_providers.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

import '../../../helpers/inspector_test_host.dart';

const _uartDef = DecoderDefinition(
  id: 'uart_test',
  displayName: 'UART',
  description: 'UART',
  requiredSignals: [SignalBinding(name: 'rx', description: 'Receive')],
);

const _spiDef = DecoderDefinition(
  id: 'spi',
  displayName: 'SPI',
  description: 'SPI',
  requiredSignals: [SignalBinding(name: 'sclk', description: 'Clock')],
  optionalSignals: [SignalBinding(name: 'cs', description: 'Chip Select')],
);

const _spiWidthDef = DecoderDefinition(
  id: 'spi',
  displayName: 'SPI',
  description: 'SPI',
  requiredSignals: [
    SignalBinding(name: 'sclk', description: 'Clock', bitWidth: 1),
  ],
);

/// A PCIe-sized bench: 1,200 signals spread over 40 scopes, five of which are
/// `rx_d*` lanes in one scope and one of which hides `rx_d` in a middle path
/// segment only.
Map<String, Variable> _bench() => inspectorTestSignals([
  for (var i = 0; i < 1200; i++)
    inspectorTestVar('tb.pcie.u${i % 40}.sig$i', ref: 's$i'),
  for (var i = 0; i < 5; i++) inspectorTestVar('tb.link.rx_data$i', ref: 'r$i'),
  inspectorTestVar('tb.rx_dbg.clk', ref: 'mid'),
]);

final Finder _field = find.byKey(
  const ValueKey<String>('decoderSignalPickerField'),
);
final Finder _dialog = find.byType(DecoderSignalPickerDialog);

L10N _l10n(WidgetTester tester) =>
    L10N.of(tester.element(find.byType(DecoderConfigSection)));

/// The signal paths the open picker currently draws.
List<String> _rows(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(of: _dialog, matching: find.byType(Text)),
    )
    .map((t) => t.data ?? '')
    .where((s) => s.startsWith('tb.'))
    .toList();

Future<void> _openPicker(WidgetTester tester, {int index = 0}) async {
  final placeholder = find.text(_l10n(tester).decoderConfigSelectSignal);
  final trigger = placeholder.evaluate().isNotEmpty
      ? placeholder.at(index)
      : find.byType(DecoderConfigSection);
  await tester.tap(trigger);
  await tester.pumpAndSettle();
  expect(_dialog, findsOneWidget);
}

Future<void> _type(WidgetTester tester, String text) async {
  await tester.enterText(_field, text);
  await tester.pumpAndSettle();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

Future<void> _pumpNew(
  WidgetTester tester,
  DecoderDefinition def,
  Map<String, Variable> signals,
) async {
  registerInspectorTestDecoder(def);
  final container = await pumpInspectorHost(tester, signals: signals);
  await startNewDecoder(tester, container, def);
}

void main() {
  group('decoderSignalPickerRows', () {
    const signals = [
      DecoderSignalChoice(path: 'a.one'),
      DecoderSignalChoice(path: 'b.TWO'),
      DecoderSignalChoice(path: 'c.one_two'),
    ];

    test('an empty query lists None, the current binding, then the rest', () {
      final rows = decoderSignalPickerRows(
        signals,
        '',
        noneRow: true,
        current: 'b.TWO',
      );
      expect(rows.map((r) => r?.path), [null, 'b.TWO', 'a.one', 'c.one_two']);
    });

    test('a required binding has no None row', () {
      final rows = decoderSignalPickerRows(signals, '', noneRow: false);
      expect(rows.map((r) => r?.path), ['a.one', 'b.TWO', 'c.one_two']);
    });

    test('a current binding the list lacks is still listed first', () {
      final rows = decoderSignalPickerRows(
        signals,
        '',
        noneRow: false,
        current: 'stale_ref',
      );
      expect(rows.first?.path, 'stale_ref');
      expect(rows, hasLength(4));
    });

    test('a query keeps case-insensitive substring matches in path order', () {
      final rows = decoderSignalPickerRows(
        signals,
        ' TWO ',
        noneRow: true,
        current: 'a.one',
      );
      expect(rows.map((r) => r?.path), ['b.TWO', 'c.one_two']);
    });
  });

  group('the picker in the decoder configuration', () {
    testWidgets('typing rx_d narrows 1,200 signals to the matches', (
      tester,
    ) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      expect(_rows(tester).length, lessThan(20));
      await _type(tester, 'rx_d');
      expect(_rows(tester), [
        'tb.link.rx_data0',
        'tb.link.rx_data1',
        'tb.link.rx_data2',
        'tb.link.rx_data3',
        'tb.link.rx_data4',
        'tb.rx_dbg.clk',
      ]);
    });

    testWidgets('a match in a middle segment of the path counts', (
      tester,
    ) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'pcie.u7.sig');
      final rows = _rows(tester);
      expect(rows, isNotEmpty);
      expect(rows.every((r) => r.contains('pcie.u7.sig')), isTrue);
      expect(rows.first, 'tb.pcie.u7.sig1007');
    });

    testWidgets('matching ignores case', (tester) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'RX_DATA3');
      expect(_rows(tester), ['tb.link.rx_data3']);
    });

    testWidgets('a query with no match says so', (tester) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'no_such_signal');
      expect(_rows(tester), isEmpty);
      expect(
        find.text(_l10n(tester).decoderConfigSignalNoMatch),
        findsOneWidget,
      );
    });

    testWidgets('Enter picks the first match', (tester) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'rx_d');
      await _key(tester, LogicalKeyboardKey.enter);
      expect(_dialog, findsNothing);
      expect(find.text('tb.link.rx_data0'), findsOneWidget);
    });

    testWidgets('Down then Enter picks the second match', (tester) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'rx_d');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await _key(tester, LogicalKeyboardKey.enter);
      expect(find.text('tb.link.rx_data1'), findsOneWidget);
    });

    testWidgets('Escape keeps the old value', (tester) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'rx_data2');
      await _key(tester, LogicalKeyboardKey.enter);
      expect(find.text('tb.link.rx_data2'), findsOneWidget);

      await tester.tap(find.text('tb.link.rx_data2'));
      await tester.pumpAndSettle();
      expect(_dialog, findsOneWidget);
      await _type(tester, 'rx_data4');
      await _key(tester, LogicalKeyboardKey.escape);
      expect(_dialog, findsNothing);
      expect(find.text('tb.link.rx_data2'), findsOneWidget);
      expect(find.text('tb.link.rx_data4'), findsNothing);
    });

    testWidgets('the current binding is listed first, and Enter keeps it', (
      tester,
    ) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'rx_data3');
      await _key(tester, LogicalKeyboardKey.enter);

      await tester.tap(find.text('tb.link.rx_data3'));
      await tester.pumpAndSettle();
      expect(_rows(tester).first, 'tb.link.rx_data3');
      await _key(tester, LogicalKeyboardKey.enter);
      expect(find.text('tb.link.rx_data3'), findsOneWidget);
    });

    testWidgets('an optional binding offers None and can be cleared', (
      tester,
    ) async {
      await _pumpNew(tester, _spiDef, _bench());
      final none = _l10n(tester).decoderConfigSignalNone;
      // sclk is required, cs is the second field.
      await _openPicker(tester, index: 1);
      expect(find.text(none), findsOneWidget);
      await _type(tester, 'rx_data1');
      await _key(tester, LogicalKeyboardKey.enter);
      expect(find.text('tb.link.rx_data1'), findsOneWidget);

      await tester.tap(find.text('tb.link.rx_data1'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: _dialog, matching: find.text(none)));
      await tester.pumpAndSettle();
      expect(_dialog, findsNothing);
      expect(find.text('tb.link.rx_data1'), findsNothing);
    });

    testWidgets('a required binding has no None row', (tester) async {
      await _pumpNew(tester, _spiDef, _bench());
      await _openPicker(tester);
      expect(find.text(_l10n(tester).decoderConfigSignalNone), findsNothing);
    });

    testWidgets('the width filter still hides signals of the wrong width', (
      tester,
    ) async {
      await _pumpNew(
        tester,
        _spiWidthDef,
        inspectorTestSignals([
          inspectorTestVar('tb.clk'),
          inspectorTestVar('tb.bus_clk', bitWidth: 8),
        ]),
      );
      await _openPicker(tester);
      expect(_rows(tester), ['tb.clk']);
      await _type(tester, 'bus');
      expect(_rows(tester), isEmpty);
    });

    testWidgets('a binding the trace no longer has stays listed first', (
      tester,
    ) async {
      registerInspectorTestDecoder(_uartDef);
      final container = await pumpInspectorHost(tester, signals: _bench());
      final id = container
          .read(activeDecodersProvider.notifier)
          .addDecoder(
            _uartDef.id,
            const DecoderConfig(signalBindings: {'rx': 'stale_ref'}),
          );
      container
          .read(inspectedObjectProvider.notifier)
          .select(InspectedDecoder(id));
      await tester.pumpAndSettle();
      await tester.tap(find.text('stale_ref'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: _dialog, matching: find.text('stale_ref')),
        findsOneWidget,
      );
    });

    testWidgets('Tab from the field skips the rows, so Enter and Space agree', (
      tester,
    ) async {
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'rx_d');
      await _key(tester, LogicalKeyboardKey.tab);
      final focused = FocusManager.instance.primaryFocus!;
      final rowInk = find.ancestor(
        of: find.text('tb.link.rx_data0'),
        matching: find.byType(InkWell),
      );
      expect(tester.widget<InkWell>(rowInk).canRequestFocus, isFalse);
      expect(focused.context, isNotNull);
      await _key(tester, LogicalKeyboardKey.enter);
      // Tab lands on Cancel, not on a row: Enter cancels and binds nothing.
      expect(_dialog, findsNothing);
      expect(find.text('tb.link.rx_data0'), findsNothing);
    });

    testWidgets('arrowing and typing are announced', (tester) async {
      final recorder = AnnouncementRecorder.attach(tester);
      await _pumpNew(tester, _uartDef, _bench());
      await _openPicker(tester);
      await _type(tester, 'rx_d');
      expect(recorder.messages.last, '6 signals');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(recorder.messages.last, 'tb.link.rx_data1');
      await _type(tester, 'no_such_signal');
      expect(recorder.messages.last, _l10n(tester).decoderConfigSignalNoMatch);
    });
  });
}
