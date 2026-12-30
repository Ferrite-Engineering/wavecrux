// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Opening a file in a tab that already shows one keeps the tab's Stage, with
// every binding re-resolved by its hierarchical path in the new file.
//
// A binding holds a backend-local signal ref, and wellen numbers refs by
// declaration order, so a ref from the old file names whatever signal the new
// file declared in that position. Keeping refs would bind a different signal
// without a word; dropping the Stage (what opening a file did before) loses
// the user's layout. These tests open real VCDs through the wellen FFI backend
// and check that bindings follow their paths, and that a path the new file
// lacks leaves its pin unbound and is reported.

import 'dart:convert';
import 'dart:io';

import 'package:crux_workspace/crux_workspace.dart' show CruxRecentStore;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/domain/models/stage_panel_config.dart';
import 'package:wavecrux/domain/models/stage_signal_binding.dart';
import 'package:wavecrux/domain/models/stage_workspace_state.dart';
import 'package:wavecrux/domain/models/workspace.dart';
import 'package:wavecrux/features/stage/providers/stage_workspace_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/unresolved_bindings_provider.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/recent_lists.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/services/session/binding_paths.dart';

import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// A Recent store that keeps nothing, so no test touches preferences.
class _NoRecentStore implements CruxRecentStore {
  const _NoRecentStore();

  @override
  Future<List<String>> load() async => const <String>[];

  @override
  Future<void> save(List<String> entries) async {}
}

class _FakeWorkspaceService extends Fake implements WorkspaceService {
  @override
  Future<String?> sidecarPathFor(
    String tabId, {
    String extension = '.json',
  }) async => null;
}

/// A VCD whose `top` scope declares [names] in order, each 1 bit wide.
String _vcd(List<String> names) {
  const codes = r'!"#$%&';
  final decls = [
    for (var i = 0; i < names.length; i++)
      '\$var wire 1 ${codes[i]} ${names[i]} \$end',
  ].join('\n');
  final zeros = [for (var i = 0; i < names.length; i++) '0${codes[i]}'];
  return '''
\$timescale 1 ns \$end
\$scope module top \$end
$decls
\$upscope \$end
\$enddefinitions \$end
#0
${zeros.join('\n')}
#10
''';
}

void main() {
  if (!requireWellenFfiLibrary('Stage kept across a file open')) return;

  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String firstPath;
  late String secondPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('wavecrux_stage_carry_');
    firstPath = p.join(dir.path, 'first.vcd');
    secondPath = p.join(dir.path, 'second.vcd');
    // first: a, b. second: z, a. The old ref of top.a is the position z
    // takes in the second file, so a kept ref would show z under pin a.
    await File(firstPath).writeAsString(_vcd(['a', 'b']));
    await File(secondPath).writeAsString(_vcd(['z', 'a']));
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException catch (_) {}
  });

  ProviderContainer container() {
    final c =
        ProviderContainer(
            overrides: <Override>[
              productTelemetryConfig,
              recentFiles.storeProvider.overrideWithValue(
                const _NoRecentStore(),
              ),
              tabIdProvider.overrideWithValue(TabId.generate()),
              workspaceServiceProvider.overrideWithValue(
                _FakeWorkspaceService(),
              ),
            ],
          )
          ..listen(waveformSourceProvider, (_, _) {})
          ..listen(stageWorkspaceProvider, (_, _) {})
          ..listen(unresolvedBindingsProvider, (_, _) {});
    addTearDown(() {
      c.read(waveformSourceProvider).value?.close();
      c.dispose();
    });
    return c;
  }

  String refOf(ProviderContainer c, String name) => c
      .read(waveformSourceProvider)
      .value!
      .findVariables(const SignalFilter())
      .singleWhere((v) => v.name == name)
      .signalRef;

  String nameOf(ProviderContainer c, String ref) => c
      .read(waveformSourceProvider)
      .value!
      .findVariables(const SignalFilter())
      .singleWhere((v) => v.signalRef == ref)
      .name;

  /// Opens the first file and binds a Stage widget's pins a and b to top.a
  /// and top.b, as the Bindings pane does (refs only, no saved path). Returns
  /// the refs bound.
  Future<({String a, String b})> openAndBind(ProviderContainer c) async {
    await c.read(waveformSourceProvider.notifier).openFile(firstPath);
    final refs = (a: refOf(c, 'a'), b: refOf(c, 'b'));
    c
        .read(stageWorkspaceProvider.notifier)
        .restoreFromSession(
          StageWorkspaceState(
            activePanelId: 'p',
            panels: [
              StagePanelConfig(
                id: 'p',
                name: 'Bench',
                instances: [
                  StageInstance(
                    id: 'i',
                    widgetId: 'led_strip',
                    label: 'Lights',
                    signalBindings: {
                      'a': StageSignalBinding(signalRef: refs.a),
                      'b': StageSignalBinding(signalRef: refs.b),
                    },
                  ),
                ],
              ),
            ],
          ),
        );
    return refs;
  }

  Map<String, StageSignalBinding> bindings(ProviderContainer c) => c
      .read(stageWorkspaceProvider)
      .panels
      .single
      .instances
      .single
      .signalBindings;

  /// The oracle: after the second file opened, the panel is still there,
  /// pin a is on the second file's top.a, pin b is unbound with its path kept,
  /// and the notice names the widget, the pin and the path.
  void expectCarried(ProviderContainer c) {
    final workspace = c.read(stageWorkspaceProvider);
    expect(workspace.panels, hasLength(1));
    expect(workspace.panels.single.name, 'Bench');
    expect(workspace.activePanelId, 'p');
    final b = bindings(c);
    expect(b['a']!.signalRef, refOf(c, 'a'));
    expect(b['a']!.signalPath, 'top.a');
    expect(b['b']!.signalRef, '');
    expect(b['b']!.signalPath, 'top.b');
    expect(c.read(unresolvedBindingsProvider), const [
      UnresolvedBinding(owner: 'Lights', slot: 'b', path: 'top.b'),
    ]);
  }

  test('opening another file keeps the Stage and re-resolves each binding by '
      'path', () async {
    final c = container();
    final old = await openAndBind(c);

    await c.read(waveformSourceProvider.notifier).openFile(secondPath);

    // Precondition: the old ref of top.a names another signal in the second
    // file, so a binding that kept its ref would be silently wrong.
    expect(nameOf(c, old.a), 'z');
    expect(refOf(c, 'a'), isNot(old.a));
    expectCarried(c);
  });

  test('a session saved after the open contains the Stage', () async {
    final c = container();
    await openAndBind(c);
    await c.read(waveformSourceProvider.notifier).openFile(secondPath);

    final sessionPath = p.join(dir.path, 'after.wavecrux');
    await c.read(sessionProvider.notifier).saveToPath(sessionPath);

    final doc =
        jsonDecode(await File(sessionPath).readAsString())
            as Map<String, dynamic>;
    final panels = (doc['stage'] as Map)['panels'] as List;
    expect(panels, hasLength(1));
    final instance =
        ((panels.single as Map)['instances'] as List).single as Map;
    final saved = instance['bindings'] as Map;
    expect(saved['a'], containsPair('path', 'top.a'));
    // The unbound pin keeps its path, so it binds again in a file that has it.
    expect(saved['b'], containsPair('path', 'top.b'));
  });

  test(
    'a pin left unbound binds again when a later file has its path',
    () async {
      final c = container();
      await openAndBind(c);
      await c.read(waveformSourceProvider.notifier).openFile(secondPath);
      expect(bindings(c)['b']!.signalRef, '');

      await c.read(waveformSourceProvider.notifier).openFile(firstPath);

      expect(bindings(c)['a']!.signalRef, refOf(c, 'a'));
      expect(bindings(c)['b']!.signalRef, refOf(c, 'b'));
      expect(c.read(unresolvedBindingsProvider), isEmpty);
    },
  );

  test(
    'a tab with no Stage opens a file with no Stage and no notice',
    () async {
      final c = container();
      await c.read(waveformSourceProvider.notifier).openFile(firstPath);
      await c.read(waveformSourceProvider.notifier).openFile(secondPath);
      expect(c.read(stageWorkspaceProvider).panels, isEmpty);
      expect(c.read(unresolvedBindingsProvider), isEmpty);
    },
  );

  test('closing the file still clears the Stage', () async {
    final c = container();
    await openAndBind(c);
    await c.read(waveformSourceProvider.notifier).close();
    expect(c.read(stageWorkspaceProvider).panels, isEmpty);
  });

  test('a session restore that opens a file restores its own Stage, not the '
      'one the tab showed', () async {
    // The session was saved from the second file with an empty Stage; the tab
    // then shows the first file with a bound Stage. Loading the session must
    // leave the session's (empty) Stage and no notice from the carried one.
    final saver = container();
    await saver.read(waveformSourceProvider.notifier).openFile(secondPath);
    final sessionPath = p.join(dir.path, 'empty_stage.wavecrux');
    await saver.read(sessionProvider.notifier).saveToPath(sessionPath);

    final c = container();
    await openAndBind(c);
    await c.read(sessionProvider.notifier).loadFromPath(sessionPath);

    expect(c.read(stageWorkspaceProvider).panels, isEmpty);
    expect(c.read(unresolvedBindingsProvider), isEmpty);
  });

  test('mutation proof: the oracle fails a Stage that kept its refs', () async {
    // The broken variant: carry the Stage across the open but keep each
    // binding's old ref. Pin a then shows z, pin b shows top.a, nothing is
    // reported, and the same oracle must reject it.
    final c = container();
    final old = await openAndBind(c);
    final kept = c.read(stageWorkspaceProvider);
    await c.read(waveformSourceProvider.notifier).openFile(secondPath);
    c.read(stageWorkspaceProvider.notifier).restoreFromSession(kept);
    c.read(unresolvedBindingsProvider.notifier).clear();

    expect(bindings(c)['a']!.signalRef, old.a);
    expect(() => expectCarried(c), throwsA(isA<TestFailure>()));
  });
}
