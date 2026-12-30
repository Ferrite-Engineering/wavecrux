// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:crux_async/crux_async.dart';
import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show cruxCxpSettingsProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/models/cursor_state.dart';
import 'package:wavecrux/domain/models/marker_state.dart';
import 'package:wavecrux/domain/models/tab_id.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/collaboration/signal_identity_resolver.dart';
import 'package:wavecrux/services/remote/cxp/cxp_signal_values.dart'
    show cxpTimeOfTick, cxpTraceIdFor;
import 'package:wavecrux/services/remote/cxp/wavecrux_name_resolver.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/tabs/active_tab_container.dart';

/// Debounce window applied to cursor-move events before they fan out as
/// CXP `notify_selection` messages. Cursor scrubbing can fire dozens of
/// updates per second from a drag gesture; the debounce coalesces them
/// into a single broadcast per quiescent burst so we don't flood every
/// subscribed peer.
const Duration kCxpCursorDebounce = Duration(milliseconds: 100);

/// Where a [CxpSelectionEmitter] sends what it produces.
///
/// Matches `CruxCxpRuntime.broadcast`'s signature, which is the production
/// sink on desktop (through `broadcastCruxCxpSelection`); the editor-host bridge is the second, posting the same
/// messages to a VSCode extension host over `window.postMessage` instead of a
/// socket. A sink rather than a server because there is exactly one selection
/// story in this app and both front doors have to tell it identically — a
/// second emitter for the bridge is how "the editor sees a different selection
/// from the peer apps" would get built.
///
/// [summary] is a human-readable one-liner for a transport that keeps an event
/// log. A sink with nothing to log ignores it.
typedef CxpSelectionSink = void Function(CxpMessage message, {String? summary});

/// Bridges WaveCrux's selection providers to outbound CXP
/// `notify_selection` broadcasts. Watches:
///
/// * [selectedSignalProvider] — emit on signal selection changes.
/// * [cursorStateProvider] — emit (debounced) on primary cursor moves,
///   carrying the current cursor tick in `metadata.wavecrux.cursor_time_fs`
///   alongside the selected signal (if any).
/// * [markerStateProvider] — emit on marker create / update / delete with
///   `ElementKind.marker`.
///
/// Only the user's own selections go out. A focus or cursor that WaveCrux
/// applied because a peer asked for it (written through
/// `SelectedSignalNotifier.selectFromPeer` or `placePrimary(fromPeer: true)`)
/// is not re-broadcast as WaveCrux's own.
///
/// All emissions go through the [CxpSelectionSink]. On desktop that is
/// `CruxCxpRuntime.broadcast`, which routes the message only to peers whose
/// `Subscribe` filters match the `notify_selection` kind — silent peers never
/// see anything. Under a VSCode extension host it is the editor-host bridge,
/// which posts the same message to the host for it to relay.
///
/// The emitter is constructed once by `cxpSelectionEmitterProvider` and lives
/// as long as the app; its sink finds the running server at send time.
/// `dispose` cancels all subscriptions and the debounce timer.
class CxpSelectionEmitter {
  /// Creates an emitter that sends to [sink]. The resolver
  /// defaults to [WaveCruxNameResolver]; injection is provided for tests.
  ///
  /// With [notifyCursor], the primary cursor also goes out as CXP
  /// `notify_cursor` (§9.12), at most once per [cursorInterval]; see
  /// [_queueNotifyCursor]. Off by default: the editor-host bridge drives this
  /// emitter too, and its host relays `notify_selection` only.
  CxpSelectionEmitter({
    required Ref ref,
    required CxpSelectionSink sink,
    NameResolver? resolver,
    Duration cursorDebounce = kCxpCursorDebounce,
    bool notifyCursor = false,
    Duration cursorInterval = kCxpCursorMinInterval,
  }) : _ref = ref,
       _sink = sink,
       _resolver = resolver ?? const WaveCruxNameResolver(),
       _cursorDebounce = Debouncer(duration: cursorDebounce),
       _notifyCursor = notifyCursor,
       _cursorInterval = cursorInterval;

  final Ref _ref;
  final CxpSelectionSink _sink;
  final NameResolver _resolver;
  final Debouncer _cursorDebounce;
  final bool _notifyCursor;
  final Duration _cursorInterval;

  /// When the last `notify_cursor` went out, for the rate limit.
  DateTime? _lastNotifyCursorAt;

  /// The trailing send of a coalesced drag, while one is due.
  Timer? _notifyCursorTimer;

  ProviderSubscription<String?>? _selectionSub;
  ProviderSubscription<TabId>? _activeTabSub;
  ProviderSubscription<CursorState>? _cursorSub;
  ProviderSubscription<MarkerState>? _markerSub;
  String? _lastSelection;
  MarkerState _lastMarkerSnapshot = const MarkerState();

  /// The active tab's container, or null to read per-tab state off the root
  /// [_ref] (no real tab / flat-container tests).
  ProviderContainer? _activeContainer;
  bool _disposed = false;

  /// Wire up the listen subscriptions. Idempotent. Must be called before
  /// the emitter does any useful work; the [cxpSelectionEmitterProvider]
  /// calls this in its build closure.
  ///
  /// `cursorStateProvider` and `markerStateProvider` are **per-tab**, so they
  /// are bound to the active tab's container and re-bound whenever the active
  /// tab changes — the CXP/collab scope-leak class. `selectedSignalProvider` is
  /// the CXP server's own global focus, so it stays on the root [_ref].
  ///
  /// The active-tab subscription is the container's, not [_ref]'s. The app
  /// reads the emitter provider once and nothing listens to it, so Riverpod
  /// pauses it, and a paused provider's `listen` on a derived provider such as
  /// [activeTabIdProvider] is never flushed: the re-bind would never run and
  /// the broadcast would stay on the tab the app launched with.
  void start() {
    if (_selectionSub != null) return;
    _lastSelection = _ref.read(selectedSignalProvider);
    _selectionSub = _ref.listen<String?>(
      selectedSignalProvider,
      _onSelectionChanged,
    );
    _activeTabSub = _ref.container.listen<TabId>(activeTabIdProvider, (_, _) {
      _bindActiveTab();
      // Another tab is another trace: its cursor (or none) is where the
      // user now looks.
      _queueNotifyCursor();
    });
    _bindActiveTab();
  }

  /// (Re)bind the per-tab cursor/marker listens to the active tab's container.
  void _bindActiveTab() {
    _cursorSub?.close();
    _markerSub?.close();
    final container = activeTabContainer(_ref);
    _activeContainer = container;
    _lastMarkerSnapshot = _readMarkers();
    if (container != null) {
      _cursorSub = container.listen<CursorState>(
        cursorStateProvider,
        (previous, next) => _onCursorChanged(next, previous: previous),
      );
      _markerSub = container.listen<MarkerState>(
        markerStateProvider,
        _onMarkerChanged,
      );
    } else {
      // No tab system (unit tests / empty canvas): fall back to the root ref so
      // a flat test container still drives the emitter.
      _cursorSub = _ref.listen<CursorState>(
        cursorStateProvider,
        (previous, next) => _onCursorChanged(next, previous: previous),
      );
      _markerSub = _ref.listen<MarkerState>(
        markerStateProvider,
        _onMarkerChanged,
      );
    }
  }

  CursorState _readCursor() =>
      _activeContainer?.read(cursorStateProvider) ??
      _ref.read(cursorStateProvider);

  /// The active waveform's `crux.design_id` (derived from its containing
  /// directory), or null when no on-disk waveform is open. Attached to every
  /// outbound `notify_selection` so a receiver that has no matching waveform
  /// open can resolve and open this design's dump from the shared workspace —
  /// the reverse cross-probe half of the shared workspace.
  String? _designId() {
    final path = _activeContainer
        ?.read(waveformSourceProvider.notifier)
        .currentFilePath;
    return path == null ? null : cxpDesignIdForPath(path);
  }

  MarkerState _readMarkers() =>
      _activeContainer?.read(markerStateProvider) ??
      _ref.read(markerStateProvider);

  /// Whether live auto-broadcast of the local selection is enabled (the shared
  /// CXP settings' `broadcastSelection`). Read fresh on each emission so a
  /// Settings toggle takes effect immediately, without a server restart.
  /// Explicit sends from the panel and the "Cross-probe to" menu do not go
  /// through the emitter, so they are unaffected by this gate.
  bool get _autoBroadcastEnabled =>
      _ref.read(cruxCxpSettingsProvider).broadcastSelection;

  /// Release subscriptions + cancel the debounce timer. Safe to call
  /// repeatedly.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _selectionSub?.close();
    _selectionSub = null;
    _activeTabSub?.close();
    _activeTabSub = null;
    _cursorSub?.close();
    _cursorSub = null;
    _markerSub?.close();
    _markerSub = null;
    _cursorDebounce.dispose();
    _notifyCursorTimer?.cancel();
    _notifyCursorTimer = null;
  }

  // ── Selection ──────────────────────────────────────────────────────────────

  void _onSelectionChanged(String? previous, String? next) {
    _lastSelection = next;
    if (next == null) return;
    // A selection applied because a peer asked for it (an inbound
    // `notify_selection` or `request_highlight`) is not WaveCrux's own and is
    // not sent back out. Two apps that both echoed what they received kept a
    // multi-element selection bouncing between them without end. The check is
    // the write's origin mark, not a comparison with the last inbound value,
    // so a user pick of the same signal afterwards still goes out.
    if (_ref.read(selectedSignalProvider.notifier).appliedFromPeer) return;
    if (!_autoBroadcastEnabled) return;
    // `next` is a backend-local `signalRef` — meaningless to any peer. Emit the
    // canonical hierarchical PATH instead so a receiver can leaf-match it
    // against its own model; skip when it doesn't resolve (stale selection).
    final path = _fullPathForSelection(next);
    if (path == null) return;
    final element = _resolver.toCanonical(
      kind: ElementKind.signal,
      local: path,
    );
    if (element == null) return;
    final cursorTime = _readCursor().primaryCursorTime;
    final designId = _designId();
    _sink(
      NotifySelection(
        elements: [element],
        displayName: path,
        metadata: <String, Object?>{
          'wavecrux.cursor_time_fs': ?cursorTime,
          cxpDesignIdMetadataKey: ?designId,
        },
      ),
      summary: path,
    );
  }

  /// Resolves the backend-local [signalRef] focus to its canonical hierarchical
  /// `fullPath` against the active tab's loaded waveform, or `null` when no
  /// waveform is open or the ref no longer resolves. A `signalRef` is a
  /// per-process handle, so cross-probe must travel in path space (see
  /// [fullPathForSignalRef]).
  String? _fullPathForSelection(String signalRef) {
    final container = _activeContainer;
    final async = container != null
        ? container.read(waveformSourceProvider)
        : _ref.read(waveformSourceProvider);
    final source = async.value;
    if (source == null) return null;
    return fullPathForSignalRef(source, signalRef);
  }

  // ── Cursor (debounced) ─────────────────────────────────────────────────────

  /// A cursor a peer's request placed (`request_highlight` with a time or a
  /// stream coordinate) is not broadcast, for the same reason as a peer's
  /// selection; it also drops a pending broadcast of an earlier local move,
  /// which the peer's placement has replaced.
  ///
  /// Only a move of the primary cursor goes out as `notify_cursor`; the
  /// secondary (measurement) cursor is not the instant the user reads.
  void _onCursorChanged(CursorState next, {CursorState? previous}) {
    final container = _activeContainer;
    final notifier = container != null
        ? container.read(cursorStateProvider.notifier)
        : _ref.read(cursorStateProvider.notifier);
    if (notifier.appliedFromPeer) {
      _cursorDebounce.cancel();
      // CXP §9.12: never a `notify_cursor` for a move made at a peer's
      // request, so two peers that follow each other do not echo.
      _notifyCursorTimer?.cancel();
      _notifyCursorTimer = null;
      return;
    }
    _scheduleCursorBroadcast(next);
    if (previous?.primaryCursorTime != next.primaryCursorTime) {
      _queueNotifyCursor();
    }
  }

  // ── Cursor as notify_cursor (rate-limited) ─────────────────────────────────

  /// Sends the active tab's cursor as `notify_cursor` now, or, when one went
  /// out less than [_cursorInterval] ago, once that interval has passed.
  ///
  /// The rate is at most one message per [_cursorInterval] (100 ms, CXP
  /// §9.12's limit for one peer; a broadcast reaches each subscribed peer
  /// once, so no peer gets more). A drag is coalesced: a move while a send is
  /// due changes nothing but what that send reads, and the send reads the
  /// cursor when it fires, so the position the cursor comes to rest at
  /// always goes out.
  void _queueNotifyCursor() {
    if (!_notifyCursor || _disposed || _notifyCursorTimer != null) return;
    final last = _lastNotifyCursorAt;
    final wait = last == null
        ? Duration.zero
        : _cursorInterval - clock.now().difference(last);
    if (wait <= Duration.zero) {
      _sendNotifyCursor();
      return;
    }
    _notifyCursorTimer = Timer(wait, () {
      _notifyCursorTimer = null;
      _sendNotifyCursor();
    });
  }

  /// The active tab's cursor as a `notify_cursor` to every subscribed peer:
  /// its time with the trace's unit (a tick count when it declares no
  /// timescale), the design and the trace it is on, and `null` for no cursor
  /// or no trace. Dropped while "Broadcast selection automatically" is off,
  /// like every other automatic broadcast.
  void _sendNotifyCursor() {
    if (_disposed || !_autoBroadcastEnabled) return;
    final container = _activeContainer;
    final source =
        (container != null
                ? container.read(waveformSourceProvider)
                : _ref.read(waveformSourceProvider))
            .value;
    final path = container != null
        ? container.read(waveformSourceProvider.notifier).currentFilePath
        : _ref.read(waveformSourceProvider.notifier).currentFilePath;
    final tick = _readCursor().primaryCursorTime;
    final String? traceId;
    final CxpTime? time;
    if (source == null) {
      traceId = null;
      time = null;
    } else {
      traceId = cxpTraceIdFor(
        _ref.read(activeTabIdProvider).value,
        path ?? '',
      );
      time = tick == null ? null : cxpTimeOfTick(tick, source.timescale);
    }
    _lastNotifyCursorAt = clock.now();
    _sink(
      NotifyCursor(
        time: time,
        designId: source == null || path == null
            ? null
            : cxpDesignIdForPath(path),
        traceId: traceId,
      ),
      summary: 'cursor ${time?.toJson() ?? 'none'}',
    );
  }

  void _scheduleCursorBroadcast(CursorState next) {
    _cursorDebounce.run(() {
      if (_disposed) return;
      _broadcastCursor(next);
    });
  }

  void _broadcastCursor(CursorState cursor) {
    if (!_autoBroadcastEnabled) return;
    final time = cursor.primaryCursorTime;
    if (time == null) return;
    final selection = _lastSelection;
    if (selection == null) return;
    // Emit the canonical PATH, not the backend-local signalRef (see
    // [_onSelectionChanged]); skip when the ref no longer resolves.
    final path = _fullPathForSelection(selection);
    if (path == null) return;
    final element = _resolver.toCanonical(
      kind: ElementKind.signal,
      local: path,
    );
    if (element == null) return;
    _sink(
      NotifySelection(
        elements: [element],
        displayName: path,
        metadata: <String, Object?>{
          'wavecrux.cursor_time_fs': time,
          cxpDesignIdMetadataKey: ?_designId(),
        },
      ),
      summary: '$path @ $time',
    );
  }

  // ── Markers ────────────────────────────────────────────────────────────────

  void _onMarkerChanged(MarkerState? previous, MarkerState next) {
    // Keep the snapshot current even when auto-broadcast is off, so re-enabling
    // it does not replay marker diffs accumulated while it was silenced.
    if (!_autoBroadcastEnabled) {
      _lastMarkerSnapshot = next;
      return;
    }
    final prev = previous ?? _lastMarkerSnapshot;
    // Identify any markers that changed (added, updated, or removed)
    // and emit notify_selection messages for each — peers can then
    // mirror the marker placement onto their own timeline.
    final allLetters = <String>{...prev.markers.keys, ...next.markers.keys};
    for (final letter in allLetters) {
      final prevTime = prev.markers[letter];
      final nextTime = next.markers[letter];
      if (prevTime == nextTime) continue;
      if (nextTime == null) continue; // marker removed — no broadcast
      final element = _resolver.toCanonical(
        kind: ElementKind.marker,
        local: letter,
      );
      if (element == null) continue;
      _sink(
        NotifySelection(
          elements: [element],
          displayName: 'marker $letter @ $nextTime',
          metadata: <String, Object?>{
            'wavecrux.cursor_time_fs': nextTime,
            cxpDesignIdMetadataKey: ?_designId(),
          },
        ),
        summary: 'marker $letter @ $nextTime',
      );
    }
    _lastMarkerSnapshot = next;
  }
}
