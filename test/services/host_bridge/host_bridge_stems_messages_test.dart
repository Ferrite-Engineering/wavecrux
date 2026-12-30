// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_cxp/crux_cxp.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';

/// The Generate RTL Stems kinds on the editor-host bridge: what crosses, what
/// decodes, and what is refused.
///
/// Every frame here is untrusted `window.postMessage` input. The property
/// under test is that a malformed or oversize answer still reaches the dialog
/// that asked, as a stated refusal, rather than decoding to nothing and
/// leaving the dialog waiting; and that only a missing request id, which
/// leaves nothing to answer, decodes to nothing.
void main() {
  group('the wire literals', () {
    // Mirrored in crux-vscode's `packages/wavecrux/src/webview/stems-host.ts`,
    // where a test pins the same strings. A rename on one side alone fails
    // silently: the host logs an unrouted frame and the dialog never hears
    // back.
    test('kinds are pinned', () {
      expect(kHostBridgeStemsOpenDialogKind, 'crux.stems_open_dialog');
      expect(kHostBridgeStemsPickSourcesKind, 'crux.stems_pick_sources');
      expect(
        kHostBridgeStemsPickSourcesResultKind,
        'crux.stems_pick_sources_result',
      );
      expect(kHostBridgeStemsSaveKind, 'crux.stems_save');
      expect(kHostBridgeStemsSaveResultKind, 'crux.stems_save_result');
    });

    test('caps are pinned', () {
      expect(kHostBridgeMaxStemsSourceFiles, 4096);
      expect(kHostBridgeMaxStemsSourceBytes, 32 * 1024 * 1024);
      expect(kHostBridgeMaxStemsSaveBytes, 16 * 1024 * 1024);
    });

    test('refusal reasons are pinned', () {
      expect(kHostBridgeStemsReasonTooManyFiles, 'too_many_files');
      expect(kHostBridgeStemsReasonTooLarge, 'too_large');
      expect(kHostBridgeStemsReasonMalformed, 'malformed');
    });
  });

  group('round trip', () {
    test('pick request carries an id and a mode, nothing else', () {
      const files = HostBridgeStemsPickSources(requestId: 'r1', folder: false);
      const folder = HostBridgeStemsPickSources(requestId: 'r2', folder: true);
      expect(files.toJson(), {'request_id': 'r1', 'mode': 'files'});
      expect(folder.toJson(), {'request_id': 'r2', 'mode': 'folder'});
      expect(HostBridgeStemsPickSources.tryFromJson(files.toJson()), files);
      expect(HostBridgeStemsPickSources.tryFromJson(folder.toJson()), folder);
    });

    test('save request carries an id, a bare name and the text', () {
      const save = HostBridgeStemsSave(
        requestId: 'r3',
        suggestedName: 'top.stems',
        text: '++ scope top a.v 1\n',
      );
      expect(save.toJson().keys, ['request_id', 'suggested_name', 'text']);
      expect(HostBridgeStemsSave.tryFromJson(save.toJson()), save);
    });

    test('pick result: picked, cancelled, refused', () {
      const picked = HostBridgeStemsPickResult(
        requestId: 'r1',
        outcome: HostBridgeStemsOutcome.done,
        sources: [
          HostBridgeStemsSource(
            path: '/w/top.v',
            text: 'module top; endmodule',
          ),
          HostBridgeStemsSource(path: '/w/cpu.v', text: ''),
        ],
      );
      const cancelled = HostBridgeStemsPickResult(
        requestId: 'r1',
        outcome: HostBridgeStemsOutcome.cancelled,
      );
      const refused = HostBridgeStemsPickResult.refused('r1', 'too_large');
      for (final message in [picked, cancelled, refused]) {
        expect(
          HostBridgeStemsPickResult.tryFromJson(message.toJson()),
          message,
          reason: message.toString(),
        );
      }
    });

    test('save result: saved, cancelled, refused', () {
      const saved = HostBridgeStemsSaveResult(
        requestId: 's1',
        outcome: HostBridgeStemsOutcome.done,
        path: '/w/top.stems',
      );
      const cancelled = HostBridgeStemsSaveResult(
        requestId: 's1',
        outcome: HostBridgeStemsOutcome.cancelled,
      );
      const refused = HostBridgeStemsSaveResult.refused('s1', 'too_large');
      for (final message in [saved, cancelled, refused]) {
        expect(
          HostBridgeStemsSaveResult.tryFromJson(message.toJson()),
          message,
          reason: message.toString(),
        );
      }
    });

    test('the answers decode through the bridge dispatch table', () {
      expect(
        decodeHostBridgePayload(kHostBridgeStemsPickSourcesResultKind, {
          'request_id': 'r1',
          'outcome': 'cancelled',
        }),
        isA<HostBridgeStemsPickResult>(),
      );
      expect(
        decodeHostBridgePayload(kHostBridgeStemsSaveResultKind, {
          'request_id': 's1',
          'outcome': 'cancelled',
        }),
        isA<HostBridgeStemsSaveResult>(),
      );
      expect(
        decodeHostBridgePayload(kHostBridgeStemsOpenDialogKind, {}),
        isA<HostBridgeStemsOpenDialog>(),
      );
    });

    test('the requests this build sends are not decoded inbound', () {
      // A host that posted a pick or a save *down* would be asking the
      // webview to read or write a file. Undecodable, so `unknown_kind`.
      expect(
        decodeHostBridgePayload(kHostBridgeStemsPickSourcesKind, {
          'request_id': 'r1',
          'mode': 'files',
        }),
        isNull,
      );
      expect(
        decodeHostBridgePayload(kHostBridgeStemsSaveKind, {
          'request_id': 'r1',
          'suggested_name': 'a.stems',
          'text': '',
        }),
        isNull,
      );
    });
  });

  group('malformed', () {
    test('no usable request id decodes to nothing', () {
      for (final id in <Object?>[null, '', 7, 'x' * 65]) {
        expect(
          HostBridgeStemsPickResult.tryFromJson({
            'request_id': id,
            'outcome': 'cancelled',
          }),
          isNull,
          reason: '$id',
        );
        expect(
          HostBridgeStemsSaveResult.tryFromJson({
            'request_id': id,
            'outcome': 'cancelled',
          }),
          isNull,
          reason: '$id',
        );
      }
    });

    test('a 64-character id is the longest accepted', () {
      expect(
        HostBridgeStemsPickResult.tryFromJson({
          'request_id': 'x' * 64,
          'outcome': 'cancelled',
        }),
        isNotNull,
      );
    });

    const malformed = HostBridgeStemsPickResult.refused(
      'r1',
      kHostBridgeStemsReasonMalformed,
    );

    test('any other defect in a pick is a stated refusal', () {
      final cases = <String, Map<String, Object?>>{
        'unknown outcome': {'request_id': 'r1', 'outcome': 'maybe'},
        'no outcome': {'request_id': 'r1'},
        'sources not a list': {
          'request_id': 'r1',
          'outcome': 'picked',
          'sources': {'path': '/a.v', 'text': ''},
        },
        'entry not a map': {
          'request_id': 'r1',
          'outcome': 'picked',
          'sources': ['/a.v'],
        },
        'entry without text': {
          'request_id': 'r1',
          'outcome': 'picked',
          'sources': [
            {'path': '/a.v'},
          ],
        },
        'entry with empty path': {
          'request_id': 'r1',
          'outcome': 'picked',
          'sources': [
            {'path': '', 'text': 'x'},
          ],
        },
        'one bad entry among good ones': {
          'request_id': 'r1',
          'outcome': 'picked',
          'sources': [
            {'path': '/a.v', 'text': 'x'},
            {'path': 42, 'text': 'y'},
          ],
        },
        'refused with a non-string reason': {
          'request_id': 'r1',
          'outcome': 'refused',
          'reason': 3,
        },
      };
      for (final MapEntry(key: name, value: json) in cases.entries) {
        expect(
          HostBridgeStemsPickResult.tryFromJson(json),
          malformed,
          reason: name,
        );
      }
    });

    test('a save that says saved without a path is a stated refusal', () {
      for (final path in <Object?>[null, '', 9]) {
        expect(
          HostBridgeStemsSaveResult.tryFromJson({
            'request_id': 's1',
            'outcome': 'saved',
            'path': path,
          }),
          const HostBridgeStemsSaveResult.refused(
            's1',
            kHostBridgeStemsReasonMalformed,
          ),
          reason: '$path',
        );
      }
      expect(
        HostBridgeStemsSaveResult.tryFromJson({
          'request_id': 's1',
          'outcome': 'written',
        }),
        const HostBridgeStemsSaveResult.refused(
          's1',
          kHostBridgeStemsReasonMalformed,
        ),
      );
    });

    test('a path named twice keeps its first entry', () {
      final result = HostBridgeStemsPickResult.tryFromJson({
        'request_id': 'r1',
        'outcome': 'picked',
        'sources': [
          {'path': '/a.v', 'text': 'first'},
          {'path': '/a.v', 'text': 'second'},
        ],
      });
      expect(result!.sources, const [
        HostBridgeStemsSource(path: '/a.v', text: 'first'),
      ]);
    });
  });

  group('oversize', () {
    Map<String, Object?> pickOf(List<Map<String, Object?>> sources) => {
      'request_id': 'r1',
      'outcome': 'picked',
      'sources': sources,
    };

    test('exactly the file cap is accepted; one more is refused', () {
      // Small caps so the boundary is exercised without 4096 entries; the
      // production value is pinned above.
      final three = [
        for (var i = 0; i < 3; i++) {'path': '/f$i.v', 'text': ''},
      ];
      final four = [
        ...three,
        {'path': '/f3.v', 'text': ''},
      ];
      expect(
        HostBridgeStemsPickResult.tryFromJson(
          pickOf(three),
          maxFiles: 3,
        )!.sources,
        hasLength(3),
      );
      expect(
        HostBridgeStemsPickResult.tryFromJson(pickOf(four), maxFiles: 3),
        const HostBridgeStemsPickResult.refused('r1', 'too_many_files'),
      );
    });

    test('the file cap is decided before any entry is read', () {
      // Five garbage entries over a cap of four: refused as too many, not
      // as malformed, so the count check ran first.
      expect(
        HostBridgeStemsPickResult.tryFromJson(
          pickOf(List.filled(5, const <String, Object?>{'path': 1})),
          maxFiles: 4,
        ),
        const HostBridgeStemsPickResult.refused('r1', 'too_many_files'),
      );
    });

    test('exactly the byte cap is accepted; one more is refused', () {
      // 4 + 6 = 10 characters of text against a cap of 10, then of 9.
      final sources = [
        {'path': '/a.v', 'text': 'abcd'},
        {'path': '/b.v', 'text': 'efghij'},
      ];
      expect(
        HostBridgeStemsPickResult.tryFromJson(
          pickOf(sources),
          maxBytes: 10,
        )!.outcome,
        HostBridgeStemsOutcome.done,
      );
      expect(
        HostBridgeStemsPickResult.tryFromJson(pickOf(sources), maxBytes: 9),
        const HostBridgeStemsPickResult.refused('r1', 'too_large'),
      );
    });

    test('the open-dialog push decodes whatever it carries', () {
      expect(
        decodeHostBridgePayload(kHostBridgeStemsOpenDialogKind, {
          'from_a_newer_host': true,
        }),
        const HostBridgeStemsOpenDialog(),
      );
    });
  });

  test('an answer frame decodes end to end through the frame decoder', () {
    final inbound = decodeHostBridgeFrame(<String, Object?>{
      'type': kHostBridgeCxpFrameType,
      'envelope': <String, Object?>{
        'cxp_version': cxpProtocolVersion,
        'message_id': 'h1',
        'from': 'vscode.host',
        'kind': kHostBridgeStemsSaveResultKind,
        'payload': <String, Object?>{
          'request_id': 's1',
          'outcome': 'saved',
          'path': '/w/top.stems',
        },
      },
    });
    expect(
      inbound?.message,
      const HostBridgeStemsSaveResult(
        requestId: 's1',
        outcome: HostBridgeStemsOutcome.done,
        path: '/w/top.stems',
      ),
    );
  });
}
