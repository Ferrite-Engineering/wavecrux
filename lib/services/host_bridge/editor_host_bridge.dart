// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The editor-host bridge: what an extension host can ask this build to do, and
// what this build tells it back.
//
// ### The third door onto the same hallway
//
// WCP (`add_items` / `set_cursor` / `focus_item`) and CXP (`request_highlight`)
// already reach the same four providers — `openFromBytes`,
// `signalGroupsProvider.addSignals`, `cursorStateProvider.placePrimary`,
// `selectedSignalProvider.select` — through one implementation with two front
// doors (ARCHITECTURE.md §"one implementation, two front doors"). This is the
// third door, and it is small for the same reason: it decodes a frame and hands
// the decoded element to [dispatchCxpHighlight], the function the CXP server
// already calls. There is no parallel highlight implementation here, and adding
// one would be the bug.
//
// ### WCP over the bridge
//
// [HostBridgeWcpCommand] (`crux.wcp_command`) carries one WCP command and is
// answered with [HostBridgeWcpResult] (`crux.wcp_result`). It is not a second
// implementation either: [_relayWcp] hands the command to
// `RemoteControlNotifier`'s own dispatcher
// ([WcpEditorHostRelay.runForEditorHost]), the same handlers a WCP client
// reaches over TCP, so an extension can remove a displayed signal, place
// either cursor with no signal, read a value at any time and put a displayed
// list back; two further relayed names, which TCP does not have, say what a
// dotted name is and reveal a scope in the signal tree. Only [kHostBridgeWcpRelayedCommands] are relayed: a webview has
// no files to `load` or `saveSession` to, and no process to `shutdown`. A
// `time` in the link grammar is converted with the open waveform's timescale
// into the command's tick parameter, in this build, because only this build
// knows the timescale. [HostItemNoticeEmitter] is the other direction: it
// posts `crux.item_added` / `crux.item_removed` when displayed signals come
// or go, whoever added or removed them.
//
// ### Untrusted input
//
// Frames arrive on `window.postMessage`. Everything below assumes the sender is
// hostile: the shape is validated before it is read, the byte payload is
// bounded (`kHostBridgeMaxOpenBytes`), an unknown kind is answered rather than
// acted on, and no path here throws — a malformed frame is ignored.
//
// ### The theme bridge
//
// [HostBridgeThemeTokens] is the one frame type in [_dispatch] with no
// acknowledgement — see the comment on that branch. It hands the raw VSCode
// tokens to `synthesizeEditorHostTheme` (`editor_host_theme_synthesizer.dart`)
// and applies the result via
// [WaveCruxCruxColorThemeNotifier.applyEphemeral], never [activate]: the
// synthesized theme must win immediately and update on every live host
// toggle, but must never overwrite the user's on-disk preset/override choice,
// which still applies the next time this build runs outside a VSCode host.
//
// ### The annotation query
//
// [HostBridgeValueQuery] is the one frame here whose effect outlives its
// dispatch. The extension draws signal values as decorations in the user's own
// Verilog and needs them to follow the *waveform* cursor — which lives in this
// build — so the query stands: [HostAnnotationValueService] holds it, answers
// it now, and answers it again on every debounced cursor move until a later
// query replaces it or an empty one cancels it. That is also why it is
// correlated by `query_id` and not `in_reply_to`.
//
// ### The cross-probe panel's state
//
// [HostBridgeCrossProbeState] is the frame that makes the docked Cross-Probe
// tab work inside a webview at all. This build's CXP server is stopped there
// by construction — `app.dart` only instantiates the lifecycle bridge on a
// desktop platform, because a webview has no `dart:io` — and the panel used to
// read that as "the CXP server is offline, enable it in Settings", which is
// advice about a setting that was already on and could not have helped. The
// extension host is the peer; it pushes its peer list, its dial failures and
// its event log down here, and [postCrossProbeSend] is how the panel's per-peer
// Send reaches a socket it does not have. Nothing on this path exists on
// desktop, where `cross_probe_panel.dart` renders the shared panel over the
// shared CXP runtime.
//
// ### Generate RTL Stems through the host
//
// The Generate RTL Stems dialog parses HDL sources and writes a stems file,
// and a webview can do neither. [requestStemsSources] and [requestStemsSave]
// are its file reads and its save under an editor host: each posts a request
// carrying a `request_id` and no path, and completes when the host's answer
// arrives on [handleFrame]. An answer whose `request_id` this bridge did not
// issue is refused, never applied. [HostBridgeStemsOpenDialog] is the other
// direction, the `EDACrux: Generate RTL Stems` command, and is only recorded
// (`editorHostStemsDialogRequestsProvider`); the viewer screen opens the
// dialog, because that needs a `BuildContext`.
//
// ### Three ways a waveform arrives
//
// The extension's `CustomEditorProvider` posts [kHostBridgeOpenWaveformKind]
// for a file small enough to cross `postMessage` whole, and a run of
// [kHostBridgeOpenWaveformChunkKind] frames for one that is not. Both end at
// the same [_openWaveform]: chunking is a transport concern that ends at
// [HostBridgeTransferAssembler], and the open path has one shape.
//
// The third carries no bytes. When the extension host runs the remote
// backend (`wavecrux serve --stdio`) beside the file, it posts
// [kHostBridgeOpenWaveformBackendKind] with the file's path, and
// [_openBackendWaveform] opens it through a `RemoteWaveformDataSource` whose
// frames ride `crux.backend` messages ([PostMessageTransport]). The host only
// does that after this build advertised [kHostBridgeRemoteBackendCapability]
// in [kHostBridgeCapabilitiesGlobal] (`host_bridge_web.dart`), so a host and
// an app from different releases fall back to bytes.

import 'dart:async';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpHandlerResult;
import 'package:crux_telemetry/crux_telemetry.dart' show TelemetryEvent;
import 'package:crux_theme/crux_theme.dart' show cruxColorThemeProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/theme/editor_host_theme_synthesizer.dart';
import 'package:wavecrux/core/theme/wavecrux_color_theme_bootstrap.dart';
import 'package:wavecrux/domain/enums/editor_host_kind.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/viewer/providers/org_session_template_seed.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/features/workspace/providers/workspace_provider.dart';
import 'package:wavecrux/services/host_bridge/editor_host_cross_probe_provider.dart';
import 'package:wavecrux/services/host_bridge/editor_host_session_provider.dart';
import 'package:wavecrux/services/host_bridge/editor_host_stems_provider.dart';
import 'package:wavecrux/services/host_bridge/host_annotation_value_service.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_transport.dart';
import 'package:wavecrux/services/host_bridge/host_item_notice_emitter.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';
import 'package:wavecrux/services/remote/cxp/cxp_selection_emitter.dart';
import 'package:wavecrux/services/remote/remote_control_notifier.dart';
import 'package:wavecrux/services/remote/wcp_server.dart' show WcpException;
import 'package:wavecrux/services/remote_backend/client/host_backend_connection.dart';
import 'package:wavecrux/services/tabs/active_tab_container.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

/// Drives this build from an editor extension host, and reports back to it.
///
/// Constructed once, at the root container, by `editorHostBridgeProvider`. On
/// every host but a webview the transport is the inert stub, so
/// [start] installs nothing, [dispose] releases nothing, and the object costs
/// one allocation — which is why nothing in the app has to ask whether it is
/// hosted before wiring it up.
class EditorHostBridge {
  /// Creates a bridge over [channel], reading and mutating state through [ref].
  ///
  /// [selectionEmitterFactory] exists for tests; production passes nothing and
  /// gets the same [CxpSelectionEmitter] the CXP server uses, pointed at this
  /// bridge's outbound sink instead of a socket.
  EditorHostBridge({
    required Ref ref,
    required HostBridgeTransport channel,
    CxpSelectionEmitter Function(Ref ref, CxpSelectionSink sink)?
    selectionEmitterFactory,
    HostBackendOpener? backendOpener,
  }) : _ref = ref,
       _channel = channel,
       _backendOpener = backendOpener ?? openHostBackendWaveform,
       _selectionEmitterFactory =
           selectionEmitterFactory ??
           ((ref, sink) => CxpSelectionEmitter(ref: ref, sink: sink));

  final Ref _ref;
  final HostBridgeTransport _channel;

  /// Opens a file through the host's backend. A parameter only so a test can
  /// count the opens; production always uses [openHostBackendWaveform].
  final HostBackendOpener _backendOpener;
  final CxpSelectionEmitter Function(Ref ref, CxpSelectionSink sink)
  _selectionEmitterFactory;

  StreamSubscription<Map<String, Object?>>? _inboundSub;

  /// Reassembles chunked waveform transfers. Bounded in every dimension — see
  /// [HostBridgeTransferAssembler]. Owned here rather than by the transport so
  /// it is exercised by the same VM tests as the rest of the dispatch.
  final HostBridgeTransferAssembler _assembler = HostBridgeTransferAssembler();

  /// Answers the extension host's standing RTL-annotation value query and keeps
  /// answering it as the cursor moves. Created eagerly and
  /// inert until the first [HostBridgeValueQuery] arrives — see
  /// [HostAnnotationValueService].
  late final HostAnnotationValueService _annotationValues =
      HostAnnotationValueService(ref: _ref, post: postCxp);
  CxpSelectionEmitter? _emitter;

  /// Posts `crux.item_added` / `crux.item_removed` as rows come and go; see
  /// [HostItemNoticeEmitter].
  HostItemNoticeEmitter? _itemNotices;
  int _nextMessageId = 0;
  bool _disposed = false;

  /// Stems requests posted to the host and not yet answered, by `request_id`.
  /// Each records the answer kind it expects, so an answer of the other kind
  /// carrying a live id is refused rather than completing the wrong request.
  final Map<String, _PendingStemsRequest> _pendingStems =
      <String, _PendingStemsRequest>{};

  /// The editor host on the other end, or [EditorHostKind.none].
  EditorHostKind get hostKind => _channel.hostKind;

  /// Subscribes to inbound frames and starts mirroring selection outbound.
  ///
  /// Idempotent, and a complete no-op when there is no host: a build with no
  /// editor on the other end must not pay for a selection listener whose
  /// broadcasts nothing would receive.
  void start() {
    if (_disposed || _inboundSub != null) return;
    if (hostKind == EditorHostKind.none) return;
    _inboundSub = _channel.inbound.listen(handleFrame);
    _emitter = _selectionEmitterFactory(_ref, postCxp)..start();
    _itemNotices = HostItemNoticeEmitter(ref: _ref, post: postCxp)..start();
  }

  /// Releases the inbound subscription and the selection emitter. Safe to call
  /// repeatedly, and safe to call on a bridge that never started.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_inboundSub?.cancel());
    _inboundSub = null;
    // Half-arrived transfers are the one thing here that holds real memory.
    _assembler.clear();
    _emitter?.dispose();
    _emitter = null;
    _itemNotices?.dispose();
    _itemNotices = null;
    // Constructing it here if no query ever arrived is a no-op allocation; the
    // service installs nothing until its first `accept`.
    _annotationValues.dispose();
    // A dialog waiting on the host must not wait forever on a bridge that can
    // no longer hear the answer.
    final pending = _pendingStems.values.toList();
    _pendingStems.clear();
    for (final request in pending) {
      request.refuse(kHostBridgeStemsReasonUnavailable);
    }
  }

  // ── Generate RTL Stems ─────────────────────────────────────────────────────

  /// Asks the host to show its open dialog (files, or a [folder] it walks for
  /// HDL files) and to send back what the user picked.
  ///
  /// Never throws. Resolves to a refusal with
  /// [kHostBridgeStemsReasonUnavailable] when there is no host to ask, and
  /// otherwise when the host answers.
  Future<HostBridgeStemsPickResult> requestStemsSources({
    required bool folder,
  }) async {
    final requestId = _issueStemsRequestId();
    if (requestId == null) {
      return const HostBridgeStemsPickResult.refused(
        '',
        kHostBridgeStemsReasonUnavailable,
      );
    }
    final pending = _PendingStemsRequest(
      kHostBridgeStemsPickSourcesResultKind,
      (reason) => HostBridgeStemsPickResult.refused(requestId, reason),
    );
    _pendingStems[requestId] = pending;
    postCxp(
      HostBridgeStemsPickSources(requestId: requestId, folder: folder),
    );
    return (await pending.completer.future) as HostBridgeStemsPickResult;
  }

  /// Asks the host to show its save dialog, pre-filled with [suggestedName],
  /// and to write [text] where the user chooses.
  ///
  /// Never throws. Text over [kHostBridgeMaxStemsSaveBytes] is refused here,
  /// before anything is posted.
  Future<HostBridgeStemsSaveResult> requestStemsSave({
    required String suggestedName,
    required String text,
  }) async {
    if (text.length > kHostBridgeMaxStemsSaveBytes) {
      return const HostBridgeStemsSaveResult.refused(
        '',
        kHostBridgeStemsReasonTooLarge,
      );
    }
    final requestId = _issueStemsRequestId();
    if (requestId == null) {
      return const HostBridgeStemsSaveResult.refused(
        '',
        kHostBridgeStemsReasonUnavailable,
      );
    }
    final pending = _PendingStemsRequest(
      kHostBridgeStemsSaveResultKind,
      (reason) => HostBridgeStemsSaveResult.refused(requestId, reason),
    );
    _pendingStems[requestId] = pending;
    postCxp(
      HostBridgeStemsSave(
        requestId: requestId,
        suggestedName: suggestedName,
        text: text,
      ),
    );
    return (await pending.completer.future) as HostBridgeStemsSaveResult;
  }

  /// A fresh `request_id`, or `null` when no frame can reach a host: a
  /// request nobody can receive would leave its dialog waiting forever.
  String? _issueStemsRequestId() {
    if (_disposed || hostKind == EditorHostKind.none || !_channel.canPost) {
      return null;
    }
    return 'stems-${_nextMessageId++}';
  }

  /// Completes the request [requestId] names with [answer], or refuses the
  /// answer when no request of its kind is outstanding under that id.
  void _answerStems(String requestId, CxpMessage answer, String inReplyTo) {
    final pending = _pendingStems[requestId];
    if (pending == null || pending.answerKind != answer.kind) {
      postCxp(
        ErrorResponse(
          code: CxpErrorCode.malformedPayload,
          message: 'no outstanding ${answer.kind} request "$requestId"',
          inReplyTo: inReplyTo,
        ),
      );
      return;
    }
    _pendingStems.remove(requestId);
    pending.completer.complete(answer);
  }

  // ── Outbound ───────────────────────────────────────────────────────────────

  /// Wraps [message] in a CXP envelope and posts it to the host.
  ///
  /// Signature matches [CxpSelectionSink] so the existing
  /// [CxpSelectionEmitter] can drive it unchanged — the `summary` a CXP server
  /// records in its event log has no counterpart here and is dropped.
  void postCxp(CxpMessage message, {String? summary}) {
    if (_disposed) return;
    _channel.post(
      hostBridgeCxpFrame(
        CxpEnvelope(
          messageId: 'wc-${_nextMessageId++}',
          from: kHostBridgePeerId,
          kind: message.kind,
          payload: message.toJson(),
        ),
      ),
    );
  }

  /// Asks the host to deliver [selection] to the peer [peerId], and returns the
  /// `message_id` the answer will be correlated on.
  ///
  /// The panel's per-peer Send button, which inside a webview cannot reach a
  /// socket. `null` when the bridge is disposed — the caller has nothing to
  /// wait for in that case.
  ///
  /// The host answers with its next [kHostBridgeCrossProbeStateKind] frame: a
  /// delivered send appears in `events`, a refused one in `send_failure`
  /// carrying this id as `in_reply_to`. See [kHostBridgeCrossProbeSendKind]
  /// for why there is no separate ack kind.
  String? postCrossProbeSend(String peerId, NotifySelection selection) {
    if (_disposed) return null;
    final messageId = 'wc-${_nextMessageId++}';
    _channel.post(
      hostBridgeCxpFrame(
        CxpEnvelope(
          messageId: messageId,
          from: kHostBridgePeerId,
          kind: kHostBridgeCrossProbeSendKind,
          payload: HostBridgeCrossProbeSend(
            peerId: peerId,
            selection: selection,
          ).toJson(),
        ),
      ),
    );
    return messageId;
  }

  /// Hands one telemetry event to the host, which owns the gate and is the only
  /// sender. See [HostRelayTelemetryService] in
  /// `host_relay_telemetry_service.dart` for why this build has no sender of
  /// its own when it is hosted.
  void postTelemetry(TelemetryEvent event) {
    if (_disposed) return;
    _channel.post(hostBridgeTelemetryFrame(event));
  }

  // ── Inbound ────────────────────────────────────────────────────────────────

  /// Acts on one frame the host posted. Never throws.
  ///
  /// Public so the dispatch can be exercised without a webview — the frame is
  /// already a plain Dart map by the time it gets here, which is the point of
  /// keeping the transport in a separate file.
  Future<void> handleFrame(Map<String, Object?> frame) async {
    if (_disposed) return;
    final inbound = decodeHostBridgeFrame(frame);
    // A frame that does not decode is not answered. There is nothing honest to
    // say about it: without a valid envelope there is no message id to reply
    // to, and inventing one would put a reply on the wire correlated to
    // nothing.
    if (inbound == null) return;
    try {
      await _dispatch(inbound);
    } on Object catch (error) {
      postCxp(
        ErrorResponse(
          code: CxpErrorCode.internalError,
          message: '$error',
          inReplyTo: inbound.envelope.messageId,
        ),
      );
    }
  }

  Future<void> _dispatch(HostBridgeInbound inbound) async {
    final message = inbound.message;
    final inReplyTo = inbound.envelope.messageId;

    if (message is RequestHighlight) {
      // The one call this whole class exists to make. `dispatchCxpHighlight` is
      // the CXP server's own handler: it resolves the element against the
      // active tab's waveform, adds it via `signalGroupsProvider.addSignals`,
      // focuses it via `selectedSignalProvider.select`, and places the cursor
      // via `cursorStateProvider.placePrimary` — the same four providers WCP
      // reaches. Nothing about that is re-implemented here.
      final result = await dispatchCxpHighlight(
        _ref,
        message.element,
        message.metadata,
        message.coordinate,
        message.time,
      );
      postCxp(
        RequestHighlightAck(
          inReplyTo: inReplyTo,
          honored: result.honored,
          reason: result.reason,
        ),
      );
      return;
    }

    if (message is HostBridgeOpenWaveformChunk) {
      final assembled = _assembler.accept(message);
      switch (assembled.state) {
        case HostBridgeTransferState.accepted:
          // Deliberately unacknowledged. `postMessage` is ordered and lossless
          // within a webview, so a per-chunk ack would be N round trips that
          // could not change what the host does next; the transfer is answered
          // once, when it completes or when it fails.
          return;
        case HostBridgeTransferState.rejected:
          postCxp(
            ErrorResponse(
              code: CxpErrorCode.malformedPayload,
              message:
                  'waveform transfer refused: ${assembled.reason ?? 'unknown'}',
              inReplyTo: inReplyTo,
            ),
          );
          return;
        case HostBridgeTransferState.completed:
          final waveform = assembled.waveform;
          if (waveform == null) return;
          final result = await _openWaveform(waveform);
          postCxp(
            RequestOpenArtifactAck(
              inReplyTo: inReplyTo,
              honored: result.honored,
              reason: result.reason,
            ),
          );
          return;
      }
    }

    if (message is HostBridgeThemeTokens) {
      // Fire-and-forget, deliberately: unlike every other branch here, a
      // theme frame has nothing for the host to correlate a reply to (it
      // is a push, not a request), and a live toggle can produce several
      // of these in quick succession — an ack per frame would be traffic
      // that changes nothing about what the host does next. See the
      // 'accepted' chunk-transfer case above for the same reasoning
      // applied to a different unacknowledged frame.
      final notifier = _ref.read(cruxColorThemeProvider.notifier);
      if (notifier is WaveCruxCruxColorThemeNotifier) {
        notifier.applyEphemeral(
          synthesizeEditorHostTheme(
            appearance: message.appearance,
            tokens: message.tokens,
          ),
        );
      }
      return;
    }

    if (message is HostBridgeValueQuery) {
      // Unacknowledged for the same reason the two pushes above are, and for
      // one more: a value query is *answered*, and the answer is the
      // acknowledgement. It is correlated by `query_id` rather than
      // `in_reply_to` because the query stands — one query, many responses as
      // the cursor moves — and `in_reply_to` names a single message. See
      // [kHostBridgeValueQueryKind].
      await _annotationValues.accept(message);
      return;
    }

    if (message is HostBridgeCrossProbeState) {
      // Unacknowledged, like the theme and host-session pushes above: the
      // host posts a fresh snapshot whenever its own peer set, dial failures
      // or event log change, and there is nothing for it to correlate a reply
      // to. It is also how a *send* is answered — see
      // [kHostBridgeCrossProbeSendKind] — which is the same "the answer is
      // the acknowledgement" arrangement the value query uses.
      //
      // Recorded, not acted on. Which of these values the cross-probe panel
      // renders, and whether it prefers them over this build's own (empty)
      // CXP server state, is `cross_probe_panel.dart`'s decision: it is the
      // only place that can see both sources.
      _ref
          .read(editorHostCrossProbeProvider.notifier)
          .set(
            EditorHostCrossProbeState(
              online: message.online,
              peers: message.peers,
              unreachable: message.unreachable,
              events: message.events,
              sendFailure: message.sendFailure,
            ),
          );
      return;
    }

    if (message is HostBridgeHostSession) {
      // Unacknowledged, for the same reason the theme frame is: it is a push
      // the host has nothing to correlate a reply to, and the host re-sends
      // it after a context release rather than waiting to hear back.
      //
      // Recorded, not acted on. What this fact *permits* — at most one
      // capability nudge per session, never on the first file — is
      // `capability_nudge_provider.dart`'s, which can see the other two
      // inputs to that decision. Splitting the policy across the bridge and
      // the notifier would put half of the nudge policy in a message handler.
      _ref
          .read(editorHostSessionProvider.notifier)
          .set(
            EditorHostSession(openedFileBefore: message.openedFileBefore),
          );
      return;
    }

    if (message is HostBridgeStemsOpenDialog) {
      // Unacknowledged, like the other pushes: the dialog opening is the
      // answer. Recorded rather than acted on, because opening a dialog needs
      // a BuildContext; the viewer screen listens and opens it.
      _ref.read(editorHostStemsDialogRequestsProvider.notifier).request();
      return;
    }

    if (message is HostBridgeStemsPickResult) {
      _answerStems(message.requestId, message, inReplyTo);
      return;
    }

    if (message is HostBridgeStemsSaveResult) {
      _answerStems(message.requestId, message, inReplyTo);
      return;
    }

    if (message is HostBridgeOpenWaveform) {
      final result = await _openWaveform(message);
      // Acknowledged with CXP's own open-artifact ack rather than a fourth
      // private shape: the payload — in_reply_to / honored / reason — is
      // exactly what an "open this artifact" answer carries, and `in_reply_to`
      // correlates it, so a host relaying it onward cannot confuse it with an
      // answer to something else.
      postCxp(
        RequestOpenArtifactAck(
          inReplyTo: inReplyTo,
          honored: result.honored,
          reason: result.reason,
        ),
      );
      return;
    }

    if (message is HostBridgeWcpCommand) {
      // The WCP dispatcher's own handlers, reached from the host: the
      // operations the frames above do not cover (removing a row, the
      // secondary cursor, a cursor with no signal, a value at any time, the
      // displayed list). Answered with the command's result or its WCP error,
      // never an ack with a reason, because a caller reads the result.
      postCxp(await _relayWcp(message, inReplyTo));
      return;
    }

    if (message is HostBridgeOpenWaveformBackend) {
      // The same acknowledgement as the byte path: `honored` says whether
      // the file is open, `reason` why not (the backend's own message, such
      // as a file it could not parse).
      final result = await _openBackendWaveform(message);
      postCxp(
        RequestOpenArtifactAck(
          inReplyTo: inReplyTo,
          honored: result.honored,
          reason: result.reason,
        ),
      );
      return;
    }

    // A kind this build does not act on — including one a newer host invented.
    // Answered, not ignored and not thrown on: that graceful reply is what
    // CXP's open kind vocabulary requires of every receiver.
    postCxp(
      ErrorResponse(
        code: CxpErrorCode.unknownKind,
        message:
            'WaveCrux does not act on "${message.kind}" over the '
            'editor-host bridge',
        inReplyTo: inReplyTo,
      ),
    );
  }

  /// Runs [message]'s WCP command through `RemoteControlNotifier`'s own
  /// dispatcher ([WcpEditorHostRelay.runForEditorHost]) and shapes the answer.
  ///
  /// A command outside [kHostBridgeWcpRelayedCommands] is refused with WCP's
  /// unknown-command code (2), and a `time` that is not in the link grammar
  /// with the bad-argument code (3), before anything runs.
  Future<HostBridgeWcpResult> _relayWcp(
    HostBridgeWcpCommand message,
    String inReplyTo,
  ) async {
    final command = message.command;
    HostBridgeWcpResult refused(int code, String text) =>
        HostBridgeWcpResult.error(
          inReplyTo: inReplyTo,
          command: command,
          code: code,
          message: text,
        );
    if (!kHostBridgeWcpRelayedCommands.contains(command)) {
      return refused(
        2,
        'WaveCrux does not relay "$command" over the editor-host bridge',
      );
    }
    final timeText = message.time;
    final time = timeText == null ? null : CxpTime.tryParse(timeText);
    if (timeText != null && time == null) {
      return refused(3, '"time" is not a time: $timeText');
    }
    try {
      final outcome = await _ref
          .read(remoteControlProvider.notifier)
          .runForEditorHost(
            command,
            Map<String, dynamic>.of(message.data),
            time: time,
            tickParameter: kHostBridgeWcpTickParameters[command],
          );
      return HostBridgeWcpResult.ok(
        inReplyTo: inReplyTo,
        command: command,
        result: outcome.result ?? const <String, Object?>{},
        tick: outcome.tick,
        timeReason: outcome.reason,
      );
    } on WcpException catch (error) {
      return refused(error.code ?? 4, error.message);
    }
  }

  /// Opens the waveform the host handed over, through the same
  /// `WaveformSourceNotifier.openFromBytes` the browser build's file picker and
  /// drop target use.
  ///
  /// ### It opens a *tab* first, and that is not optional
  ///
  /// The obvious implementation — write straight into
  /// `readActive(_ref, waveformSourceProvider.notifier)` — was what this method
  /// did, and it is wrong in the one configuration that matters. On a cold
  /// webview the workspace has **zero tabs**, so `activeTabContainer` returns
  /// null (by design: it refuses to spin up a per-tab container for a tab that
  /// never opens) and the write lands on the dead root-scope instance. The
  /// acknowledgement is honest — the source really did open — and the panel
  /// shows the empty canvas, because the workspace still has nothing in it.
  /// From the outside that is "double-clicking a waveform in the Explorer
  /// opens WaveCrux's start screen", which is the discoverability payload of
  /// the whole integration failing silently while every log line says success.
  ///
  /// Found by live verification, not by a test: every unit test here runs on a
  /// flat container where the root-scope fallback is the *correct* target, so
  /// the bug is invisible to exactly the harness that covers this file.
  ///
  /// `wavecruxWorkspace.openFile` is the same call `_openBytesAndNavigate` (the
  /// web drop zone) makes, and it both creates and activates the tab — so the
  /// per-tab container resolved below is the one the UI is about to render.
  ///
  /// No `kIsWeb` guard, deliberately. `openFromBytes` is a web capability and
  /// the only editor host is a webview, so off the web this is unreachable by
  /// construction; adding a second refusal for an unreachable case would mean
  /// two failure paths where the `catch` below already produces the right
  /// answer — an unhonoured ack carrying the reason, never a throw.
  Future<CruxCxpHandlerResult> _openWaveform(
    HostBridgeOpenWaveform message,
  ) async {
    try {
      final tabId = await _ref.wavecruxWorkspace.openFile(
        message.displayName,
        displayName: message.displayName,
      );
      if (_disposed) return CruxCxpHandlerResult.ok;
      final tab = _ref.read(tabContainerManagerProvider).containerFor(tabId);
      await tab
          .read(waveformSourceProvider.notifier)
          .openFromBytes(message.bytes, message.displayName);
      // A new tab with no saved session, as from File > Open, so it is offered
      // the organization's session template. Never throws.
      await seedOrgSessionTemplateLogging(tab);
      return CruxCxpHandlerResult.ok;
    } on Object catch (error) {
      // A host that never stood the workspace up (a flat-container test, a
      // build with no tab machinery) still gets the waveform: falling back to
      // the active-tab resolver preserves the behaviour every existing test
      // asserts, rather than turning an environment difference into a refusal.
      try {
        await readActive(
          _ref,
          waveformSourceProvider.notifier,
        ).openFromBytes(message.bytes, message.displayName);
        return CruxCxpHandlerResult.ok;
      } on Object {
        return CruxCxpHandlerResult(
          honored: false,
          reason: 'could not open ${message.displayName}: $error',
        );
      }
    }
  }

  /// Opens the waveform the host serves from its backend, through
  /// `WaveformSourceNotifier.openRemote`, into a tab opened first for the
  /// reason [_openWaveform] gives.
  ///
  /// The dump's bytes never reach this build: the backend beside the file
  /// answers the hierarchy and the signals the viewer asks for, over the
  /// bridge. Unlike the byte path the acknowledgement says whether the open
  /// worked, with the backend's reason when it did not (a file it cannot
  /// parse, a process that would not start).
  Future<CruxCxpHandlerResult> _openBackendWaveform(
    HostBridgeOpenWaveformBackend message,
  ) async {
    Future<WaveformDataSource> connect() =>
        _backendOpener(_channel, message.path);
    WaveformSourceNotifier notifier;
    ProviderContainer? tab;
    try {
      final tabId = await _ref.wavecruxWorkspace.openFile(
        message.displayName,
        displayName: message.displayName,
      );
      if (_disposed) return CruxCxpHandlerResult.ok;
      tab = _ref.read(tabContainerManagerProvider).containerFor(tabId);
      notifier = tab.read(waveformSourceProvider.notifier);
    } on Object {
      // As in [_openWaveform]: a host with no tab machinery still gets the
      // waveform, through the active-tab resolver.
      notifier = readActive(_ref, waveformSourceProvider.notifier);
    }
    final error = await notifier.openRemote(connect, message.displayName);
    if (error != null) {
      return CruxCxpHandlerResult(
        honored: false,
        reason: 'could not open ${message.displayName}: $error',
      );
    }
    if (tab != null) await seedOrgSessionTemplateLogging(tab);
    return CruxCxpHandlerResult.ok;
  }
}

/// Opens a file through the host's backend; see [openHostBackendWaveform].
typedef HostBackendOpener =
    Future<WaveformDataSource> Function(
      HostBridgeTransport channel,
      String path,
    );

/// One stems request awaiting the host's answer.
class _PendingStemsRequest {
  _PendingStemsRequest(this.answerKind, this._refusal);

  /// The CXP kind the answer must carry.
  final String answerKind;
  final CxpMessage Function(String reason) _refusal;
  final Completer<CxpMessage> completer = Completer<CxpMessage>();

  /// Completes with a refusal for [reason], unless already answered.
  void refuse(String reason) {
    if (!completer.isCompleted) completer.complete(_refusal(reason));
  }
}
