// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The color of a decoder row: its own, else the color of the signal row for
// its data signal, else its palette color. The expected values below are
// worked by hand from the rule as `decoderColorSourceRef` documents it, not
// read back from the code.

import 'package:crux_material/crux_material.dart' show Color;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/theme/wavecrux_colors.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/domain/models/signal_binding.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/features/decoders/constants/transaction_lane_constants.dart';
import 'package:wavecrux/features/decoders/providers/active_decoders_provider.dart';
import 'package:wavecrux/features/decoders/providers/decoder_row_colors_provider.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/collaboration/signal_identity_resolver.dart';
import 'package:wavecrux/services/decoders/uart_decoder.dart';

import '../../../helpers/product_telemetry_config.dart';

typedef _SourceRule =
    String? Function(ActiveDecoder decoder, DecoderDefinition? definition);

SignalBinding _b(String name) => SignalBinding(name: name, description: name);

DecoderDefinition _def(
  List<String> required, [
  List<String> optional = const [],
]) => DecoderDefinition(
  id: 'test',
  displayName: 'Test',
  description: 'test',
  requiredSignals: [for (final n in required) _b(n)],
  optionalSignals: [for (final n in optional) _b(n)],
);

ActiveDecoder _dec(
  Map<String, String> bindings, {
  String id = 'decoder_0',
  int? argb,
}) => ActiveDecoder(
  id: id,
  decoderId: 'test',
  config: DecoderConfig(signalBindings: bindings),
  instanceNumber: 1,
  argbColor: argb,
);

/// The hand-worked table: (what the case is, definition, bindings, the ref
/// the row should take its color from).
final List<(String, DecoderDefinition?, Map<String, String>, String?)> _table =
    [
      ('UART on tx only', _def(['tx'], ['rx', 'clk']), {'tx': 'TX'}, 'TX'),
      (
        'UART on rx only (tx unbound)',
        _def(['tx'], ['rx', 'clk']),
        {
          'tx': '',
          'rx': 'RX',
        },
        'RX',
      ),
      (
        'UART on both lines: no one data signal',
        _def(['tx'], ['rx']),
        {
          'tx': 'TX',
          'rx': 'RX',
        },
        null,
      ),
      (
        'a binding named data',
        _def(['clk', 'valid', 'data']),
        {
          'clk': 'C',
          'valid': 'V',
          'data': 'D',
        },
        'D',
      ),
      (
        'data wins over a *data binding that comes first',
        _def(['tdata', 'data']),
        {'tdata': 'T', 'data': 'D'},
        'D',
      ),
      (
        'a bus data line by suffix (PCIe tlp_data)',
        _def([
          'clk',
          'tlp_valid',
          'tlp_data',
        ]),
        {'clk': 'C', 'tlp_valid': 'V', 'tlp_data': 'TD'},
        'TD',
      ),
      (
        'the first *data in definition order (writedata before readdata)',
        _def([
          'clk',
          'writedata',
          'readdata',
        ]),
        {'readdata': 'R', 'writedata': 'W', 'clk': 'C'},
        'W',
      ),
      (
        'suffix match ignores case',
        _def(['clk', 'TDATA']),
        {
          'clk': 'C',
          'TDATA': 'T',
        },
        'T',
      ),
      (
        'an unbound data binding does not count',
        _def(['clk', 'data', 'sda']),
        {
          'clk': '',
          'data': '',
          'sda': 'S',
        },
        'S',
      ),
      (
        'several lines, none of them data: none',
        _def(['sclk', 'mosi']),
        {
          'sclk': 'C',
          'mosi': 'M',
        },
        null,
      ),
      ('nothing bound: none', _def(['tx']), {'tx': ''}, null),
      (
        'no definition (an unloaded plugin): bindings by name',
        null,
        {
          'b_data': 'B',
          'a_data': 'A',
        },
        'A',
      ),
      (
        'a binding outside the definition comes after it',
        _def(['wdata']),
        {
          'adata': 'A',
          'wdata': 'W',
        },
        'W',
      ),
    ];

/// Every row of [_table] that [rule] answers wrongly.
List<String> _faults(_SourceRule rule) => [
  for (final (name, def, bindings, expected) in _table)
    if (rule(_dec(bindings), def) != expected)
      '$name: ${rule(_dec(bindings), def)}, not $expected',
];

void main() {
  group('decoderColorSourceRef', () {
    test('answers every hand-worked case', () {
      expect(_faults(decoderColorSourceRef), isEmpty);
    });

    test('mutation proof: the table fails each broken variant of the '
        'rule', () {
      // Broken: the first *data binding even when one is named data.
      String? suffixFirst(ActiveDecoder d, DecoderDefinition? def) {
        final names = [
          ...?def?.requiredSignals.map((s) => s.name),
          ...?def?.optionalSignals.map((s) => s.name),
        ];
        for (final n in names) {
          final ref = d.config.signalBindings[n] ?? '';
          if (ref.isNotEmpty && n.toLowerCase().endsWith('data')) return ref;
        }
        return decoderColorSourceRef(d, def);
      }

      // Broken: no fallback to the only bound line.
      String? noSingle(ActiveDecoder d, DecoderDefinition? def) {
        final bound = d.config.signalBindings.entries
            .where((e) => e.value.isNotEmpty)
            .toList();
        final r = decoderColorSourceRef(d, def);
        return bound.length == 1 &&
                !bound.single.key.toLowerCase().endsWith('data')
            ? null
            : r;
      }

      // Broken: an unbound binding counts as bound.
      String? countsUnbound(ActiveDecoder d, DecoderDefinition? def) {
        if (d.config.signalBindings.containsKey('data')) {
          return d.config.signalBindings['data'];
        }
        return decoderColorSourceRef(d, def);
      }

      // Broken: always the first bound binding.
      String? firstBound(ActiveDecoder d, DecoderDefinition? def) {
        for (final e in d.config.signalBindings.entries) {
          if (e.value.isNotEmpty) return e.value;
        }
        return null;
      }

      for (final (name, broken) in <(String, _SourceRule)>[
        ('suffix before data', suffixFirst),
        ('no single-line fallback', noSingle),
        ('unbound counts', countsUnbound),
        ('first bound', firstBound),
      ]) {
        expect(_faults(broken), isNotEmpty, reason: name);
      }
    });
  });

  group('computeDecoderRowColors', () {
    final uart = _def(['tx'], ['rx']);
    DecoderDefinition? defOf(String _) => uart;
    const orange = 0xFFFF8800;
    const blue = 0xFF2255CC;

    SignalEntry row(String ref, {int? argb, String? id}) => SignalEntry.signal(
      id: id,
      signalRef: ref,
      displayName: ref,
      argbColor: argb,
    );

    test("a row inherits the color its data signal's row is drawn in", () {
      final colors = computeDecoderRowColors(
        decoders: [
          _dec({'tx': 'TX'}, id: 'd0'),
          _dec({'tx': '', 'rx': 'RX'}, id: 'd1'),
        ],
        entries: [
          row('TX', argb: orange),
          row('RX', argb: blue),
        ],
        definitionOf: defOf,
      );
      expect(colors, {'d0': const Color(orange), 'd1': const Color(blue)});
    });

    test("its own color wins over its signal's", () {
      final colors = computeDecoderRowColors(
        decoders: [
          _dec({'tx': 'TX'}, id: 'd0', argb: 0xFF00FF00),
        ],
        entries: [row('TX', argb: orange)],
        definitionOf: defOf,
      );
      expect(colors['d0'], const Color(0xFF00FF00));
    });

    test('with no data signal, or one not in the viewer, the palette color '
        'by position', () {
      final colors = computeDecoderRowColors(
        decoders: [
          _dec({'tx': 'TX', 'rx': 'RX'}, id: 'd0'),
          _dec({'tx': 'GONE'}, id: 'd1'),
        ],
        entries: [row('TX', argb: orange)],
        definitionOf: defOf,
      );
      expect(colors['d0'], transactionLanePalette[0]);
      expect(colors['d1'], transactionLanePalette[1]);
    });

    test('the first row of the signal in display order, inside a group too, '
        'is the one inherited from', () {
      final colors = computeDecoderRowColors(
        decoders: [
          _dec({'tx': 'TX'}, id: 'd0'),
        ],
        entries: [
          const SignalEntry.separator(),
          SignalEntry.group(
            groupName: 'g',
            collapsed: true,
            children: [row('TX', argb: blue)],
          ),
          row('TX', argb: orange),
        ],
        definitionOf: defOf,
      );
      expect(colors['d0'], const Color(blue));
    });

    test('a signal row with no stored color is inherited as it is drawn, in '
        'the default signal color', () {
      final colors = computeDecoderRowColors(
        decoders: [
          _dec({'tx': 'TX'}, id: 'd0'),
        ],
        entries: [row('TX')],
        definitionOf: defOf,
      );
      expect(colors['d0'], WavecruxColors.signalGreen);
    });
  });

  group('decoderRowColorsProvider', () {
    late ProviderContainer c;
    setUp(() {
      DecoderRegistry.instance.register(
        UartDecoder.decoderDefinition,
        UartDecoder.new,
      );
      c = ProviderContainer(overrides: [productTelemetryConfig]);
    });
    tearDown(() {
      c.dispose();
      DecoderRegistry.instance.clear();
    });

    ActiveDecodersNotifier decoders() =>
        c.read(activeDecodersProvider.notifier);
    SignalGroupsNotifier rows() => c.read(signalGroupsProvider.notifier);

    void showRows() => rows().restoreFromSession(
      SignalGroup(
        entries: [
          SignalEntry.signal(
            signalRef: 'TX',
            displayName: 'tx',
            argbColor: 0xFFFF8800,
          ),
          SignalEntry.signal(
            signalRef: 'RX',
            displayName: 'rx',
            argbColor: 0xFF2255CC,
          ),
        ],
      ),
    );

    test(
      "a decoder row follows a change to its data signal's color",
      () async {
        showRows();
        final id = decoders().addDecoder(
          'uart',
          const DecoderConfig(signalBindings: {'tx': 'TX'}),
        );
        final seen = <Color?>[];
        c.listen(
          decoderRowColorsProvider.select((m) => m[id]),
          (_, next) => seen.add(next),
          fireImmediately: true,
        );
        expect(seen, [const Color(0xFFFF8800)]);

        // A listener (the canvas, the row) hears the change without anyone
        // touching the decoder.
        rows().setSignalColor(0, const Color(0xFF00AA00));
        await Future<void>.delayed(Duration.zero);
        expect(seen, [const Color(0xFFFF8800), const Color(0xFF00AA00)]);
        expect(c.read(decoderRowColorsProvider)[id], const Color(0xFF00AA00));
      },
    );

    test("its own color wins, and a reset gives the row back its signal's "
        'color', () {
      showRows();
      final id = decoders().addDecoder(
        'uart',
        const DecoderConfig(signalBindings: {'tx': 'TX'}),
      );
      expect(decoders().setColor(id, 0xFF112233), isTrue);
      expect(c.read(decoderRowColorsProvider)[id], const Color(0xFF112233));
      // The signal changing no longer moves it.
      rows().setSignalColor(0, const Color(0xFF00AA00));
      expect(c.read(decoderRowColorsProvider)[id], const Color(0xFF112233));

      expect(decoders().setColor(id, null), isTrue);
      expect(c.read(activeDecodersProvider).single.argbColor, isNull);
      expect(c.read(decoderRowColorsProvider)[id], const Color(0xFF00AA00));
    });

    test('setColor on an unknown instance changes nothing', () {
      final id = decoders().addDecoder(
        'uart',
        const DecoderConfig(signalBindings: {'tx': 'TX'}),
      );
      final before = c.read(activeDecodersProvider);
      expect(decoders().setColor('decoder_99', 0xFF112233), isFalse);
      expect(identical(c.read(activeDecodersProvider), before), isTrue);
      expect(c.read(activeDecodersProvider).single.id, id);
    });

    test("the session snapshot and restore carry the row's own color", () {
      final id = decoders().addDecoder(
        'uart',
        const DecoderConfig(signalBindings: {'tx': 'TX'}),
      );
      decoders().setColor(id, 0xFF112233);
      final snap = decoders().snapshot();
      expect(snap.single.argbColor, 0xFF112233);

      decoders()
        ..clearAll()
        ..restoreDecoders(snap);
      expect(c.read(activeDecodersProvider).single.argbColor, 0xFF112233);
    });

    test("the collaboration recipe carries the row's own color both "
        'ways', () {
      final resolver = SignalIdentityResolver(
        pathToRef: const {'top.tx': 'TX'},
        refToPath: const {'TX': 'top.tx'},
      );
      final id = decoders().addDecoder(
        'uart',
        const DecoderConfig(signalBindings: {'tx': 'TX'}),
      );
      decoders().setColor(id, 0xFF112233);
      final recipe = decoders().toCompositionRecipe(resolver);
      expect(recipe.single.argbColor, 0xFF112233);

      decoders().applyCompositionRecipe([
        recipe.single,
        const PersistedDecoder(
          decoderId: 'uart',
          instanceNumber: 2,
          config: DecoderConfig(signalBindings: {'tx': 'top.tx'}),
        ),
      ], resolver);
      final mirrored = c.read(activeDecodersProvider);
      expect(mirrored[0].argbColor, 0xFF112233);
      expect(mirrored[1].argbColor, isNull);
    });
  });
}
