// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';

import '../../../helpers/cxp_test_overrides.dart';
import '../../../helpers/fake_waveform_data_source.dart';
import '../../../helpers/product_telemetry_config.dart';

/// A peer's `request_highlight` reaches an array element by the name the
/// dump gives it (wavecrux#132, wavecrux#139): Icarus' escaped word
/// `\mem[0]` and Verilator's `cam_dphy_dat[0]` under its scope, as the
/// waveform reader now names them. A netlist or an editor names the escaped
/// word without its `\` (`mem[0]`), and that reaches it too.
void main() {
  Variable v(String name, String scopePath, String ref, int width) => Variable(
    name: name,
    varType: VarType.reg,
    direction: VarDirection.unknown,
    signalRef: ref,
    scopePath: scopePath,
    bitWidth: width,
  );

  final source = FakeWaveformDataSource(
    scopes: [
      Scope(
        name: 'top',
        path: 'top',
        type: ScopeType.module,
        variables: [
          v('memory', 'top', '1', 8),
          v(r'\mem[0]', 'top', '0', 8),
        ],
        childScopes: [
          Scope(
            name: 'cam_dphy_dat',
            path: 'top.cam_dphy_dat',
            type: ScopeType.module,
            variables: [
              v('cam_dphy_dat[0]', 'top.cam_dphy_dat', '5', 2),
              v('cam_dphy_dat[1]', 'top.cam_dphy_dat', '6', 2),
            ],
          ),
        ],
      ),
    ],
  );

  Future<(bool, Set<String>)> highlight(String path) async {
    final container = ProviderContainer(
      overrides: [
        ...cxpTestOverrides,
        productTelemetryConfig,
        waveformSourceProvider.overrideWith(
          () => _PreloadedSourceNotifier(source),
        ),
      ],
    );
    addTearDown(container.dispose);
    final result = await dispatchCxpHighlight(
      container.read(_refProvider),
      ElementId(kind: ElementKind.signal, path: path),
    );
    return (result.honored, container.read(selectedVariablesProvider));
  }

  test('the full path of an element in its scope', () async {
    final (honored, selected) = await highlight(
      'top.cam_dphy_dat.cam_dphy_dat[1]',
    );
    expect(honored, isTrue);
    expect(selected, {'top.cam_dphy_dat.cam_dphy_dat[1]'});
  });

  test('an escaped word by the path the dump writes', () async {
    final (honored, selected) = await highlight(r'top.\mem[0]');
    expect(honored, isTrue);
    expect(selected, {r'top.\mem[0]'});
  });

  test(r'an escaped word by its name without the \', () async {
    final (honored, selected) = await highlight('design.mem[0]');
    expect(honored, isTrue);
    expect(selected, {r'top.\mem[0]'});
  });

  test('a name that is only a prefix of an element is not one', () async {
    final (honored, _) = await highlight('top.mem');
    expect(honored, isFalse);
  });
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

class _PreloadedSourceNotifier extends WaveformSourceNotifier {
  _PreloadedSourceNotifier(this._source);
  final FakeWaveformDataSource _source;
  @override
  AsyncValue<FakeWaveformDataSource> build() => AsyncData(_source);
}
