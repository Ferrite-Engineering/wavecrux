// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_table/crux_table.dart';
import 'package:crux_theme/crux_theme.dart'
    show kCruxMonoFontFamily, kCruxMonoFontFamilyFallback;
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/providers/browser_download_provider.dart';
import 'package:wavecrux/core/providers/system_dialog_provider.dart';
import 'package:wavecrux/core/utils/speakable_text.dart';
import 'package:wavecrux/domain/models/signal_activity.dart';
import 'package:wavecrux/domain/models/timescale.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/viewer/providers/activity_column_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/switching_activity_provider.dart';
import 'package:wavecrux/features/viewer/providers/time_providers.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/widgets/table_width_floor.dart';

// ── ActivityReportPanel ───────────────────────────────────────────────────────

/// Bottom-pane panel showing the switching activity analysis results.
///
/// Displays a sortable table with columns: Signal Path, Transitions,
/// Toggle Rate, Clock?, Frequency, Duty Cycle.  Clock candidates are
/// highlighted with a clock icon.  Tapping a row selects the signal in the
/// waveform view.  An Export CSV button writes the table to a file.
class ActivityReportPanel extends ConsumerStatefulWidget {
  const ActivityReportPanel({super.key});

  @override
  ConsumerState<ActivityReportPanel> createState() =>
      _ActivityReportPanelState();
}

class _ActivityReportPanelState extends ConsumerState<ActivityReportPanel> {
  ActivityColumn _sortColumn = ActivityColumn.toggleRate;
  bool _ascending = false;

  void _setSort(ActivityColumn col) {
    setState(() {
      if (_sortColumn == col) {
        _ascending = !_ascending;
      } else {
        _sortColumn = col;
        _ascending = false;
      }
    });
  }

  List<SignalActivity> _sorted(List<SignalActivity> signals) {
    final list = [...signals]
      ..sort((a, b) {
        int cmp;
        switch (_sortColumn) {
          case ActivityColumn.signal:
            cmp = a.signalPath.compareTo(b.signalPath);
          case ActivityColumn.transitions:
            cmp = a.transitionCount.compareTo(b.transitionCount);
          case ActivityColumn.toggleRate:
            cmp = a.toggleRate.compareTo(b.toggleRate);
          case ActivityColumn.clock:
            cmp = (a.isClockCandidate ? 1 : 0).compareTo(
              b.isClockCandidate ? 1 : 0,
            );
          case ActivityColumn.frequency:
            final af = a.estimatedFrequency ?? -1;
            final bf = b.estimatedFrequency ?? -1;
            cmp = af.compareTo(bf);
          case ActivityColumn.dutyCycle:
            final ad = a.dutyCycle ?? -1;
            final bd = b.dutyCycle ?? -1;
            cmp = ad.compareTo(bd);
        }
        return _ascending ? cmp : -cmp;
      });
    return list;
  }

  Future<void> _exportCsv(
    BuildContext context,
    List<SignalActivity> signals,
    L10N l10n,
    Timescale? timescale,
  ) async {
    const fileName = 'switching_activity.csv';
    // In the browser the CSV downloads; there is no save dialog with a path.
    final download = ref.read(browserDownloadProvider);
    String? path;
    if (download == null) {
      if (ref.read(systemDialogInFlightProvider)) return;
      // Read before the await; see [SystemDialogInFlight.end].
      final inFlight = ref.read(systemDialogInFlightProvider.notifier)..begin();
      try {
        path = await FilePicker.saveFile(
          // file_picker 12 requires bytes & writes the file; pass empty so it
          // only returns the chosen path and we write the CSV below.
          bytes: Uint8List(0),
          fileName: fileName,
          type: FileType.custom,
          allowedExtensions: ['csv'],
        );
      } finally {
        inFlight.end();
      }
      if (path == null) return;
    }

    final buf = StringBuffer()
      ..writeln(
        '${l10n.activityColumnSignalPath},'
        '${l10n.activityColumnTransitions},'
        '${l10n.activityColumnToggleRate},'
        '${l10n.activityColumnClock},'
        '${l10n.activityColumnFrequency},'
        '${l10n.activityColumnDutyCycle}',
      );
    for (final s in signals) {
      final freq = s.estimatedFrequency != null
          ? _formatFreq(s.estimatedFrequency!)
          : '';
      final dc = s.dutyCycle != null
          ? '${(s.dutyCycle! * 100).toStringAsFixed(1)}%'
          : '';
      buf.writeln(
        '"${s.signalPath}",'
        '${s.transitionCount},'
        '${_formatToggleRate(s.toggleRate, timescale)},'
        '${s.isClockCandidate ? l10n.activityClockLabel : ''},'
        '$freq,'
        '$dc',
      );
    }

    if (download != null) {
      await download(fileName: fileName, bytes: utf8.encode(buf.toString()));
    } else {
      await File(path!).writeAsString(buf.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final activityState = ref.watch(switchingActivityProvider);
    final timescale = ref.watch(currentTimescaleProvider);

    if (activityState.isAnalyzing) {
      return _buildAnalyzing(context, l10n, colorScheme);
    }

    final report = activityState.report;
    if (report == null) {
      return _buildEmpty(context, l10n, colorScheme);
    }

    final sorted = _sorted(report.signals);
    final layout = ref.watch(activityColumnLayout.layout);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PanelHeader(
          l10n: l10n,
          colorScheme: colorScheme,
          onClear: () => ref.read(switchingActivityProvider.notifier).clear(),
          onExportCsv: () => _exportCsv(context, sorted, l10n, timescale),
          totalTransitions: report.totalTransitions,
        ),
        Expanded(
          child: TableWidthFloor(
            floor:
                activityColumns.columns.length * activityColumns.minColumnWidth,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CruxTableHeader<ActivityColumn>(
                  tableId: kActivityTableId,
                  layout: layout,
                  controller: ref.read(activityColumnLayout.layout.notifier),
                  cellBuilder: (context, column) => _headerCell(l10n, column),
                ),
                Expanded(
                  child: ListView.builder(
                    padding: EdgeInsets.zero,
                    itemCount: sorted.length,
                    itemExtent: kCruxTableRowHeight,
                    itemBuilder: (_, i) => _SignalRow(
                      activity: sorted[i],
                      layout: layout,
                      l10n: l10n,
                      timescale: timescale,
                      onTap: () => ref
                          .read(selectedVariablesProvider.notifier)
                          .selectOnly(sorted[i].signalPath),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _headerCell(L10N l10n, ActivityColumn column) {
    final sorted = column == _sortColumn;
    return SizedBox(
      height: kCruxTableRowHeight,
      child: CruxSortableHeaderCell(
        key: cruxTableHeaderKey(kActivityTableId, column),
        label: _columnLabel(l10n, column),
        sorted: sorted,
        ascending: _ascending,
        semanticsValue: !sorted
            ? null
            : _ascending
            ? l10n.transactionTableSortedAscending
            : l10n.transactionTableSortedDescending,
        onTap: () => _setSort(column),
      ),
    );
  }

  Widget _buildEmpty(
    BuildContext context,
    L10N l10n,
    ColorScheme colorScheme,
  ) => ColoredBox(
    color: colorScheme.surface,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          l10n.activityEmptyState,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
        ),
      ),
    ),
  );

  Widget _buildAnalyzing(
    BuildContext context,
    L10N l10n,
    ColorScheme colorScheme,
  ) => ColoredBox(
    color: colorScheme.surface,
    child: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.activityAnalyzing,
            style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    ),
  );
}

// ── _PanelHeader ──────────────────────────────────────────────────────────────

class _PanelHeader extends StatelessWidget {
  const _PanelHeader({
    required this.l10n,
    required this.colorScheme,
    required this.onClear,
    required this.onExportCsv,
    required this.totalTransitions,
  });

  final L10N l10n;
  final ColorScheme colorScheme;
  final VoidCallback onClear;
  final VoidCallback onExportCsv;
  final int totalTransitions;

  @override
  Widget build(BuildContext context) => Container(
    height: 32,
    padding: const EdgeInsets.symmetric(horizontal: 8),
    color: colorScheme.surfaceContainerHighest,
    child: Row(
      children: [
        Icon(Icons.bolt, size: 14, color: colorScheme.primary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            l10n.activityPanelTitle,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: colorScheme.onSurface,
            ),
          ),
        ),
        Text(
          '$totalTransitions total',
          style: TextStyle(
            fontSize: 10,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 8),
        CruxButton(label: l10n.activityExportCsv, onPressed: onExportCsv),
        CruxButton(label: l10n.activityClearButton, onPressed: onClear),
      ],
    ),
  );
}

// ── _SignalRow ─────────────────────────────────────────────────────────────────

String _columnLabel(L10N l10n, ActivityColumn column) => switch (column) {
  ActivityColumn.signal => l10n.activityColumnSignalPath,
  ActivityColumn.transitions => l10n.activityColumnTransitions,
  ActivityColumn.toggleRate => l10n.activityColumnToggleRate,
  ActivityColumn.clock => l10n.activityColumnClock,
  ActivityColumn.frequency => l10n.activityColumnFrequency,
  ActivityColumn.dutyCycle => l10n.activityColumnDutyCycle,
};

class _SignalRow extends StatelessWidget {
  const _SignalRow({
    required this.activity,
    required this.layout,
    required this.l10n,
    required this.timescale,
    required this.onTap,
  });

  final SignalActivity activity;
  final CruxColumnLayout<ActivityColumn> layout;
  final L10N l10n;
  final Timescale? timescale;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final text = theme.textTheme.bodySmall!.copyWith(
      color: colorScheme.onSurface,
    );
    final mono = text.copyWith(
      fontFamily: kCruxMonoFontFamily,
      fontFamilyFallback: kCruxMonoFontFamilyFallback,
    );
    final freq = activity.estimatedFrequency != null
        ? _formatFreq(activity.estimatedFrequency!)
        : '—';
    final dc = activity.dutyCycle != null
        ? '${(activity.dutyCycle! * 100).toStringAsFixed(1)}%'
        : '—';
    final rate = _formatToggleRate(activity.toggleRate, timescale);
    final words = SpeakableGlyphWords.of(l10n);
    // The row's one announcement. A column with no value is left out.
    final spoken = <String>[
      activity.signalPath,
      '${l10n.activityColumnTransitions} ${activity.transitionCount}',
      '${l10n.activityColumnToggleRate} $rate',
      if (activity.isClockCandidate) l10n.activityClockLabel,
      if (activity.estimatedFrequency != null)
        '${l10n.activityColumnFrequency} $freq',
      if (activity.dutyCycle != null) '${l10n.activityColumnDutyCycle} $dc',
    ].map((part) => speakableText(part, words)).join(', ');

    int flex(ActivityColumn column) => layout.flexOf(column);

    return Semantics(
      container: true,
      button: true,
      label: spoken,
      child: InkWell(
        onTap: onTap,
        child: Row(
          children: [
            // The leaf name; the full path is its tooltip.
            CruxTableCell(
              text: activity.signalPath.contains('.')
                  ? activity.signalPath.split('.').last
                  : activity.signalPath,
              tooltip: activity.signalPath,
              flex: flex(ActivityColumn.signal),
              style: mono,
            ),
            CruxTableCell(
              text: '${activity.transitionCount}',
              flex: flex(ActivityColumn.transitions),
              style: text,
            ),
            CruxTableCell(
              text: rate,
              flex: flex(ActivityColumn.toggleRate),
              style: mono,
            ),
            Expanded(
              flex: flex(ActivityColumn.clock),
              child: ExcludeSemantics(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: kCruxTableCellPadding,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: activity.isClockCandidate
                        ? Tooltip(
                            message: l10n.activityClockLabel,
                            triggerMode: TooltipTriggerMode.manual,
                            child: Icon(
                              Icons.access_time,
                              size: 16,
                              color: colorScheme.tertiary,
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
            CruxTableCell(
              text: freq,
              flex: flex(ActivityColumn.frequency),
              style: mono.copyWith(
                color: activity.isClockCandidate
                    ? colorScheme.tertiary
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            CruxTableCell(
              text: dc,
              flex: flex(ActivityColumn.dutyCycle),
              style: mono,
            ),
          ],
        ),
      ),
    );
  }
}

// ── helpers ───────────────────────────────────────────────────────────────────

String _formatFreq(double hz) {
  if (hz >= 1e9) return '${(hz / 1e9).toStringAsFixed(2)} GHz';
  if (hz >= 1e6) return '${(hz / 1e6).toStringAsFixed(2)} MHz';
  if (hz >= 1e3) return '${(hz / 1e3).toStringAsFixed(2)} kHz';
  return '${hz.toStringAsFixed(2)} Hz';
}

/// Formats [toggleRate] (transitions per simulation tick) as a human-readable
/// transitions-per-second value scaled to the most appropriate SI prefix.
///
/// Falls back to "X.XXX/tick" when [timescale] is unavailable.
String _formatToggleRate(double toggleRate, Timescale? timescale) {
  final secondsPerTick = timescale?.secondsPerTick;
  if (secondsPerTick == null || secondsPerTick <= 0) {
    return '${toggleRate.toStringAsPrecision(3)}/tick';
  }
  final transitionsPerSecond = toggleRate / secondsPerTick;
  if (transitionsPerSecond >= 1e9) {
    return '${(transitionsPerSecond / 1e9).toStringAsFixed(2)} GT/s';
  }
  if (transitionsPerSecond >= 1e6) {
    return '${(transitionsPerSecond / 1e6).toStringAsFixed(2)} MT/s';
  }
  if (transitionsPerSecond >= 1e3) {
    return '${(transitionsPerSecond / 1e3).toStringAsFixed(2)} kT/s';
  }
  return '${transitionsPerSecond.toStringAsFixed(2)} T/s';
}
