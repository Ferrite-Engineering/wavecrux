// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP for the editor host: the extension host's `crux.wcp_command` frame,
// relayed by `EditorHostBridge` into this notifier's own dispatcher. The
// commands are the TCP server's, run by the same handlers against the same
// active tab; what this adds is only what a frame from the host needs that a
// WCP client does not: a time in the link grammar converted with the open
// waveform's timescale, a cursor placed on the host's behalf not announced
// back as the user's, and a cursor the host placed brought into view. Two
// commands exist only here, for the host's terminal links: which of some
// dotted names the waveform has, and revealing a scope in the signal tree. A
// part file, so it keeps the notifier's private access.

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

/// Each loaded waveform's names, indexed once: a terminal asks line by line,
/// and walking a gate-level hierarchy for each line would stall the viewer.
final Expando<({WaveSignalIndex variables, Set<String> scopes})>
_namesBySource = Expando<({WaveSignalIndex variables, Set<String> scopes})>();

({WaveSignalIndex variables, Set<String> scopes}) _namesOf(
  WaveformDataSource source,
) => _namesBySource[source] ??= () {
  final scopes = <String>{};
  void collect(List<Scope> items) {
    for (final scope in items) {
      scopes.add(scope.path);
      collect(scope.childScopes);
    }
  }

  collect(source.rootScopes);
  return (
    variables: WaveSignalIndex.fromVariables(
      source.findVariables(const SignalFilter()),
    ),
    scopes: scopes,
  );
}();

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
    final result = switch (command) {
      kHostBridgeLookupNamesCommand => _lookupNames(params),
      kHostBridgeRevealScopeCommand => _revealScope(params),
      _ => await _handleCommand(command, params, fromPeer: true),
    };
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

  WaveformDataSource get _loadedSource {
    final source = _activeTab.read(waveformSourceProvider).value;
    if (source == null) {
      throw const WcpException('No waveform file loaded', code: 5);
    }
    return source;
  }

  /// [kHostBridgeLookupNamesCommand]: what each of `names` is in the active
  /// tab's waveform. A name that is both a scope and a variable (a VHDL
  /// record) is the variable, which is what a click can add; a name several
  /// variables hold is neither, since a click could only be refused.
  Map<String, dynamic> _lookupNames(Map<String, dynamic> data) {
    final names = data['names'];
    if (names is! List || names.length > kHostBridgeMaxLookupNames) {
      throw const WcpException(
        '"names" must be a list of at most '
        '$kHostBridgeMaxLookupNames names',
        code: 3,
      );
    }
    final index = _namesOf(_loadedSource);
    final found = <String, String>{};
    for (final name in names) {
      if (name is! String) continue;
      if (index.variables.byPath.containsKey(name)) {
        found[name] = 'variable';
      } else if (index.scopes.contains(name)) {
        found[name] = 'scope';
      }
    }
    return <String, dynamic>{'names': found};
  }

  /// [kHostBridgeRevealScopeCommand]: opens the signal tree if it is closed
  /// and asks it to bring the scope into view, selected. No signal is added.
  Map<String, dynamic> _revealScope(Map<String, dynamic> data) {
    final path = data['scope_path'];
    if (path is! String || path.isEmpty) {
      throw const WcpException(
        '"scope_path" must be a non-empty string',
        code: 3,
      );
    }
    if (!_namesOf(_loadedSource).scopes.contains(path)) {
      throw WcpException('Scope not found: $path', code: 6);
    }
    final tab = _activeTab;
    tab.read(selectedVariablesProvider.notifier).clear();
    tab
        .read(panelLayoutProvider.notifier)
        .revealLeftDockTab(kLeftDockTabSignals);
    tab.read(revealedScopeProvider.notifier).request(path);
    return <String, dynamic>{'scope_path': path};
  }
}
