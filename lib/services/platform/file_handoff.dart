// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Files a later launch hands to the running WaveCrux on Windows and Linux.
//
// Those systems open a file by starting a new process with the file as an
// argument, so a double-clicked dump used to start a second WaveCrux, which
// restored every tab of the workspace as well. The launch now hands its files
// to the instance already running (`single_instance_handoff.dart`), and this
// file is the running instance's side: what kinds of file are handed over,
// how what arrives is split by kind, and how the files are opened.
//
// macOS needs none of this: the system delivers a file to the running app,
// which opens it through the router (`/viewer?file=`).

import 'dart:async';

import 'package:crux_project/crux_project.dart' show kCruxProjectExtension;
import 'package:crux_single_instance/crux_single_instance.dart';
import 'package:flutter/foundation.dart';
import 'package:wavecrux/services/pack/wavecrux_pack_spec.dart';
import 'package:wavecrux/services/session/session_service.dart';

/// The extensions File > Open offers, lowercase and without the leading `.`:
/// the waveform formats, a saved session, a share bundle and a design
/// manifest.
///
/// One list for both ways a user opens a file: the picker, and on Windows and
/// Linux a second launch with files, which hands over only files of these
/// kinds (`waveCruxSingleInstanceFilePolicy`) so a double-clicked file opens
/// as picking it would.
const List<String> kOpenFileExtensions = <String>[
  'vcd',
  'fst',
  'ghw',
  'fsdb',
  'lxt',
  'lxt2',
  // A saved session; it opens in a tab of its own, as a session.
  'wavecrux',
  // A share bundle arrives from someone else, so File > Open is the path most
  // recipients take to it: the file association only helps once they know
  // what the icon is.
  'wavecruxpack',
  // A design manifest opens the waveform it names.
  kCruxProjectExtension,
];

/// Whether [path] opens as a saved view rather than as a waveform: a
/// `.wavecrux` session or a `.wavecruxpack` share bundle.
bool opensAsSavedView(String path) =>
    SessionService.isSessionFilePath(path) ||
    WaveCruxPackSpec.isPackFilePath(path);

/// Opens [paths], files a later launch handed over, as File > Open opens them,
/// in the order given: a session or share bundle ([opensAsSavedView]) through
/// [openSavedView], anything else (a waveform, or a design manifest, which
/// names one) through [openWaveform].
///
/// Each callback answers the tab the file ended in, or null when nothing was
/// opened (the user declined a dialog, or the screen went away). A callback
/// that throws is reported to [onFailure] and the remaining files still open;
/// a file that opens but cannot be read shows its error as it does from the
/// picker, which is the callback's business. When the launch handed over more
/// than one file, the first one's tab is made active at the end, as for files
/// named on the command line.
Future<void> openHandedOverFiles<T extends Object>(
  List<String> paths, {
  required Future<T?> Function(String path) openSavedView,
  required Future<T?> Function(String path) openWaveform,
  required void Function(T tab) activate,
  void Function(String path, Object error)? onFailure,
}) async {
  T? first;
  for (final path in paths) {
    final T? tab;
    try {
      tab = opensAsSavedView(path)
          ? await openSavedView(path)
          : await openWaveform(path);
    } on Object catch (e) {
      onFailure?.call(path, e);
      continue;
    }
    first ??= tab;
  }
  if (paths.length > 1 && first != null) activate(first);
}

/// Holds what arrives while nobody listens and hands it to the next listener.
///
/// One listener at a time: a new listener takes over from the last, and
/// whatever arrived in between is held for it, so an app state that is built
/// again (a second mount in the same process) picks up where the last left.
class _Held<T> {
  final List<T> _pending = <T>[];
  MultiStreamController<T>? _listener;

  void add(T value) {
    final listener = _listener;
    if (listener == null) {
      _pending.add(value);
    } else {
      listener.add(value);
    }
  }

  late final Stream<T> stream = Stream<T>.multi((controller) {
    _listener = controller;
    _pending
      ..forEach(controller.add)
      ..clear();
    controller.onCancel = () {
      if (identical(_listener, controller)) _listener = null;
    };
  });
}

/// What later launches hand to this running instance, split by kind as it
/// arrives (Windows and Linux).
///
/// It listens to [deliveries] at once. [onDelivery] runs for every delivery,
/// links, files and a request to come forward alike: the app raises its
/// window there. Links and files are held until listened to ([links],
/// [files]), so what arrives during startup waits rather than being lost.
class ForwardedDeliveries {
  /// Receives [deliveries], the claim's `SingleInstancePrimary.deliveries`.
  ForwardedDeliveries(
    Stream<SingleInstanceDelivery> deliveries, {
    this.onDelivery,
  }) {
    _subscription = deliveries.listen(_take);
  }

  /// Runs once per delivery, before it is passed on.
  final void Function()? onDelivery;

  late final StreamSubscription<SingleInstanceDelivery> _subscription;
  final _Held<String> _links = _Held<String>();
  final _Held<List<String>> _files = _Held<List<String>>();

  void _take(SingleInstanceDelivery delivery) {
    onDelivery?.call();
    switch (delivery) {
      case SingleInstanceLink(:final link):
        _links.add(link);
      case SingleInstanceFiles(:final paths):
        _files.add(paths);
      case SingleInstanceActivate():
        // Coming forward is all it asks, and [onDelivery] has done it.
        break;
    }
  }

  /// The `wavecrux://` links later launches handed over, each as delivered.
  Stream<String> get links => _links.stream;

  /// The files later launches handed over: one list per launch, absolute
  /// paths of regular files of a kind in [kOpenFileExtensions], in the order
  /// the launch named them.
  Stream<List<String>> get files => _files.stream;

  /// Stops receiving. For tests.
  @visibleForTesting
  Future<void> close() => _subscription.cancel();
}

/// Where the viewer finds the files later launches handed over.
///
/// `bootstrap` attaches [ForwardedDeliveries.files] when this process is the
/// running instance; the viewer listens to [batches] while it is mounted.
class HandedOverFiles {
  HandedOverFiles._();

  static Stream<List<String>>? _source;

  /// Takes the files later launches hand to this running instance. Call once,
  /// from `bootstrap`; a second call replaces the first.
  // Named as IncomingLinkService.attachForwardedLinks is, its counterpart.
  // ignore: use_setters_to_change_properties
  static void attach(Stream<List<String>> files) => _source = files;

  /// Drops what [attach] took. For tests.
  @visibleForTesting
  static void detach() => _source = null;

  /// One list of paths per launch that handed files over, on Windows and
  /// Linux. Never emits elsewhere: macOS delivers files to the running app
  /// itself, and the web and mobile start no second process.
  static Stream<List<String>> get batches {
    final source = _source;
    if (source == null || kIsWeb) return const Stream.empty();
    return switch (defaultTargetPlatform) {
      TargetPlatform.windows || TargetPlatform.linux => source,
      _ => const Stream.empty(),
    };
  }
}
