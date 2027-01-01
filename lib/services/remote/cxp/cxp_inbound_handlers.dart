// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart';
import 'package:crux_ide_layout/crux_ide_layout.dart'
    show CruxToasts, announceCrux;
import 'package:crux_io/crux_io.dart' show SpawnHost;
import 'package:crux_material/crux_material.dart';
import 'package:crux_telemetry/crux_telemetry.dart';
import 'package:crux_window_chrome/crux_window_chrome.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wavecrux/core/router.dart' show rootScaffoldMessengerKey;
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/cursors/providers/cursor_providers.dart';
import 'package:wavecrux/features/settings/providers/settings_providers.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/stage/providers/riscv_commit_auto_stage.dart';
import 'package:wavecrux/features/stage/providers/riscv_commit_landing_provider.dart';
import 'package:wavecrux/features/stage/providers/stage_workspace_provider.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/navigation_provider.dart';
import 'package:wavecrux/features/viewer/providers/org_session_template_seed.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/features/viewer/providers/unloaded_tab_load.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/remote/cxp/cxp_time_landing.dart';
import 'package:wavecrux/services/remote/cxp/cxp_workspace_link.dart';
import 'package:wavecrux/services/remote/cxp/formal_eqy_pairing.dart';
import 'package:wavecrux/services/remote/cxp/formal_stream_coordinate_resolver.dart';
import 'package:wavecrux/services/remote/cxp/riscv_stream_coordinate_resolver.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/riscv/riscv_retire_stream_service.dart';
import 'package:wavecrux/services/riscv/rvfi_detection_service.dart';
import 'package:wavecrux/services/tabs/active_tab_container.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';
import 'package:wavecrux/services/wave_session/wave_queries.dart';

part 'cxp_inbound_handlers.g.dart';

// Per-tab reads go through `readActive` (services/tabs/active_tab_container.dart).
//
// The CXP server is a root-scoped `keepAlive` notifier, so its `ref` is the
// root container — but `waveformSourceProvider`, `signalGroupsProvider`,
// `cursorStateProvider`, and `markerStateProvider` are per-tab, and reading
// them off the root ref hits dead instances the UI never updates.
// `selectedSignalProvider` is genuinely root, and resolves to root either way
// via child-scope fall-through. The editor-host bridge is the second caller of
// that helper, which is why it no longer lives here.

/// Adapts inbound CXP `request_highlight` payloads onto the same internal
/// code paths the WCP server uses for `add_items`, `set_cursor`, and
/// `focus_item`. One implementation, two front doors.
///
/// * [ElementKind.signal] — look the signal up by `signalRef`/`fullPath`
///   in the loaded waveform, add it to the signal list (idempotent if
///   already present), and focus it via `selectedSignalProvider`.
/// * [ElementKind.scope] — gather every variable whose path begins with
///   the requested scope and add them all at once. Mirrors the WCP
///   `add_items` recursive=true path.
/// * [ElementKind.marker] — interpret the path as a single lowercase
///   marker letter, look up its tick time, and place the primary cursor.
/// * [ElementKind.instance], [ElementKind.net], [ElementKind.port] —
///   treat as signal-like references and resolve through the same
///   pipeline as [ElementKind.signal].
/// * Other kinds (`rule`, `test`, `breakpoint`) — return honored=false.
/// * A kind this build does not know at all (the wire type is open, so a
///   newer peer may send one) — same graceful honored=false reply.
///
/// A signal-like element, or a `source` that opens a trace, may carry [time]
/// (CXP §9.3.3) or, failing that, `crux.time_ps` in [metadata] (§9.3.2): once
/// the element is honoured, the primary cursor moves to that time and is
/// scrolled into view. `time` wins when both are present. See
/// [_applyTimeMetadata].
///
/// Failure modes:
/// * No file loaded → `honored: false`, `reason: "no waveform file loaded"`.
/// * Element not found in the current waveform → `honored: false`,
///   `reason: "element not found"`.
/// * Marker letter not currently set → `honored: false`,
///   `reason: "marker not set"`.
Future<CruxCxpHandlerResult> dispatchCxpHighlight(
  Ref ref,
  ElementId element, [
  Map<String, Object?> metadata = const <String, Object?>{},
  CxpStreamCoordinate? coordinate,
  CxpTime? time,
]) async {
  final outcome = await _dispatchCxpHighlight(
    ref,
    element,
    metadata,
    coordinate,
  );
  // The optional `time` field (CXP §9.3.3), or failing that the `crux.time_ps`
  // key (§9.3.2), moves the cursor to a time on the signal just brought into
  // view, or in the trace a `source` just opened. It runs before the
  // coordinate below, which is the more specific request and must win the
  // cursor.
  final timed = _applyTimeMetadata(ref, element, metadata, time, outcome);
  // `element` said what to open; the optional CXP §9.9 coordinate says
  // where to land inside it. Applied after the element, because a coordinate
  // is resolved against the trace the element just opened.
  final placed = await _applyStreamCoordinate(
    ref,
    timed,
    coordinate,
    openedTab: outcome.openedTab,
  );
  // Both outcomes are recorded, and that is the point of the `honored`
  // property: a cross-probe a peer sent and this app could not act on is the
  // failure mode the suite network-effect funnel exists to surface, so
  // dropping it would leave the metric reading healthy exactly when it is not.
  ref
      .read(telemetryServiceProvider)
      .record(
        TelemetryEvent(
          'cxp.crossprobe',
          properties: <String, Object?>{
            'direction': 'inbound',
            'honored': placed.honored,
          },
        ),
      );
  return placed;
}

/// Applies the `time` field (CXP §9.3.3, https://edacrux.app/cxp) or, failing
/// that, the `crux.time_ps` metadata key (§9.3.2) of a `request_highlight`:
/// puts the primary cursor at that time in the trace's tab and scrolls it into
/// view.
///
/// Two kinds of element take a time. A signal-like one is placed in the active
/// tab, which is where [_dispatchCxpHighlight] resolved it. A `source` takes
/// one only when [_highlightSource] opened or brought forward a trace for it
/// ([_ElementOutcome.trace]), and the time is placed in that trace's tab: this
/// is SimCrux's Open in WaveCrux, which names the dump and the failure time. A
/// `source` that is not a trace (an HDL file) opens nothing and ignores it.
///
/// **The honoured flag never moves.** The element is what was asked for; the
/// time rides along. So nothing here turns an honoured element into a refusal:
/// a time that is absent, an element that was not honoured (there is no
/// waveform to put a cursor in), and every other kind return the element's
/// result untouched, and a value WaveCrux cannot place (not a non-negative
/// integer, a waveform with no timescale) comes back as a reason on an
/// otherwise-honoured reply, which the sender's user sees.
///
/// The time is converted to the dump's own timescale and clamped to the dump's
/// range; a clamp is reported the same way, in the reason. A coordinate on the
/// same message is applied after this and wins the cursor when it lands.
CruxCxpHandlerResult _applyTimeMetadata(
  Ref ref,
  ElementId element,
  Map<String, Object?> metadata,
  CxpTime? time,
  _ElementOutcome outcome,
) {
  final elementResult = outcome.result;
  if (!elementResult.honored) return elementResult;
  final ProviderContainer? trace;
  if (element.kind.known == KnownElementKind.source) {
    trace = outcome.trace;
    if (trace == null) return elementResult;
  } else if (_timedKinds.contains(element.kind.known)) {
    trace = null;
  } else {
    return elementResult;
  }
  // The trace's own tab when a source opened one; otherwise the active tab,
  // falling back to the root container when there is no real tab.
  T read<T>(ProviderListenable<T> provider) =>
      trace != null ? trace.read(provider) : readActive(ref, provider);
  final source = read(waveformSourceProvider).value;
  if (source == null) return elementResult;
  final resolution = resolveCxpTime(
    time,
    metadata,
    timescale: source.timescale,
    startTime: source.startTime,
    endTime: source.endTime,
  );
  if (resolution == null) return elementResult;
  final tick = resolution.tick;
  if (tick == null) {
    return CruxCxpHandlerResult(honored: true, reason: resolution.reason);
  }
  read(cursorStateProvider.notifier).placePrimary(tick, fromPeer: true);
  _scrollTimeIntoView(ref, tick, tab: trace);
  if (resolution.reason == null) return elementResult;
  return CruxCxpHandlerResult(honored: true, reason: resolution.reason);
}

/// The element kinds a time applies to in the active tab: the ones
/// [_dispatchCxpHighlight] resolves as a signal in the open waveform. A
/// `source` takes one in the tab of the trace it opened instead.
const Set<KnownElementKind?> _timedKinds = <KnownElementKind?>{
  KnownElementKind.signal,
  KnownElementKind.instance,
  KnownElementKind.net,
  KnownElementKind.port,
};

/// Pans the active tab's viewport to centre [tick] when it is outside the
/// visible range, and leaves a cursor that is already on screen where it is.
///
/// A viewport that has not been laid out yet (a tab the hand-off opened a
/// moment ago) has nothing to pan, and does not need it: its first layout fits
/// the whole waveform, which contains the cursor.
///
/// [tab], when given, is the tab to pan instead of the active one.
void _scrollTimeIntoView(Ref ref, int tick, {ProviderContainer? tab}) {
  T read<T>(ProviderListenable<T> provider) =>
      tab != null ? tab.read(provider) : readActive(ref, provider);
  final mapper = read(timeMapperProvider);
  if (mapper.isEmpty) return;
  if (!read(timeMapperProvider.notifier).isLaidOut) return;
  if (tick >= mapper.visibleStartTime && tick <= mapper.visibleEndTime) return;
  read(navigationProvider.notifier).jumpToTime(tick);
}

/// Applies the inbound `request_highlight`'s optional semantic stream
/// coordinate (CXP §9.9, https://edacrux.app/cxp#sec-9-9) on top of the
/// element's own [elementResult].
///
/// **The honoured flag never moves.** CXP §9.4: *"A receiver that honours the
/// element but cannot resolve the coordinate MUST still honour the element,
/// and SHOULD say so in the acknowledgement's `reason`."* Landing at the top
/// of the right trace is a better outcome than refusing it, so every failure
/// below turns into a reason on an otherwise-honoured ack — which the
/// originating app surfaces as a toast — and never into `honored: false` and
/// never into a throw.
///
/// A null coordinate, and a coordinate in a stream this build does not
/// implement, both return [elementResult] essentially untouched. That
/// tolerance is the forward-compatibility path CXP §9.9.1 requires: the same
/// triple will one day address an AXI transaction or an Ethernet frame, and a
/// peer that sends one must not be answered with an error.
///
/// [openedTab] says whether the element hand-off **opened the trace's tab
/// itself**, and it is the whole basis of the auto-mount decision below. See
/// [_mountCommitInspector].
Future<CruxCxpHandlerResult> _applyStreamCoordinate(
  Ref ref,
  CruxCxpHandlerResult elementResult,
  CxpStreamCoordinate? coordinate, {
  required bool openedTab,
}) async {
  if (coordinate == null) return elementResult;
  // Nothing to land *inside* an element that was not honoured. The element's
  // own reason is the more useful one, so it stands unmodified.
  if (!elementResult.honored) return elementResult;
  if (FormalStreamCoordinateResolver.implementsStream(coordinate.streamId)) {
    return await _applyFormalCoordinate(ref, coordinate);
  }
  if (!RiscvStreamCoordinateResolver.implementsStream(coordinate.streamId)) {
    return CruxCxpHandlerResult(
      honored: true,
      reason: RiscvStreamCoordinateResolver.declineUnknownStream(
        coordinate.streamId,
      ).reason,
    );
  }

  final _StreamCoordinateOutcome outcome;
  try {
    outcome = await _resolveStreamCoordinate(ref, coordinate);
  } on Object catch (e) {
    // "Never throw" is the standing constraint on this whole path. A trace
    // that surprises the substrate degrades to an honoured element with an
    // explanation, exactly like every other unresolvable coordinate.
    return CruxCxpHandlerResult(
      honored: true,
      reason: 'could not resolve the stream coordinate: $e',
    );
  }

  final resolution = outcome.resolution;
  final time = resolution.time;
  if (time == null) {
    return CruxCxpHandlerResult(honored: true, reason: resolution.reason);
  }

  // The cursor IS the Commit Inspector's selection. Its history views show
  // the retirements at or before the primary cursor and mark the last of them
  // as current, so placing the cursor exactly on the retirement's tick
  // selects that retirement, folds the register file to it, and scopes the
  // memory and trap logs to it — one move, five consistent views.
  readActive(
    ref,
    cursorStateProvider.notifier,
  ).placePrimary(time, fromPeer: true);
  _scrollTimeIntoView(ref, time);
  // …but a tab this hand-off opened a moment ago has no Stage panel, so there
  // is no Commit Inspector for the cursor to select *in*, and no banner to
  // explain the move. Mount one. Only into a tab we opened, and only now —
  // past every decline above, so this is reached only when the coordinate
  // genuinely resolved against an RVFI stream in this trace.
  final autoMounted =
      openedTab && _mountCommitInspector(ref, outcome.availableSignals);
  readActive(ref, riscvCommitLandingProvider.notifier).record(
    streamId: coordinate.streamId,
    sequenceIndex: coordinate.sequenceIndex,
    time: time,
    subId: coordinate.subId,
    order: resolution.retired?.order,
    channelIndex: resolution.channelIndex,
    attributes: coordinate.attributes,
    autoMounted: autoMounted,
  );
  if (resolution.retired != null) return CruxCxpHandlerResult.ok;
  // CXP §9.9.2's prescribed fallback: the step exists, nothing retired there.
  // Reported rather than dressed up as a hit — the sender asked for an
  // instruction and did not get one.
  return const CruxCxpHandlerResult(
    honored: true,
    reason:
        'no instruction retired at that step; the cursor was placed there '
        'and nothing was selected',
  );
}

/// Lands a CXP §9.9.3 `formal.trace_step` coordinate in the active tab's
/// trace: the counterexample or cover hand-off SimCrux sends with the trace as
/// a `source` element.
///
/// The same contract as the RVFI path: the element stays honoured whatever
/// happens here, a step that cannot be placed becomes the ack's `reason`, and
/// nothing throws. The user is told either way, by a toast that is also
/// announced, because the inbound path has no `BuildContext` and a cursor
/// that moved (or did not) without a word is invisible to a screen reader.
Future<CruxCxpHandlerResult> _applyFormalCoordinate(
  Ref ref,
  CxpStreamCoordinate coordinate,
) async {
  FormalCoordinateResolution resolution;
  try {
    resolution = await _resolveFormalCoordinate(ref, coordinate);
  } on Object catch (e) {
    resolution = FormalCoordinateResolution.declined(
      'could not resolve the stream coordinate: $e',
    );
  }
  final time = resolution.time;
  if (time == null) {
    _announceFormalLanding((l10n) => l10n.formalTraceStepDeclined);
    return CruxCxpHandlerResult(honored: true, reason: resolution.reason);
  }
  readActive(
    ref,
    cursorStateProvider.notifier,
  ).placePrimary(time, fromPeer: true);
  // A step past the visible range would otherwise land off-screen while the
  // toast says the cursor is on it; pan to it, keeping the zoom.
  _scrollTimeIntoView(ref, time);
  final step = resolution.step!;
  final replayed =
      coordinate.attributes[CxpStreamCoordinate.formalModeAttribute] ==
      RiscvCoordinateAttributes.demoMode;
  _announceFormalLanding(
    (l10n) => replayed
        ? l10n.formalTraceLandedReplayed(step)
        : l10n.formalTraceLanded(step),
  );
  return CruxCxpHandlerResult.ok;
}

/// Loads every variable the grid reads (the lazy-load trap, ARCHITECTURE
/// §6.6) and resolves [coordinate] against the active tab's trace.
Future<FormalCoordinateResolution> _resolveFormalCoordinate(
  Ref ref,
  CxpStreamCoordinate coordinate,
) async {
  final source = readActive(ref, waveformSourceProvider).value;
  if (source == null) {
    return const FormalCoordinateResolution.declined(
      'no waveform file loaded, so the stream coordinate could not be '
      'resolved',
    );
  }
  final all = source.findVariables(const SignalFilter());
  final variables = all.length > kFormalGridVariableCap
      ? all.sublist(0, kFormalGridVariableCap)
      : all;
  for (final variable in variables) {
    if (source.isSignalLoaded(variable.signalRef)) continue;
    try {
      await source.loadSignal(variable.signalRef);
    } on Object {
      // A signal the source will not load is read as having no changes; the
      // grid then judges what it can see.
    }
  }
  return const FormalStreamCoordinateResolver().resolve(
    coordinate: coordinate,
    source: source,
    variables: variables,
  );
}

/// Shows and announces the formal landing message [message] picks, through
/// the context-free toast host.
///
/// Localized off the root messenger's context, the route
/// [_autoStagePanelName] uses, because an inbound socket message has no
/// `BuildContext`. With no messenger (a server-only start, a unit test) there
/// is no one to tell, and nothing is shown. Where no toast host exists (phone
/// and tablet layouts), the message is still announced.
void _announceFormalLanding(String Function(L10N l10n) message) {
  final messenger = rootScaffoldMessengerKey.currentState;
  if (messenger == null || !messenger.mounted) return;
  final l10n = Localizations.of<L10N>(messenger.context, L10N);
  if (l10n == null) return;
  final text = message(l10n);
  if (!CruxToasts.showInfo(text)) {
    announceCrux(messenger.context, text);
  }
}

/// Builds the retire stream of the active tab's trace and resolves
/// [coordinate] against it.
///
/// **The lazy-load trap applies here in full** (ARCHITECTURE §6.6). Resolving
/// a retirement means the substrate walks the source, and
/// `WaveformDataSource.valueAt` answers `null` both for "not loaded" and for
/// "no value yet" — so every ref the detected bundle names is loaded *before*
/// the walk. A CXP highlight is the worst case for this: the trace was opened
/// a moment ago by the hand-off itself and nothing has been added to the
/// viewer, so nothing is loaded.
///
/// The retire stream is built with a **null disassembler** on purpose.
/// Composing one costs an async asset load, and nothing the resolver reads —
/// tick, `rvfi_order`, PC, channel — comes from disassembly. The Commit
/// Inspector builds its own fully-disassembled stream when it renders.
Future<_StreamCoordinateOutcome> _resolveStreamCoordinate(
  Ref ref,
  CxpStreamCoordinate coordinate,
) async {
  final source = readActive(ref, waveformSourceProvider).value;
  if (source == null) {
    return const _StreamCoordinateOutcome(
      RiscvCoordinateResolution.declined(
        'no waveform file loaded, so the stream coordinate could not be '
        'resolved',
      ),
    );
  }
  final available = <String, Variable>{
    for (final v in source.findVariables(const SignalFilter())) v.fullPath: v,
  };
  final detection = const RvfiDetectionService().detect(available);
  if (detection.bindings.allRefs.isEmpty) {
    return const _StreamCoordinateOutcome(
      RiscvCoordinateResolution.declined(
        'the loaded trace exposes no RVFI bundle, so a RISC-V stream '
        'coordinate cannot be resolved in it',
      ),
    );
  }
  for (final signalRef in detection.bindings.allRefs) {
    if (source.isSignalLoaded(signalRef)) continue;
    try {
      await source.loadSignal(signalRef);
    } on Object {
      // A ref the source will not load degrades the stream rather than
      // failing the highlight; the resolver reports whatever it can and
      // cannot see from what did load.
    }
  }
  final retires = const RiscvRetireStreamService(null).build(
    source: source,
    bindings: detection.bindings,
    startTime: source.startTime,
    endTime: source.endTime,
  );
  return _StreamCoordinateOutcome(
    const RiscvStreamCoordinateResolver().resolve(
      coordinate: coordinate,
      source: source,
      bindings: detection.bindings,
      retires: retires,
    ),
    available,
  );
}

/// A coordinate resolution plus the variable map it was resolved against.
///
/// The map rides along because the auto-mount needs exactly the same
/// available-signal view the detection ran on, and re-deriving it would be a
/// second source of truth for "what is in this trace".
@immutable
class _StreamCoordinateOutcome {
  const _StreamCoordinateOutcome(
    this.resolution, [
    this.availableSignals = const <String, Variable>{},
  ]);

  final RiscvCoordinateResolution resolution;
  final Map<String, Variable> availableSignals;
}

/// Adds an RVFI Commit Inspector to the tab the cross-probe just opened, and
/// returns whether it did.
///
/// **This is the whole of the "only into a tab we opened" rule's teeth.** The
/// caller gates on `openedTab`; everything below assumes that gate has already
/// been passed and is concerned only with *not* mounting a second inspector
/// into a tab that already has one.
///
/// Routed through [_readActive] because the Stage workspace and the panel
/// layout are both per-tab: the mount must land in the tab holding the trace
/// this coordinate resolved in, not in the root scope.
bool _mountCommitInspector(Ref ref, Map<String, Variable> available) {
  try {
    return mountRiscvCommitInspector(
          workspace: readActive(ref, stageWorkspaceProvider.notifier),
          current: readActive(ref, stageWorkspaceProvider),
          layout: readActive(ref, panelLayoutProvider.notifier),
          availableSignals: available,
          panelName: _autoStagePanelName(),
        ) !=
        null;
  } on Object {
    // "Nothing on this path throws" holds for the mount too. A landing that
    // already placed the cursor correctly must not be turned into an error by
    // a convenience that failed — the user simply adds the inspector by hand.
    return false;
  }
}

/// The localized name for the Stage panel the cross-probe creates.
///
/// Resolved off the root messenger's context — the same non-widget
/// localization route [_showOpenWaveformSnackBar] uses — because this runs on
/// an inbound socket message with no `BuildContext` of its own. A panel name is
/// a plain persisted string chosen once at creation (exactly as the user's own
/// `stagePanelDefaultName` is), so resolving it here and storing the result is
/// the same contract a hand-created panel has.
///
/// Falls back to the English literal when no messenger is mounted — a
/// server-only startup or a unit test. A panel that exists with an
/// untranslated name beats a hand-off that does nothing.
String _autoStagePanelName() {
  final messenger = rootScaffoldMessengerKey.currentState;
  if (messenger == null || !messenger.mounted) return 'RVFI Commit';
  return Localizations.of<L10N>(
        messenger.context,
        L10N,
      )?.riscvCommitLandingPanelName ??
      'RVFI Commit';
}

/// An element hand-off's reply, plus whether honouring it **opened a tab that
/// was not open before**.
///
/// That second bit is not cosmetic. A tab the cross-probe opened is one the
/// user has never arranged, so filling it in is a service; a tab that was
/// already open is the user's own arrangement, and rearranging it underneath
/// them is not. Every path that can open a tab reports which of the two it
/// did, and [_applyStreamCoordinate] is the only consumer.
@immutable
class _ElementOutcome {
  const _ElementOutcome(this.result, {this.openedTab = false, this.trace});

  /// The reply that rides back to the sender, unchanged by this wrapper.
  final CruxCxpHandlerResult result;

  /// True only when a **new** tab was created for this hand-off. Activating a
  /// tab that already held the file (the P21 dedupe) is false: nothing was
  /// created, and the user arranged what is there.
  final bool openedTab;

  /// The tab holding the trace a `source` hand-off opened or brought forward,
  /// set only when the trace loaded. It is where [_applyTimeMetadata] puts a
  /// time the message carries; null for every other element.
  final ProviderContainer? trace;
}

Future<_ElementOutcome> _dispatchCxpHighlight(
  Ref ref,
  ElementId element,
  Map<String, Object?> metadata,
  CxpStreamCoordinate? coordinate,
) async {
  // `ElementKind` is an open wire type; switch on the retained
  // `KnownElementKind` mirror so this stays an exhaustive switch, and let
  // the `null` case cover kinds minted by a peer built against a later
  // protocol revision.
  switch (element.kind.known) {
    case KnownElementKind.signal:
    case KnownElementKind.instance:
    case KnownElementKind.net:
    case KnownElementKind.port:
      return await _highlightSignalLikeOrOpen(ref, element.path, metadata);
    case KnownElementKind.scope:
      return _ElementOutcome(await _highlightScope(ref, element.path));
    case KnownElementKind.marker:
      return _ElementOutcome(await _highlightMarker(ref, element.path));
    case KnownElementKind.source:
      return await _highlightSource(ref, element.path, metadata, coordinate);
    case KnownElementKind.rule:
    case KnownElementKind.test:
    case KnownElementKind.breakpoint:
    case KnownElementKind.property:
    case KnownElementKind.timingPath:
    case KnownElementKind.cell:
    case null:
      // `null` = a kind this build has never heard of. Ignored gracefully,
      // with the same honored=false reply the known-but-unhandled kinds
      // get: the requester learns WaveCrux did nothing, and nothing throws.
      return const _ElementOutcome(
        CruxCxpHandlerResult(
          honored: false,
          reason: 'wavecrux does not handle that kind of element',
        ),
      );
  }
}

/// Highlights a signal-like [path] locally, and when that misses — no waveform
/// open, OR the signal isn't in the open waveform — falls back to the shared
/// workspace: reads `crux.design_id` from [metadata], resolves the
/// design's `waveform` artifact, opens it in a new tab (the same
/// [WaveformSourceNotifier.openFile] path the SimCrux `source` handoff uses),
/// and re-runs the highlight against the now-loaded source. This is the R8 fix:
/// a `notify_selection` / `request_highlight` that arrives with no matching
/// waveform open now resolves and opens the VCD instead of dead-ending on a
/// snackbar. Returns the original miss reason when nothing resolves, so the
/// caller can keep its existing actionable feedback.
Future<_ElementOutcome> _highlightSignalLikeOrOpen(
  Ref ref,
  String path,
  Map<String, Object?> metadata,
) async {
  final local = await _highlightSignalLike(ref, path);
  // The waveform was already open and the signal resolved in it — no tab was
  // created, so nothing downstream may rearrange this tab.
  if (local.honored) return _ElementOutcome(local);
  final opened = await _openDesignWaveformFromWorkspace(ref, metadata);
  if (!opened.loaded) return _ElementOutcome(local);
  // openFile creates AND activates the tab, so `_readActive` now resolves the
  // freshly-loaded source: re-run the same leaf-matching highlight against it.
  return _ElementOutcome(
    await _highlightSignalLike(ref, path),
    openedTab: opened.openedTab,
  );
}

/// Resolves `crux.design_id` from [metadata] against the shared workspace and,
/// if a `waveform` artifact is recorded for that design, opens it in a new tab.
/// Returns whether a waveform was opened. The join is one-directional: the
/// consumer never re-derives an id from the file it opens — it trusts the
/// sender's `crux.design_id` and lets [resolveWaveformArtifactPath] pick the
/// file, so out-of-tree outputs and tb-vs-DUT scope naming never break it.
Future<({bool loaded, bool openedTab})> _openDesignWaveformFromWorkspace(
  Ref ref,
  Map<String, Object?> metadata,
) async {
  const nothing = (loaded: false, openedTab: false);
  final designId = metadata[cxpDesignIdMetadataKey];
  if (designId is! String || designId.isEmpty) return nothing;
  final path = resolveWaveformArtifactPath(ref, designId);
  if (path == null) return nothing;
  final opened = await _openWaveformInNewTab(ref, path);
  return (loaded: opened.loaded, openedTab: opened.openedTab);
}

/// Opens the waveform at absolute [path] via the same workspace-then-source
/// path File→Open and the SimCrux handoff use, and returns whether the source
/// is loaded without error (`loaded`), whether a **new tab was created for
/// it** (`openedTab`), and whether the tab now holds a **new session** with
/// nothing of the user's in it (`newSession`).
///
/// The first two are deliberately separate answers. Activating a tab that
/// already held the file loads a source without creating anything, and a
/// caller that conflated the two would treat the user's own arranged tab as
/// fair game for rearrangement.
///
/// `newSession` is true for a new tab, and for a tab that was in the
/// workspace but never loaded and had no sidecar: it was opened as a new
/// session here, and whatever it shows came from the organization's session
/// template, not from the user. A caller fills such a tab in as it fills a
/// new one. A never-loaded tab that had a sidecar is the user's saved session
/// again, and a loaded tab is the user's: both are false.
///
/// P21 dedupe: BEFORE opening a new tab, check whether [path] is already open
/// in ANY tab — active or not. If it is, ACTIVATE that existing tab (rather
/// than opening a second instance of the same file) so the follow-up
/// add/select/reveal lands in it. Only when the file isn't open anywhere do we
/// open a fresh tab. File identity is matched on the tab's recorded
/// [WavecruxTab.filePath] via [tabListProvider] — the same "is this file open"
/// lookup File→Open's `_openOrFocusFile` uses — not an ad-hoc string compare.
Future<({bool loaded, bool openedTab, bool newSession})> _openWaveformInNewTab(
  Ref ref,
  String path,
) async {
  final alreadyOpen = ref
      .read(tabListProvider)
      .where((t) => t.filePath == path)
      .toList(growable: false);
  if (alreadyOpen.isNotEmpty) {
    // Activate the existing tab. `setActiveTab` switches both the tab AND its
    // pane, so a match in a non-active pane is focused too; awaiting the
    // mutation lets `_readActive`/`activeTabContainer` resolve to it on the
    // subsequent highlight re-run.
    final tabId = alreadyOpen.first.id;
    await ref.wavecruxWorkspace.setActiveTab(tabId);
    final container = ref.read(tabContainerManagerProvider).containerFor(tabId);
    // A restored-but-deferred tab may not have loaded its source yet; load it
    // so the follow-up highlight has variables to match against, as File >
    // Open's dedupe does: its sidecar, else a new session offered the
    // template. When the activation started the deferred-load listener's load
    // of it, this waits for that load instead of starting a second one. A tab
    // that is already loaded is left untouched (no needless reload).
    final load = await loadFocusedTab(container, path);
    final loaded = container.read(waveformSourceProvider);
    // Reused, not created: the user arranged this tab, unless it only just
    // got its first session here.
    return (
      loaded: loaded is! AsyncError && loaded.value != null,
      openedTab: false,
      newSession: load == UnloadedTabLoad.newSession,
    );
  }
  final tabId = await ref.wavecruxWorkspace.openFile(path);
  final container = ref.read(tabContainerManagerProvider).containerFor(tabId);
  await container.read(waveformSourceProvider.notifier).openFile(path);
  // A new tab with no saved session, as from File > Open, so it is offered the
  // organization's session template, and before the follow-up highlight adds
  // its signal: the template replaces the signal list, so seeding after the
  // highlight would drop the signal the peer asked for. A loaded tab reused
  // above is not offered it; a never-loaded one was offered it by its load.
  await seedOrgSessionTemplateLogging(container);
  final loaded = container.read(waveformSourceProvider);
  return (
    loaded: loaded is! AsyncError && loaded.value != null,
    openedTab: true,
    newSession: true,
  );
}

Future<CruxCxpHandlerResult> _highlightSignalLike(
  Ref ref,
  String path,
) async {
  final source = readActive(ref, waveformSourceProvider).value;
  if (source == null) {
    // Actionable, user-facing reason: a net/signal reference carries no file
    // to open (unlike the `source` kind), so all WaveCrux can do is tell the
    // user to open a waveform first. On an inbound `notify_selection` this
    // reason is surfaced as a local snackbar (see [handleInboundSelection]);
    // on a `request_highlight` it rides back to the sender as the ack reason.
    return const CruxCxpHandlerResult(
      honored: false,
      reason: _noWaveformReason,
    );
  }
  final allVars = source.findVariables(const SignalFilter());
  final index = WaveSignalIndex.fromVariables(allVars);
  final Variable match;
  switch (_resolveSignalLike(path, allVars, index)) {
    case null:
      return const CruxCxpHandlerResult(
        honored: false,
        reason: 'element not found',
      );
    case _SignalLikeAmbiguous(:final name):
      // More than one wire holds the path the request names: highlighting
      // one of them would show the peer's element on another wire. Declined,
      // naming the holders, as the command line refuses the path.
      return CruxCxpHandlerResult(
        honored: false,
        reason: index.notFoundMessage(name, null),
      );
    case _SignalLikeFound(:final variable):
      match = variable;
  }
  // Add the signal if it's not already in the viewer; focus it either way.
  final entries = readActive(ref, signalGroupsProvider).entries;
  final alreadyPresent = entries.any(
    (e) => e.signalRef == match.signalRef,
  );
  if (!alreadyPresent) {
    readActive(ref, signalGroupsProvider.notifier).addSignals([match]);
  }
  // selectedSignalProvider is the CXP server's own global focus, genuinely
  // root-scoped, so it is read off the root ref. It must keep being written
  // (the Cross-Probe panel's per-peer send and a later cursor broadcast read
  // it), but as a peer's write: the selection emitter does not send a
  // selection a peer asked for back out as WaveCrux's own. Two apps that both
  // did kept a multi-register cross-probe bouncing between them without end.
  ref.read(selectedSignalProvider.notifier).selectFromPeer(match.signalRef);
  // …but the VIEWER draws its selected/highlighted row from the PER-TAB
  // `selectedVariablesProvider` (a set keyed by fullPath / row identity), not
  // the root focus. Without also selecting it there the cross-probed signal
  // appears on the canvas but never visibly highlights — the payoff bug of the
  // CXP cross-probe path. Route through `_readActive` so it lands in the active
  // tab's container, and replace the selection with just this signal.
  readActive(
    ref,
    selectedVariablesProvider.notifier,
  ).selectOnly(match.fullPath);
  // Auto-reveal: bring the cross-probed signal's lane into view (expanding its
  // group if collapsed). Without this the selection highlights on the canvas
  // and in the side panes, but a signal below the fold gives the user no cue
  // to scroll. Reveal is gated to this inbound/programmatic path so a manual
  // click never yanks the viewport.
  readActive(
    ref,
    revealSignalRequestProvider.notifier,
  ).request(match.fullPath);
  return CruxCxpHandlerResult.ok;
}

/// The `reason` a signal-like highlight returns when no waveform is loaded.
/// Kept as a constant so the inbound-selection snackbar path can recognise
/// this specific failure without string-fragility.
const String _noWaveformReason = 'no waveform file loaded';

/// Resolves an inbound signal-like [path] against the loaded [allVars],
/// tiered so a cross-tool reference matches without introducing false
/// positives:
///
/// 1. **Exact** — `fullPath` or opaque `signalRef` equals [path]. Highest
///    priority; a WaveCrux-native reference always wins here.
/// 2. **Leaf suffix** — the trailing `.`-separated segment of [path] (e.g.
///    `sample_a` in NetCrux's `cdc_capture.sample_a`) matched against
///    `fullPath` ending in `.<leaf>`, `fullPath == leaf` (top-level signal),
///    or `signalRef == leaf`. This is what lets a NetCrux net name resolve
///    to the differently-rooted testbench path `tb_cdc_capture.dut.sample_a`.
///
/// When several variables tie at the leaf tier, the one whose own scope path
/// agrees with the INBOUND scope path over the most trailing segments wins;
/// shortest `fullPath` (then lexicographic) breaks a genuine tie so the choice
/// stays deterministic.
///
/// **Why scope agreement rather than plain shortest-path.** The peer sends a
/// full hierarchical path — `picorv32.genblk2.pcpi_div.pcpi_rd` — and taking
/// only the leaf throws away every segment that could disambiguate it. When a
/// submodule port name is *also* a net name in the parent (extremely common:
/// the parent declares `pcpi_rd` and connects the child's `pcpi_rd` to
/// `pcpi_div_rd`), shortest-path picks the parent's — which is a different wire
/// carrying a different value. The failure is silent and confident, which is
/// the worst shape a resolution bug can take: the user sees a plausible value
/// highlighted on the wrong signal and has no signal that anything went wrong.
///
/// Measured on picorv32 elaborated with ENABLE_MUL/ENABLE_DIV (two real
/// submodules behind `generate` blocks) cross-referenced against an Icarus VCD
/// of the full hierarchy — 229 public nets, three modules:
///
/// | matcher | exactly correct | wrong wire | unresolved |
/// |---|---|---|---|
/// | leaf + shortest path | 197 (86.0%) | 8 | 0 |
/// | leaf + scope agreement | 218 (95.2%) | 0 | 0 |
///
/// The 11 remaining non-exact matches under scope agreement are all top-level
/// boundary ports resolving to the testbench's own copy — the same wire seen
/// from one scope up, verified by identical value streams in the dump — so the
/// annotated value is right and only the label is one level off. That is 229 of
/// 229 value-correct.
///
/// Note what did NOT change: zero misses either way. The old matcher always
/// found *something*; it just sometimes found the wrong thing.
///
/// **A path more than one wire holds** (a dump declaring each bit of a
/// register on its own: wellen names `q [3]` and `q [1]` both `q`) is
/// [_SignalLikeAmbiguous] at either tier, never one of its holders: they
/// tie exactly on every score above, so any pick would be arbitrary. Each
/// holder is matched by its path and declared index instead (`tb.dut.q[3]`),
/// the name [WaveSignalIndex] gives it. Null when nothing matches.
_SignalLikeResolution? _resolveSignalLike(
  String path,
  List<Variable> allVars,
  WaveSignalIndex index,
) {
  if (index.ambiguous.containsKey(path)) return _SignalLikeAmbiguous(path);
  final exact = index.resolve(path);
  if (exact != null) return _SignalLikeFound(exact);
  final leaf = _signalLikeLeaf(path);
  if (leaf.isEmpty) return null;
  final suffix = '.$leaf';
  final sentSegments = _signalLikeScopeTail(path);
  Variable? best;
  var bestAgreement = -1;
  // A Verilog escaped identifier keeps its `\` in the dump (`\mem[0]`) but
  // not in a netlist's or editor's name for it (`mem[0]`).
  final bareLeaf = _withoutEscape(leaf);
  for (final v in allVars) {
    final isLeafMatch =
        v.fullPath.endsWith(suffix) ||
        v.fullPath == leaf ||
        v.signalRef == leaf ||
        _withoutEscape(v.name) == bareLeaf;
    if (!isLeafMatch) continue;
    final agreement = _trailingAgreement(v.fullPath.split('.'), sentSegments);
    if (best == null ||
        agreement > bestAgreement ||
        (agreement == bestAgreement &&
            (v.fullPath.length < best.fullPath.length ||
                (v.fullPath.length == best.fullPath.length &&
                    v.fullPath.compareTo(best.fullPath) < 0)))) {
      best = v;
      bestAgreement = agreement;
    }
  }
  if (best == null) return null;
  // The winner's path is held by several wires: they all scored the same.
  if (index.ambiguous.containsKey(best.fullPath)) {
    return _SignalLikeAmbiguous(best.fullPath);
  }
  return _SignalLikeFound(best);
}

/// What [_resolveSignalLike] made of an inbound signal-like path.
sealed class _SignalLikeResolution {
  const _SignalLikeResolution();
}

/// The one variable the path names.
final class _SignalLikeFound extends _SignalLikeResolution {
  const _SignalLikeFound(this.variable);
  final Variable variable;
}

/// The path resolved to [name], which more than one variable holds.
final class _SignalLikeAmbiguous extends _SignalLikeResolution {
  const _SignalLikeAmbiguous(this.name);
  final String name;
}

/// [name] without the leading `\` of a Verilog escaped identifier.
String _withoutEscape(String name) =>
    name.startsWith(r'\') ? name.substring(1) : name;

/// How many trailing segments [candidate] and [sent] share.
///
/// Compared from the leaf backwards because the two hierarchies are rooted
/// differently by construction — the waveform is rooted at the testbench
/// (`testbench.uut.…`) and the netlist at the design top (`picorv32.…`) — so
/// only the tail can ever agree. Anchoring at the root would score every
/// candidate zero and reduce this to the old behaviour.
int _trailingAgreement(List<String> candidate, List<String> sent) {
  var n = 0;
  while (n < candidate.length &&
      n < sent.length &&
      candidate[candidate.length - 1 - n] == sent[sent.length - 1 - n]) {
    n++;
  }
  return n;
}

/// The inbound [path] split into scope segments, with any legacy
/// `:port:` / `:net:` / `:cell:` marker stripped first so a marked path from an
/// older peer contributes its scope segments too rather than scoring zero.
List<String> _signalLikeScopeTail(String path) {
  const markers = <String>[':port:', ':net:', ':cell:'];
  var cut = -1;
  var markerLen = 0;
  for (final marker in markers) {
    final idx = path.lastIndexOf(marker);
    if (idx > cut) {
      cut = idx;
      markerLen = marker.length;
    }
  }
  // Keep the segments BEFORE the marker as scope (`fsm_lock` in
  // `fsm_lock:port:state`) and the tail after it as the leaf.
  final head = cut >= 0 ? path.substring(0, cut) : '';
  final tail = cut >= 0 ? path.substring(cut + markerLen) : path;
  return <String>[
    if (head.isNotEmpty) ...head.split('.'),
    ...tail.split('.'),
  ];
}

/// Extracts the trailing signal leaf from an inbound signal-like [path].
///
/// A NetCrux net/port cross-probe now arrives as a clean dot-joined name
/// (`cdc_capture.sample_a`, `fsm_lock.state`), whose leaf is just the last
/// `.`-separated segment. But a peer built before that fix — or a code path
/// that still uses `buildElementPath`'s marked form — can send a MARKED path
/// like `fsm_lock:port:state`, `<scope>:net:<id>`, or `<scope>:cell:<name>`,
/// which has no dot before the leaf. Splitting such a path on `.` alone yields
/// the whole string, so it never leaf-matches. This tolerates those markers by
/// first taking the segment after the LAST `:port:` / `:net:` / `:cell:` marker,
/// then dot-splitting that tail. A clean, unmarked path has no marker and falls
/// straight through to the plain dot split, so exact/clean matching is unchanged.
String _signalLikeLeaf(String path) {
  const markers = <String>[':port:', ':net:', ':cell:'];
  var cut = -1;
  var markerLen = 0;
  for (final marker in markers) {
    final idx = path.lastIndexOf(marker);
    if (idx > cut) {
      cut = idx;
      markerLen = marker.length;
    }
  }
  final tail = cut >= 0 ? path.substring(cut + markerLen) : path;
  return tail.split('.').last;
}

Future<CruxCxpHandlerResult> _highlightScope(
  Ref ref,
  String path,
) async {
  final source = readActive(ref, waveformSourceProvider).value;
  if (source == null) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'no waveform file loaded',
    );
  }
  final allVars = source.findVariables(const SignalFilter());
  final scopeVars = allVars
      .where((v) => v.fullPath.startsWith('$path.'))
      .toList(growable: false);
  if (scopeVars.isEmpty) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'scope not found',
    );
  }
  // Reuse the same addSignals path WCP's recursive add_items uses;
  // dedupe against already-present entries.
  final entries = readActive(ref, signalGroupsProvider).entries;
  final present = <String>{for (final e in entries) e.signalRef ?? ''};
  final toAdd = scopeVars
      .where((v) => !present.contains(v.signalRef))
      .toList(growable: false);
  if (toAdd.isNotEmpty) {
    readActive(ref, signalGroupsProvider.notifier).addSignals(toAdd);
  }
  return CruxCxpHandlerResult.ok;
}

Future<CruxCxpHandlerResult> _highlightMarker(
  Ref ref,
  String path,
) async {
  // WaveCruxNameResolver guarantees a valid marker path (single lowercase
  // letter) before it reaches us, but be defensive — a peer that
  // bypassed the resolver may still send malformed input.
  if (path.length != 1 ||
      path.codeUnitAt(0) < 0x61 ||
      path.codeUnitAt(0) > 0x7A) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'invalid marker name',
    );
  }
  final markerTime = readActive(ref, markerStateProvider).getMarker(path);
  if (markerTime == null) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'marker not set',
    );
  }
  readActive(
    ref,
    cursorStateProvider.notifier,
  ).placePrimary(markerTime, fromPeer: true);
  return CruxCxpHandlerResult.ok;
}

/// Waveform-file extensions a CXP source highlight is allowed to open.
/// Compared case-insensitively against the tail of the element path.
const _waveformExtensions = ['.vcd', '.fst', '.ghw', '.wavecrux'];

/// The rule a `request_highlight(source)` waveform path is held to: the
/// containment floor only — absolute, well-formed, no NUL — and deliberately
/// not the open-directory roots [cxpPathContainmentProvider] applies to
/// `request_open_source`. `request_open_artifact` is held to the floor too
/// ([kCxpOpenArtifactContainment]).
///
/// This door is SimCrux's "Debug in WaveCrux" hand-off. The waveform it names
/// sits in a simulation run folder the user has never opened in WaveCrux, so
/// no tab and no recent-files entry covers it, and a roots check would refuse
/// every hand-off. The peer presenting it already holds this process's
/// per-process auth token, which makes it a same-user process; what the floor
/// still refuses is the shape a path must never take on its way into a file
/// open — a relative path resolved against whatever directory WaveCrux was
/// launched from, or a NUL that truncates it.
const CxpPathContainment _kSourceHandoffFloor = CxpPathContainment();

/// Handles a `request_highlight` for an [ElementKind.source] element.
///
/// Two distinct meanings share the `source` kind. When the path names a
/// waveform file (a recognized extension in [_waveformExtensions]), this is
/// the cross-app "Debug in WaveCrux" handoff: a sibling
/// product — e.g. SimCrux — points WaveCrux at a dump it produced and expects
/// WaveCrux to OPEN it. The handoff opens the waveform in a NEW tab titled by
/// the file's basename (never clobbering the user's current tab) and works
/// from the welcome screen too: [WaveCruxWorkspaceNotifier.openFile] creates
/// AND activates the tab, and the waveform is then loaded into that tab's own
/// container via the same [WaveformSourceNotifier.openFile] path File→Open
/// uses (`viewer_screen` `_openPath`), so convert-on-open, sandbox-bookmark,
/// and viewer-reset behaviour stays identical to a normal open. A trace that
/// is already open in some tab is not opened again: that tab is brought
/// forward ([_openWaveformInNewTab]).
///
/// If a `notify_selection` preceded this open (the "which signals to show"
/// hint the dispatcher sends first), its suggested signals are resolved
/// against the freshly-loaded source and placed on the new tab's canvas. A
/// formal trace that arrives with no such hint gets every signal instead
/// ([_applyDefaultFormalSignals]). An existing tab that already shows signals
/// keeps them, unless it was never loaded and this hand-off gave it a new
/// session: then the rows it shows are the organization's session template,
/// and the suggestions go on top of them, as on a new tab. A never-loaded tab
/// with a sidecar is the user's saved session again and keeps its rows.
///
/// Any other source path is an RTL source citation (e.g. a `.v:line:col` lint
/// location a LintCrux cross-probe sends, or RTL source-code navigation). The
/// scenario intent — nudge the cursor to the signal near that source line —
/// needs a source-line→signal mapping WaveCrux does not have in v1: it holds a
/// waveform, never the RTL, and the citation carries no signal identifier (only
/// `file:line:column`), so there is nothing to resolve a lane from. Rather than
/// fake it, reply honored=false with a reason that (a) states that v1 limit so
/// an originator like LintCrux can surface "WaveCrux can't map a source
/// line to a signal yet", and (b) keeps the `request_open_source` retry hint for
/// the RTL-navigation caller. This honored=false-with-reason IS the documented
/// v1 behaviour for source citations.
///
/// Failure modes:
/// * A path that is not absolute and well-formed (relative, empty, carrying
///   a NUL) → `honored: false` with [CxpPathContainment]'s floor reason, and
///   nothing is opened. See [_kSourceHandoffFloor] for why this door gets the
///   floor and not the open-directory roots.
/// * Missing / unreadable / unparseable waveform → `honored: false`,
///   `reason: "failed to open the waveform"` (the notifier lands in
///   [AsyncError]).
///
/// [metadata] is the request's. When it names an equivalence trace's two
/// halves (`formal.eqy.gold_scope`, `formal.eqy.gate_scope`, CXP §9.3.1), the
/// new tab is arranged by [_applyEqyPairing] after the suggested signals.
///
/// A trace that loaded is returned as the outcome's [_ElementOutcome.trace],
/// the tab in which [dispatchCxpHighlight] then places the request's `time`
/// (CXP §9.3.3) or `crux.time_ps`.
Future<_ElementOutcome> _highlightSource(
  Ref ref,
  String path,
  Map<String, Object?> metadata,
  CxpStreamCoordinate? coordinate,
) async {
  final lower = path.toLowerCase();
  final isWaveform = _waveformExtensions.any(lower.endsWith);
  if (!isWaveform) {
    return const _ElementOutcome(
      CruxCxpHandlerResult(
        honored: false,
        reason:
            'no signal mapping for a source-line citation yet — '
            'retry as request_open_source to open the file',
      ),
    );
  }
  // Checked AFTER the extension test on purpose: the branch above opens
  // nothing, and its "retry as request_open_source" reply is the documented
  // answer to a source citation. The reason rides back in the ack and never
  // repeats the path.
  final refusal = _kSourceHandoffFloor.refuse(path);
  if (refusal != null) {
    return _ElementOutcome(
      CruxCxpHandlerResult(honored: false, reason: refusal),
    );
  }
  // A trace that is already open is brought forward, not opened a second
  // time: a "Debug in WaveCrux" followed by a cross-probe of the same row
  // names the same file twice, and the second must land in the first's tab.
  final opened = await _openWaveformInNewTab(ref, path);
  final tabId = ref.read(activeTabIdProvider);
  final container = ref.read(tabContainerManagerProvider).containerFor(tabId);
  if (!opened.loaded) {
    return _ElementOutcome(
      // The error text carries the path it failed on, so a fixed phrase goes
      // on the wire (CXP §9.11).
      const CruxCxpHandlerResult(
        honored: false,
        reason: 'failed to open the waveform',
      ),
      // A tab this hand-off created exists — it just holds an error. Nothing
      // may be mounted into it: there is no trace to bind against.
      openedTab: opened.openedTab,
    );
  }
  final source = container.read(waveformSourceProvider).value;
  // A tab this hand-off created, a never-loaded one it just gave a new session
  // (whose rows, if any, are the organization's template, as on a new tab),
  // or one the user left with nothing on its canvas, is filled in. A tab that
  // already shows signals is the user's own arrangement and is left as it is;
  // the stash is still emptied so the hints of this hand-off do not leak into
  // a later one.
  final fresh =
      opened.openedTab ||
      opened.newSession ||
      container.read(signalGroupsProvider).entries.isEmpty;
  if (fresh) {
    _applySuggestedSignals(ref, container, source);
    _applyEqyPairing(container, source, metadata);
    _applyDefaultFormalSignals(container, source, metadata, coordinate);
  } else {
    ref.read(cxpSuggestedSignalsProvider.notifier).take();
  }
  return _ElementOutcome(
    CruxCxpHandlerResult.ok,
    openedTab: opened.openedTab,
    trace: container,
  );
}

/// The most signals [_applyDefaultFormalSignals] puts on a canvas.
///
/// A formal trace is a few hundred signals; the cap only keeps a hand-off of
/// an unusually large design from filling the canvas with all of it.
const int kFormalDefaultSignalLimit = 1000;

/// Puts the trace's signals on the canvas of a formal hand-off that arrived
/// without a list of signals to show.
///
/// "Debug in WaveCrux" sends one (`<scope>.*` for each top scope of the
/// trace, ahead of the highlight); the cross-probe of a formal row sends the
/// trace, its coordinate and the `formal.` keys and nothing more, so its tab
/// opened with a cursor on the failing step and an empty canvas. A formal
/// trace is the solver's whole answer, small by construction, and the point of
/// opening it is to read it, so with nothing suggested every signal is shown.
///
/// A no-op unless the hand-off is formal (a `formal.trace_step` coordinate, or
/// a registered `formal.` metadata key) and the canvas is still empty, which
/// leaves a suggested list, an equivalence arrangement and any other trace
/// untouched.
void _applyDefaultFormalSignals(
  ProviderContainer container,
  WaveformDataSource? source,
  Map<String, Object?> metadata,
  CxpStreamCoordinate? coordinate,
) {
  if (source == null) return;
  final formal =
      (coordinate != null &&
          FormalStreamCoordinateResolver.implementsStream(
            coordinate.streamId,
          )) ||
      metadata.keys.any((key) => key.startsWith('formal.'));
  if (!formal) return;
  if (container.read(signalGroupsProvider).entries.isNotEmpty) return;
  final all = source.findVariables(const SignalFilter());
  if (all.isEmpty) return;
  container
      .read(signalGroupsProvider.notifier)
      .addSignals(all.take(kFormalDefaultSignalLimit).toList());
}

/// Arranges an equivalence-check trace on the tab [container] holds: the
/// miter's outputs first, then the gold and gate designs as a pair of groups
/// ([EqyTracePairing]). A no-op unless [metadata] names both scopes and the
/// trace holds them; the keys are advisory, so a trace without them opens
/// exactly as any other.
///
/// Only ever called on a tab this hand-off has just created, so the
/// arrangement rearranges nothing the user made.
void _applyEqyPairing(
  ProviderContainer container,
  WaveformDataSource? source,
  Map<String, Object?> metadata,
) {
  if (source == null) return;
  final scopes = EqyTracePairing.scopesFrom(metadata);
  if (scopes == null) return;
  final arrangement = EqyTracePairing.arrange(
    source.findVariables(const SignalFilter()),
    goldScope: scopes.gold,
    gateScope: scopes.gate,
  );
  if (arrangement == null) return;
  container
      .read(signalGroupsProvider.notifier)
      .prependArrangement(
        lead: arrangement.miterOutputs,
        groups: [
          (name: arrangement.goldScope, signals: arrangement.gold),
          (name: arrangement.gateScope, signals: arrangement.gate),
        ],
      );
}

/// Drains the stashed `notify_selection` signal paths, resolves each against
/// [source], and adds the matches to [container]'s signal list via the same
/// `addSignals` path [_highlightSignalLike] uses. Consume-once: the stash is
/// emptied here so an unrelated later source-open starts with a clean canvas.
/// Unresolvable entries are skipped; an empty stash is a no-op.
void _applySuggestedSignals(
  Ref ref,
  ProviderContainer container,
  WaveformDataSource? source,
) {
  final suggested = ref.read(cxpSuggestedSignalsProvider.notifier).take();
  if (source == null || suggested.isEmpty) return;
  final allVars = source.findVariables(const SignalFilter());
  final resolved = resolveSuggestedSignals(suggested, allVars);
  if (resolved.isNotEmpty) {
    container.read(signalGroupsProvider.notifier).addSignals(resolved);
    // Give the handoff ONE clear focus rather than a wall of highlights: the
    // whole suggested set is added to the canvas above, but only the PRIMARY
    // suggestion is selected. `notify_selection` carries no explicit primary,
    // so the first resolved entry is the primary. Selecting the entire set (the
    // old behaviour) lit up every added lane at once and read as noise. The
    // per-tab selection is a set keyed by fullPath; `selectOnly` narrows it to
    // the primary. Written straight through the freshly-opened tab's own
    // [container].
    final primary = resolved.first;
    container
        .read(selectedVariablesProvider.notifier)
        .selectOnly(primary.fullPath);
    // Reveal the primary suggested signal so the handoff lands with its lane
    // scrolled into view, not merely selected somewhere below the fold.
    container
        .read(revealSignalRequestProvider.notifier)
        .request(primary.fullPath);
  }
}

/// Resolves the `notify_selection` [suggested] entries against [allVars],
/// returning the de-duplicated (by [Variable.signalRef]) variables in
/// first-match order. Exposed for testing; production callers reach it via
/// [_applySuggestedSignals].
@visibleForTesting
List<Variable> resolveSuggestedSignals(
  List<String> suggested,
  List<Variable> allVars,
) {
  final resolved = <Variable>[];
  final seen = <String>{};
  for (final wanted in suggested) {
    for (final v in _resolveSuggestion(wanted, allVars)) {
      if (seen.add(v.signalRef)) resolved.add(v);
    }
  }
  return resolved;
}

/// Resolves one `notify_selection` entry against [allVars].
///
/// SimCrux's "Debug in WaveCrux" handoff sends a list of exact signal names
/// and globs, in order, and [_applySuggestedSignals] selects the first
/// variable that resolves as the primary. For a simulation row the list is the
/// project's `signals_of_interest` names (`tb.dut.pc`), or with none the glob
/// `'<top>.*'` for the test's top module; for a Verilator VCD each name is
/// sent under its `TOP.` wrapper (`TOP.tb.dut.pc`), and for an FST in both
/// spellings, the `TOP.` one first, since only one of them can match. A
/// formal row sends `'<scope>.*'` for each top scope of its trace. An entry is
/// therefore interpreted as:
///
/// * A trailing-`.*` glob (`'<prefix>.*'`) → a SCOPE-SUBTREE match: every
///   variable whose [Variable.fullPath] is `<prefix>` itself or lives under
///   it (starts with `'<prefix>.'`). This is the same scope-prefix rule
///   [_highlightScope] uses, and pulls in nested instance signals too (e.g.
///   `<top>.dut.…`). WaveCrux spells the top scope as its bare module name
///   with `.`-separated components and no synthetic root (wellen
///   `_buildScope`), so `<prefix>` lines up with the scope names SimCrux
///   writes.
/// * Any other glob (contains `*`) → a wildcard match of the whole pattern
///   against `fullPath` (`*` spans `.` separators).
/// * No `*` → the original exact match by opaque `signalRef` or `fullPath`.
Iterable<Variable> _resolveSuggestion(
  String wanted,
  List<Variable> allVars,
) {
  if (wanted.endsWith('.*')) {
    final prefix = wanted.substring(0, wanted.length - 2);
    return allVars.where(
      (v) => v.fullPath == prefix || v.fullPath.startsWith('$prefix.'),
    );
  }
  if (wanted.contains('*')) {
    final pattern = _globToRegExp(wanted);
    return allVars.where((v) => pattern.hasMatch(v.fullPath));
  }
  return allVars.where(
    (v) => v.signalRef == wanted || v.fullPath == wanted,
  );
}

/// Translates a glob into an anchored [RegExp]. Only `*` is special — it
/// matches any run of characters, `.` separators included; every other
/// character matches literally.
RegExp _globToRegExp(String glob) {
  final buf = StringBuffer('^');
  for (var i = 0; i < glob.length; i++) {
    final ch = glob[i];
    buf.write(ch == '*' ? '.*' : RegExp.escape(ch));
  }
  buf.write(r'$');
  return RegExp(buf.toString());
}

/// Metadata key SimCrux's "Debug in WaveCrux" handoff uses to carry the
/// signals to show (exact names and globs) on its `notify_selection`. Mirrors SimCrux's
/// `kSimcruxSuggestedSignalsKey` — a SimCrux-local metadata key, not a
/// crux_cxp shared constant, so it is spelled out literally here.
const String _kSimcruxSuggestedSignalsKey = 'simcrux.suggested_signals';

/// Handles an inbound CXP `notify_selection` end-to-end.
///
/// Two things happen, in order:
///
/// 1. **Stash** the selection for a possible following source-open handoff
///    ([stashCxpSelectionSignals]) — unchanged behaviour, and all the
///    SimCrux "Debug in WaveCrux" flow relies on.
/// 2. **Live highlight** — when the peer's selection names a signal-like
///    element (net/signal/instance/port) and a waveform is already open in
///    the active tab, highlight it immediately instead of waiting for a
///    source-open that may never come. This is what makes a NetCrux → WaveCrux
///    cross-probe visibly *do something* the instant the user clicks a CDC
///    crossing. When signal-like elements are present but no waveform is
///    loaded, a snackbar tells the user to open one first (a net reference
///    carries no file WaveCrux could open on its behalf).
///
/// Wired into `WaveCruxCxpRequestHandler.selection`.
void handleInboundSelection(
  Ref ref,
  List<ElementId> elements,
  Map<String, Object?> metadata,
) {
  stashCxpSelectionSignals(ref, elements, metadata);
  final signalLike = <ElementId>[
    for (final e in elements)
      if (_isSignalLikeKind(e.kind.known)) e,
  ];
  if (signalLike.isEmpty) return;
  unawaited(_liveHighlightInboundSelection(ref, signalLike, metadata));
}

/// Highlights the first resolvable signal-like element from an inbound
/// selection. Each element is resolved through [_highlightSignalLikeOrOpen], so
/// a miss on a not-open (or wrong) waveform now falls back to opening the
/// design's waveform from the shared workspace using the
/// selection's `crux.design_id` [metadata]. Only when nothing resolves AND there
/// is still no waveform open do we nudge the user to open one — a net reference
/// carries no file WaveCrux could open on its own. Fire-and-forget from
/// [handleInboundSelection].
Future<void> _liveHighlightInboundSelection(
  Ref ref,
  List<ElementId> signalLike,
  Map<String, Object?> metadata,
) async {
  for (final element in signalLike) {
    final result = await _highlightSignalLikeOrOpen(
      ref,
      element.path,
      metadata,
    );
    if (result.result.honored) {
      // A highlight was applied (possibly after opening the waveform). This
      // is a live selection, not a request, so the runtime does not bounce
      // the dock for it: the same setting gates it here.
      if (ref.read(cruxCxpSettingsProvider).requestAttention) {
        unawaited(requestUserAttention());
      }
      return;
    }
  }
  if (readActive(ref, waveformSourceProvider).value == null) {
    _showOpenWaveformSnackBar();
  }
}

/// Shows a transient toast asking the user to open a waveform. The text is
/// localized through the root messenger's context; a no-op when no messenger is
/// mounted (server-only startup). Only ever called on the UI isolate where the
/// widget binding is live.
void _showOpenWaveformSnackBar() {
  final messenger = rootScaffoldMessengerKey.currentState;
  if (messenger == null || !messenger.mounted) return;
  final l10n = Localizations.of<L10N>(messenger.context, L10N);
  if (l10n == null) return;
  CruxToasts.showInfo(l10n.cxpHighlightNoWaveform);
}

/// Records the suggested signals carried by an inbound CXP `notify_selection`
/// so the next source-open handoff ([_highlightSource]) can place the
/// matching signals on the freshly-opened tab's canvas. Called by
/// [handleInboundSelection] (which `WaveCruxCxpRequestHandler.selection`
/// calls).
///
/// The handoff's suggestions live in [metadata] under
/// [_kSimcruxSuggestedSignalsKey], NOT in [elements]: for this handoff
/// `elements` is just the source-VCD reference. They are a list of exact
/// names and globs, in order, the first that resolves being the primary
/// (e.g. `['tb.dut.pc', 'tb.dut.trap']` from a project's
/// `signals_of_interest`, `['TOP.tb.dut.pc']` for a Verilator VCD, or
/// `['tb.*']` with none; see [_resolveSuggestion]). As a fallback for other
/// senders that put real signal elements on the selection, signal-like
/// element paths are used when the metadata key is absent.
void stashCxpSelectionSignals(
  Ref ref,
  List<ElementId> elements,
  Map<String, Object?> metadata,
) {
  // Primary channel: the SimCrux metadata names and globs. Guard the shape —
  // the value is untrusted wire data: it must be a List (a non-List value is
  // ignored, not cast), and only its String entries are usable.
  final rawGlobs = metadata[_kSimcruxSuggestedSignalsKey];
  if (rawGlobs is List) {
    final globs = rawGlobs.whereType<String>().toList();
    if (globs.isNotEmpty) {
      ref.read(cxpSuggestedSignalsProvider.notifier).set(globs);
      return;
    }
  }
  // Fallback: signal-like element paths (scopes, markers, source refs are
  // ignored). Empty for the SimCrux handoff, which carries no signal elements.
  final paths = <String>[
    for (final e in elements)
      if (_isSignalLikeKind(e.kind.known)) e.path,
  ];
  ref.read(cxpSuggestedSignalsProvider.notifier).set(paths);
}

bool _isSignalLikeKind(KnownElementKind? kind) =>
    kind == KnownElementKind.signal ||
    kind == KnownElementKind.instance ||
    kind == KnownElementKind.net ||
    kind == KnownElementKind.port;

/// Stash for the signal paths carried by the most-recent inbound CXP
/// `notify_selection`. The "Debug in WaveCrux" handoff sends a
/// `notify_selection` (the signals to show) immediately before the
/// `request_highlight(source)` that opens the waveform; [_highlightSource]
/// drains this stash once the file has loaded and places those signals on the
/// fresh tab's canvas. Consume-once so a later unrelated source-open starts
/// with an empty canvas.
@Riverpod(keepAlive: true)
class CxpSuggestedSignals extends _$CxpSuggestedSignals {
  @override
  List<String> build() => const [];

  /// Records the signal paths from an inbound `notify_selection`.
  void set(List<String> paths) {
    state = List<String>.unmodifiable(paths);
  }

  /// Returns the stashed paths and clears the stash (consume-once).
  List<String> take() {
    final paths = state;
    state = const [];
    return paths;
  }
}

/// Adapts inbound CXP `request_open_artifact` payloads onto WaveCrux's
/// waveform-open path. A peer names a shared *design* ([designId]) and the
/// *kind* of artifact it wants opened ([artifactKind]); WaveCrux consumes only
/// `waveform` artifacts, resolves the concrete file through its own shared
/// workspace store (preferring that over the sender's [hintPath], whose
/// absolute path may not exist on this machine's layout), opens it in a new
/// tab, and requests attention. Replies honored=false with a reason — rather
/// than silently ignoring — when the kind isn't a waveform, neither a record
/// nor a hint names a file, the path fails the floor
/// ([kCxpOpenArtifactContainment]: empty, relative, a NUL, or padded with
/// white space), it is not a file here, or the open fails.
///
/// A waveform WaveCrux has never opened is honoured: this route is not
/// rooted in the directories the user has opened, and
/// [kCxpOpenArtifactContainment] says why.
Future<CruxCxpHandlerResult> dispatchCxpOpenArtifact(
  Ref ref,
  String designId,
  String artifactKind,
  String? hintPath,
) async {
  if (artifactKind != kCxpWaveformArtifactKind) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'wavecrux opens only waveform artifacts',
    );
  }
  final path = await resolveOpenArtifactWaveformPath(ref, designId) ?? hintPath;
  if (path == null) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'no waveform artifact recorded for that design',
    );
  }
  // CXP §11: the same scrutiny the wire's `file_path` gets, applied to the
  // value about to be opened rather than to the value looked up. The sender
  // chose the `design_id` that selected this record, the hint that may have
  // supplied it, and — the workspace directory being user-writable —
  // possibly the record itself, so "we resolved it ourselves" is not a
  // provenance. On this route that scrutiny is the floor, judged on the
  // exact string opened below; see [kCxpOpenArtifactContainment] for why it
  // is not the open directories. The reason travels back in the ack and
  // never repeats the path (CXP §9.11).
  final refusal = kCxpOpenArtifactContainment.refuse(path);
  if (refusal != null) {
    return CruxCxpHandlerResult(honored: false, reason: refusal);
  }
  // The hint can name a file that is not there — the sender's path on its
  // own machine layout, or a dump since deleted — or something that is not
  // a file at all. Opening it would leave a tab holding nothing but an
  // error, so decline instead. Checked only after the floor, so a malformed
  // path is refused without this process ever looking at it. (A workspace
  // record never gets here missing: the store drops records whose file is
  // gone.)
  if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'the artifact is not a file here',
    );
  }
  final opened = await _openWaveformInNewTab(ref, path);
  if (!opened.loaded) {
    // No path in the reason: it travels back to the sender (CXP §9.11).
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'failed to open the waveform',
    );
  }
  return CruxCxpHandlerResult.ok;
}

/// Adapts inbound CXP `request_open_source` payloads onto a shell-out to
/// the editor command configured in [AppSettings.cxpEditorCommand]. An
/// empty command (the default) means CXP open-source is disabled — the
/// handler replies `honored: false`.
///
/// The runner is pluggable via [cxpEditorCommandRunnerProvider] so tests
/// can intercept the process invocation without launching a real editor.
///
/// [filePath] arrives over a socket, so this is the boundary at which it is
/// checked: [CxpPathContainment] refuses a path that is not absolute and
/// well-formed, and — once the session has directories open — one outside
/// them (CXP §11), before anything is spawned. The refusal reaches the peer
/// as the ack's `reason`. The header of `crux_io`'s spawn guards explains
/// why containment rather than escaping is the right instrument on a
/// `Process.run` argv.
///
/// This check is the one that keeps an editor to the directories the user
/// has opened. `LocalCxpServer` screens the wire value before dispatch, but
/// only with the floor: its one rule also screens a `request_open_artifact`
/// hint, which must not be rooted (see [kCxpOpenArtifactContainment]). The
/// rooted rule is applied here, on the value that becomes an editor argv,
/// whatever route reached this handler — it is also reachable from the WCP
/// front door.
Future<CruxCxpHandlerResult> dispatchCxpOpenSource(
  Ref ref,
  String filePath,
  int line,
  int? column,
) async {
  final settings = ref.read(appSettingsProvider).value;
  final command = settings?.cxpEditorCommand ?? '';
  if (command.trim().isEmpty) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'no editor command configured',
    );
  }
  final refusal = ref.read(cxpPathContainmentProvider).refuse(filePath);
  if (refusal != null) {
    return CruxCxpHandlerResult(honored: false, reason: refusal);
  }
  final target = column == null ? '$filePath:$line' : '$filePath:$line:$column';
  final runner = ref.read(cxpEditorCommandRunnerProvider);
  return await runner(command, target);
}

/// Type of the editor-command runner injected via
/// [cxpEditorCommandRunnerProvider]. The default implementation shells
/// to `Process.run`. Override in tests to capture invocations.
typedef CxpEditorCommandRunner =
    Future<CruxCxpHandlerResult> Function(
      String command,
      String target,
    );

/// Default editor-command runner: [runEditorCommand] against the live host.
Future<CruxCxpHandlerResult> _defaultEditorCommandRunner(
  String command,
  String target,
) => runEditorCommand(command, target);

/// Spawns one process for the editor-command runner. Injectable so a test can
/// see the argv without starting anything.
typedef CxpEditorProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

/// Splits [command] into argv tokens (whitespace-aware with single/double
/// quote handling), appends [target], and runs the process. Returns
/// `honored: true` on a zero exit code, otherwise a structured failure.
///
/// The editor name is resolved against [host] before the spawn. On Windows,
/// `CreateProcess` searches the calling process's current directory ahead of
/// PATH, and WaveCrux's current directory is whatever shell launched it — for
/// a developer, the repository being worked on — so a `code.exe` committed
/// there would otherwise win. An editor that nothing on PATH answers to is
/// refused as "editor not found" with nothing spawned, rather than handed on
/// bare to that same search. Off Windows the name is used as given.
///
/// The command is awaited for at most [deadline]. One still running then was
/// launched (a failed launch throws at once) and is an editor that waits for
/// its file to close, as `code --wait` or `subl -w` do: it stays open, and the
/// request is answered as honored now rather than when the file is closed.
///
/// [host] defaults to the live process and [run] to `Process.run`.
@visibleForTesting
Future<CruxCxpHandlerResult> runEditorCommand(
  String command,
  String target, {
  SpawnHost? host,
  CxpEditorProcessRunner? run,
  Duration deadline = kCxpEditorLaunchDeadline,
}) async {
  final tokens = _splitArgs(command);
  if (tokens.isEmpty) {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'editor command is empty',
    );
  }
  final args = <String>[...tokens.skip(1), target];
  try {
    final executable = (host ?? SpawnHost.current()).requireExecutable(
      tokens.first,
    );
    final result = await (run ?? Process.run)(
      executable,
      args,
    ).timeout(deadline);
    if (result.exitCode == 0) return CruxCxpHandlerResult.ok;
    return CruxCxpHandlerResult(
      honored: false,
      reason: 'editor exited with ${result.exitCode}',
    );
  } on TimeoutException {
    return CruxCxpHandlerResult.ok;
  } on ProcessException {
    // The exception names the executable and the arguments, the target path
    // among them, so a fixed phrase goes on the wire (CXP §9.11).
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'editor not found',
    );
  } on Object {
    return const CruxCxpHandlerResult(
      honored: false,
      reason: 'editor could not be launched',
    );
  }
}

/// How long [runEditorCommand] waits for the editor command to return before
/// it answers the peer. Most editor commands hand the file to a running editor
/// and return at once.
const Duration kCxpEditorLaunchDeadline = Duration(seconds: 10);

/// Whitespace-aware argv splitter. Honors single and double quotes; does
/// not handle backslash escapes. Sufficient for typical editor command
/// shapes (`code -g`, `subl -a`, `nvr --remote-silent`, `emacsclient -n`).
@visibleForTesting
List<String> splitEditorCommandArgs(String command) => _splitArgs(command);

List<String> _splitArgs(String command) {
  final tokens = <String>[];
  final buf = StringBuffer();
  var quote = '';
  for (var i = 0; i < command.length; i++) {
    final ch = command[i];
    if (quote.isNotEmpty) {
      if (ch == quote) {
        quote = '';
      } else {
        buf.write(ch);
      }
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      continue;
    }
    if (ch == ' ' || ch == '\t') {
      if (buf.isNotEmpty) {
        tokens.add(buf.toString());
        buf.clear();
      }
      continue;
    }
    buf.write(ch);
  }
  if (buf.isNotEmpty) tokens.add(buf.toString());
  return tokens;
}

/// Editor-command runner used by [dispatchCxpOpenSource]. Tests override
/// this provider to inject a capturing fake so they can assert call
/// shapes without launching an external process.
@Riverpod(keepAlive: true)
CxpEditorCommandRunner cxpEditorCommandRunner(Ref ref) =>
    _defaultEditorCommandRunner;
