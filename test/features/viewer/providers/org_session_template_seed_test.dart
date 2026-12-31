// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/core/license/license_resolved_provider.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/features/viewer/providers/org_session_template_seed.dart';
import 'package:wavecrux/features/viewer/providers/panel_layout_provider.dart';
import 'package:wavecrux/features/viewer/providers/session_providers.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/services/policy/org_share_resource.dart';
import 'package:wavecrux/services/policy/org_theme_and_templates.dart';

import '../../../support/fake_waveform_source.dart';

/// A tab whose open succeeded: the seed's precondition.
class _LoadedSource extends WaveformSourceNotifier {
  @override
  AsyncValue<WaveformDataSource?> build() =>
      AsyncData<WaveformDataSource?>(FakeWaveformSource.reference());
}

/// A tab whose open failed.
class _FailedSource extends WaveformSourceNotifier {
  @override
  AsyncValue<WaveformDataSource?> build() =>
      AsyncError(Exception('not a waveform'), StackTrace.empty);
}

/// A tab that restored a saved session.
class _SavedSession extends SessionNotifier {
  @override
  String? build() => '/work/mine.wavecrux';
}

/// Covers the seed itself: that it lands, how it fails, and the guards that
/// decide whether a tab gets the template at all.
///
/// The decoder was written, tested and green (`org_apply_test.dart`) while
/// nothing handed its result to a tab, and then for months only two of the
/// many ways a tab gets a file did (wavecrux#141). That the call sites seed is
/// proven where each one lives: File > Open and the command line in
/// `test/features/viewer/screens/viewer_screen_org_template_test.dart`; a tab
/// restored at launch, and the dedupe of a never-loaded tab, in
/// `test/features/viewer/providers/unloaded_tab_load_test.dart`; a link in
/// `test/services/links/wavecrux_link_handler_test.dart`; a CXP hand-off in
/// `test/services/remote/cxp/formal_counterexample_handoff_test.dart`. This
/// file proves what a call site may rely on when it calls.
void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('org-template'));
  tearDown(() => temp.deleteSync(recursive: true));

  ProviderContainer containerFor(
    OrgResourceRef? reference, {
    WaveformSourceNotifier Function() source = _LoadedSource.new,
    List<Override> extra = const [],
  }) {
    final container = ProviderContainer(
      overrides: [
        orgSessionTemplateProvider.overrideWithValue(reference),
        waveformSourceProvider.overrideWith(source),
        ...extra,
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  OrgResourceRef refTo(String path) => OrgResourceRef(
    resource: OrgShareResource.parse(path)!,
    locked: false,
  );

  test('no policy file means nothing happens at all', () async {
    // Every default install takes this path, so it is the one that must not
    // touch the tab: an engineer who has never heard of policy files opens
    // exactly the empty session they always did.
    final outcome = await seedOrgSessionTemplate(containerFor(null));
    expect(outcome.seeded, isFalse);
    expect(outcome.problem, isNull);
  });

  test('a template lands, and the tab stays unsaved', () async {
    // The assertion the other five cannot make between them: that the feature
    // WORKS. Everything else here pins how it fails.
    final template = File('${temp.path}/house.wavecrux')
      ..writeAsStringSync(
        jsonEncode(<String, Object?>{
          'version': 1,
          'panels': <String, Object?>{'signalTree': false, 'stageView': true},
        }),
      );

    final container = containerFor(refTo(template.path));
    final outcome = await seedOrgSessionTemplate(container);
    expect(outcome.seeded, isTrue);
    expect(outcome.problem, isNull);

    expect(
      container.read(sessionProvider),
      isNull,
      reason:
          'A seeded tab must still be UNSAVED. `restoreFromState` is used '
          'rather than `loadFromPath` precisely so the tab does not adopt the '
          'organization’s share as its own session file — otherwise the next '
          'Save would silently write back over the team’s template.',
    );
  });

  test('an unreachable share reports, and does not throw', () async {
    // This runs immediately after a waveform opened successfully. Throwing
    // here would replace the engineer's freshly-loaded waveform with an error
    // because a file share was down — trading a working tab for a convenience.
    final missing = '${temp.path}/nobody-mounted-this.wavecrux';

    // Awaited directly rather than wrapped in `returnsNormally`. That matcher
    // is vacuous against an async function: calling one returns a Future
    // without running far enough to throw, so it passes whatever happens
    // afterwards. Awaiting is the only way this test can see a rejection.
    final outcome = await seedOrgSessionTemplate(containerFor(refTo(missing)));
    expect(outcome.seeded, isFalse);
    expect(
      outcome.problem,
      isNotNull,
      reason:
          'A configured-but-unreachable share must be distinguishable from '
          '"no template configured". An organization that published one and '
          'finds half the team without it needs the app to have said why.',
    );
  });

  test(
    'a document that is not a session reports, and does not throw',
    () async {
      final junk =
          File(
            '${temp.path}/not-a-session.wavecrux',
          )..writeAsStringSync(
            jsonEncode({'version': 1, 'panels': 'not-an-object'}),
          );

      final outcome = await seedOrgSessionTemplate(
        containerFor(refTo(junk.path)),
      );
      expect(outcome.seeded, isFalse);
      expect(
        outcome.problem,
        isNotNull,
        reason:
            'A malformed template must degrade to a plain empty session with a '
            'logged reason, never to an exception thrown over a waveform that '
            'has already loaded successfully.',
      );
    },
  );

  test('the problem names the path, never the contents', () async {
    // An org template is a team's layout, and this string ends up in a log
    // an engineer may paste into a ticket. The path is the actionable half;
    // the contents are the part that is nobody else's business.
    final junk = File('${temp.path}/broken.wavecrux')
      ..writeAsStringSync('{"version": 1, "panels": "not-an-object"}');

    final outcome = await seedOrgSessionTemplate(
      containerFor(refTo(junk.path)),
    );
    expect(outcome.problem, contains('broken.wavecrux'));
    expect(
      outcome.problem,
      isNot(contains('not-an-object')),
      reason: 'the document’s contents must not reach the log',
    );
  });

  group('cold start: the tier resolves after the waveform opened', () {
    // Until the keychain answers every launch reads as Open Core, and the
    // template reference is gated on the tier. A seed that read it at once
    // would see "no template" on an Enterprise seat and never look again.
    late File template;
    setUp(() {
      template = File('${temp.path}/house.wavecrux')
        ..writeAsStringSync(
          jsonEncode(<String, Object?>{
            'version': 1,
            'panels': <String, Object?>{'signalTree': false},
          }),
        );
    });

    test('the seed waits for the licence, then applies the template', () async {
      final resolved = Completer<void>();
      var enterprise = false;
      final container = ProviderContainer(
        overrides: [
          licenseResolvedProvider.overrideWith((ref) => resolved.future),
          orgSessionTemplateProvider.overrideWith(
            (ref) => enterprise ? refTo(template.path) : null,
          ),
          waveformSourceProvider.overrideWith(_LoadedSource.new),
        ],
      );
      addTearDown(container.dispose);

      final seeding = seedOrgSessionTemplate(container);
      // The keychain answers: the tier moves to Enterprise, then the
      // licence service reports it has resolved.
      await Future<void>.delayed(Duration.zero);
      enterprise = true;
      container.invalidate(orgSessionTemplateProvider);
      resolved.complete();

      final outcome = await seeding;
      expect(outcome.seeded, isTrue);
      expect(outcome.problem, isNull);
    });

    test('a licence that never resolves does not hold the seed', () async {
      final container = ProviderContainer(
        overrides: [
          licenseResolvedProvider.overrideWith(
            (ref) => Completer<void>().future,
          ),
        ],
      );
      addTearDown(container.dispose);
      final sw = Stopwatch()..start();
      await awaitLicenseResolved(
        container,
        timeout: const Duration(milliseconds: 50),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('open core is resolved from the start', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await expectLater(
        container.read(licenseResolvedProvider.future),
        completes,
      );
    });
  });

  group('the guards every call site relies on', () {
    // Every open that gives a tab a new session calls the seed right after the
    // open returns, whatever happened, and leaves the decision here. These are
    // the decisions.
    late OrgResourceRef house;
    setUp(() {
      final template = File('${temp.path}/house.wavecrux')
        ..writeAsStringSync(
          jsonEncode(<String, Object?>{
            'version': 1,
            'panels': <String, Object?>{'valueColumn': false},
          }),
        );
      house = refTo(template.path);
    });

    bool valueColumn(ProviderContainer tab) =>
        tab.read(panelLayoutProvider).valueColumnVisible;

    test('a failed open seeds nothing', () async {
      final tab = containerFor(house, source: _FailedSource.new);
      final outcome = await seedOrgSessionTemplate(tab);
      expect(outcome.seeded, isFalse);
      expect(outcome.problem, isNull, reason: 'nothing to log: not offered');
      expect(
        valueColumn(tab),
        isTrue,
        reason: 'the engineer sees the load error, not a layout over nothing',
      );
    });

    test('a tab that restored a saved session is that session', () async {
      final tab = containerFor(
        house,
        extra: [sessionProvider.overrideWith(_SavedSession.new)],
      );
      final outcome = await seedOrgSessionTemplate(tab);
      expect(outcome.seeded, isFalse);
      expect(valueColumn(tab), isTrue);
    });

    test('a second seed of the same tab is a no-op', () async {
      final tab = containerFor(house);
      expect((await seedOrgSessionTemplate(tab)).seeded, isTrue);
      expect(valueColumn(tab), isFalse);

      // The engineer brings the value column back, then the same tab is
      // opened into again (a dedupe, a reload, a second call site).
      tab
          .read(panelLayoutProvider.notifier)
          .setValueColumnVisible(
            visible: true,
          );
      final again = await seedOrgSessionTemplate(tab);
      expect(again.seeded, isFalse);
      expect(
        valueColumn(tab),
        isTrue,
        reason: 'the template must never be replayed over the engineer’s work',
      );
    });

    test('two seeds racing on one tab apply the template once', () async {
      // The deferred-load listener and the open that activated the tab can
      // both reach the seed for one tab while the licence is still resolving.
      final resolved = Completer<void>();
      final tab = containerFor(
        house,
        extra: [licenseResolvedProvider.overrideWith((ref) => resolved.future)],
      );
      final first = seedOrgSessionTemplate(tab);
      final second = seedOrgSessionTemplate(tab);
      resolved.complete();
      final outcomes = await Future.wait([first, second]);
      expect(outcomes.where((o) => o.seeded), hasLength(1));
    });

    test('each tab gets its own chance', () async {
      expect(
        (await seedOrgSessionTemplate(containerFor(house))).seeded,
        isTrue,
      );
      expect(
        (await seedOrgSessionTemplate(containerFor(house))).seeded,
        isTrue,
      );
    });
  });
}
