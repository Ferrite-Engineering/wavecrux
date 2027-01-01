// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP for the editor host: the extension host's `crux.wcp_command` frame,
// relayed by `EditorHostBridge` into this notifier's own dispatcher. The
// commands are the TCP server's, run by the same handlers against the same
// active tab; what this adds is only what a frame from the host needs that a
// WCP client does not: a time in the link grammar converted with the open
// waveform's timescale, a cursor placed on the host's behalf not announced
// back as the user's, and a cursor the host placed brought into view. A part
// file, so it keeps the notifier's private access.

part of 'remote_control_notifier.dart';

/// The largest tick a converted time may name when it is not clamped to the
/// waveform (a value read past the end): the largest integer a web build
/// holds exactly.
const int _kMaxExactTick = 9007199254740991;

/// What one command relayed for the editor host did.
@immutable
class WcpEditorHostOutcome {
  /// Creates the outcome.
  const WcpEditorHostOutcome({required this.result, this.tick, this.reason});

  /// The handler's payload, or null for a command that returns none.
  final Map<String, dynamic>? result;

  /// The tick the request's time was converted to, when it had one.
  final int? tick;

  /// Why the time was moved to land, when it was (clamped to the waveform).
  final String? reason;
}

/// The editor-host relay's entry into [RemoteControlNotifier].
extension WcpEditorHostRelay on RemoteControlNotifier {
  /// Runs the WCP [command] with [data] for the editor host, against the
  /// active tab, exactly as the TCP server would, and returns what it did.
  ///
  /// [time], when given, is converted to a tick of the active tab's waveform
  /// (ticks as they are, a time with a unit through its timescale, rounded to
  /// the nearest tick) and written to [tickParameter]. For `set_cursor` the
  /// tick is clamped to the waveform, as a peer's highlight is, and the
  /// outcome's reason says so; for a value read it is not, because the value
  /// at a clamped time answers another question.
  ///
  /// A cursor `set_cursor` places is marked as placed for another program (so
  /// the selection emitter does not announce it as the user's move) and
  /// brought into view.
  ///
  /// Throws [WcpException] as the handlers do: 3 for a bad argument or a time
  /// that cannot be placed (a unit on a waveform with no timescale), 5 with
  /// no waveform loaded, 6 for an item not found.
  Future<WcpEditorHostOutcome> runForEditorHost(
    String command,
    Map<String, dynamic> data, {
    CxpTime? time,
    String? tickParameter,
  }) async {
    int? tick;
    String? reason;
    var params = data;
    if (time != null) {
      if (tickParameter == null) {
        throw WcpException('"$command" takes no time', code: 3);
      }
      final source = _activeTab.read(waveformSourceProvider).value;
      if (source == null) {
        throw const WcpException('No waveform file loaded', code: 5);
      }
      final clamp = command == 'set_cursor';
      final resolution = resolveCxpTime(
        time,
        const <String, Object?>{},
        timescale: source.timescale,
        startTime: clamp ? source.startTime : 0,
        endTime: clamp ? source.endTime : _kMaxExactTick,
      );
      final resolved = resolution?.tick;
      if (resolved == null) {
        throw WcpException(
          resolution?.reason ?? 'the time could not be placed',
          code: 3,
        );
      }
      tick = resolved;
      reason = resolution?.reason;
      params = <String, dynamic>{...data, tickParameter: resolved};
    }
    final result = await _handleCommand(command, params, fromPeer: true);
    if (command == 'set_cursor') {
      final tab = _activeTab;
      final cursor = tab.read(cursorStateProvider);
      final placed = params['cursor'] == _kSecondaryCursor
          ? cursor.secondaryCursorTime
          : cursor.primaryCursorTime;
      if (placed != null) {
        tab.read(navigationProvider.notifier).revealTime(placed);
      }
    }
    return WcpEditorHostOutcome(result: result, tick: tick, reason: reason);
  }
}
