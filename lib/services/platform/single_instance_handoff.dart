// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:io' show Directory, Platform;
import 'dart:ui' show AppExitResponse;

import 'package:crux_linux_integration/crux_linux_integration.dart'
    show LinuxDesktopApp;
import 'package:crux_single_instance/crux_single_instance.dart';
import 'package:flutter/foundation.dart' show immutable, kIsWeb;
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:path/path.dart' as p;
import 'package:wavecrux/services/links/wavecrux_link.dart';
import 'package:wavecrux/services/platform/allow_foreground_handoff.dart';
import 'package:wavecrux/services/platform/file_handoff.dart';

/// Whether this host opens a link by starting a new process: Windows and
/// Linux. macOS hands the link to the running application itself, and the web,
/// iOS and Android register no scheme.
bool get handsLinksToRunningInstance =>
    !kIsWeb && (Platform.isWindows || Platform.isLinux);

/// The `wavecrux://` link policy the running instance enforces: one URL of our
/// scheme, no white space or control characters, no longer than the app's own
/// parser accepts. The parser still decides what a link asks for.
SingleInstanceLinkPolicy waveCruxSingleInstancePolicy() =>
    SingleInstanceLinkPolicy(
      schemes: const [kWaveCruxLinkScheme],
      // Tied to the parser's bound, not to the package's default, which
      // happens to be the same number today.
      // ignore: avoid_redundant_argument_values
      maxLinkBytes: kWaveCruxLinkMaxLength,
    );

/// What the running instance accepts as files from a later launch: absolute
/// paths of existing regular files of the kinds File > Open offers
/// ([kOpenFileExtensions]). The package checks it on both sides and the
/// running instance's answer decides; what is in the files is checked by the
/// code that opens them, as for a file picked in File > Open.
SingleInstanceFilePolicy waveCruxSingleInstanceFilePolicy() =>
    SingleInstanceFilePolicy(extensions: kOpenFileExtensions);

/// What one launch hands to the running instance, decided from its command
/// line by [waveCruxHandOver].
@immutable
class WaveCruxHandOver {
  const WaveCruxHandOver._({
    required this.activateIfRunning,
    required this.acceptActivation,
    this.link,
    this.files,
  });

  /// The `wavecrux://` link to hand over, or null.
  final String? link;

  /// The absolute paths to hand over, or null.
  final List<String>? files;

  /// Whether a launch with no [link] and no [files] asks the running instance
  /// to come forward, and whether this launch, if it becomes the running
  /// instance, agrees to such requests from later ones.
  final bool activateIfRunning;

  /// Whether this launch, when it becomes the running instance, agrees to a
  /// later launch's request to come forward. Independent of what this launch
  /// hands over: a launch with an option hands over nothing and asks for
  /// nothing, yet as the running instance it must still take a later bare
  /// launch's request, or that launch opens a second window.
  final bool acceptActivation;

  @override
  String toString() =>
      'WaveCruxHandOver(link: $link, files: $files, '
      'activateIfRunning: $activateIfRunning, '
      'acceptActivation: $acceptActivation)';
}

/// Decides what a launch hands to the running instance.
///
/// [launchLinks] and [launchArgs] are the two halves of
/// [WaveCruxLaunchArgs]: a launch with a link carries nothing else, because
/// every other argument was dropped with it, so a link mixed with files hands
/// over the link alone, exactly as such a launch opens the link alone.
///
/// - One link: the link.
/// - More than one link: nothing, and no request to come forward. The app's
///   parser refuses the launch as a whole, and the launch says so itself.
/// - No arguments at all: a request to come forward.
/// - Arguments that are all files of the kinds [filePolicy] accepts (made
///   absolute against [workingDirectory], since the running instance has
///   another): the files.
/// - Anything else (an option such as `--reset`, `--session`, `--no-restore`
///   or `--wcp-port`, a `--` separator, a file of another kind or one that is
///   not there, or no [filePolicy]): nothing, and no request to come forward.
///   Such a launch asks for what the running instance would not do with
///   files alone, or has something to report, so it runs as its own instance
///   as every launch did before.
///
/// Whenever nothing is handed over, the launch becomes the running instance
/// if there is none, and runs on its own if there is.
///
/// A release build always agrees to come forward when a later launch asks
/// ([WaveCruxHandOver.acceptActivation]), whatever this launch handed over.
///
/// With [linksOnly] (a debug or profile build) only the link is handed over,
/// and nothing asks or agrees to come forward: links-only is how every launch
/// behaved before files and activation were handed over.
WaveCruxHandOver waveCruxHandOver({
  required List<String> launchLinks,
  required List<String> launchArgs,
  required String workingDirectory,
  required SingleInstanceFilePolicy? filePolicy,
  bool linksOnly = false,
}) {
  final accept = !linksOnly;
  final nothing = WaveCruxHandOver._(
    activateIfRunning: false,
    acceptActivation: accept,
  );
  if (launchLinks.length == 1) {
    return WaveCruxHandOver._(
      link: launchLinks.single,
      activateIfRunning: accept,
      acceptActivation: accept,
    );
  }
  if (launchLinks.isNotEmpty || linksOnly) return nothing;
  if (launchArgs.isEmpty) {
    return WaveCruxHandOver._(
      activateIfRunning: true,
      acceptActivation: accept,
    );
  }
  for (final arg in launchArgs) {
    if (arg.isEmpty || arg.startsWith('-')) return nothing;
  }
  // join keeps an absolute argument as it is and puts a relative one under
  // the working directory.
  final files = List<String>.unmodifiable(<String>[
    for (final arg in launchArgs) p.join(workingDirectory, arg),
  ]);
  if (filePolicy == null || !filePolicy.accepts(files)) return nothing;
  return WaveCruxHandOver._(
    files: files,
    activateIfRunning: true,
    acceptActivation: accept,
  );
}

/// Claims the single running instance, or hands this launch's link or files
/// to it, or asks it to come forward.
///
/// Returns null on a host that opens links and files in the running
/// application already (macOS, the web and mobile), where nothing is claimed.
/// Otherwise the claim: [SingleInstanceDelivered] means the running instance
/// has what this launch handed over and this process should exit;
/// [SingleInstancePrimary] means this is the running instance;
/// [SingleInstanceStandalone] means carry on as a launch that knows nothing
/// of any other, opening its own link or files.
///
/// What is handed over is [waveCruxHandOver]'s decision over [launchLinks]
/// and [launchArgs] (the command line after the link split); relative paths
/// are resolved against [workingDirectory], the process's current directory
/// when null. [linksOnly] is passed on to [waveCruxHandOver].
///
/// [singleInstance] replaces the platform's claim and, being given, switches
/// the claim on for any host; it exists for tests.
Future<SingleInstanceClaim?> claimSingleInstance({
  required LinuxDesktopApp desktopApp,
  required List<String> launchLinks,
  List<String> launchArgs = const <String>[],
  String? workingDirectory,
  bool linksOnly = false,
  SingleInstance? singleInstance,
}) async {
  if (singleInstance == null && !handsLinksToRunningInstance) return null;
  final instance =
      singleInstance ??
      SingleInstance(
        appId: desktopApp.appId,
        policy: waveCruxSingleInstancePolicy(),
        filePolicy: waveCruxSingleInstanceFilePolicy(),
      );
  final handOver = waveCruxHandOver(
    launchLinks: launchLinks,
    launchArgs: launchArgs,
    workingDirectory: workingDirectory ?? Directory.current.path,
    filePolicy: instance.filePolicy,
    linksOnly: linksOnly,
  );
  // On Windows the running instance raises its window when the delivery
  // arrives, which Windows allows only with this launch's leave.
  if (singleInstance == null &&
      (handOver.link != null ||
          handOver.files != null ||
          handOver.activateIfRunning)) {
    allowRunningInstanceForeground();
  }
  return await instance.claim(
    link: handOver.link,
    files: handOver.files,
    activateIfRunning: handOver.activateIfRunning,
    acceptActivation: handOver.acceptActivation,
  );
}

/// How long an exit request waits for the claim to be released.
const Duration _releaseBudget = Duration(seconds: 2);

/// Releases [primary] when the app is asked to exit, then lets the exit go
/// ahead. Never vetoes.
///
/// An orderly quit (a window close, a quit from the system, and on Linux
/// SIGTERM and SIGHUP, which `routeTerminationSignalsThroughExitRequest`
/// turns into the same request) reaches Dart as an exit request; closing the
/// claim there removes the socket, the advert and the lock file instead of
/// leaving them for the next launch to clear.
///
/// The close must stay reachable from the running app. The claim holds its
/// lock through an open file that only [SingleInstancePrimary.close] reads,
/// so an ahead-of-time build in which nothing calls close drops that file
/// as unused: its finalizer closes the descriptor, the lock goes with it,
/// and every later launch becomes a second running instance instead of
/// handing its link over.
///
/// Needs the widgets binding. Returns the listener, which stays registered
/// with the binding until disposed.
AppLifecycleListener releaseSingleInstanceOnExit(
  SingleInstancePrimary primary,
) => AppLifecycleListener(
  onExitRequested: () async {
    try {
      await primary.close().timeout(_releaseBudget);
    } on Object {
      // Best effort: the process ending releases the lock as well.
    }
    return AppExitResponse.exit;
  },
);
