// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/annotation.dart';
import 'package:wavecrux/domain/models/session_state.dart';
import 'package:wavecrux/domain/models/signal_filter.dart';
import 'package:wavecrux/domain/models/signal_group.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/services/waveform/array_element_names.dart';

/// Moves a session saved before array elements kept their own name onto the
/// names they have now.
///
/// Up to 2.0, a VCD or FST array element was stored under the path wellen
/// split it into: `top.\mem.[0]` for Icarus' `\mem[0]`,
/// `top.cam_dphy_dat.cam_dphy_dat.[0]` for Verilator's `cam_dphy_dat[0]`.
/// The element is now `top.\mem[0]` and
/// `top.cam_dphy_dat.cam_dphy_dat[0]` (see `array_element_names.dart`), so
/// such a session's signal rows, decoder and Stage bindings and annotations
/// would match nothing and be dropped.
///
/// A saved path moves only when the opened file has no variable with that
/// path and has one with its newer form
/// ([legacyArrayElementPathCandidates]): a GHW file, whose arrays still read
/// `mem.[0]`, keeps every path it had. The next save writes the new paths.
abstract final class LegacyArrayPaths {
  /// `saved path → the variable it names now` for each of [paths] that
  /// [source] no longer has under the saved path but has under a newer form.
  /// Empty, without a scan of the hierarchy, when no path holds a split
  /// element.
  static Map<String, Variable> lookup(
    WaveformDataSource source,
    Iterable<String> paths,
  ) {
    final candidates = <String, List<String>>{};
    for (final path in paths) {
      final c = legacyArrayElementPathCandidates(path);
      if (c.isNotEmpty) candidates[path] = c;
    }
    if (candidates.isEmpty) return const {};

    final wanted = <String>{
      ...candidates.keys,
      for (final c in candidates.values) ...c,
    };
    final present = <String, Variable>{};
    for (final v in source.findVariables(const SignalFilter())) {
      final path = v.fullPath;
      if (wanted.contains(path)) present.putIfAbsent(path, () => v);
    }

    final out = <String, Variable>{};
    for (final e in candidates.entries) {
      if (present.containsKey(e.key)) continue;
      for (final c in e.value) {
        final now = present[c];
        if (now != null) {
          out[e.key] = now;
          break;
        }
      }
    }
    return out;
  }

  /// Every hierarchical path [session] stores: signal rows, decoder and Stage
  /// bindings, and the rows annotations are anchored to.
  static Set<String> pathsIn(SessionState session) => {
    ..._rowPaths(session.signalGroup.entries),
    for (final d in session.decoders) ...d.config.signalPaths.values,
    for (final panel in session.stageWorkspace.panels)
      for (final instance in panel.instances)
        for (final b in instance.signalBindings.values) ?b.signalPath,
    for (final a in session.annotations) ?a.anchor.elementId,
  };

  /// [session] with every saved path in [moved] replaced by its variable's
  /// path. A row still showing the old leaf (`[0]`) as its name takes the
  /// variable's name (`\mem[0]`); a name the user gave it stays.
  static SessionState migrate(
    SessionState session,
    Map<String, Variable> moved,
  ) {
    if (moved.isEmpty) return session;
    final paths = {for (final e in moved.entries) e.key: e.value.fullPath};
    return session.copyWith(
      signalGroup: session.signalGroup.copyWith(
        entries: _migrateRows(session.signalGroup.entries, moved),
      ),
      decoders: [
        for (final d in session.decoders)
          d.copyWith(
            config: d.config.copyWith(
              signalPaths: {
                for (final e in d.config.signalPaths.entries)
                  e.key: paths[e.value] ?? e.value,
              },
            ),
          ),
      ],
      stageWorkspace: session.stageWorkspace.copyWith(
        panels: [
          for (final panel in session.stageWorkspace.panels)
            panel.copyWith(
              instances: [
                for (final instance in panel.instances)
                  instance.copyWith(
                    signalBindings: {
                      for (final e in instance.signalBindings.entries)
                        e.key: switch (paths[e.value.signalPath]) {
                          final path? => e.value.copyWith(signalPath: path),
                          null => e.value,
                        },
                    },
                  ),
              ],
            ),
        ],
      ),
      annotations: [
        for (final a in session.annotations) _migrateAnnotation(a, paths),
      ],
    );
  }

  /// [session] moved onto the paths [source] has now: [lookup] over
  /// [pathsIn], then [migrate].
  static SessionState migrateFor(
    SessionState session,
    WaveformDataSource source,
  ) => migrate(session, lookup(source, pathsIn(session)));

  static Iterable<String> _rowPaths(List<SignalEntry> entries) sync* {
    for (final e in entries) {
      switch (e.kind) {
        case SignalEntryKind.signal:
          if (e.signalPath != null) yield e.signalPath!;
        case SignalEntryKind.group:
          yield* _rowPaths(e.children);
        case SignalEntryKind.separator:
        case SignalEntryKind.comment:
          break;
      }
    }
  }

  static List<SignalEntry> _migrateRows(
    List<SignalEntry> entries,
    Map<String, Variable> moved,
  ) => [
    for (final e in entries)
      switch (e.kind) {
        SignalEntryKind.signal => _migrateRow(e, moved),
        SignalEntryKind.group => e.copyWith(
          children: _migrateRows(e.children, moved),
        ),
        SignalEntryKind.separator || SignalEntryKind.comment => e,
      },
  ];

  static SignalEntry _migrateRow(
    SignalEntry row,
    Map<String, Variable> moved,
  ) {
    final old = row.signalPath;
    final now = old == null ? null : moved[old];
    if (old == null || now == null) return row;
    final oldLeaf = old.substring(old.lastIndexOf('.') + 1);
    final keepsOldName = row.displayName == null || row.displayName == oldLeaf;
    return row.copyWith(
      signalPath: now.fullPath,
      displayName: keepsOldName ? now.name : null,
    );
  }

  static Annotation _migrateAnnotation(
    Annotation a,
    Map<String, String> paths,
  ) => switch (a.anchor) {
    PointAnchor(:final time, :final rowId) when paths.containsKey(rowId) =>
      a.copyWith(
        anchor: PointAnchor(time: time, rowId: paths[rowId]!),
      ),
    RangeAnchor(:final startTime, :final endTime, :final rowId?)
        when paths.containsKey(rowId) =>
      a.copyWith(
        anchor: RangeAnchor(
          startTime: startTime,
          endTime: endTime,
          rowId: paths[rowId],
        ),
      ),
    _ => a,
  };
}
