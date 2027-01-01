// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// LOCALE_SWEEP_EXEMPT: canvas data-path wiring test (which lanes go through
// tiles, which load whole, and when they repaint); the one message it
// asserts is looked up through L10N.

// The canvas over a DisplayWindowSource (the remote backend): a digital lane
// is drawn from what the source reduces for the view, asked for with
// ensureDisplay and never loaded whole; it stays as it was until the
// source's displayUpdates says its part arrived. An analog lane goes the same
// way with its reading when the source draws analog lanes (its tiles carry
// each column's min and max), and loads whole when it does not. A part that
// failed is said, with a Retry that asks again.

import 'dart:async';

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/display_format.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/signal_change.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/viewer/rendering/waveform_canvas_render_object.dart';
import 'package:wavecrux/features/viewer/rendering/waveform_lane_data.dart';
import 'package:wavecrux/features/viewer/widgets/waveform_canvas.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/value_format/analog_magnitude.dart';
import 'package:wavecrux/services/waveform/display_changes.dart';

import '../../../helpers/fake_waveform_data_source.dart';

/// What the fake source "reduced" for the digital lane: three changes.
const List<SignalChange> _reduced = [
  SignalChange(time: 0, value: '0011'),
  SignalChange(time: 20000, value: '0101'),
  SignalChange(time: 60000, value: '1111'),
];

const List<SignalChange> _analog = [
  SignalChange(time: 0, value: '0000'),
  SignalChange(time: 30000, value: '1000'),
  SignalChange(time: 70000, value: '0100'),
];

/// A [DisplayWindowSource] whose parts arrive (or fail) when the test says.
class _TileSource extends FakeWaveformDataSource
    implements DisplayWindowSource {
  _TileSource({this.drawsAnalog = false})
    : super(
        endTime: 100000,
        signals: const {'bus': _reduced, 'amp': _analog},
        scopes: const [
          Scope(
            name: 'top',
            type: ScopeType.module,
            path: 'top',
            variables: [
              Variable(
                name: 'bus',
                varType: VarType.reg,
                direction: VarDirection.output,
                signalRef: 'bus',
                scopePath: 'top',
                bitWidth: 4,
              ),
              Variable(
                name: 'amp',
                varType: VarType.reg,
                direction: VarDirection.output,
                signalRef: 'amp',
                scopePath: 'top',
                bitWidth: 4,
              ),
            ],
          ),
        ],
      );

  final StreamController<void> _updates = StreamController<void>.broadcast();
  final List<List<String>> ensureCalls = [];
  final List<Map<String, AnalogMagnitude>> ensureMagnitudes = [];
  final List<AnalogMagnitude?> changesMagnitudes = [];

  @override
  final bool drawsAnalog;
  final List<String> loadCalls = [];
  final Set<String> _whole = {};
  bool arrived = false;
  bool failed = false;

  void arrive() {
    arrived = true;
    failed = false;
    _updates.add(null);
  }

  void fail() {
    failed = true;
    _updates.add(null);
  }

  @override
  bool isSignalLoaded(String signalRef) => _whole.contains(signalRef);

  @override
  Future<void> loadSignal(String signalRef) async {
    loadCalls.add(signalRef);
    _whole.add(signalRef);
  }

  @override
  Future<void> ensureDisplay(
    List<String> signalRefs,
    DisplayWindow window, {
    Map<String, AnalogMagnitude> magnitudes = const {},
  }) async {
    ensureCalls.add(List.of(signalRefs));
    ensureMagnitudes.add(Map.of(magnitudes));
    // A retry clears the failure, as the remote source asks again.
    failed = false;
  }

  @override
  bool isDisplayReady(
    String signalRef,
    DisplayWindow window, {
    AnalogMagnitude? magnitude,
  }) => arrived;

  @override
  bool displayFailed(
    String signalRef,
    DisplayWindow window, {
    AnalogMagnitude? magnitude,
  }) => failed;

  @override
  DisplayChanges? displayChanges(
    String signalRef,
    int start,
    int end, {
    required double ticksPerColumn,
    double columnOrigin = 0,
    AnalogMagnitude? magnitude,
  }) {
    if (signalRef == 'amp') changesMagnitudes.add(magnitude);
    if (!arrived) return null;
    return DisplayChanges.fromList(signalRef == 'amp' ? _analog : _reduced);
  }

  @override
  DisplayValue displayValueAt(String signalRef, int time) =>
      arrived ? const DisplayValue('0011') : const DisplayValue.pending();

  @override
  Stream<void> get displayUpdates => _updates.stream;
}

class _SourceNotifier extends WaveformSourceNotifier {
  _SourceNotifier(this._source);
  final WaveformDataSource _source;

  @override
  AsyncValue<WaveformDataSource?> build() => AsyncData(_source);
}

class _Groups extends SignalGroupsNotifier {
  @override
  SignalGroup build() => SignalGroup(
    entries: [
      SignalEntry.signal(signalRef: 'bus', displayName: 'bus'),
      SignalEntry.signal(
        signalRef: 'amp',
        displayName: 'amp',
        renderAsAnalog: true,
      ),
    ],
  );
}

Future<_TileSource> _mount(
  WidgetTester tester, {
  bool drawsAnalog = false,
}) async {
  final source = _TileSource(drawsAnalog: drawsAnalog);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        waveformSourceProvider.overrideWith(() => _SourceNotifier(source)),
        signalGroupsProvider.overrideWith(_Groups.new),
      ],
      child: const MaterialApp(
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        home: Scaffold(
          body: SizedBox(width: 800, height: 400, child: WaveformCanvas()),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
  return source;
}

WaveformLaneData _lane(WidgetTester tester, String ref) => tester
    .widget<WaveformCanvasView>(find.byType(WaveformCanvasView))
    .lanes
    .singleWhere((l) => l.signalRef == ref);

void main() {
  testWidgets('a digital lane is asked for through ensureDisplay, never '
      'loaded whole, and paints when its part arrives', (tester) async {
    final source = await _mount(tester);

    expect(
      source.ensureCalls.any((refs) => refs.contains('bus')),
      isTrue,
      reason: 'the view asked for the digital lane',
    );
    expect(source.loadCalls, isNot(contains('bus')));
    expect(_lane(tester, 'bus').changes, isEmpty, reason: 'not arrived yet');

    source.arrive();
    await tester.pump();
    await tester.pump();

    expect(
      [for (final c in _lane(tester, 'bus').changes) '${c.time}=${c.value}'],
      [for (final c in _reduced) '${c.time}=${c.value}'],
    );
    expect(_lane(tester, 'bus').valueAtStart, '0011');
    expect(source.loadCalls, isNot(contains('bus')));
  });

  testWidgets('an analog lane is asked for with its reading, never loaded '
      'whole, when the source draws analog lanes', (tester) async {
    final source = await _mount(tester, drawsAnalog: true);

    expect(source.loadCalls, isNot(contains('amp')));
    final asked = source.ensureMagnitudes.where((m) => m.containsKey('amp'));
    expect(asked, isNotEmpty, reason: 'the view asked for the analog lane');
    // The lane's own reading: a 4-bit bus drawn by its display format.
    expect(
      asked.first['amp'],
      const FormatMagnitude(bitWidth: 4, format: DisplayFormat.hexadecimal),
    );
    expect(source.ensureMagnitudes.last.containsKey('bus'), isFalse);

    source.arrive();
    await tester.pump();
    await tester.pump();
    expect(
      [for (final c in _lane(tester, 'amp').changes) '${c.time}=${c.value}'],
      [for (final c in _analog) '${c.time}=${c.value}'],
    );
    expect(source.changesMagnitudes.last, isA<FormatMagnitude>());
  });

  testWidgets('an analog lane loads whole and is never asked for as '
      'tiles when the source does not draw analog lanes', (tester) async {
    final source = await _mount(tester);

    expect(source.loadCalls, contains('amp'));
    expect(
      source.ensureCalls.any((refs) => refs.contains('amp')),
      isFalse,
    );
    expect(_lane(tester, 'amp').changes, isNotEmpty);
  });

  testWidgets('a lane keeps what it showed while its next part is on the '
      'way', (tester) async {
    final source = await _mount(tester);
    source.arrive();
    await tester.pump();
    await tester.pump();
    expect(_lane(tester, 'bus').changes, hasLength(_reduced.length));

    // The next part is not here yet: the rebuild keeps the old changes
    // rather than blanking the lane.
    source.arrived = false;
    source._updates.add(null);
    await tester.pump();
    await tester.pump();
    expect(_lane(tester, 'bus').changes, hasLength(_reduced.length));
  });

  testWidgets('a part that failed is said, with a Retry that asks again', (
    tester,
  ) async {
    final source = await _mount(tester);
    final l10n = L10N.of(tester.element(find.byType(WaveformCanvas)));

    source.fail();
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('remoteDisplayLoadFailed')), findsOneWidget);
    expect(find.text(l10n.remoteDisplayLoadFailed), findsOneWidget);

    // Let the message finish arriving before choosing its action.
    await tester.pump(const Duration(milliseconds: 500));
    final asked = source.ensureCalls.length;
    await tester.tap(find.text(l10n.remoteDisplayRetry));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(source.ensureCalls.length, greaterThan(asked));
  });
}
