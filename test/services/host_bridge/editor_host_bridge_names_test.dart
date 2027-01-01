// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/app_settings.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/host_bridge/editor_host_bridge.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

import '../../helpers/cxp_test_overrides.dart';
import '../../helpers/fake_waveform_data_source.dart';
import '../../helpers/product_telemetry_config.dart';
import '../../helpers/wellen_ffi_library_gate.dart';
import '../../support/fake_host_bridge_transport.dart';

/// The two relayed-only commands behind the editor host's terminal links:
/// what a dotted name is, and revealing a scope in the signal tree.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Variable variable(String scope, String name) => Variable(
    name: name,
    varType: VarType.wire,
    direction: VarDirection.unknown,
    signalRef: 's_${scope}_$name',
    scopePath: scope,
    bitWidth: 1,
  );

  FakeWaveformDataSource fixture() => FakeWaveformDataSource(
    scopes: [
      Scope(
        name: 'top',
        path: 'top',
        type: ScopeType.module,
        variables: [
          variable('top', 'clk'),
          // A record: a variable and a scope under one name.
          variable('top', 'rec'),
          // Two wires under one path: neither can be picked by name.
          variable('top', 'twin'),
          const Variable(
            name: 'twin',
            varType: VarType.wire,
            direction: VarDirection.unknown,
            signalRef: 's_twin_other',
            scopePath: 'top',
            bitWidth: 1,
          ),
        ],
        childScopes: [
          Scope(
            name: 'rec',
            path: 'top.rec',
            type: ScopeType.module,
            variables: [variable('top.rec', 'x')],
          ),
          Scope(
            name: 'u',
            path: 'top.u',
            type: ScopeType.module,
            variables: [variable('top.u', 'q')],
          ),
        ],
      ),
    ],
    signals: const {},
  );

  ({ProviderContainer root, ProviderContainer tab}) makeContainers(
    WaveformDataSource? source,
  ) {
    final tcm = TabContainerManager(
      extraTabOverrides: <Override>[
        waveformSourceProvider.overrideWith(() => _SourceNotifier(source)),
      ],
    );
    final root = ProviderContainer(
      overrides: <Override>[
        ...cxpTestOverrides,
        productTelemetryConfig,
        appSettingsProvider.overrideWith(_FakeAppSettings.new),
        tabContainerManagerProvider.overrideWithValue(tcm),
        waveformSourceProvider.overrideWith(() => _SourceNotifier(null)),
      ],
    );
    tcm.init(root);
    addTearDown(() {
      tcm.dispose();
      root.dispose();
    });
    return (
      root: root,
      tab: tcm.containerFor(root.read(activeTabIdProvider)),
    );
  }

  /// Posts one WCP command frame and returns the result payload.
  Future<Map<String, Object?>> relay(
    ProviderContainer root,
    String command,
    Map<String, Object?> data,
  ) async {
    final transport = FakeHostBridgeTransport();
    final bridge = EditorHostBridge(
      ref: root.read(_refProvider),
      channel: transport,
    )..start();
    addTearDown(bridge.dispose);
    await bridge.handleFrame(<String, Object?>{
      'type': kHostBridgeCxpFrameType,
      'envelope': <String, Object?>{
        'cxp_version': cxpProtocolVersion,
        'message_id': 'n1',
        'from': 'vscode.host',
        'kind': kHostBridgeWcpCommandKind,
        'payload': <String, Object?>{'command': command, 'data': data},
      },
    });
    return <Map<String, Object?>>[
      for (final frame in transport.posted)
        if (frame['type'] == kHostBridgeCxpFrameType)
          if (CxpEnvelope.fromJson(frame['envelope']! as Map<String, Object?>)
              case final envelope
              when envelope.kind == kHostBridgeWcpResultKind)
            envelope.payload,
    ].single;
  }

  Map<String, Object?> namesOf(Map<String, Object?> payload) =>
      (payload['result']! as Map<String, Object?>)['names']!
          as Map<String, Object?>;

  test('the command names match the host side', () {
    // crux-vscode `packages/wavecrux/src/links/terminal-targets.ts`.
    expect(kHostBridgeLookupNamesCommand, 'wavecrux.lookupNames');
    expect(kHostBridgeRevealScopeCommand, 'wavecrux.revealScope');
    expect(kHostBridgeMaxLookupNames, 256);
  });

  group('lookupNames', () {
    test('says variable, scope or nothing', () async {
      final (:root, tab: _) = makeContainers(fixture());
      final payload = await relay(root, 'wavecrux.lookupNames', {
        'names': [
          'top.clk',
          'top.u',
          'top.u.q',
          'top.rec',
          'top.twin',
          'top.nope',
          'clk.top',
          7,
        ],
      });
      expect(payload['ok'], isTrue);
      expect(namesOf(payload), {
        'top.clk': 'variable',
        'top.u': 'scope',
        'top.u.q': 'variable',
        'top.rec': 'variable',
      });
    });

    test('is refused with no waveform, and over the bound', () async {
      final (root: none, tab: _) = makeContainers(null);
      final unloaded = await relay(none, 'wavecrux.lookupNames', {
        'names': ['top.clk'],
      });
      expect(unloaded['code'], 5);

      final (:root, tab: _) = makeContainers(fixture());
      final long = await relay(root, 'wavecrux.lookupNames', {
        'names': List<String>.filled(kHostBridgeMaxLookupNames + 1, 'a.b'),
      });
      expect(long['code'], 3);
      final bad = await relay(root, 'wavecrux.lookupNames', const {});
      expect(bad['code'], 3);
    });
  });

  group('revealScope', () {
    test('opens the tree, asks for the scope and adds no signal', () async {
      final (:root, :tab) = makeContainers(fixture());
      tab
          .read(panelLayoutProvider.notifier)
          .setSignalTreeVisible(visible: false);
      tab.read(selectedVariablesProvider.notifier).selectOnly('top.clk');

      final payload = await relay(root, 'wavecrux.revealScope', {
        'scope_path': 'top.u',
      });

      expect(payload['ok'], isTrue);
      expect(tab.read(revealedScopeProvider)?.path, 'top.u');
      expect(tab.read(panelLayoutProvider).signalTreeVisible, isTrue);
      expect(tab.read(panelLayoutProvider).leftDockTab, kLeftDockTabSignals);
      expect(tab.read(selectedVariablesProvider), isEmpty);
      expect(tab.read(signalGroupsProvider).signalCount, 0);
    });

    test('refuses a variable, an unknown name and an empty path', () async {
      final (:root, :tab) = makeContainers(fixture());
      for (final path in ['top.clk', 'top.nope']) {
        final payload = await relay(root, 'wavecrux.revealScope', {
          'scope_path': path,
        });
        expect(payload['code'], 6, reason: path);
      }
      final empty = await relay(root, 'wavecrux.revealScope', {
        'scope_path': '',
      });
      expect(empty['code'], 3);
      expect(tab.read(revealedScopeProvider), isNull);
    });
  });

  // An FST dump's hierarchy is compressed binary, which only the app reads.
  // The expected names are those the fixture's VCD twin declares
  // (`test/fixtures/vcd/deep_hierarchy.vcd`).
  group('an FST dump', () {
    if (!requireWellenFfiLibrary('names of an FST dump')) return;

    test('has its dotted names looked up, and no others', () async {
      final source = WellenProvider();
      await source.openFile('test/fixtures/fst/deep_hierarchy.fst');
      addTearDown(source.close);
      final (:root, tab: _) = makeContainers(source);

      final payload = await relay(root, 'wavecrux.lookupNames', {
        'names': [
          'top.cpu.alu.result',
          'top.mem.addr',
          'top.cpu.reg_file',
          'top.cpu.alu.nope',
          'top.alu.result',
        ],
      });

      expect(namesOf(payload), {
        'top.cpu.alu.result': 'variable',
        'top.mem.addr': 'variable',
        'top.cpu.reg_file': 'scope',
      });
    });
  });
}

final _refProvider = Provider<Ref>((ref) => ref);

class _FakeAppSettings extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async => const AppSettings();
}

class _SourceNotifier extends WaveformSourceNotifier {
  _SourceNotifier(this._source);
  final WaveformDataSource? _source;
  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}
