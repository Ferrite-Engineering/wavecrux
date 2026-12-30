// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/editor_host_kind.dart';
import 'package:wavecrux/services/host_bridge/editor_host_bridge.dart';
import 'package:wavecrux/services/host_bridge/editor_host_stems_provider.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';

import '../../support/fake_host_bridge_transport.dart';

/// The bridge half of Generate RTL Stems under an editor host: a request goes
/// up carrying an id and no path, and only an answer carrying that id, of
/// the kind the request expects, completes it.
void main() {
  final refProvider = Provider<Ref>((ref) => ref);

  late ProviderContainer container;
  late FakeHostBridgeTransport transport;
  late EditorHostBridge bridge;

  EditorHostBridge makeBridge(FakeHostBridgeTransport channel) =>
      EditorHostBridge(ref: container.read(refProvider), channel: channel);

  setUp(() {
    container = ProviderContainer();
    transport = FakeHostBridgeTransport();
    bridge = makeBridge(transport);
  });

  tearDown(() {
    bridge.dispose();
    container.dispose();
  });

  Map<String, Object?> frameOf(
    String kind,
    Map<String, Object?> payload, {
    String messageId = 'h1',
  }) => <String, Object?>{
    'type': kHostBridgeCxpFrameType,
    'envelope': <String, Object?>{
      'cxp_version': cxpProtocolVersion,
      'message_id': messageId,
      'from': 'vscode.host',
      'kind': kind,
      'payload': payload,
    },
  };

  /// The envelopes the bridge posted, in order.
  List<CxpEnvelope> posted() => [
    for (final frame in transport.posted)
      CxpEnvelope.fromJson(frame['envelope']! as Map<String, Object?>),
  ];

  test('a pick request names a mode and an id, and no path', () async {
    final pending = bridge.requestStemsSources(folder: true);
    final request = posted().single;
    expect(request.kind, kHostBridgeStemsPickSourcesKind);
    expect(request.payload.keys.toSet(), {'request_id', 'mode'});
    expect(request.payload['mode'], 'folder');

    await bridge.handleFrame(
      frameOf(kHostBridgeStemsPickSourcesResultKind, {
        'request_id': request.payload['request_id'],
        'outcome': 'picked',
        'sources': [
          {'path': '/w/top.v', 'text': 'module top; endmodule'},
        ],
      }),
    );
    final result = await pending;
    expect(result.outcome, HostBridgeStemsOutcome.done);
    expect(result.sources.single.path, '/w/top.v');
  });

  test('a save request carries the text and a suggested name', () async {
    final pending = bridge.requestStemsSave(
      suggestedName: 'top.stems',
      text: '++ scope top /w/top.v 1\n',
    );
    final request = posted().single;
    expect(request.kind, kHostBridgeStemsSaveKind);
    expect(request.payload['suggested_name'], 'top.stems');
    await bridge.handleFrame(
      frameOf(kHostBridgeStemsSaveResultKind, {
        'request_id': request.payload['request_id'],
        'outcome': 'saved',
        'path': '/w/top.stems',
      }),
    );
    expect((await pending).path, '/w/top.stems');
  });

  test('two outstanding requests are answered by id, in any order', () async {
    final first = bridge.requestStemsSources(folder: false);
    final second = bridge.requestStemsSources(folder: false);
    final ids = [for (final e in posted()) e.payload['request_id']];
    expect(ids.toSet(), hasLength(2));

    await bridge.handleFrame(
      frameOf(kHostBridgeStemsPickSourcesResultKind, {
        'request_id': ids[1],
        'outcome': 'cancelled',
      }),
    );
    await bridge.handleFrame(
      frameOf(kHostBridgeStemsPickSourcesResultKind, {
        'request_id': ids[0],
        'outcome': 'picked',
        'sources': <Object?>[],
      }),
    );
    expect((await first).outcome, HostBridgeStemsOutcome.done);
    expect((await second).outcome, HostBridgeStemsOutcome.cancelled);
  });

  group('refusals', () {
    test('an answer to an id this bridge never issued is refused', () async {
      await bridge.handleFrame(
        frameOf(
          kHostBridgeStemsPickSourcesResultKind,
          {
            'request_id': 'stems-999',
            'outcome': 'picked',
            'sources': [
              {'path': '/etc/passwd', 'text': 'root'},
            ],
          },
          messageId: 'h-unknown',
        ),
      );
      final error = posted().single;
      expect(error.kind, CxpMessageKind.errorResponse);
      expect(error.payload['in_reply_to'], 'h-unknown');
      expect(error.payload['code'], CxpErrorCode.malformedPayload);
    });

    test('an answer is used once; a replay of it is refused', () async {
      final pending = bridge.requestStemsSave(
        suggestedName: 'a.stems',
        text: '',
      );
      final id = posted().single.payload['request_id'];
      final answer = frameOf(kHostBridgeStemsSaveResultKind, {
        'request_id': id,
        'outcome': 'cancelled',
      });
      await bridge.handleFrame(answer);
      await pending;
      await bridge.handleFrame(answer);
      expect(posted().last.kind, CxpMessageKind.errorResponse);
    });

    test('an answer of the wrong kind does not complete the request', () async {
      var completed = false;
      final pending = bridge.requestStemsSources(folder: false).then((r) {
        completed = true;
        return r;
      });
      final id = posted().single.payload['request_id'];
      await bridge.handleFrame(
        frameOf(kHostBridgeStemsSaveResultKind, {
          'request_id': id,
          'outcome': 'saved',
          'path': '/w/x.stems',
        }),
      );
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      expect(posted().last.kind, CxpMessageKind.errorResponse);

      // The right answer still lands.
      await bridge.handleFrame(
        frameOf(kHostBridgeStemsPickSourcesResultKind, {
          'request_id': id,
          'outcome': 'cancelled',
        }),
      );
      expect((await pending).outcome, HostBridgeStemsOutcome.cancelled);
    });

    test('an oversize pick reaches the dialog as a stated refusal', () async {
      final pending = bridge.requestStemsSources(folder: true);
      final id = posted().single.payload['request_id'];
      await bridge.handleFrame(
        frameOf(kHostBridgeStemsPickSourcesResultKind, {
          'request_id': id,
          'outcome': 'picked',
          'sources': List.filled(kHostBridgeMaxStemsSourceFiles + 1, {
            'path': '/a.v',
            'text': '',
          }),
        }),
      );
      final result = await pending;
      expect(result.outcome, HostBridgeStemsOutcome.refused);
      expect(result.reason, kHostBridgeStemsReasonTooManyFiles);
    });

    test(
      'stems text over the save cap is refused before anything is posted',
      () async {
        final result = await bridge.requestStemsSave(
          suggestedName: 'big.stems',
          text: 'x' * (kHostBridgeMaxStemsSaveBytes + 1),
        );
        expect(result.reason, kHostBridgeStemsReasonTooLarge);
        expect(transport.posted, isEmpty);
      },
    );

    test(
      'with no host on the other end a request is refused at once',
      () async {
        for (final channel in [
          FakeHostBridgeTransport(hostKind: EditorHostKind.none),
          FakeHostBridgeTransport(canPost: false),
        ]) {
          final unhosted = makeBridge(channel);
          addTearDown(unhosted.dispose);
          final pick = await unhosted.requestStemsSources(folder: false);
          final save = await unhosted.requestStemsSave(
            suggestedName: 'a.stems',
            text: '',
          );
          expect(pick.reason, kHostBridgeStemsReasonUnavailable);
          expect(save.reason, kHostBridgeStemsReasonUnavailable);
          expect(channel.posted, isEmpty);
        }
      },
    );

    test('dispose refuses every outstanding request', () async {
      final pick = bridge.requestStemsSources(folder: false);
      final save = bridge.requestStemsSave(suggestedName: 'a.stems', text: '');
      bridge.dispose();
      expect((await pick).reason, kHostBridgeStemsReasonUnavailable);
      expect((await save).reason, kHostBridgeStemsReasonUnavailable);
    });
  });

  test(
    'the open-dialog push is recorded for the viewer, unacknowledged',
    () async {
      expect(container.read(editorHostStemsDialogRequestsProvider), 0);
      await bridge.handleFrame(frameOf(kHostBridgeStemsOpenDialogKind, {}));
      await bridge.handleFrame(frameOf(kHostBridgeStemsOpenDialogKind, {}));
      // Two requests are two changes, so a second command opens the dialog
      // again after the first was closed.
      expect(container.read(editorHostStemsDialogRequestsProvider), 2);
      expect(transport.posted, isEmpty);
    },
  );
}
