// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_cxp_ui/crux_cxp_ui.dart' show CruxCxpSignalValuesResult;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:meta/meta.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/tab_id.dart';
import 'package:wavecrux/features/tabs/providers/tab_providers.dart';
import 'package:wavecrux/features/viewer/providers/signal_group_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/remote/cxp/cxp_signal_values.dart';
import 'package:wavecrux/services/tabs/tab_container_manager.dart';

/// Why a request naming a trace that is no longer open is declined
/// (CXP §9.13.1: never another trace).
const String kCxpValuesTraceClosedReason = 'that trace is no longer open';

/// Why a request naming a design with no open trace is declined.
const String kCxpValuesNoDesignTraceReason =
    'no open trace belongs to that design';

/// Why a request is declined when no trace is open in the active window.
const String kCxpValuesNoTraceReason = 'no waveform is open';

/// One trace open in a WaveCrux tab, as a CXP peer can name it.
@immutable
class CxpOpenTrace {
  /// The trace open in the tab [tabId], read from [container].
  const CxpOpenTrace({
    required this.tabId,
    required this.source,
    required this.traceId,
    required this.designId,
    required this.read,
    required this.isActive,
  });

  /// The tab it is open in.
  final TabId tabId;

  /// The loaded data.
  final WaveformDataSource source;

  /// Its `trace_id` ([cxpTraceIdFor]).
  final String traceId;

  /// Its `crux.design_id`, or null for a trace with no file (a live stream).
  final String? designId;

  /// Reads a provider of the tab the trace is open in.
  final T Function<T>(ProviderListenable<T> provider) read;

  /// Whether its tab is the active one.
  final bool isActive;
}

/// Every trace open in a tab of this window, the active tab's first.
///
/// A tab whose container was never created (restored, never shown) and a tab
/// whose file has not finished loading hold no open trace: answering from
/// them would load a file, which a value request never does (CXP §9.13).
/// With no tab at all (a flat container, in tests) the root container's
/// source stands for the active tab, as `readActive` reads it.
List<CxpOpenTrace> cxpOpenTraces(Ref ref) {
  final activeId = ref.read(activeTabIdProvider);
  final tabs = ref.read(tabListProvider);
  final traces = <CxpOpenTrace>[];
  if (tabs.isEmpty) {
    final source = ref.read(waveformSourceProvider).value;
    if (source == null) return traces;
    final path = ref.read(waveformSourceProvider.notifier).currentFilePath;
    traces.add(
      CxpOpenTrace(
        tabId: activeId,
        source: source,
        traceId: cxpTraceIdFor(activeId.value, path ?? ''),
        designId: path == null ? null : cxpDesignIdForPath(path),
        read: ref.read,
        isActive: true,
      ),
    );
    return traces;
  }
  final TabContainerManager manager;
  try {
    manager = ref.read(tabContainerManagerProvider);
  } on Object {
    return traces;
  }
  for (final tab in tabs) {
    if (!manager.hasContainerFor(tab.id)) continue;
    final container = manager.containerFor(tab.id);
    final source = container.read(waveformSourceProvider).value;
    if (source == null) continue;
    final path = container
        .read(waveformSourceProvider.notifier)
        .currentFilePath;
    final trace = CxpOpenTrace(
      tabId: tab.id,
      source: source,
      traceId: cxpTraceIdFor(tab.id.value, path ?? ''),
      designId: path == null ? null : cxpDesignIdForPath(path),
      read: container.read,
      isActive: tab.id == activeId,
    );
    if (trace.isActive) {
      traces.insert(0, trace);
    } else {
      traces.add(trace);
    }
  }
  return traces;
}

/// The trace [request] is read from (CXP §9.13.1), or the reason none is:
/// its `trace_id` when present, never another; else an open trace of its
/// `design_id`, the active tab's when it is one; else the active tab's.
({CxpOpenTrace? trace, String? reason}) selectCxpValueTrace(
  List<CxpOpenTrace> traces,
  RequestSignalValues request,
) {
  final traceId = request.traceId;
  if (traceId != null) {
    for (final trace in traces) {
      if (trace.traceId == traceId) return (trace: trace, reason: null);
    }
    return (trace: null, reason: kCxpValuesTraceClosedReason);
  }
  final designId = request.designId;
  if (designId != null) {
    for (final trace in traces) {
      if (trace.designId == designId) return (trace: trace, reason: null);
    }
    return (trace: null, reason: kCxpValuesNoDesignTraceReason);
  }
  for (final trace in traces) {
    if (trace.isActive) return (trace: trace, reason: null);
  }
  return (trace: null, reason: kCxpValuesNoTraceReason);
}

/// Answers a peer's `request_signal_values` from a trace this window already
/// has open ([selectCxpValueTrace], [readCxpSignalValues]), each signal in
/// the radix its tab shows it in. The cursor, the selection and the view
/// stay as they were.
Future<CruxCxpSignalValuesResult> dispatchCxpSignalValues(
  Ref ref,
  RequestSignalValues request,
) async {
  final chosen = selectCxpValueTrace(cxpOpenTraces(ref), request);
  final trace = chosen.trace;
  if (trace == null) return CruxCxpSignalValuesResult.declined(chosen.reason!);
  return await readCxpSignalValues(
    request: request,
    source: trace.source,
    traceId: trace.traceId,
    shownRadix: cxpShownRadixes(trace.read(signalGroupsProvider).entries),
  );
}
