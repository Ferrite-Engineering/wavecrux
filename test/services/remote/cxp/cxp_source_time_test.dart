// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

@TestOn('vm')
library;

import 'dart:io';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpHandlerResult;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/waveform/wellen_provider.dart';

import '../../../helpers/in_memory_workspace_service.dart';
import '../../../helpers/product_telemetry_config.dart';
import '../../../helpers/wellen_ffi_library_gate.dart';

/// **A time on a trace opened as a `source` (CXP §9.3.3, rev. 17).**
///
/// SimCrux's Open in WaveCrux sends one `request_highlight` whose element is
/// the simulation dump as a `source` and whose `time` is the failure time the
/// test's message names (`trap at 220 ns`). The trace opens in its own tab and
/// the primary cursor of that tab goes to the time, converted, rounded and
/// clamped as for a signal; a coordinate on the same message wins the cursor.
///
/// Every expected tick is derived by hand from the trace text below and the
/// §9.3.3 rule (a value with a unit is converted to the trace's timescale): the
/// dumps declare `$timescale 1ns`, so `220ns` is tick 220, and the last sample
/// is `#500`, so the trace ends at tick 500. Drives the production entry point
/// [dispatchCxpHighlight] over the real workspace, tab container manager and
/// the native reader the app opens files with.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!requireWellenFfiLibrary('Source time hand-off')) return;

  late Directory dir;
  late String dump;
  late String untimed;
  late String rtl;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('cxp_source_time_');
    dump = (File(p.join(dir.path, 'tb.vcd'))..writeAsStringSync(_dump)).path;
    untimed = (File(
      p.join(dir.path, 'untimed.vcd'),
    )..writeAsStringSync(_untimedDump)).path;
    rtl = (File(
      p.join(dir.path, 'cpu.sv'),
    )..writeAsStringSync('module cpu; endmodule\n')).path;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  final handshake = p.join(
    Directory.current.path,
    'test',
    'fixtures',
    'formal',
    'captured',
    'sby/handshake_imm/captured/prove_bug/engine_0/trace.vcd',
  );

  testWidgets('the cursor of the opened tab goes to the time: 220ns on a 1 ns '
      'trace is tick 220', (tester) async {
    final harness = await _handOff(tester, [
      _Highlight(dump, time: CxpTime.parse('220ns')),
    ]);
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, isNull);
    expect(harness.openTabCount, 1, reason: 'the hand-off opened the trace');
    expect(harness.cursorTime, 220);
  });

  testWidgets('a time in another unit is converted, rounding half a tick up', (
    tester,
  ) async {
    // 0.2205 us is 220.5 ns: half a tick on a 1 ns trace rounds up to 221.
    final harness = await _handOff(tester, [
      _Highlight(dump, time: CxpTime.parse('0.2205us')),
    ]);
    expect(harness.result.reason, isNull);
    expect(harness.cursorTime, 221);
  });

  testWidgets('crux.time_ps on the source is honoured the same way', (
    tester,
  ) async {
    final harness = await _handOff(tester, [
      _Highlight(dump, metadata: const {'crux.time_ps': 220000}),
    ]);
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, isNull);
    expect(harness.cursorTime, 220);
  });

  testWidgets('past the end of the trace it is clamped to the end, and the '
      'ack says so', (tester) async {
    final harness = await _handOff(tester, [
      _Highlight(dump, time: CxpTime.parse('9us')),
    ]);
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, contains('nearest end'));
    expect(harness.cursorTime, 500);
  });

  testWidgets('a trace that declares no timescale is still opened; the time '
      'is not applied and the ack says why', (tester) async {
    final harness = await _handOff(tester, [
      _Highlight(untimed, time: CxpTime.parse('220ns')),
    ]);
    expect(harness.result.honored, isTrue);
    expect(harness.result.reason, contains('no timescale'));
    expect(harness.openTabCount, 1);
    expect(harness.cursorTime, isNull);
  });

  testWidgets('a coordinate on the same message wins the cursor', (
    tester,
  ) async {
    // The handshake trace declares 1 ns; 20ns alone would be tick 20, and
    // formal step 6 is the sample at time 60 (smt_step 6 in the file).
    final harness = await _handOff(tester, [
      _Highlight(
        handshake,
        time: CxpTime.parse('20ns'),
        coordinate: CxpStreamCoordinate(
          streamId: CxpStreamCoordinate.formalTraceStepStreamId,
          sequenceIndex: 6,
          attributes: const <String, String>{
            CxpStreamCoordinate.formalVerdictAttribute: 'FAIL',
            CxpStreamCoordinate.formalPropertyKindAttribute: 'assert',
          },
        ),
      ),
    ]);
    expect(harness.result.honored, isTrue);
    expect(harness.cursorTime, 60);
  });

  testWidgets('a trace already open is brought forward and the time lands in '
      'its tab', (tester) async {
    final harness = await _handOff(tester, [
      _Highlight(dump),
      _Highlight(dump, time: CxpTime.parse('300ns')),
    ]);
    expect(harness.result.honored, isTrue);
    expect(harness.openTabCount, 1, reason: 'not opened a second time');
    expect(harness.cursorTime, 300);
  });

  testWidgets('without a time the trace opens and the cursor is not placed', (
    tester,
  ) async {
    final harness = await _handOff(tester, [_Highlight(dump)]);
    expect(harness.result, CruxCxpHandlerResult.ok);
    expect(harness.cursorTime, isNull);
  });

  testWidgets('a source that is not a trace ignores the time: nothing opens '
      'and no cursor is made', (tester) async {
    final harness = await _handOff(tester, [
      _Highlight(rtl, time: CxpTime.parse('220ns')),
    ]);
    expect(harness.result.honored, isFalse);
    expect(harness.result.reason, contains('request_open_source'));
    expect(harness.openTabCount, 0);
  });
}

/// One `request_highlight` of [path] as a `source`.
class _Highlight {
  const _Highlight(
    this.path, {
    this.time,
    this.metadata = const <String, Object?>{},
    this.coordinate,
  });

  final String path;
  final CxpTime? time;
  final Map<String, Object?> metadata;
  final CxpStreamCoordinate? coordinate;
}

/// What the hand-off produced: the last request's reply and the active tab.
class _Harness {
  _Harness(this.result, this.tab, this.root);

  final CruxCxpHandlerResult result;
  final ProviderContainer tab;
  final ProviderContainer root;

  int get openTabCount => root.read(tabListProvider).length;

  /// The primary cursor in [tab]. Read through a subscription kept until the
  /// container goes, so the read schedules no disposal in the fake zone.
  int? get cursorTime =>
      tab.listen(cursorStateProvider, (_, _) {}).read().primaryCursorTime;
}

/// Sends each of [requests] in turn through [dispatchCxpHighlight].
Future<_Harness> _handOff(
  WidgetTester tester,
  List<_Highlight> requests,
) async {
  final tcm = TabContainerManager(
    extraTabOverrides: [
      waveformSourceProvider.overrideWith(_NativeTraceSourceNotifier.new),
    ],
  );
  final root = ProviderContainer(
    overrides: [
      productTelemetryConfig,
      ...testWorkspaceOverrides(),
      tabContainerManagerProvider.overrideWithValue(tcm),
    ],
  );
  tcm.init(root);
  addTearDown(() {
    tcm.dispose();
    root.dispose();
  });
  final result = await tester.runAsync(() async {
    late CruxCxpHandlerResult last;
    for (final request in requests) {
      last = await dispatchCxpHighlight(
        root.read(_refProvider),
        ElementId(kind: ElementKind.source, path: request.path),
        request.metadata,
        request.coordinate,
        request.time,
      );
    }
    await root.wavecruxWorkspace.flushPendingSave();
    return last;
  });
  return _Harness(
    result!,
    tcm.containerFor(root.read(activeTabIdProvider)),
    root,
  );
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

/// A per-tab source notifier that opens the trace with the native reader the
/// app uses.
class _NativeTraceSourceNotifier extends WaveformSourceNotifier {
  @override
  AsyncValue<WaveformDataSource?> build() =>
      const AsyncData<WaveformDataSource?>(null);

  @override
  Future<void> openFile(String path, {bool preserveDecoders = false}) async {
    currentFilePath = path;
    final source = WellenProvider();
    await source.openFile(path);
    addTearDown(source.close);
    state = AsyncData(source);
  }
}

/// A 1 ns dump whose samples include tick 220 and end at tick 500.
const String _dump = r'''
$timescale 1ns $end
$scope module tb $end
$var wire 1 ! trap $end
$var wire 8 " pc $end
$upscope $end
$enddefinitions $end
#0
0!
b00000000 "
#100
b00000100 "
#220
1!
#300
b00001000 "
#500
0!
''';

/// The same dump with no `$timescale`: a value with a unit cannot be placed.
const String _untimedDump = r'''
$scope module tb $end
$var wire 1 ! trap $end
$upscope $end
$enddefinitions $end
#0
0!
#220
1!
#500
0!
''';
