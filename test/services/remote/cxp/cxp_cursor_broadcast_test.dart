// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WaveCrux's primary cursor as CXP `notify_cursor` (CXP §9.12): at most one
// message per 100 ms, the resting position of a drag always sent, nothing
// for a move a peer asked for, nothing while "Broadcast selection
// automatically" is off.

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/cxp/cxp_selection_emitter.dart';
import 'package:wavecrux/services/remote/cxp/cxp_signal_values.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_binding.dart';

import '../../../support/fake_waveform_source.dart';

const String _path = '/work/designs/cpu/sim/run.vcd';

/// What the sink received, with the fake time it arrived at.
typedef _Sent = ({Duration at, CxpMessage message});

void main() {
  group('notify_cursor', () {
    test('at most one per 100 ms; a drag is coalesced and its resting '
        'position always arrives', () {
      fakeAsync((async) {
        final h = _Harness(async)..move(12);
        // The first move goes out at once.
        expect(h.cursorTimes(), <String?>['12ns']);
        // A drag: four moves inside 60 ms.
        for (final t in <int>[13, 14, 15, 16]) {
          async.elapse(const Duration(milliseconds: 15));
          h.move(t);
        }
        expect(h.cursorTimes(), <String?>['12ns']);
        // 100 ms after the first, the position the drag rests at, once.
        async.elapse(const Duration(milliseconds: 40));
        expect(h.cursorTimes(), <String?>['12ns', '16ns']);
        async.elapse(const Duration(seconds: 1));
        expect(h.cursorTimes(), <String?>['12ns', '16ns']);
        // A move long after goes out at once again.
        h.move(20);
        expect(h.cursorTimes(), <String?>['12ns', '16ns', '20ns']);
        // Never two closer than 100 ms.
        final at = h.cursorSends().map((s) => s.at).toList();
        for (var i = 1; i < at.length; i++) {
          expect(
            at[i] - at[i - 1],
            greaterThanOrEqualTo(kCxpCursorMinInterval),
          );
        }
        h.dispose();
      });
    });

    test('a steady drag sends one message per 100 ms, not one per move', () {
      fakeAsync((async) {
        final h = _Harness(async);
        // 1 s of moves every 10 ms: 101 moves.
        for (var t = 0; t <= 100; t++) {
          h.move(t);
          async.elapse(const Duration(milliseconds: 10));
        }
        async.elapse(const Duration(milliseconds: 200));
        final sent = h.cursorTimes();
        expect(sent.length, inInclusiveRange(10, 12));
        expect(sent.last, '100ns');
        h.dispose();
      });
    });

    test('names the time with the trace unit, its design and its trace', () {
      fakeAsync((async) {
        final h = _Harness(async)..move(12);
        final message = h.cursorSends().single.message as NotifyCursor;
        expect(message.time, CxpTime.parse('12ns'));
        expect(message.designId, cxpDesignIdForPath(_path));
        expect(
          message.traceId,
          cxpTraceIdFor(h.container.read(activeTabIdProvider).value, _path),
        );
        h.container.read(cursorStateProvider.notifier).clearAll();
        async.elapse(const Duration(milliseconds: 150));
        final cleared = h.cursorSends().last.message as NotifyCursor;
        expect(cleared.time, isNull);
        expect(cleared.traceId, message.traceId);
        h.dispose();
      });
    });

    test('a cursor a peer placed is not sent, and drops a pending send', () {
      fakeAsync((async) {
        final h = _Harness(async)..move(12);
        async.elapse(const Duration(milliseconds: 20));
        h.move(13);
        h.container
            .read(cursorStateProvider.notifier)
            .placePrimary(30, fromPeer: true);
        async.elapse(const Duration(seconds: 1));
        expect(h.cursorTimes(), <String?>['12ns']);
        h.dispose();
      });
    });

    test('moving only the secondary cursor sends nothing', () {
      fakeAsync((async) {
        final h = _Harness(async)..move(12);
        async.elapse(const Duration(milliseconds: 200));
        h.container.read(cursorStateProvider.notifier).placeSecondary(20);
        async.elapse(const Duration(milliseconds: 200));
        expect(h.cursorTimes(), <String?>['12ns']);
        h.dispose();
      });
    });

    test('nothing goes out while Broadcast selection automatically is off', () {
      fakeAsync((async) {
        final h = _Harness(
          async,
          settings: const CruxCxpSettings(
            enabled: true,
            port: 54322,
            broadcastSelection: false,
          ),
        )..move(12);
        async.elapse(const Duration(seconds: 1));
        expect(h.cursorSends(), isEmpty);
        h.dispose();
      });
    });

    test('an emitter not asked for cursor moves sends none (the editor-host '
        'bridge relays selections only)', () {
      fakeAsync((async) {
        final h = _Harness(async, notifyCursor: false)..move(12);
        async.elapse(const Duration(seconds: 1));
        expect(h.cursorSends(), isEmpty);
        h.dispose();
      });
    });
  });
}

class _Harness {
  _Harness(
    this.async, {
    CruxCxpSettings settings = const CruxCxpSettings(
      enabled: true,
      port: 54322,
    ),
    bool notifyCursor = true,
  }) : _start = async.elapsed {
    container = ProviderContainer(
      overrides: <Override>[
        cruxCxpProductBindingProvider.overrideWithValue(kWaveCruxCxpBinding),
        cruxCxpLaunchSettingsProvider.overrideWithValue(settings),
        waveformSourceProvider.overrideWith(
          () => _PreloadedSourceNotifier(FakeWaveformSource.reference()),
        ),
      ],
    );
    emitter = CxpSelectionEmitter(
      ref: container.read(_refProvider),
      notifyCursor: notifyCursor,
      sink: (message, {summary}) =>
          sent.add((at: async.elapsed - _start, message: message)),
    )..start();
    async.flushMicrotasks();
  }

  final FakeAsync async;
  final Duration _start;
  late final ProviderContainer container;
  late final CxpSelectionEmitter emitter;
  final List<_Sent> sent = <_Sent>[];

  void move(int tick) {
    container.read(cursorStateProvider.notifier).placePrimary(tick);
    async.flushMicrotasks();
  }

  List<_Sent> cursorSends() =>
      sent.where((s) => s.message is NotifyCursor).toList();

  List<String?> cursorTimes() => <String?>[
    for (final s in cursorSends()) (s.message as NotifyCursor).time?.toJson(),
  ];

  void dispose() {
    emitter.dispose();
    container.dispose();
  }
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

class _PreloadedSourceNotifier extends WaveformSourceNotifier {
  _PreloadedSourceNotifier(this._source);
  final WaveformDataSource _source;
  @override
  AsyncValue<WaveformDataSource> build() {
    currentFilePath = _path;
    return AsyncData(_source);
  }
}
