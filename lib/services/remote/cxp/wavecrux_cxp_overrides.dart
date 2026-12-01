// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_cxp_ui/crux_cxp_ui.dart';
import 'package:crux_license/crux_license.dart' show cruxPolicyProvider;
import 'package:crux_telemetry/crux_telemetry.dart';
import 'package:crux_window_chrome/crux_window_chrome.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:wavecrux/core/app_info/application_build_info_provider.dart';
import 'package:wavecrux/core/policy/org_server_policy.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_binding.dart';
import 'package:wavecrux/services/remote/cxp/wavecrux_cxp_request_handler.dart';

/// What `bootstrap()` hands the root container to run WaveCrux's side of CXP
/// on the shared lifecycle.
///
/// On a desktop it loads the saved CXP settings first, so a launch with CXP
/// off never starts the server or writes a manifest, even briefly. On the web
/// and on a phone no CXP code runs, and the settings are left to load lazily.
///
/// On a desktop it also wires the directed cross-probe's foreground hand-off
/// ([cruxCxpForegroundHandoffProvider]), which shows the "Bring the target
/// forward" switch in Settings.
///
/// The organization's policy still decides whether the server may run: the
/// shared runtime asks [cruxCxpServerPolicyProvider], answered here by
/// `resolveCxpServerPolicy` (a locked org value beats the engineer's own
/// setting).
Future<List<Override>> wavecruxCxpOverrides() async {
  final launch = cruxCxpDesktopHost()
      ? await loadCruxCxpLaunchSettings(kWaveCruxCxpBinding)
      : null;
  return <Override>[
    cruxCxpProductBindingProvider.overrideWithValue(kWaveCruxCxpBinding),
    if (launch != null) cruxCxpLaunchSettingsProvider.overrideWithValue(launch),
    cruxCxpRequestHandlerProvider.overrideWith(WaveCruxCxpRequestHandler.new),
    cruxCxpProductVersionProvider.overrideWith((ref) async {
      try {
        return (await ref.watch(applicationBuildInfoProvider.future)).version;
      } on Object {
        return 'dev';
      }
    }),
    cruxCxpAttentionRequesterProvider.overrideWithValue(
      () => unawaited(requestUserAttention()),
    ),
    // A directed cross-probe hands the foreground to the target, through the
    // runner's `crux_window_chrome/foreground` channel (crux_cxp_ui's shared
    // adapter; null off the desktop).
    cruxCxpForegroundHandoffProvider.overrideWith(
      (ref) => cruxCxpDesktopForegroundHandoff(),
    ),
    cruxCxpServerPolicyProvider.overrideWith((ref) {
      final policy = ref.watch(cruxPolicyProvider).document;
      return ({required bool userEnabled}) =>
          resolveCxpServerPolicy(policy, userSetting: userEnabled).value;
    }),
    // One funnel step per send that left this process (crux_cxp_ui's shared
    // observer).
    crossProbeSendObserverProvider.overrideWith(
      (ref) => cruxCxpCrossProbeSendObserver(
        (name, properties) => ref
            .read(telemetryServiceProvider)
            .record(TelemetryEvent(name, properties: properties)),
      ),
    ),
  ];
}
