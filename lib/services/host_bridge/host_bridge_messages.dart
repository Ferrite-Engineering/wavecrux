// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The host-bridge wire contract: what crosses `window.postMessage` between a
// VSCode extension host and this build, and nothing about *how* it crosses.
//
// Pure Dart — no Flutter, no `dart:js_interop`. The platform half lives behind
// the conditional export in [host_bridge.dart]; everything here is shared by
// both sides of that split and is therefore testable on the VM, which is the
// whole reason it is a separate file. See ARCHITECTURE.md's conditional-export
// section and the sibling shims (`wellen_provider.dart`,
// `wellen_wasm_provider.dart`, `lxt2fst_converter.dart`).
//
// ### Why CXP shapes rather than a private envelope
//
// The bridge carries `CxpEnvelope`s. A VSCode extension that also speaks CXP to
// the other three Crux apps is then a *relay*: it forwards what it receives
// without translating, and the Dart side gains no second protocol to keep in
// step with the first. The one message the protocol has no shape for is
// "here are the bytes of a waveform" — a webview has no filesystem, so
// `request_open_artifact`'s path-based resolution cannot help it — and that is
// carried as a product-defined kind, which is exactly what `CxpMessageKind`'s
// open string vocabulary exists for.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_telemetry/crux_telemetry.dart' show TelemetryEvent;
import 'package:flutter/foundation.dart' show immutable, listEquals, mapEquals;
import 'package:wavecrux/services/remote/cxp/cxp_event_log_entry.dart';

// ── The marker the extension's index.html shim sets ──────────────────────────

/// Name of the global the extension's `index.html` shim freezes into `window`
/// **before** the Dart entry point loads.
///
/// Mirrors `EDITOR_HOST_MARKER_GLOBAL` in crux-vscode's
/// `packages/wavecrux/src/webview/html.ts`. Renaming it on one side and not the
/// other fails silently — the build reports `form_factor: 'web'` forever after
/// — so both sides name the constant and a test on each side pins it.
const String kEditorHostMarkerGlobal = 'cruxEditorHost';

/// Value of `cruxEditorHost.kind` that means "a VSCode extension host".
const String kEditorHostMarkerKindVscode = 'vscode';

/// Version of the marker contract this build understands.
const int kEditorHostMarkerProtocol = 1;

// ── The frame types the host and the webview exchange ────────────────────────

/// `type` of a frame carrying a [CxpEnvelope] in its `envelope` field.
///
/// Both directions use it: the host relays inbound peer gossip down, and this
/// build's selection changes and acknowledgements go back up.
const String kHostBridgeCxpFrameType = 'crux.cxp';

/// `type` of a frame carrying one telemetry event descriptor in its `event`
/// field.
///
/// Matches `TELEMETRY_MESSAGE_TYPE` in crux-vscode's
/// `packages/wavecrux/src/webview/panel.ts`, which hands `event` to host-core's
/// `TelemetryClient.recordFromWebview`. The descriptor is deliberately just
/// `{name, properties}`: the envelope — `installation_id`, `os`, `form_factor`,
/// the license tier — is the host's to assemble, so there is no envelope field
/// a webview could get wrong or spoof.
const String kHostBridgeTelemetryFrameType = 'crux.telemetry';

/// Bridge framing version, carried on every outbound frame. Distinct from
/// [cxpProtocolVersion], which versions the payload inside the frame.
const int kHostBridgeProtocolVersion = 1;

/// The `from` peer id this build stamps on envelopes it posts to the host.
///
/// A webview has no CXP manifest and no port, so it has no discovered peer
/// identity; the host substitutes its own when it relays onward. This is a
/// stable label, not an identifier anything routes on.
const String kHostBridgePeerId = 'wavecrux.webview';

/// Product-defined CXP message kind: "open the waveform whose bytes are in this
/// payload".
///
/// `CxpMessageKind` is a class of string constants rather than an enum
/// precisely so a product can define a kind without a protocol revision, and
/// this is that case: a webview cannot open a path, so the host — which holds
/// the `TextDocument`/`CustomDocument` — hands over the bytes instead. A CXP
/// peer that does not know the kind answers `unknown_kind` and stays connected,
/// which is the behaviour the open vocabulary is designed around.
const String kHostBridgeOpenWaveformKind = 'crux.open_waveform_bytes';

/// Product-defined CXP message kind: "here is one slice of a waveform whose
/// bytes are too large to cross `postMessage` in a single frame".
///
/// A structured clone of a several-hundred-megabyte `Uint8Array` is one
/// allocation of that size in the extension host, one more in the webview, and
/// a main-thread stall in both while it happens; a multi-gigabyte one simply
/// fails. So the host slices, and [HostBridgeTransferAssembler] reassembles.
/// The completed transfer becomes an ordinary [HostBridgeOpenWaveform] — the
/// open path has one shape, and chunking is a transport concern that ends at
/// the assembler.
///
/// Mirrors `OPEN_WAVEFORM_CHUNK_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/open-waveform.ts`.
const String kHostBridgeOpenWaveformChunkKind = 'crux.open_waveform_chunk';

/// Largest number of chunks one transfer may declare.
///
/// [kHostBridgeMaxOpenBytes] over the host's 4 MiB chunk size is 64 chunks;
/// 4096 leaves a host free to pick a much smaller chunk and still bounds the
/// bookkeeping. A `count` above this is refused before a single byte is
/// buffered, so a hostile frame cannot make the app hold a transfer open
/// waiting for chunks that will never come.
const int kHostBridgeMaxChunksPerTransfer = 4096;

/// How many transfers [HostBridgeTransferAssembler] will hold open at once.
///
/// Two, not one: VSCode can restore a whole editor group at startup, and a
/// second waveform beginning while the first is still arriving must not
/// discard the first. Beyond that the least-recently-touched transfer is
/// dropped — memory is the scarce resource here, and an abandoned transfer
/// (a webview reload mid-stream) has no other way to be collected.
const int kHostBridgeMaxConcurrentTransfers = 2;

/// Product-defined CXP message kind: "here is the active VSCode color theme,
/// as raw color tokens plus its appearance kind".
///
/// Pushed by the extension's webview shim (`html.ts`) — not the extension
/// host process, which is Node.js and has no DOM, and therefore no access to
/// VSCode's resolved theme colors. VSCode injects them as `--vscode-*` CSS
/// custom properties on the webview document and keeps them live-updated on
/// every theme change, so the shim reads a curated set of them and relays a
/// fresh frame through the very channel this build already listens on — no
/// extension-host code is involved in the read. See
/// `packages/wavecrux/src/webview/html.ts` (crux-vscode) for the curated
/// token list and the `MutationObserver` that detects a live toggle, and
/// `editor_host_theme_synthesizer.dart` for what this build does with the
/// result.
const String kHostBridgeThemeKind = 'crux.theme_tokens';

/// Largest number of raw color tokens accepted in one [HostBridgeThemeTokens]
/// frame. The shim's curated list is a few dozen entries; this is headroom
/// against a malformed or hostile host, not a working budget.
const int kHostBridgeMaxThemeTokens = 128;

/// The `appearance` values a [HostBridgeThemeTokens] frame may carry —
/// mirrors `vscode.ColorThemeKind` exactly, including both high-contrast
/// variants. Neither high-contrast kind is folded into `dark`:
/// `editor_host_theme_synthesizer.dart` resolves `highContrast` to
/// [Brightness.dark] and `highContrastLight` to [Brightness.light], and
/// applies a stricter contrast floor to both than the two ordinary kinds get.
const Set<String> kHostBridgeThemeAppearances = <String>{
  'light',
  'dark',
  'highContrast',
  'highContrastLight',
};

/// "Here is the active VSCode color theme" — the frame the webview shim
/// posts once on load and again on every live theme change. See
/// [kHostBridgeThemeKind].
@immutable
class HostBridgeThemeTokens extends CxpMessage {
  /// Creates the message.
  const HostBridgeThemeTokens({required this.appearance, required this.tokens});

  /// Decodes the payload, or returns `null` when malformed.
  ///
  /// Deliberately lenient on individual token values: a value this build
  /// cannot parse as a hex color is dropped from [tokens] rather than
  /// failing the whole frame, so one VSCode color id whose value this build
  /// does not recognize cannot blank out every token that did parse.
  /// `appearance` and the map shape are the only hard requirements.
  static HostBridgeThemeTokens? tryFromJson(Map<String, Object?> json) {
    final appearance = json['appearance'];
    if (appearance is! String ||
        !kHostBridgeThemeAppearances.contains(appearance)) {
      return null;
    }
    final rawTokens = hostBridgeStringMap(json['tokens']);
    if (rawTokens == null || rawTokens.length > kHostBridgeMaxThemeTokens) {
      return null;
    }
    final tokens = <String, String>{};
    for (final entry in rawTokens.entries) {
      final value = entry.value;
      if (value is String && value.isNotEmpty) tokens[entry.key] = value;
    }
    return HostBridgeThemeTokens(appearance: appearance, tokens: tokens);
  }

  /// `vscode.ColorThemeKind`, lower-camel-cased: one of
  /// [kHostBridgeThemeAppearances].
  final String appearance;

  /// Raw `#RRGGBB`/`#RRGGBBAA` values keyed by VSCode's dotted color id
  /// (e.g. `editor.background`) — the same hex form `ThemePackCodec` reads
  /// and writes, so the synthesizer parses them with
  /// `ThemePackCodec.tryParseColor` rather than a second color parser.
  final Map<String, String> tokens;

  @override
  String get kind => kHostBridgeThemeKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'appearance': appearance,
    'tokens': Map<String, Object?>.of(tokens),
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeThemeTokens &&
          other.appearance == appearance &&
          mapEquals(other.tokens, tokens));

  @override
  int get hashCode => Object.hash(
    appearance,
    Object.hashAllUnordered(
      tokens.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  @override
  String toString() =>
      'HostBridgeThemeTokens($appearance, ${tokens.length} tokens)';
}

/// Product-defined CXP message kind: "here is what I know about the
/// installation you are running in".
///
/// One fact today — whether this installation has opened a waveform before —
/// and it is here because it is the one thing the webview structurally cannot
/// work out. The nudge policy forbids a capability nudge on the first file a user
/// opens; deciding that needs state that outlives the window, and only the
/// extension host has any (`ExtensionContext.globalState`, where the extension
/// already persists the same fact for `file.first_opened`).
///
/// A push, not a request: like [kHostBridgeThemeKind] it carries nothing the
/// host could correlate a reply to, and it is answered by the app's behaviour
/// rather than by an ack.
///
/// Mirrors `HOST_SESSION_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/host-session.ts`. A rename on one side only
/// fails **silently and safely**: this build answers `unknown_kind`, the
/// session provider keeps [EditorHostSession.unknown], and that default
/// suppresses the nudge rather than misfiring it. A test on each side pins
/// the literal.
const String kHostBridgeHostSessionKind = 'crux.host_session';

/// "Here is what the host knows about this installation." See
/// [kHostBridgeHostSessionKind].
@immutable
class HostBridgeHostSession extends CxpMessage {
  /// Creates the message.
  const HostBridgeHostSession({required this.openedFileBefore});

  /// Decodes the payload, or returns `null` when it is malformed.
  ///
  /// Strict on the type: a missing or non-boolean `opened_file_before` is a
  /// frame this build cannot act on, and coercing a truthy value would invent
  /// a `true` — the one value that *enables* a nudge — out of a malformed
  /// frame.
  static HostBridgeHostSession? tryFromJson(Map<String, Object?> json) {
    final openedFileBefore = json['opened_file_before'];
    if (openedFileBefore is! bool) return null;
    return HostBridgeHostSession(openedFileBefore: openedFileBefore);
  }

  /// Whether this installation had opened a waveform before the one now
  /// arriving. Sampled by the host *before* it marks the installation as
  /// having opened one, so the very first open reports `false`.
  final bool openedFileBefore;

  @override
  String get kind => kHostBridgeHostSessionKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'opened_file_before': openedFileBefore,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeHostSession &&
          other.openedFileBefore == openedFileBefore);

  @override
  int get hashCode => openedFileBefore.hashCode;

  @override
  String toString() => 'HostBridgeHostSession($openedFileBefore)';
}

/// Product-defined CXP message kind: "tell me what these signals are worth at
/// the cursor, and keep telling me".
///
/// The extension's RTL annotation renders
/// signal values as decorations in the user's own Verilog. The waveform, the
/// cursor and the translators all live here; the decorations live in the
/// extension host. So the host names the paths it has resolved for the lines
/// currently on screen, and this build answers with their formatted values.
///
/// **A standing query, not a one-shot.** The host cannot know when the cursor
/// moves — the cursor is ours — and a host that polled for it would either lag
/// the drag or burn a frame budget asking. So the most recent query stays the
/// active one: it is answered immediately and again on every (debounced) cursor
/// move, until a later query replaces its path list or an empty one cancels it.
/// That puts the cursor-follow debounce on the side that owns the cursor, which
/// is the same reason [kCxpCursorDebounce] lives where it does.
///
/// Answered with [kHostBridgeValueResponseKind], correlated by `query_id`
/// rather than by `in_reply_to`: a standing query produces many responses, and
/// `in_reply_to` names one message. Mirrors `VALUE_QUERY_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/value-query.ts`.
const String kHostBridgeValueQueryKind = 'crux.value_query';

/// Product-defined CXP message kind: the answer to a [kHostBridgeValueQueryKind].
///
/// Mirrors `VALUE_RESPONSE_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/value-query.ts`.
const String kHostBridgeValueResponseKind = 'crux.value_response';

/// Largest number of design paths one [HostBridgeValueQuery] may name.
///
/// A viewport is forty-odd lines and the host caps itself well under this;
/// the bound is against a malformed or hostile host, since every path costs a
/// hierarchy lookup and possibly a signal load. Over the cap the frame does not
/// decode at all, so no work is started.
const int kHostBridgeMaxValueQueryPaths = 256;

/// "What are these signals worth at the cursor?" See [kHostBridgeValueQueryKind].
@immutable
class HostBridgeValueQuery extends CxpMessage {
  /// Creates the message.
  const HostBridgeValueQuery({required this.queryId, required this.paths});

  /// Decodes the payload, or returns `null` when malformed.
  ///
  /// Strict on `query_id` and on the list shape; lenient within the list, where
  /// a non-string or blank entry is dropped rather than failing the frame. One
  /// unresolvable line in a viewport must not cost the other thirty-nine their
  /// annotations — and an empty list after filtering is still a valid query: it
  /// is how the host cancels.
  static HostBridgeValueQuery? tryFromJson(Map<String, Object?> json) {
    final queryId = json['query_id'];
    if (queryId is! String || queryId.isEmpty) return null;
    final rawPaths = json['paths'];
    if (rawPaths is! List) return null;
    if (rawPaths.length > kHostBridgeMaxValueQueryPaths) return null;
    final paths = <String>[];
    for (final raw in rawPaths) {
      if (raw is! String) continue;
      final path = raw.trim();
      if (path.isEmpty || paths.contains(path)) continue;
      paths.add(path);
    }
    return HostBridgeValueQuery(queryId: queryId, paths: paths);
  }

  /// Correlates the responses. Opaque to this build.
  final String queryId;

  /// Hierarchical design paths, de-duplicated, in the host's order.
  final List<String> paths;

  @override
  String get kind => kHostBridgeValueQueryKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'query_id': queryId,
    'paths': List<Object?>.of(paths),
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeValueQuery &&
          other.queryId == queryId &&
          listEquals(other.paths, paths));

  @override
  int get hashCode => Object.hash(queryId, Object.hashAll(paths));

  @override
  String toString() => 'HostBridgeValueQuery($queryId, ${paths.length} paths)';
}

/// "Here is what they are worth." See [kHostBridgeValueResponseKind].
@immutable
class HostBridgeValueResponse extends CxpMessage {
  /// Creates the message.
  const HostBridgeValueResponse({
    required this.queryId,
    required this.values,
    this.cursorLabel,
  });

  /// The query this answers.
  final String queryId;

  /// Formatted value per design path, rendered by this build's own translators
  /// so an annotation reads exactly like the waveform's value column.
  ///
  /// A path with no entry is a path this build could not answer for — not in
  /// the design, or with no transition at or before the cursor. Absence is a
  /// normal answer; the host annotates nothing rather than showing a blank.
  final Map<String, String> values;

  /// The cursor time these values were sampled at, formatted with the file's
  /// timescale. Shown in the host's hover so an annotation can never be read as
  /// "now" when it means "at the cursor".
  final String? cursorLabel;

  @override
  String get kind => kHostBridgeValueResponseKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'query_id': queryId,
    'values': Map<String, Object?>.of(values),
    if (cursorLabel != null) 'cursor_label': cursorLabel,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeValueResponse &&
          other.queryId == queryId &&
          other.cursorLabel == cursorLabel &&
          mapEquals(other.values, values));

  @override
  int get hashCode => Object.hash(
    queryId,
    cursorLabel,
    Object.hashAllUnordered(
      values.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  @override
  String toString() =>
      'HostBridgeValueResponse($queryId, ${values.length} values)';
}

/// Product-defined CXP message kind: "here is everything the cross-probe
/// panel needs to render, as of now".
///
/// ### Why the panel needs this at all
///
/// `app.dart` instantiates the CXP lifecycle bridge only on a desktop
/// platform, because a webview has no `dart:io` and cannot bind a TCP socket.
/// That gate is correct and stays. What was wrong was the conclusion the
/// panel drew from it: `cruxCxpServerStatusProvider` reports not running inside VSCode,
/// so the panel showed "the CXP server is offline — enable it in Settings",
/// blaming a setting that was already on and could never have helped, while
/// the *extension host* was a healthy CXP peer the whole time, with its own
/// `peer_id`, its own manifest and its own live peer list.
///
/// So under an editor host the panel's four reactive sources come from the
/// host instead of from this build's (absent) CXP server. One frame carries
/// all of them, because they are one consistent snapshot and shipping them
/// as four independent pushes would let the panel render a peer list from
/// one instant against an event log from another.
///
/// **A push, not a request**, exactly like [kHostBridgeThemeKind]: the host
/// posts a fresh frame whenever its own state changes and this build never
/// polls. See `packages/host-core/src/cross-probe/` (crux-vscode) for the
/// producing half and `CROSS_PROBE_STATE_KIND` in
/// `packages/wavecrux/src/webview/cross-probe.ts` for the literal, which a
/// test on each side pins.
const String kHostBridgeCrossProbeStateKind = 'crux.cross_probe_state';

/// Product-defined CXP message kind: "send this selection to that one peer".
///
/// The reverse direction of [kHostBridgeCrossProbeStateKind]: the panel's
/// per-peer Send button. A webview cannot reach a peer's socket, so the host
/// does it — the payload is CXP §9.3's own `notify_selection` shape
/// (https://edacrux.app/cxp#sec-9-3) under
/// `selection`, decoded on the host with the shared decoder rather than by
/// hand, plus the `peer_id` naming which discovered peer to send it to
/// (CXP §9.3 has no addressee field because a `notify_selection` is normally
/// broadcast; a *directed* send needs one).
///
/// Answered by the host's next [kHostBridgeCrossProbeStateKind] frame — the
/// send appears in `events` when it was delivered, and in `send_failure`
/// correlated on this frame's `message_id` when it was not. There is no
/// separate ack kind for the same reason [kHostBridgeValueQueryKind] has
/// none: the answer *is* the acknowledgement, and the answer already has a
/// frame.
const String kHostBridgeCrossProbeSendKind = 'crux.cross_probe_send';

/// Largest number of peers, unreachable-peer records or events one
/// [HostBridgeCrossProbeState] frame may carry.
///
/// The event ceiling matches `kCxpEventLogMaxEntries` (50) so a hosted panel
/// shows the same depth of history as a desktop one. The peer ceilings are
/// far above any real manifest directory and exist only so a malformed or
/// hostile host cannot make this build allocate without bound; over the cap
/// the list is **truncated**, not rejected, because a panel showing the first
/// fifty of an absurd peer list is a better answer than a panel showing
/// nothing.
const int kHostBridgeMaxCrossProbePeers = 64;

/// See [kHostBridgeMaxCrossProbePeers].
const int kHostBridgeMaxCrossProbeEvents = 50;

/// "Here is the cross-probe state" — see [kHostBridgeCrossProbeStateKind].
@immutable
class HostBridgeCrossProbeState extends CxpMessage {
  /// Creates the message.
  const HostBridgeCrossProbeState({
    required this.online,
    this.peers = const <PeerIdentity>[],
    this.unreachable = const <CxpDialFailure>[],
    this.events = const <CxpEventLogEntry>[],
    this.sendFailure,
  });

  /// Decodes the payload, or returns `null` when malformed.
  ///
  /// Strict on `online` — it drives whether the offline banner shows, and
  /// coercing a truthy value would invent an answer to the exact question
  /// this whole frame exists to answer honestly. Lenient inside the three
  /// lists: an entry this build cannot decode is dropped rather than failing
  /// the frame, because one peer with a malformed identity must not cost the
  /// user their whole peer list.
  static HostBridgeCrossProbeState? tryFromJson(Map<String, Object?> json) {
    final online = json['online'];
    if (online is! bool) return null;
    return HostBridgeCrossProbeState(
      online: online,
      peers: _decodeList(
        json['peers'],
        kHostBridgeMaxCrossProbePeers,
        _peerFromJson,
      ),
      unreachable: _decodeList(
        json['unreachable'],
        kHostBridgeMaxCrossProbePeers,
        _dialFailureFromJson,
      ),
      events: _decodeList(
        json['events'],
        kHostBridgeMaxCrossProbeEvents,
        _eventFromJson,
      ),
      sendFailure: _sendFailureFromJson(json['send_failure']),
    );
  }

  /// Whether cross-probing is live. Under an editor host this is the *host's*
  /// peer, never this build's CXP server — which is stopped by construction
  /// and whose `isRunning` is exactly the flag that produced the false
  /// "server is offline" banner.
  final bool online;

  /// Discovered peers, decoded from their `PeerIdentity` JSON
  /// (https://edacrux.app/cxp#sec-8-1).
  final List<PeerIdentity> peers;

  /// Peers the host discovered and could not dial.
  final List<CxpDialFailure> unreachable;

  /// The host's cross-probe event log, oldest-first — the same ordering
  /// `cruxCxpEventLogProvider` uses, so the panel's controller maps both through
  /// one function.
  final List<CxpEventLogEntry> events;

  /// The send this frame is refusing, when it is refusing one. See
  /// [kHostBridgeCrossProbeSendKind].
  final HostBridgeCrossProbeSendFailure? sendFailure;

  @override
  String get kind => kHostBridgeCrossProbeStateKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'online': online,
    'peers': peers.map((p) => p.toJson()).toList(growable: false),
    'unreachable': unreachable
        .map(
          (f) => <String, Object?>{
            'peer_id': f.peerId,
            'host': f.host,
            'port': f.port,
            'error': '${f.error}',
            'consecutive_failures': f.consecutiveFailures,
            'next_retry_after_ticks': f.nextRetryAfterTicks,
          },
        )
        .toList(growable: false),
    'events': events
        .map(
          (e) => <String, Object?>{
            'message_kind': e.messageKind,
            'direction': e.direction.name,
            'peer_label': e.peerLabel,
            'timestamp_ms': e.timestamp.millisecondsSinceEpoch,
            if (e.summary != null) 'summary': e.summary,
          },
        )
        .toList(growable: false),
    if (sendFailure != null) 'send_failure': sendFailure!.toJson(),
  };

  @override
  String toString() =>
      'HostBridgeCrossProbeState(online: $online, ${peers.length} peers, '
      '${unreachable.length} unreachable, ${events.length} events)';
}

/// A directed panel send the host could not deliver.
///
/// [inReplyTo] is the `message_id` of the [HostBridgeCrossProbeSend] frame
/// this answers, which is what lets the panel show one toast per rejected
/// send rather than one per state push — the host re-sends its state on every
/// peer change, and a failure with no identity would re-fire the toast each
/// time.
@immutable
class HostBridgeCrossProbeSendFailure {
  /// Creates a send-failure record.
  const HostBridgeCrossProbeSendFailure({
    required this.inReplyTo,
    required this.peerLabel,
    this.reason,
  });

  /// The `message_id` of the send frame this refuses.
  final String inReplyTo;

  /// Human-readable label of the peer the send was aimed at.
  final String peerLabel;

  /// Why it failed, in the host's words, or `null` when there is nothing to
  /// add beyond "it did not go".
  final String? reason;

  /// JSON encoding.
  Map<String, Object?> toJson() => <String, Object?>{
    'in_reply_to': inReplyTo,
    'peer_label': peerLabel,
    if (reason != null) 'reason': reason,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeCrossProbeSendFailure &&
          other.inReplyTo == inReplyTo &&
          other.peerLabel == peerLabel &&
          other.reason == reason);

  @override
  int get hashCode => Object.hash(inReplyTo, peerLabel, reason);

  @override
  String toString() =>
      'HostBridgeCrossProbeSendFailure($peerLabel, $inReplyTo, $reason)';
}

/// "Send this selection to that peer" — see [kHostBridgeCrossProbeSendKind].
///
/// Outbound only: this build constructs it, the host decodes it. There is
/// deliberately no `tryFromJson`, and therefore no branch for it in
/// [decodeHostBridgePayload] — a host that posted one *down* would be asking
/// the webview to reach a socket it does not have, and answering
/// `unknown_kind` is the honest reply.
@immutable
class HostBridgeCrossProbeSend extends CxpMessage {
  /// Creates the message.
  const HostBridgeCrossProbeSend({
    required this.peerId,
    required this.selection,
  });

  /// `peer_id` of the discovered peer to send to.
  final String peerId;

  /// The CXP §9.3 announcement itself, encoded by `crux_cxp`'s own
  /// [NotifySelection] rather than by a shape invented here.
  final NotifySelection selection;

  @override
  String get kind => kHostBridgeCrossProbeSendKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'peer_id': peerId,
    'selection': selection.toJson(),
  };

  @override
  String toString() =>
      'HostBridgeCrossProbeSend($peerId, ${selection.elements.length} elements)';
}

// ── Generate RTL Stems through the host ──────────────────────────────────────
//
// A webview has no filesystem, so the Generate RTL Stems dialog cannot read
// the HDL sources it parses or write the stems file it produces. Under an
// editor host both go through the host instead, and **the webview never names
// a path**: it asks the host to show *its own* open dialog and is answered
// with the `{path, text}` pairs the user picked there; it hands the host the
// stems text and a bare suggested file name, and is answered with where the
// user saved it. The host reads only what its dialog returned and writes only
// to the URI its save dialog returned, so nothing a webview posts can steer a
// read or a write. See `packages/wavecrux/src/webview/stems-host.ts`
// (crux-vscode) for the host half, which pins every literal below.
//
// Requests are correlated on `request_id`, not `in_reply_to`, so the answer
// can be matched without the host keeping the envelope it was asked in.

/// Product-defined CXP message kind: "open the Generate RTL Stems dialog".
///
/// Host to app, a push with an empty payload: the `EDACrux: Generate RTL
/// Stems` command posts it to the active waveform panel. Mirrors
/// `STEMS_OPEN_DIALOG_KIND` in crux-vscode's `stems-host.ts`.
const String kHostBridgeStemsOpenDialogKind = 'crux.stems_open_dialog';

/// Product-defined CXP message kind: "show the user your open dialog and send
/// me the HDL sources they pick". App to host. Mirrors
/// `STEMS_PICK_SOURCES_KIND`.
const String kHostBridgeStemsPickSourcesKind = 'crux.stems_pick_sources';

/// Product-defined CXP message kind: the answer to
/// [kHostBridgeStemsPickSourcesKind]. Host to app. Mirrors
/// `STEMS_PICK_SOURCES_RESULT_KIND`.
const String kHostBridgeStemsPickSourcesResultKind =
    'crux.stems_pick_sources_result';

/// Product-defined CXP message kind: "show the user your save dialog and
/// write this stems text where they choose". App to host. Mirrors
/// `STEMS_SAVE_KIND`.
const String kHostBridgeStemsSaveKind = 'crux.stems_save';

/// Product-defined CXP message kind: the answer to [kHostBridgeStemsSaveKind].
/// Host to app. Mirrors `STEMS_SAVE_RESULT_KIND`.
const String kHostBridgeStemsSaveResultKind = 'crux.stems_save_result';

/// Most HDL source files one pick may carry. Over it the host refuses before
/// reading anything, and this build refuses a frame that carries more.
/// Mirrors `MAX_STEMS_SOURCE_FILES`.
const int kHostBridgeMaxStemsSourceFiles = 4096;

/// Most source text one pick may carry, summed over its files.
///
/// The host counts UTF-8 bytes as it reads; this build counts UTF-16 code
/// units of the decoded text, which is never more than the UTF-8 byte count,
/// so anything the host accepts also passes here. Mirrors
/// `MAX_STEMS_SOURCE_BYTES`.
const int kHostBridgeMaxStemsSourceBytes = 32 * 1024 * 1024;

/// Largest stems text this build asks the host to save.
///
/// The same 16 MiB the extension's stems index will parse
/// (`DEFAULT_STEMS_PARSE_LIMITS.maxLength` in host-core), so a file the host
/// saves is always one the annotation index will read. Mirrors
/// `MAX_STEMS_SAVE_BYTES`.
const int kHostBridgeMaxStemsSaveBytes = 16 * 1024 * 1024;

/// Longest `request_id` accepted; it becomes a key in a map this build holds.
const int kHostBridgeMaxStemsRequestIdLength = 64;

/// Refusal reason: the pick named more than [kHostBridgeMaxStemsSourceFiles]
/// files.
const String kHostBridgeStemsReasonTooManyFiles = 'too_many_files';

/// Refusal reason: the pick's text, or the stems text to save, is over its
/// byte cap.
const String kHostBridgeStemsReasonTooLarge = 'too_large';

/// Refusal reason: the frame did not have the shape its kind requires.
const String kHostBridgeStemsReasonMalformed = 'malformed';

/// Refusal reason: nothing on the other end can answer (no host, or the
/// bridge was disposed while the request was outstanding).
const String kHostBridgeStemsReasonUnavailable = 'unavailable';

/// How a host-side stems request ended.
enum HostBridgeStemsOutcome {
  /// The user picked sources ([HostBridgeStemsPickResult]) or saved the file
  /// ([HostBridgeStemsSaveResult]).
  done,

  /// The user dismissed the host's dialog.
  cancelled,

  /// The request was refused; the result's `reason` says why.
  refused,
}

String? _stemsRequestIdFrom(Object? raw) {
  if (raw is! String ||
      raw.isEmpty ||
      raw.length > kHostBridgeMaxStemsRequestIdLength) {
    return null;
  }
  return raw;
}

/// "Open the Generate RTL Stems dialog." See [kHostBridgeStemsOpenDialogKind].
@immutable
class HostBridgeStemsOpenDialog extends CxpMessage {
  /// Creates the message.
  const HostBridgeStemsOpenDialog();

  @override
  String get kind => kHostBridgeStemsOpenDialogKind;

  @override
  Map<String, Object?> toJson() => const <String, Object?>{};

  @override
  bool operator ==(Object other) => other is HostBridgeStemsOpenDialog;

  @override
  int get hashCode => kind.hashCode;
}

/// "Show your open dialog." See [kHostBridgeStemsPickSourcesKind].
///
/// Two fields and no more: no path, no default folder, no extension filter.
/// The host applies its own HDL filter, and a request carrying any other
/// field is refused there, which is what keeps a webview from steering the
/// host's dialog anywhere.
@immutable
class HostBridgeStemsPickSources extends CxpMessage {
  /// Creates the request.
  const HostBridgeStemsPickSources({
    required this.requestId,
    required this.folder,
  });

  /// Decodes the payload, or returns `null` when it is malformed. Used by
  /// the round-trip test; the host decodes its own copy.
  static HostBridgeStemsPickSources? tryFromJson(Map<String, Object?> json) {
    final requestId = _stemsRequestIdFrom(json['request_id']);
    if (requestId == null) return null;
    final mode = json['mode'];
    if (mode != 'files' && mode != 'folder') return null;
    return HostBridgeStemsPickSources(
      requestId: requestId,
      folder: mode == 'folder',
    );
  }

  /// Correlates the answer.
  final String requestId;

  /// Whether the host should pick a folder (walked for HDL files) rather than
  /// individual files.
  final bool folder;

  @override
  String get kind => kHostBridgeStemsPickSourcesKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'request_id': requestId,
    'mode': folder ? 'folder' : 'files',
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeStemsPickSources &&
          other.requestId == requestId &&
          other.folder == folder);

  @override
  int get hashCode => Object.hash(requestId, folder);
}

/// One HDL source the host read for a pick: the path its dialog returned and
/// the file's text.
@immutable
class HostBridgeStemsSource {
  /// Creates a source.
  const HostBridgeStemsSource({required this.path, required this.text});

  /// The file's path on the host, as the host's filesystem names it. Written
  /// into the stems file as the source location; never read by this build.
  final String path;

  /// The file's contents.
  final String text;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeStemsSource &&
          other.path == path &&
          other.text == text);

  @override
  int get hashCode => Object.hash(path, text);
}

/// The host's answer to a [HostBridgeStemsPickSources].
@immutable
class HostBridgeStemsPickResult extends CxpMessage {
  /// Creates the answer.
  const HostBridgeStemsPickResult({
    required this.requestId,
    required this.outcome,
    this.sources = const <HostBridgeStemsSource>[],
    this.reason,
  });

  /// A refusal for [requestId].
  const HostBridgeStemsPickResult.refused(this.requestId, String this.reason)
    : outcome = HostBridgeStemsOutcome.refused,
      sources = const <HostBridgeStemsSource>[];

  /// Decodes the payload.
  ///
  /// Returns `null` only when `request_id` is missing or malformed, because
  /// then there is nothing to answer. Every other defect decodes as a
  /// **refusal** for that request, so the dialog that asked hears a stated
  /// reason instead of waiting on an answer that will never come:
  ///
  ///  * an unknown `outcome`, a `sources` that is not a list, or any entry
  ///    without a non-empty string `path` and a string `text` is
  ///    [kHostBridgeStemsReasonMalformed]; one bad entry fails the whole
  ///    pick, since a design missing a file it named would elaborate wrong
  ///    without saying so;
  ///  * more than [maxFiles] entries is [kHostBridgeStemsReasonTooManyFiles],
  ///    decided before any entry is read;
  ///  * text summing past [maxBytes] is [kHostBridgeStemsReasonTooLarge].
  ///
  /// A path named twice keeps its first entry.
  static HostBridgeStemsPickResult? tryFromJson(
    Map<String, Object?> json, {
    int maxFiles = kHostBridgeMaxStemsSourceFiles,
    int maxBytes = kHostBridgeMaxStemsSourceBytes,
  }) {
    final requestId = _stemsRequestIdFrom(json['request_id']);
    if (requestId == null) return null;
    HostBridgeStemsPickResult refuse(String reason) =>
        HostBridgeStemsPickResult.refused(requestId, reason);
    switch (json['outcome']) {
      case 'cancelled':
        return HostBridgeStemsPickResult(
          requestId: requestId,
          outcome: HostBridgeStemsOutcome.cancelled,
        );
      case 'refused':
        final reason = json['reason'];
        return refuse(
          reason is String && reason.isNotEmpty && reason.length <= 64
              ? reason
              : kHostBridgeStemsReasonMalformed,
        );
      case 'picked':
        break;
      default:
        return refuse(kHostBridgeStemsReasonMalformed);
    }
    final raw = json['sources'];
    if (raw is! List) return refuse(kHostBridgeStemsReasonMalformed);
    if (raw.length > maxFiles) {
      return refuse(kHostBridgeStemsReasonTooManyFiles);
    }
    final sources = <HostBridgeStemsSource>[];
    final seen = <String>{};
    var total = 0;
    for (final entry in raw) {
      final map = hostBridgeStringMap(entry);
      if (map == null) return refuse(kHostBridgeStemsReasonMalformed);
      final path = map['path'];
      final text = map['text'];
      if (path is! String || path.isEmpty || text is! String) {
        return refuse(kHostBridgeStemsReasonMalformed);
      }
      total += text.length;
      if (total > maxBytes) return refuse(kHostBridgeStemsReasonTooLarge);
      if (seen.add(path)) {
        sources.add(HostBridgeStemsSource(path: path, text: text));
      }
    }
    return HostBridgeStemsPickResult(
      requestId: requestId,
      outcome: HostBridgeStemsOutcome.done,
      sources: sources,
    );
  }

  /// The request this answers.
  final String requestId;

  /// How the pick ended.
  final HostBridgeStemsOutcome outcome;

  /// What the user picked; empty unless [outcome] is
  /// [HostBridgeStemsOutcome.done].
  final List<HostBridgeStemsSource> sources;

  /// Why it was refused; set only when [outcome] is
  /// [HostBridgeStemsOutcome.refused].
  final String? reason;

  @override
  String get kind => kHostBridgeStemsPickSourcesResultKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'request_id': requestId,
    'outcome': switch (outcome) {
      HostBridgeStemsOutcome.done => 'picked',
      HostBridgeStemsOutcome.cancelled => 'cancelled',
      HostBridgeStemsOutcome.refused => 'refused',
    },
    if (outcome == HostBridgeStemsOutcome.done)
      'sources': [
        for (final s in sources)
          <String, Object?>{'path': s.path, 'text': s.text},
      ],
    if (reason != null) 'reason': reason,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeStemsPickResult &&
          other.requestId == requestId &&
          other.outcome == outcome &&
          other.reason == reason &&
          listEquals(other.sources, sources));

  @override
  int get hashCode =>
      Object.hash(requestId, outcome, reason, Object.hashAll(sources));

  @override
  String toString() =>
      'HostBridgeStemsPickResult($requestId, ${outcome.name}, '
      '${sources.length} sources${reason == null ? '' : ', $reason'})';
}

/// "Save this stems text where the user chooses." See
/// [kHostBridgeStemsSaveKind].
///
/// [suggestedName] is a bare file name the host pre-fills in its save
/// dialog; the host refuses one that contains a path separator.
@immutable
class HostBridgeStemsSave extends CxpMessage {
  /// Creates the request.
  const HostBridgeStemsSave({
    required this.requestId,
    required this.suggestedName,
    required this.text,
  });

  /// Decodes the payload, or returns `null` when malformed. Used by the
  /// round-trip test; the host decodes its own copy.
  static HostBridgeStemsSave? tryFromJson(Map<String, Object?> json) {
    final requestId = _stemsRequestIdFrom(json['request_id']);
    if (requestId == null) return null;
    final name = json['suggested_name'];
    final text = json['text'];
    if (name is! String || name.isEmpty || text is! String) return null;
    return HostBridgeStemsSave(
      requestId: requestId,
      suggestedName: name,
      text: text,
    );
  }

  /// Correlates the answer.
  final String requestId;

  /// The file name to pre-fill, e.g. `top.stems`.
  final String suggestedName;

  /// The stems file's contents.
  final String text;

  @override
  String get kind => kHostBridgeStemsSaveKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'request_id': requestId,
    'suggested_name': suggestedName,
    'text': text,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeStemsSave &&
          other.requestId == requestId &&
          other.suggestedName == suggestedName &&
          other.text == text);

  @override
  int get hashCode => Object.hash(requestId, suggestedName, text);
}

/// The host's answer to a [HostBridgeStemsSave].
@immutable
class HostBridgeStemsSaveResult extends CxpMessage {
  /// Creates the answer.
  const HostBridgeStemsSaveResult({
    required this.requestId,
    required this.outcome,
    this.path,
    this.reason,
  });

  /// A refusal for [requestId].
  const HostBridgeStemsSaveResult.refused(this.requestId, String this.reason)
    : outcome = HostBridgeStemsOutcome.refused,
      path = null;

  /// Decodes the payload: `null` only without a usable `request_id`, and a
  /// [kHostBridgeStemsReasonMalformed] refusal for any other defect (an
  /// unknown `outcome`, or `saved` without a non-empty `path`), for the
  /// reason [HostBridgeStemsPickResult.tryFromJson] gives.
  static HostBridgeStemsSaveResult? tryFromJson(Map<String, Object?> json) {
    final requestId = _stemsRequestIdFrom(json['request_id']);
    if (requestId == null) return null;
    switch (json['outcome']) {
      case 'saved':
        final path = json['path'];
        if (path is! String || path.isEmpty) {
          return HostBridgeStemsSaveResult.refused(
            requestId,
            kHostBridgeStemsReasonMalformed,
          );
        }
        return HostBridgeStemsSaveResult(
          requestId: requestId,
          outcome: HostBridgeStemsOutcome.done,
          path: path,
        );
      case 'cancelled':
        return HostBridgeStemsSaveResult(
          requestId: requestId,
          outcome: HostBridgeStemsOutcome.cancelled,
        );
      case 'refused':
        final reason = json['reason'];
        return HostBridgeStemsSaveResult.refused(
          requestId,
          reason is String && reason.isNotEmpty && reason.length <= 64
              ? reason
              : kHostBridgeStemsReasonMalformed,
        );
      default:
        return HostBridgeStemsSaveResult.refused(
          requestId,
          kHostBridgeStemsReasonMalformed,
        );
    }
  }

  /// The request this answers.
  final String requestId;

  /// How the save ended.
  final HostBridgeStemsOutcome outcome;

  /// Where the host wrote the file, for display; set only when [outcome] is
  /// [HostBridgeStemsOutcome.done].
  final String? path;

  /// Why it was refused; set only when [outcome] is
  /// [HostBridgeStemsOutcome.refused].
  final String? reason;

  @override
  String get kind => kHostBridgeStemsSaveResultKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'request_id': requestId,
    'outcome': switch (outcome) {
      HostBridgeStemsOutcome.done => 'saved',
      HostBridgeStemsOutcome.cancelled => 'cancelled',
      HostBridgeStemsOutcome.refused => 'refused',
    },
    if (path != null) 'path': path,
    if (reason != null) 'reason': reason,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeStemsSaveResult &&
          other.requestId == requestId &&
          other.outcome == outcome &&
          other.path == path &&
          other.reason == reason);

  @override
  int get hashCode => Object.hash(requestId, outcome, path, reason);

  @override
  String toString() =>
      'HostBridgeStemsSaveResult($requestId, ${outcome.name}'
      '${reason == null ? '' : ', $reason'})';
}

// ── WCP over the bridge ───────────────────────────────────────────────────────

/// Product-defined CXP message kind: "run this WCP command".
///
/// The extension's viewer API needs operations the other frames here do not
/// reach: removing a displayed signal, the secondary cursor, a cursor placed
/// with no signal, a value at any time, the displayed-signal list, and a saved
/// list put back. The desktop app already does each behind WCP
/// (`remote_control_notifier.dart`), so this frame relays the command into
/// that same dispatcher: one implementation, a third front door beside the
/// TCP server and CXP. Only the commands in [kHostBridgeWcpRelayedCommands]
/// are relayed; a webview has no files to load or write, so `load`, the
/// exports and the session save are not among them.
///
/// Payload: `command` (the WCP command name), `data` (its parameters, as the
/// id dialect nests them; absent for none), and an optional `time` in the
/// link `t` grammar (CXP §9.3.3: whole ticks, or a number with a unit), which
/// this build converts with the open waveform's timescale into the command's
/// tick parameter ([kHostBridgeWcpTickParameters]). Answered with
/// [kHostBridgeWcpResultKind], correlated by `in_reply_to`.
///
/// Mirrors `WCP_COMMAND_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/wcp-relay.ts`.
const String kHostBridgeWcpCommandKind = 'crux.wcp_command';

/// Product-defined CXP message kind: the answer to a
/// [kHostBridgeWcpCommandKind].
///
/// `in_reply_to`, `command`, and `ok`. When `ok` is true, `result` is the
/// handler's own payload (what the WCP id dialect returns as `data`; `{}` for
/// a command with none), plus `tick` when a `time` was converted and
/// `time_reason` when it was moved to land (clamped to the waveform). When
/// `ok` is false, `code` and `message` are the WCP error's (2 a command not
/// relayed, 3 a bad argument, 5 no waveform loaded, 6 an item not found).
///
/// Mirrors `WCP_RESULT_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/wcp-relay.ts`.
const String kHostBridgeWcpResultKind = 'crux.wcp_result';

/// Relayed-only command: "is each of these dotted names a variable, a scope,
/// or neither?", for the editor host's terminal links, which can read a VCD
/// header itself and no other format's hierarchy.
///
/// `data`: `names`, a list of at most [kHostBridgeMaxLookupNames] strings.
/// `result`: `names`, an object holding `"variable"` or `"scope"` for each
/// name the active tab's waveform has; a name it does not have, and a name
/// more than one variable holds, is left out. Not a WCP command over TCP.
const String kHostBridgeLookupNamesCommand = 'wavecrux.lookupNames';

/// Relayed-only command: reveal a scope in the signal tree and select it,
/// adding nothing to the waveform.
///
/// `data`: `scope_path`. `result`: `scope_path`. Refused with code 6 for a
/// scope the waveform does not have. Not a WCP command over TCP.
const String kHostBridgeRevealScopeCommand = 'wavecrux.revealScope';

/// The most names one [kHostBridgeLookupNamesCommand] may ask about.
const int kHostBridgeMaxLookupNames = 256;

/// The WCP commands a [HostBridgeWcpCommand] may name.
///
/// Each acts on or reads the active tab and needs no file system:
/// `add_items`, `clear`, `get_item_list`, `remove_items`, `set_cursor`
/// (including its `cursor: "secondary"`), `wavecrux.getState`,
/// `wavecrux.getValueAt`, and the two only the editor host has,
/// [kHostBridgeLookupNamesCommand] and [kHostBridgeRevealScopeCommand].
const Set<String> kHostBridgeWcpRelayedCommands = <String>{
  'add_items',
  'clear',
  'get_item_list',
  'remove_items',
  'set_cursor',
  'wavecrux.getState',
  'wavecrux.getValueAt',
  kHostBridgeLookupNamesCommand,
  kHostBridgeRevealScopeCommand,
};

/// The parameter a relayed command's converted `time` is written to. A
/// `time` on any other command is refused.
const Map<String, String> kHostBridgeWcpTickParameters = <String, String>{
  'set_cursor': 'timestamp',
  'wavecrux.getValueAt': 'time',
};

/// Longest command name a [HostBridgeWcpCommand] decodes.
const int kHostBridgeMaxWcpCommandLength = 64;

/// Longest `time` a [HostBridgeWcpCommand] decodes.
const int kHostBridgeMaxWcpTimeLength = 64;

/// "Run this WCP command." See [kHostBridgeWcpCommandKind].
@immutable
class HostBridgeWcpCommand extends CxpMessage {
  /// Creates the request.
  const HostBridgeWcpCommand({
    required this.command,
    this.data = const <String, Object?>{},
    this.time,
  });

  /// Decodes the payload, or returns `null` when it is malformed: `command`
  /// not a non-empty string within [kHostBridgeMaxWcpCommandLength], `data`
  /// present but not an object, or `time` present but not a string within
  /// [kHostBridgeMaxWcpTimeLength]. Whether the command is relayed is the
  /// bridge's answer, not a decoding failure, so an unrelayed name decodes.
  static HostBridgeWcpCommand? tryFromJson(Map<String, Object?> json) {
    final command = json['command'];
    if (command is! String ||
        command.isEmpty ||
        command.length > kHostBridgeMaxWcpCommandLength) {
      return null;
    }
    final rawData = json['data'];
    final Map<String, Object?> data;
    if (rawData == null) {
      data = const <String, Object?>{};
    } else {
      final decoded = hostBridgeStringMap(rawData);
      if (decoded == null) return null;
      data = decoded;
    }
    final time = json['time'];
    if (time != null &&
        (time is! String ||
            time.isEmpty ||
            time.length > kHostBridgeMaxWcpTimeLength)) {
      return null;
    }
    return HostBridgeWcpCommand(
      command: command,
      data: data,
      time: time as String?,
    );
  }

  /// The WCP command name.
  final String command;

  /// Its parameters.
  final Map<String, Object?> data;

  /// A time in the link `t` grammar for the command's tick parameter, or
  /// null.
  final String? time;

  @override
  String get kind => kHostBridgeWcpCommandKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'command': command,
    if (data.isNotEmpty) 'data': Map<String, Object?>.of(data),
    if (time != null) 'time': time,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeWcpCommand &&
          other.command == command &&
          other.time == time &&
          mapEquals(other.data, data));

  @override
  int get hashCode => Object.hash(command, time, data.length);

  @override
  String toString() => 'HostBridgeWcpCommand($command)';
}

/// "Here is what the command did." See [kHostBridgeWcpResultKind].
@immutable
class HostBridgeWcpResult extends CxpMessage {
  /// A command that ran: [result] is the handler's payload.
  const HostBridgeWcpResult.ok({
    required this.inReplyTo,
    required this.command,
    required Map<String, Object?> this.result,
    this.tick,
    this.timeReason,
  }) : ok = true,
       code = null,
       message = null;

  /// A command refused with WCP's error [code] and [message].
  const HostBridgeWcpResult.error({
    required this.inReplyTo,
    required this.command,
    required int this.code,
    required String this.message,
  }) : ok = false,
       result = null,
       tick = null,
       timeReason = null;

  /// The request this answers.
  final String inReplyTo;

  /// The command it named.
  final String command;

  /// Whether the command ran.
  final bool ok;

  /// The handler's payload, when [ok].
  final Map<String, Object?>? result;

  /// The tick the request's `time` was converted to, when it had one.
  final int? tick;

  /// Why the time was moved to land (clamped to the waveform), if it was.
  final String? timeReason;

  /// WCP's error code, when not [ok].
  final int? code;

  /// WCP's error message, when not [ok].
  final String? message;

  @override
  String get kind => kHostBridgeWcpResultKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'in_reply_to': inReplyTo,
    'command': command,
    'ok': ok,
    if (result != null) 'result': result,
    if (tick != null) 'tick': tick,
    if (timeReason != null) 'time_reason': timeReason,
    if (code != null) 'code': code,
    if (message != null) 'message': message,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeWcpResult &&
          other.inReplyTo == inReplyTo &&
          other.command == command &&
          other.ok == ok &&
          other.tick == tick &&
          other.timeReason == timeReason &&
          other.code == code &&
          other.message == message &&
          mapEquals(other.result, result));

  @override
  int get hashCode => Object.hash(inReplyTo, command, ok, tick, code);

  @override
  String toString() =>
      'HostBridgeWcpResult($inReplyTo, $command, '
      '${ok ? 'ok' : 'error $code: $message'})';
}

/// Product-defined CXP message kind: "these signals were added to the
/// viewer". Posted by this build, never acted on when received.
///
/// Payload: `paths` (the new rows' hierarchical paths, in display order, at
/// most [kHostBridgeMaxItemNoticePaths]), `count` (how many rows were added,
/// which is more than `paths` holds only past that bound), and `displayed`
/// (every displayed signal's path after the change, in display order),
/// omitted when more than [kHostBridgeMaxItemNoticePaths] rows are shown.
/// Every addition is reported, whoever made it: the user, a link, the host,
/// or a session template. A row whose path is not known (a session saved
/// before rows carried paths) is left out rather than named by its handle.
///
/// Mirrors `ITEM_ADDED_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/wcp-relay.ts`.
const String kHostBridgeItemAddedKind = 'crux.item_added';

/// Product-defined CXP message kind: "these signals were removed from the
/// viewer". The payload is [kHostBridgeItemAddedKind]'s.
///
/// Mirrors `ITEM_REMOVED_KIND` in crux-vscode's
/// `packages/wavecrux/src/webview/wcp-relay.ts`.
const String kHostBridgeItemRemovedKind = 'crux.item_removed';

/// The most paths one item notice names, and the most displayed rows its
/// `displayed` list is sent for.
const int kHostBridgeMaxItemNoticePaths = 4096;

/// "These signals were added" or "removed". See [kHostBridgeItemAddedKind].
@immutable
class HostBridgeItemNotice extends CxpMessage {
  /// Creates the notice. [added] picks the kind.
  const HostBridgeItemNotice({
    required this.added,
    required this.paths,
    required this.count,
    this.displayed,
  });

  /// Whether this reports additions ([kHostBridgeItemAddedKind]) or removals.
  final bool added;

  /// The paths of the rows added or removed, at most
  /// [kHostBridgeMaxItemNoticePaths].
  final List<String> paths;

  /// How many rows were added or removed.
  final int count;

  /// Every displayed path after the change, or null past the bound.
  final List<String>? displayed;

  @override
  String get kind =>
      added ? kHostBridgeItemAddedKind : kHostBridgeItemRemovedKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'paths': List<Object?>.of(paths),
    'count': count,
    if (displayed != null) 'displayed': List<Object?>.of(displayed!),
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeItemNotice &&
          other.added == added &&
          other.count == count &&
          listEquals(other.paths, paths) &&
          listEquals(other.displayed, displayed));

  @override
  int get hashCode => Object.hash(added, count, Object.hashAll(paths));

  @override
  String toString() =>
      'HostBridgeItemNotice(${added ? 'added' : 'removed'} $count)';
}

/// Decodes at most [max] entries of [raw] with [decode], dropping the ones
/// that fail. See [HostBridgeCrossProbeState.tryFromJson] for why a bad entry
/// is dropped rather than fatal.
List<T> _decodeList<T>(
  Object? raw,
  int max,
  T? Function(Map<String, Object?> json) decode,
) {
  if (raw is! List) return <T>[];
  final out = <T>[];
  for (final entry in raw) {
    if (out.length >= max) break;
    final json = hostBridgeStringMap(entry);
    if (json == null) continue;
    final decoded = decode(json);
    if (decoded != null) out.add(decoded);
  }
  return out;
}

PeerIdentity? _peerFromJson(Map<String, Object?> json) {
  try {
    return PeerIdentity.fromJson(json);
  } on FormatException {
    return null;
  }
}

CxpDialFailure? _dialFailureFromJson(Map<String, Object?> json) {
  final peerId = json['peer_id'];
  if (peerId is! String || peerId.isEmpty) return null;
  final host = json['host'];
  final port = json['port'];
  return CxpDialFailure(
    peerId: peerId,
    host: host is String ? host : '',
    port: port is int ? port : 0,
    // The host's `error` is a string it already stringified; keeping it as
    // one rather than re-wrapping it in an exception preserves exactly what
    // the panel renders on desktop, where `error.toString()` is what is
    // shown.
    error: json['error'] is String ? json['error']! : 'unreachable',
    consecutiveFailures: json['consecutive_failures'] is int
        ? json['consecutive_failures']! as int
        : 1,
    nextRetryAfterTicks: json['next_retry_after_ticks'] is int
        ? json['next_retry_after_ticks']! as int
        : 0,
  );
}

CxpEventLogEntry? _eventFromJson(Map<String, Object?> json) {
  final messageKind = json['message_kind'];
  if (messageKind is! String || messageKind.isEmpty) return null;
  final peerLabel = json['peer_label'];
  if (peerLabel is! String) return null;
  final timestampMs = json['timestamp_ms'];
  final summary = json['summary'];
  return CxpEventLogEntry(
    timestamp: timestampMs is int
        ? DateTime.fromMillisecondsSinceEpoch(timestampMs)
        : DateTime.now(),
    direction: json['direction'] == 'outbound'
        ? CxpEventDirection.outbound
        : CxpEventDirection.inbound,
    messageKind: messageKind,
    peerLabel: peerLabel,
    summary: summary is String && summary.isNotEmpty ? summary : null,
  );
}

HostBridgeCrossProbeSendFailure? _sendFailureFromJson(Object? raw) {
  final json = hostBridgeStringMap(raw);
  if (json == null) return null;
  final inReplyTo = json['in_reply_to'];
  if (inReplyTo is! String || inReplyTo.isEmpty) return null;
  final peerLabel = json['peer_label'];
  final reason = json['reason'];
  return HostBridgeCrossProbeSendFailure(
    inReplyTo: inReplyTo,
    peerLabel: peerLabel is String ? peerLabel : '',
    reason: reason is String && reason.isNotEmpty ? reason : null,
  );
}

/// Largest payload [HostBridgeOpenWaveform] will decode, in bytes.
///
/// Inbound `postMessage` data is untrusted (a frame is a JS value the app did
/// not construct), and the one field here that can be made arbitrarily large is
/// the waveform buffer. 256 MiB is well above any trace the single-threaded
/// WASM parser finishes in a usable time and well below the point where
/// decoding the frame is itself the failure. Over the cap the message does not
/// decode at all, so the app never allocates the buffer.
const int kHostBridgeMaxOpenBytes = 256 * 1024 * 1024;

// ── Inbound decoding ─────────────────────────────────────────────────────────

/// A decoded inbound frame: the envelope's routing metadata plus its payload.
@immutable
class HostBridgeInbound {
  /// Creates a decoded inbound frame.
  const HostBridgeInbound({required this.envelope, required this.message});

  /// The envelope, needed for `in_reply_to` on the acknowledgement.
  final CxpEnvelope envelope;

  /// The decoded payload — a CXP message type, or [HostBridgeOpenWaveform].
  final CxpMessage message;
}

/// Coerces [raw] to a string-keyed map, or returns `null`.
///
/// Strict on purpose: `dartify()` yields `Map<Object?, Object?>` for a JS
/// object, and a lazy `cast` would defer the type failure to the first read —
/// inside message handling, where a throw is exactly what must not happen. A
/// non-string key means the value did not come from JSON and is rejected whole.
Map<String, Object?>? hostBridgeStringMap(Object? raw) {
  if (raw is Map<String, Object?>) return raw;
  if (raw is! Map) return null;
  final out = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) return null;
    out[key] = entry.value;
  }
  return out;
}

/// Decodes a frame the host posted into an envelope and its payload, or returns
/// `null` when [raw] is not a well-formed [kHostBridgeCxpFrameType] frame this
/// build can act on.
///
/// Every rejection is silent and total — a malformed frame is ignored, never
/// partially applied and never thrown out of. The checks, in order:
///
///  1. the frame is a string-keyed map whose `type` is the CXP frame type;
///  2. `envelope` decodes as a [CxpEnvelope] (missing required fields throw
///     [FormatException] inside [CxpEnvelope.fromJson], which is caught here);
///  3. the envelope's major version is compatible with ours — CXP's own
///     version policy, applied at the bridge rather than re-invented;
///  4. the payload decodes for its kind, including the bounds on
///     [HostBridgeOpenWaveform].
HostBridgeInbound? decodeHostBridgeFrame(Object? raw) {
  final frame = hostBridgeStringMap(raw);
  if (frame == null) return null;
  if (frame['type'] != kHostBridgeCxpFrameType) return null;
  final envelopeJson = hostBridgeStringMap(frame['envelope']);
  if (envelopeJson == null) return null;
  try {
    final envelope = CxpEnvelope.fromJson(envelopeJson);
    if (!isCompatibleCxpVersion(envelope.cxpVersion)) return null;
    final message = decodeHostBridgePayload(envelope.kind, envelope.payload);
    if (message == null) return null;
    return HostBridgeInbound(envelope: envelope, message: message);
  } on FormatException {
    return null;
  } on Object {
    return null;
  }
}

/// Decodes an envelope payload of [kind], adding this bridge's product-defined
/// kinds to the ones [decodeCxpMessage] already knows.
///
/// Returns `null` for a kind this build does not model and for a payload that
/// does not decode — the caller answers `unknown_kind` rather than crashing,
/// which is what CXP's open kind vocabulary requires of every receiver.
CxpMessage? decodeHostBridgePayload(String kind, Map<String, Object?> payload) {
  if (kind == kHostBridgeOpenWaveformKind) {
    return HostBridgeOpenWaveform.tryFromJson(payload);
  }
  if (kind == kHostBridgeOpenWaveformChunkKind) {
    return HostBridgeOpenWaveformChunk.tryFromJson(payload);
  }
  if (kind == kHostBridgeOpenWaveformBackendKind) {
    return HostBridgeOpenWaveformBackend.tryFromJson(payload);
  }
  if (kind == kHostBridgeThemeKind) {
    return HostBridgeThemeTokens.tryFromJson(payload);
  }
  if (kind == kHostBridgeHostSessionKind) {
    return HostBridgeHostSession.tryFromJson(payload);
  }
  if (kind == kHostBridgeValueQueryKind) {
    return HostBridgeValueQuery.tryFromJson(payload);
  }
  if (kind == kHostBridgeCrossProbeStateKind) {
    return HostBridgeCrossProbeState.tryFromJson(payload);
  }
  if (kind == kHostBridgeWcpCommandKind) {
    return HostBridgeWcpCommand.tryFromJson(payload);
  }
  // The stems requests this build *sends* (pick sources, save) are not
  // decoded here: a host that posted one down would be asking the webview to
  // read or write a file, which it cannot, and `unknown_kind` is the reply.
  if (kind == kHostBridgeStemsOpenDialogKind) {
    // The payload carries nothing, so every map decodes: a host that adds a
    // field later must not stop the dialog from opening.
    return const HostBridgeStemsOpenDialog();
  }
  if (kind == kHostBridgeStemsPickSourcesResultKind) {
    return HostBridgeStemsPickResult.tryFromJson(payload);
  }
  if (kind == kHostBridgeStemsSaveResultKind) {
    return HostBridgeStemsSaveResult.tryFromJson(payload);
  }
  try {
    return decodeCxpMessage(kind, payload);
  } on FormatException {
    return null;
  }
}

/// Decodes a waveform buffer from a payload field, or returns `null` when the
/// value is not bytes or exceeds [kHostBridgeMaxOpenBytes].
///
/// Four shapes are accepted because the host may reach us by either route: the
/// VSCode webview channel is a structured clone, which preserves a `Uint8Array`
/// (arriving as [Uint8List] or a [ByteBuffer] after `dartify()`), while a
/// JSON-only relay has to base64 it. Both are the same bytes; refusing one of
/// them would make the bridge depend on which transport the host happened to
/// pick.
/// [maxBytes] defaults to [kHostBridgeMaxOpenBytes] and is a parameter only so
/// the cap can be exercised with a small buffer — asserting a 256 MiB refusal
/// by allocating 256 MiB would be a strange way to test the check that exists
/// to avoid the allocation.
Uint8List? hostBridgeBytesFrom(
  Object? raw, {
  int maxBytes = kHostBridgeMaxOpenBytes,
}) {
  Uint8List? bytes;
  if (raw is Uint8List) {
    bytes = raw;
  } else if (raw is ByteBuffer) {
    bytes = raw.asUint8List();
  } else if (raw is List<int>) {
    if (raw.length > maxBytes) return null;
    bytes = Uint8List.fromList(raw);
  } else if (raw is String) {
    // Length-check the encoded form first: base64 expands 3 bytes to 4, so a
    // string over 4/3 of the cap cannot decode under it, and this refuses the
    // oversize buffer without ever allocating it.
    if (raw.length > (maxBytes ~/ 3) * 4 + 4) return null;
    try {
      bytes = base64Decode(raw);
    } on FormatException {
      return null;
    }
  }
  if (bytes == null) return null;
  if (bytes.lengthInBytes > maxBytes) return null;
  return bytes;
}

/// "Open this waveform from the bytes I am handing you" — the one message the
/// bridge carries that CXP has no shape for. See
/// [kHostBridgeOpenWaveformKind].
@immutable
class HostBridgeOpenWaveform extends CxpMessage {
  /// Creates the message.
  const HostBridgeOpenWaveform({
    required this.displayName,
    required this.bytes,
  });

  /// Decodes the payload, or returns `null` when it is malformed or the buffer
  /// exceeds [kHostBridgeMaxOpenBytes].
  ///
  /// Returns `null` rather than throwing because every other rejection on this
  /// path is a `null`, and a message that asks for too much is not a different
  /// class of event from one that asks for nonsense.
  static HostBridgeOpenWaveform? tryFromJson(
    Map<String, Object?> json, {
    int maxBytes = kHostBridgeMaxOpenBytes,
  }) {
    final displayName = json['display_name'];
    if (displayName is! String || displayName.isEmpty) return null;
    final bytes = hostBridgeBytesFrom(
      json['bytes'] ?? json['bytes_base64'],
      maxBytes: maxBytes,
    );
    if (bytes == null) return null;
    return HostBridgeOpenWaveform(displayName: displayName, bytes: bytes);
  }

  /// The file's basename — used for format detection and as the tab label.
  final String displayName;

  /// The waveform's raw bytes, at most [kHostBridgeMaxOpenBytes] of them.
  final Uint8List bytes;

  @override
  String get kind => kHostBridgeOpenWaveformKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'display_name': displayName,
    'bytes_base64': base64Encode(bytes),
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeOpenWaveform &&
          other.displayName == displayName &&
          other.bytes.lengthInBytes == bytes.lengthInBytes &&
          identical(other.bytes, bytes));

  @override
  int get hashCode => Object.hash(displayName, bytes.lengthInBytes);

  @override
  String toString() =>
      'HostBridgeOpenWaveform($displayName, ${bytes.lengthInBytes} bytes)';
}

// ── The remote backend through the host ─────────────────────────────────────

/// Frame `type` for one remote backend protocol frame relayed by the host
/// (`spec/remote-backend/protocol.md` §2.2).
///
/// The host runs `wavecrux serve --stdio` beside the file and relays between
/// the process's stdio and this build: one message per frame, the payload as
/// `frame` (bytes, no length prefix). The host also says when the process
/// ended (`ended: true`, with `detail`), and this build asks it to stop the
/// process with `close: true`. These frames carry no CXP envelope: they are
/// the backend protocol's, not CXP's.
const String kHostBridgeBackendFrameType = 'crux.backend';

/// "Open this waveform through the backend you run beside it": the host's
/// alternative to [kHostBridgeOpenWaveformKind] for a file whose bytes should
/// not cross the bridge (a dump on a remote machine, or one too large for the
/// single-threaded WebAssembly parser).
///
/// Payload: `path` (the file's path where the backend runs, which the backend
/// opens) and `display_name`. Answered with CXP's `request_open_artifact_ack`,
/// like the byte path. The host relays only an `open` of this exact path.
const String kHostBridgeOpenWaveformBackendKind = 'crux.open_waveform_backend';

/// The global this build sets at startup, when it is hosted, to tell the host
/// what it can do: `{remoteBackend: <protocol major>}`. The host's shim reads
/// it at first frame and reports it in its first-frame diagnostic; a host that
/// finds no `remoteBackend` there sends bytes.
const String kHostBridgeCapabilitiesGlobal = 'cruxWaveCruxCapabilities';

/// The capability key in [kHostBridgeCapabilitiesGlobal]: the remote backend
/// protocol major this build speaks.
const String kHostBridgeRemoteBackendCapability = 'remoteBackend';

/// The longest path [HostBridgeOpenWaveformBackend] accepts.
const int kHostBridgeMaxBackendPathLength = 4096;

/// "Open the waveform at [path] through the backend the host runs." See
/// [kHostBridgeOpenWaveformBackendKind].
@immutable
class HostBridgeOpenWaveformBackend extends CxpMessage {
  /// Creates the message.
  const HostBridgeOpenWaveformBackend({
    required this.path,
    required this.displayName,
  });

  /// Decodes the payload, or returns `null` when it is malformed: a missing or
  /// empty field, a path longer than [kHostBridgeMaxBackendPathLength], or a
  /// path holding a NUL.
  static HostBridgeOpenWaveformBackend? tryFromJson(Map<String, Object?> json) {
    final path = json['path'];
    final displayName = json['display_name'];
    if (path is! String || path.isEmpty) return null;
    if (path.length > kHostBridgeMaxBackendPathLength) return null;
    if (path.contains('\u0000')) return null;
    if (displayName is! String || displayName.isEmpty) return null;
    return HostBridgeOpenWaveformBackend(path: path, displayName: displayName);
  }

  /// The file's path where the backend runs.
  final String path;

  /// The file's basename, the tab label.
  final String displayName;

  @override
  String get kind => kHostBridgeOpenWaveformBackendKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'display_name': displayName,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HostBridgeOpenWaveformBackend &&
          other.path == path &&
          other.displayName == displayName);

  @override
  int get hashCode => Object.hash(path, displayName);

  @override
  String toString() => 'HostBridgeOpenWaveformBackend($displayName)';
}

/// One slice of a chunked waveform transfer. See
/// [kHostBridgeOpenWaveformChunkKind].
///
/// Every field the assembler needs to validate a chunk *without consulting the
/// transfer it belongs to* is carried on the chunk itself — `count`,
/// `total_bytes` and `display_name` are repeated on all of them. That
/// redundancy is what lets a chunk be rejected on its own terms (an impossible
/// index, a total over the cap) before it is buffered, and lets a chunk that
/// disagrees with its transfer be detected rather than blended into it.
@immutable
class HostBridgeOpenWaveformChunk extends CxpMessage {
  /// Creates one slice of a transfer.
  const HostBridgeOpenWaveformChunk({
    required this.transferId,
    required this.index,
    required this.count,
    required this.displayName,
    required this.totalBytes,
    required this.bytes,
  });

  /// Decodes a chunk payload, or returns `null` when any bound is violated.
  ///
  /// The bounds, in the order they are applied — each one before the
  /// allocation it protects against:
  ///
  ///  1. `transfer_id` is a non-empty string of at most
  ///     [maxTransferIdLength] characters (it is a map key the app holds);
  ///  2. `count` is `1..`[kHostBridgeMaxChunksPerTransfer];
  ///  3. `index` is `0..count - 1`;
  ///  4. `total_bytes` is `1..maxBytes`;
  ///  5. the chunk's own bytes decode under `maxBytes` and do not exceed
  ///     `total_bytes` — a single chunk claiming more than the whole transfer
  ///     is malformed by construction.
  static HostBridgeOpenWaveformChunk? tryFromJson(
    Map<String, Object?> json, {
    int maxBytes = kHostBridgeMaxOpenBytes,
  }) {
    final transferId = json['transfer_id'];
    if (transferId is! String ||
        transferId.isEmpty ||
        transferId.length > maxTransferIdLength) {
      return null;
    }
    final displayName = json['display_name'];
    if (displayName is! String || displayName.isEmpty) return null;
    final count = json['count'];
    if (count is! int || count < 1 || count > kHostBridgeMaxChunksPerTransfer) {
      return null;
    }
    final index = json['index'];
    if (index is! int || index < 0 || index >= count) return null;
    final totalBytes = json['total_bytes'];
    if (totalBytes is! int || totalBytes < 1 || totalBytes > maxBytes) {
      return null;
    }
    final bytes = hostBridgeBytesFrom(
      json['bytes'] ?? json['bytes_base64'],
      maxBytes: maxBytes,
    );
    if (bytes == null || bytes.lengthInBytes > totalBytes) return null;
    return HostBridgeOpenWaveformChunk(
      transferId: transferId,
      index: index,
      count: count,
      displayName: displayName,
      totalBytes: totalBytes,
      bytes: bytes,
    );
  }

  /// Longest `transfer_id` accepted. The host's is a short opaque token; the
  /// cap exists because the value becomes a key in a map this build holds.
  static const int maxTransferIdLength = 64;

  /// Opaque token grouping the chunks of one transfer.
  final String transferId;

  /// This chunk's position, `0`-based.
  final int index;

  /// How many chunks the whole transfer has.
  final int count;

  /// The file's basename, repeated on every chunk. See the class docs.
  final String displayName;

  /// The assembled length the transfer will have, repeated on every chunk.
  final int totalBytes;

  /// This slice's bytes.
  final Uint8List bytes;

  /// Whether this is the slice that completes the transfer.
  bool get isLast => index == count - 1;

  @override
  String get kind => kHostBridgeOpenWaveformChunkKind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'transfer_id': transferId,
    'index': index,
    'count': count,
    'display_name': displayName,
    'total_bytes': totalBytes,
    'bytes_base64': base64Encode(bytes),
  };

  @override
  String toString() =>
      'HostBridgeOpenWaveformChunk($displayName, $transferId '
      '${index + 1}/$count, ${bytes.lengthInBytes} of $totalBytes bytes)';
}

/// What [HostBridgeTransferAssembler.accept] decided about one chunk.
enum HostBridgeTransferState {
  /// Buffered; the transfer is still incomplete.
  accepted,

  /// This chunk completed the transfer — [HostBridgeTransferResult.waveform]
  /// carries the assembled bytes.
  completed,

  /// The chunk was refused and the transfer it named (if any) discarded.
  /// [HostBridgeTransferResult.reason] says why.
  rejected,
}

/// The outcome of offering one chunk to the assembler.
@immutable
class HostBridgeTransferResult {
  /// Creates a result.
  const HostBridgeTransferResult(this.state, {this.waveform, this.reason});

  /// What happened.
  final HostBridgeTransferState state;

  /// Set only when [state] is [HostBridgeTransferState.completed].
  final HostBridgeOpenWaveform? waveform;

  /// Set only when [state] is [HostBridgeTransferState.rejected]. Short and
  /// machine-ish: it travels back to the host as an `ErrorResponse` message.
  final String? reason;
}

/// Reassembles chunked waveform transfers, bounded in every dimension that a
/// hostile or merely broken host could otherwise grow without limit.
///
/// ### What "bounded" means here, concretely
///
/// * **Per transfer**: at most [kHostBridgeMaxOpenBytes], enforced against the
///   declared `total_bytes` before the first chunk is buffered *and* against
///   the running total as each chunk arrives.
/// * **Across transfers**: at most [kHostBridgeMaxConcurrentTransfers] open,
///   and at most [kHostBridgeMaxOpenBytes] buffered in total — a host cannot
///   open two transfers to hold twice the cap.
/// * **In time**: chunks must arrive **strictly in order**. `postMessage`
///   preserves ordering, so an out-of-order index means the stream is not the
///   one this assembler is reassembling, and the transfer is discarded rather
///   than held open indefinitely waiting for a gap to fill. This is also what
///   removes any need for a timer: nothing here expires, because nothing here
///   can be left half-open by anything but abandonment, which the
///   least-recently-touched eviction collects.
/// * **In agreement**: `count`, `total_bytes` and `display_name` must match
///   what the transfer's first chunk declared. A mid-stream change is a
///   different transfer wearing the same id.
///
/// A rejection always discards the whole transfer. There is no partial-open:
/// half a waveform is not a smaller waveform, it is a corrupt one.
class HostBridgeTransferAssembler {
  /// Creates an assembler. [maxBytes] is a parameter only so the caps can be
  /// exercised with small buffers — asserting a 256 MiB refusal by allocating
  /// 256 MiB would be a strange way to test the check that exists to avoid the
  /// allocation.
  HostBridgeTransferAssembler({this.maxBytes = kHostBridgeMaxOpenBytes});

  /// The per-transfer and total buffered ceiling, in bytes.
  final int maxBytes;

  /// Open transfers, in least-recently-touched-first order (Dart's `Map`
  /// preserves insertion order, and a touched transfer is re-inserted).
  final Map<String, _HostBridgeTransfer> _open =
      <String, _HostBridgeTransfer>{};

  /// How many transfers are currently open. Inspection seam for tests.
  int get openTransferCount => _open.length;

  /// Total bytes currently buffered across all open transfers.
  int get bufferedBytes =>
      _open.values.fold(0, (sum, transfer) => sum + transfer.received);

  /// Offers [chunk] to the assembler.
  ///
  /// Never throws. See the class docs for every way this can return
  /// [HostBridgeTransferState.rejected].
  HostBridgeTransferResult accept(HostBridgeOpenWaveformChunk chunk) {
    if (chunk.totalBytes > maxBytes) {
      return _reject(chunk.transferId, 'transfer exceeds the byte cap');
    }

    var transfer = _open[chunk.transferId];
    if (transfer == null) {
      if (chunk.index != 0) {
        // A transfer this build never saw the start of. Nothing to append to,
        // and inventing a prefix of zeroes would produce a corrupt waveform
        // that looks like a successful open.
        return _reject(chunk.transferId, 'chunk arrived before its transfer');
      }
      if (bufferedBytes + chunk.totalBytes > maxBytes) {
        return _reject(
          chunk.transferId,
          'transfer would exceed the total buffered cap',
        );
      }
      _evictWhileOverConcurrencyLimit();
      transfer = _HostBridgeTransfer(
        displayName: chunk.displayName,
        count: chunk.count,
        totalBytes: chunk.totalBytes,
      );
      _open[chunk.transferId] = transfer;
    } else if (!transfer.agreesWith(chunk)) {
      return _reject(chunk.transferId, 'chunk disagrees with its transfer');
    } else if (chunk.index != transfer.nextIndex) {
      return _reject(chunk.transferId, 'chunk out of order');
    }

    if (transfer.received + chunk.bytes.lengthInBytes > transfer.totalBytes) {
      return _reject(chunk.transferId, 'transfer overran its declared length');
    }
    transfer.append(chunk.bytes);

    if (!chunk.isLast) {
      // Touch: re-inserting moves it to the end of the eviction order.
      _open
        ..remove(chunk.transferId)
        ..[chunk.transferId] = transfer;
      return const HostBridgeTransferResult(HostBridgeTransferState.accepted);
    }

    if (transfer.received != transfer.totalBytes) {
      return _reject(chunk.transferId, 'transfer ended short of its length');
    }
    _open.remove(chunk.transferId);
    return HostBridgeTransferResult(
      HostBridgeTransferState.completed,
      waveform: HostBridgeOpenWaveform(
        displayName: transfer.displayName,
        bytes: transfer.take(),
      ),
    );
  }

  /// Drops every open transfer and the memory behind it.
  void clear() => _open.clear();

  HostBridgeTransferResult _reject(String transferId, String reason) {
    _open.remove(transferId);
    return HostBridgeTransferResult(
      HostBridgeTransferState.rejected,
      reason: reason,
    );
  }

  void _evictWhileOverConcurrencyLimit() {
    while (_open.length >= kHostBridgeMaxConcurrentTransfers) {
      _open.remove(_open.keys.first);
    }
  }
}

/// One in-flight transfer's accumulated state.
class _HostBridgeTransfer {
  _HostBridgeTransfer({
    required this.displayName,
    required this.count,
    required this.totalBytes,
  });

  final String displayName;
  final int count;
  final int totalBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);

  int received = 0;
  int nextIndex = 0;

  bool agreesWith(HostBridgeOpenWaveformChunk chunk) =>
      chunk.count == count &&
      chunk.totalBytes == totalBytes &&
      chunk.displayName == displayName;

  void append(Uint8List bytes) {
    _builder.add(bytes);
    received += bytes.lengthInBytes;
    nextIndex += 1;
  }

  Uint8List take() => _builder.takeBytes();
}

// ── Outbound framing ─────────────────────────────────────────────────────────

/// Wraps [envelope] in the frame shape the host's message router expects.
Map<String, Object?> hostBridgeCxpFrame(CxpEnvelope envelope) =>
    <String, Object?>{
      'type': kHostBridgeCxpFrameType,
      'protocol': kHostBridgeProtocolVersion,
      'envelope': envelope.toJson(),
    };

/// Wraps [event] in the frame host-core's `recordFromWebview` reads.
///
/// Carries the event *descriptor* only. The timestamp is deliberately dropped:
/// `crux_telemetry` never transmits it either (per-event client timestamps
/// amount to an interaction sequence), and the host's queue ages on its own
/// clock.
Map<String, Object?> hostBridgeTelemetryFrame(TelemetryEvent event) =>
    <String, Object?>{
      'type': kHostBridgeTelemetryFrameType,
      'protocol': kHostBridgeProtocolVersion,
      'event': <String, Object?>{
        'name': event.name,
        if (event.properties.isNotEmpty)
          'properties': Map<String, Object?>.of(event.properties),
      },
    };
