// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// Seeding the organization's session template into a tab.
///
/// `org_session_template.dart` decodes one and strips its source file;
/// `org_theme_and_templates.dart` reads the policy reference. Neither hands the
/// result to a tab, which is why the whole feature was inert: an administrator
/// could publish a template, `crux-policy lint` would accept it, and no
/// engineer would ever see it.
///
/// ### Where it is called: every open that gives a tab a new session
///
/// The template is for any tab that starts without a saved session, however
/// the file arrived. So every place that opens a waveform into a tab calls
/// this right after the open, except the ones that restore a session:
///
/// * `loadUnloadedTab` (`unloaded_tab_load.dart`), which loads a tab that is
///   in the workspace but was never loaded, for `app.dart`'s deferred-load
///   listener (a tab restored at launch) and `_refreshFocusedExistingTab` in
///   `viewer_screen_file_io.dart` (the dedupe of a never-loaded tab that is
///   already active):
///
///   ```text
///   sidecar exists → sessionProvider.loadFromPath(sidecar)  → return
///   otherwise      → waveformSource.openFile(path)          → SEED HERE
///   ```
///
/// * `_openPath` in `viewer_screen_file_io.dart`, where File > Open, a drop on
///   the window, the command line, an Open With event, Recent Files, the
///   sample waveform and the phone's "other tabs from your last session" list
///   all end, with its FSDB and URL branches, and the browser's picker and drop
///   zone (`_openFileWeb`, `_openBytesAndNavigate`).
/// * A link that opens a new tab (`wavecrux_link_handler.dart`), a waveform an
///   editor host hands over (`editor_host_bridge.dart`), a cross-probe that
///   opens the file it names in a new tab (`cxp_inbound_handlers.dart`),
///   Generate Test VCD's "open in a new tab", and an overlay's own new-tab
///   opens (Convert PCAP to VCD).
///
/// Not called, on purpose: a `.wavecrux` session or share bundle (the tab is
/// that session), Duplicate Tab (it replays the source tab's own view), and
/// WCP's `load` (a remote controller owns that tab's item list, and rows it
/// never added would change what `get_item_list` answers).
///
/// Not called yet: a link or cross-probe that focuses a tab already in the
/// workspace. A loaded tab needs nothing. A never-loaded tab that the focus
/// makes active is loaded by the deferred-load listener (sidecar, else seed).
/// But a never-loaded tab that was already active stays invisible to that
/// listener, and the link and cross-probe handlers load it themselves with a
/// plain `openFile`: no sidecar restore and no template, unlike File >
/// Open's dedupe of the same tab.
///
/// ### The guards, and why they live here and not at the call sites
///
/// A call site only has to say "a file just opened in this tab". Whether the
/// tab gets the template is decided in [seedOrgSessionTemplate], once, so a
/// new caller cannot get it wrong:
///
/// * **The open failed** (or was superseded, or is still running): nothing is
///   seeded. The engineer sees the load error, not a layout over nothing.
/// * **The tab holds a saved session** (`sessionProvider` names a file): the
///   tab is that session and the template is never laid over it.
/// * **The tab already had its chance**: the template is offered to a tab
///   once. A second open into the same tab, a dedupe that focuses it, or two
///   call sites racing on one tab (the deferred-load listener and the open
///   that activated the tab) seed nothing more, so a layout the engineer has
///   started changing is never replayed over. The claim is taken before the
///   first `await`, so two concurrent calls cannot both pass it.
///
/// ### Why not somewhere more central
///
/// Two seams were tried first and both were wrong, recorded here so the third
/// person does not try them again:
///
/// * **`workspace_provider.dart`**, where `openFile` and `openSession` already
///   distinguish the two cases perfectly. Importing the session providers there
///   makes the root `workspaceProvider` reach the per-tab `timeMapperProvider`,
///   which the per-tab scope-leak guard rejects — correctly. Allowlisting it
///   would blind the guard to the one provider most worth watching.
/// * **A listener on "the waveform finished loading."** It races: a sidecar
///   restore opens the waveform *inside* `loadFromPath`, before that method
///   sets the session path, so the listener cannot tell a fresh open from a
///   restore in flight. It would seed a template over the session the user is
///   in the middle of restoring — the exact thing
///   `org_session_template.dart` says must never happen.
///
/// ### Why this lives under `features/`, not `services/policy/`
///
/// Its siblings do: `org_session_template.dart` decodes, `org_share_resource`
/// reads, `org_theme_and_templates` resolves the policy reference — all pure,
/// all under `services/`. This one drives `sessionProvider`, and the §6.2
/// import-layering guard rejects a `services/` file importing `features/`.
///
/// That rejection is correct and the fix was to move, not to allowlist. The
/// precedent is `applyOrgSignalGroups`: the pure resolution lives in
/// `services/policy/org_signal_groups.dart` and the application happens in
/// `features/viewer/providers/signal_group_providers.dart`. Same split, same
/// reason — policy *resolution* is a service, policy *application* is whatever
/// layer owns the thing being changed.
///
/// ### Why it seeds after the waveform, not before
///
/// A template's `sourceFilePath` is stripped on the way in, by design. Seeding
/// before a waveform exists would leave every signal reference unresolved
/// against a backend that is not there yet, and the layout would be inert. The
/// restore path re-resolves refs against the *active* source, so the waveform
/// has to be open first.
///
/// ### Why it waits for the licence first
///
/// The template is an Enterprise key, and the tier resolves after startup.
/// On the first tab of a cold start the waveform can finish opening before
/// the keychain answers, and a seed that read the reference then would see
/// Open Core, find no template, and never look again: the seat would open
/// without it until the next restart. So the seed awaits
/// `licenseResolvedProvider` (bounded by `kLicenseResolvedWait`) before it
/// reads the reference.
///
/// A barrier rather than the late-apply listener the theme pack has, because
/// a template is per tab and one-shot. A theme is global and idempotent, so
/// applying it late is harmless. A template applied late would have to find
/// the tabs that opened fresh before the tier resolved and replay a layout
/// over whatever the engineer had started doing in them, the clobbering that
/// `org_session_template.dart` rules out. Waiting keeps the seed exactly where
/// it is, right after the open that gave the tab its new session.
library;

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:wavecrux/core/license/license_resolved_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/policy/org_session_template.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';

/// A template the organization set and the user did not get. `developer.log`
/// emits nothing from a release build, so this goes to the product log.
final _log = Logger('wavecrux.policy');

/// The tabs that have had their one chance at the template, keyed by the tab's
/// own [ProviderContainer].
///
/// An [Expando] rather than a per-tab provider: the claim is private to this
/// file and dies with the container, and a provider would have to join the
/// per-tab override list (or the scope-leak guard rightly rejects it) for
/// something no widget ever reads.
final Expando<bool> _offered = Expando<bool>('org session template offered');

/// What happened when a tab asked for the organization's session template.
@immutable
final class OrgSessionTemplateOutcome {
  /// Creates an [OrgSessionTemplateOutcome].
  const OrgSessionTemplateOutcome({required this.seeded, this.problem});

  /// The organization configured none — every default install.
  static const OrgSessionTemplateOutcome none = OrgSessionTemplateOutcome(
    seeded: false,
  );

  /// Whether a template was decoded and replayed into the tab.
  final bool seeded;

  /// Why it did not seed, when one was configured. A path, never a value.
  final String? problem;
}

/// Seeds the organization's session template into [tab].
///
/// [tab] is that tab's own [ProviderContainer] — the callers already hold one,
/// and taking it explicitly is what keeps this off the root container and out
/// of the scope-leak guard's way.
///
/// Call it right after a waveform open into [tab] returns, whether or not the
/// open worked. It seeds only when all of these hold (the library comment
/// says why): the open left a loaded waveform, the tab holds no saved session,
/// and the tab has not been offered the template before. Otherwise it returns
/// [OrgSessionTemplateOutcome.none] and touches nothing.
///
/// Waits for the licence tier to resolve before reading the template's
/// policy reference; see the library comment.
///
/// Returns [OrgSessionTemplateOutcome.none] when no policy file names a
/// template, so a default install opens exactly the empty session it always
/// did.
///
/// **Never throws.** This runs immediately after a waveform opened
/// successfully, and a template is a convenience: an unreachable share must
/// leave the engineer with a working tab, not an error where their waveform
/// should be. Failures are returned so the caller can log them, and every
/// caller does — an organization that published a template and finds half the
/// team without it needs the application to have said why.
Future<OrgSessionTemplateOutcome> seedOrgSessionTemplate(
  ProviderContainer tab,
) async {
  // A failed open, one superseded by a later open, or one still running:
  // there is no waveform for a layout to resolve against, and the engineer
  // must see the load error, not a template. Not a claim: nothing was
  // offered.
  final opened = tab.read(waveformSourceProvider);
  if (opened is! AsyncData || opened.value == null) {
    return OrgSessionTemplateOutcome.none;
  }
  // The tab is a saved session: the template is only for tabs without one.
  if (tab.read(sessionProvider) != null) {
    _offered[tab] = true;
    return OrgSessionTemplateOutcome.none;
  }
  // One chance per tab, claimed before the first await so two calls racing on
  // the same tab cannot both get past here.
  if (_offered[tab] ?? false) return OrgSessionTemplateOutcome.none;
  _offered[tab] = true;

  await awaitLicenseResolved(tab);
  final reference = tab.read(orgSessionTemplateProvider);
  if (reference == null) return OrgSessionTemplateOutcome.none;

  final load = loadOrgShareResource(reference.resource);
  if (!load.isOk) {
    return OrgSessionTemplateOutcome(seeded: false, problem: load.detail);
  }

  // Re-encoded because the two halves of this feature never composed: the
  // share loader parses to a Map, and the template decoder takes the raw
  // document so it can own the "is this even JSON" diagnostic. Nothing called
  // both until now, so the mismatch had never surfaced. Bridged here rather
  // than by widening `SessionService.decodeDocument` for one caller — the
  // round trip is on a small file read once per tab open, and it keeps the
  // decoder's error messages the ones a person actually sees.
  final template = decodeOrgSessionTemplate(
    jsonEncode(load.contents),
    diagnosticName: reference.resource.path,
  );
  if (template.problem case final problem?) {
    return OrgSessionTemplateOutcome(seeded: false, problem: problem);
  }
  final state = template.state;
  if (state == null) return OrgSessionTemplateOutcome.none;

  // `restoreFromState`, not `loadFromPath`: it replays the layout without
  // touching the tab's session file path or the recent-files list. A seeded
  // tab must still be "unsaved" — the template is a starting point, and
  // recording it as the file this tab came from would make the next Save
  // silently target the organization's share.
  await tab.read(sessionProvider.notifier).restoreFromState(state);
  return const OrgSessionTemplateOutcome(seeded: true);
}

/// Seeds and logs, for the call sites that want exactly that (all of them).
///
/// Kept beside the function it wraps rather than copied into every caller,
/// because "log the problem" is the half most likely to be dropped in one of
/// them and never noticed — the feature would still work for everybody whose
/// share is reachable, which is everybody who tests it.
Future<void> seedOrgSessionTemplateLogging(ProviderContainer tab) async {
  final outcome = await seedOrgSessionTemplate(tab);
  if (outcome.problem case final problem?) {
    _log.warning('Organization session template not applied: $problem');
  }
}
