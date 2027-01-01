// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:crux_ide_layout/crux_ide_layout.dart'
    show CruxButton, CruxButtonVariant;
import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/features/rtl_source/widgets/generate_stems_dialog.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/host_bridge/editor_host_bridge.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/rtl_source/stems_generator.dart';

import '../../../support/fake_host_bridge_transport.dart';

const _topV = '''
module top(
  input wire clk,
  output [7:0] q
);
  cpu u_cpu (.clk(clk), .q(q));
endmodule
''';

const _cpuV = '''
module cpu(input clk, output [7:0] q);
  reg [7:0] acc;
endmodule
''';

/// A generator whose disk path fails the test if it is ever taken.
///
/// `generateFromPaths` reads with `dart:io`, which is what threw
/// `Unsupported operation: _Namespace` in the VS Code panel. Under an editor
/// host the dialog must parse the text the host sent with the pure
/// `generate`, so this override is the proof that it never reaches the disk.
class _NoDiskGenerator extends StemsGenerator {
  const _NoDiskGenerator();

  static int diskCalls = 0;

  @override
  Future<StemsGenerationResult> generateFromPaths(
    List<String> paths, {
    String? topModule,
  }) {
    diskCalls++;
    throw UnsupportedError('Unsupported operation: _Namespace');
  }
}

/// The Generate RTL Stems dialog inside an editor host, driven through a real
/// [EditorHostBridge] over a fake transport: the test plays the host, reading
/// each request the dialog posts and answering it as crux-vscode would.
/// The dialog's primary action, a filled `CruxButton`.
final Finder _primary = find.byWidgetPredicate(
  (w) => w is CruxButton && w.variant == CruxButtonVariant.primary,
);

void main() {
  final refProvider = Provider<Ref>((ref) => ref);

  late ProviderContainer container;
  late FakeHostBridgeTransport transport;
  late EditorHostBridge bridge;
  late L10N l10n;

  setUp(() async {
    _NoDiskGenerator.diskCalls = 0;
    container = ProviderContainer();
    transport = FakeHostBridgeTransport();
    bridge = EditorHostBridge(
      ref: container.read(refProvider),
      channel: transport,
    );
    l10n = await L10N.delegate.load(const Locale('en'));
  });

  tearDown(() {
    bridge.dispose();
    container.dispose();
  });

  /// The last request the dialog posted to the host.
  CxpEnvelope lastRequest() => CxpEnvelope.fromJson(
    transport.posted.last['envelope']! as Map<String, Object?>,
  );

  Future<void> answer(String kind, Map<String, Object?> payload) =>
      bridge.handleFrame(<String, Object?>{
        'type': kHostBridgeCxpFrameType,
        'envelope': <String, Object?>{
          'cxp_version': cxpProtocolVersion,
          'message_id': 'host-${transport.posted.length}',
          'from': 'vscode.host',
          'kind': kind,
          'payload': payload,
        },
      });

  Future<void> answerPick(
    WidgetTester tester,
    Map<String, Object?> rest,
  ) async {
    final request = lastRequest();
    expect(request.kind, kHostBridgeStemsPickSourcesKind);
    await answer(kHostBridgeStemsPickSourcesResultKind, {
      'request_id': request.payload['request_id'],
      ...rest,
    });
    await tester.pumpAndSettle();
  }

  Future<void> answerSave(
    WidgetTester tester,
    Map<String, Object?> rest,
  ) async {
    final request = lastRequest();
    expect(request.kind, kHostBridgeStemsSaveKind);
    await answer(kHostBridgeStemsSaveResultKind, {
      'request_id': request.payload['request_id'],
      ...rest,
    });
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester,
    void Function(GenerateStemsOutcome?) onResult, {
    Locale? locale,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async => onResult(
                await GenerateStemsDialog.show(
                  context,
                  generator: const _NoDiskGenerator(),
                  hostIo: EditorHostStemsIo(bridge),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  const picked = <String, Object?>{
    'outcome': 'picked',
    'sources': [
      {'path': '/home/dev/proj/rtl/top.v', 'text': _topV},
      {'path': '/home/dev/proj/rtl/cpu.v', 'text': _cpuV},
    ],
  };

  testWidgets('reads and saves through the host, never the disk', (
    tester,
  ) async {
    GenerateStemsOutcome? outcome;
    await open(tester, (r) => outcome = r);

    await tester.tap(find.byIcon(Icons.create_new_folder_outlined));
    await tester.pump();
    expect(lastRequest().payload, containsPair('mode', 'folder'));
    await answerPick(tester, picked);
    expect(find.text('top.v'), findsOneWidget);
    expect(find.text('cpu.v'), findsOneWidget);

    await tester.tap(_primary);
    await tester.pump();

    final save = lastRequest();
    expect(save.kind, kHostBridgeStemsSaveKind);
    // A bare name, not a path: the host's save dialog decides where.
    expect(save.payload['suggested_name'], 'top.stems');
    expect(save.payload.keys.toSet(), {
      'request_id',
      'suggested_name',
      'text',
    });
    final text = save.payload['text']! as String;
    // Parsed from the host's text, with the host's paths as source files.
    expect(text, contains('++ comp 0 file /home/dev/proj/rtl/top.v'));
    expect(text, contains('++ comp 1 file /home/dev/proj/rtl/cpu.v'));
    expect(text, contains('++ scope top 0 '));
    expect(text, contains('++ var top.u_cpu.acc 1 '));

    await answerSave(tester, {
      'outcome': 'saved',
      'path': '/home/dev/proj/top.stems',
    });
    expect(find.byType(GenerateStemsDialog), findsNothing);
    expect(outcome, isNotNull);
    expect(outcome!.savedByHost, isTrue);
    expect(outcome!.stemsPath, '/home/dev/proj/top.stems');
    expect(outcome!.topModule, 'top');
    expect(outcome!.stems.isNotEmpty, isTrue);
    expect(_NoDiskGenerator.diskCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a cancelled pick adds nothing and says nothing', (
    tester,
  ) async {
    await open(tester, (_) {});
    await tester.tap(find.byIcon(Icons.note_add_outlined));
    await tester.pump();
    expect(lastRequest().payload, containsPair('mode', 'files'));
    await answerPick(tester, {'outcome': 'cancelled'});
    expect(find.text(l10n.rtlGenerateNoSourcesYet), findsOneWidget);
    expect(_NoDiskGenerator.diskCalls, 0);
  });

  testWidgets('a cancelled save keeps the dialog open with its sources', (
    tester,
  ) async {
    GenerateStemsOutcome? outcome;
    var popped = false;
    await open(tester, (r) {
      popped = true;
      outcome = r;
    });
    await tester.tap(find.byIcon(Icons.note_add_outlined));
    await tester.pump();
    await answerPick(tester, picked);
    await tester.tap(_primary);
    await tester.pump();
    await answerSave(tester, {'outcome': 'cancelled'});

    expect(popped, isFalse);
    expect(outcome, isNull);
    expect(find.text('top.v'), findsOneWidget);
    // Generate is live again, so the user can retry.
    final generate = tester.widget<CruxButton>(_primary);
    expect(generate.onPressed, isNotNull);
  });

  testWidgets('a refused pick states the reason', (tester) async {
    await open(tester, (_) {});
    await tester.tap(find.byIcon(Icons.create_new_folder_outlined));
    await tester.pump();
    await answerPick(tester, {
      'outcome': 'refused',
      'reason': kHostBridgeStemsReasonTooManyFiles,
    });
    expect(
      find.text(
        l10n.rtlGenerateHostTooManyFiles(kHostBridgeMaxStemsSourceFiles),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a refused save states the reason and stays open', (
    tester,
  ) async {
    await open(tester, (_) {});
    await tester.tap(find.byIcon(Icons.note_add_outlined));
    await tester.pump();
    await answerPick(tester, picked);
    await tester.tap(_primary);
    await tester.pump();
    await answerSave(tester, {
      'outcome': 'refused',
      'reason': kHostBridgeStemsReasonTooLarge,
    });
    expect(
      find.text(l10n.rtlGenerateHostStemsTooLarge(16)),
      findsOneWidget,
    );
    expect(find.byType(GenerateStemsDialog), findsOneWidget);
  });

  // Every host refusal string, rendered in each shipped CJK locale.
  for (final locale in const [
    Locale('zh', 'CN'),
    Locale('zh'),
    Locale('ja'),
    Locale('ko'),
  ]) {
    testWidgets('a refused pick renders in $locale', (tester) async {
      final strings = await L10N.delegate.load(locale);
      await open(tester, (_) {}, locale: locale);
      for (final (reason, expected) in [
        (
          kHostBridgeStemsReasonTooManyFiles,
          strings.rtlGenerateHostTooManyFiles(kHostBridgeMaxStemsSourceFiles),
        ),
        (
          kHostBridgeStemsReasonTooLarge,
          strings.rtlGenerateHostSourcesTooLarge(32),
        ),
        ('busy', strings.rtlGenerateHostRefused('busy')),
      ]) {
        await tester.tap(find.byIcon(Icons.note_add_outlined));
        await tester.pump();
        await answerPick(tester, {'outcome': 'refused', 'reason': reason});
        expect(find.text(expected), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Cancel stays live while the host save dialog is up', (
    tester,
  ) async {
    var popped = false;
    await open(tester, (_) => popped = true);
    await tester.tap(find.byIcon(Icons.note_add_outlined));
    await tester.pump();
    await answerPick(tester, picked);
    await tester.tap(_primary);
    await tester.pump();
    expect(lastRequest().kind, kHostBridgeStemsSaveKind);

    // The host never answers. The user must still be able to leave. (Fixed
    // pumps, not pumpAndSettle: the waiting spinner never settles.)
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const ValueKey('editorDiscardConfirmDiscard')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(GenerateStemsDialog), findsNothing);
    expect(popped, isTrue);

    // A late answer finds the dialog gone and is dropped quietly.
    await answerSave(tester, {'outcome': 'saved', 'path': '/w/top.stems'});
    expect(tester.takeException(), isNull);
  });
}
