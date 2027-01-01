// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The stdio transport against child processes: a shell that prints a banner,
// a child that never answers, a child that exits mid-request, and, when a
// built CLI is at hand, the real
// `wavecrux serve --stdio`: a scripted session with HOME and TMPDIR pointed
// at empty directories on both sides, after which neither holds a file.
@TestOn('!windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/protocol/compression_io.dart';
import 'package:wavecrux/services/remote_backend/protocol/frames.dart';
import 'package:wavecrux/services/remote_backend/protocol/messages.dart';
import 'package:wavecrux/services/remote_backend/transport/process_stdio_transport.dart';
import 'package:wavecrux/services/waveform/wellen_provider_io.dart';

/// The built CLI: `CRUX_MCP_SERVER_BIN` (CI's cli-binary job), else a local
/// `tool/build_cli.sh` bundle, else none.
String? _serverBinary() {
  final env = Platform.environment['CRUX_MCP_SERVER_BIN'];
  if (env != null && env.isNotEmpty) return env;
  const local = 'build/cli/bundle/bin/wavecrux';
  return File(local).existsSync() ? File(local).absolute.path : null;
}

void main() {
  test('text before the preamble is reported as a banner', () async {
    await expectLater(
      ProcessStdioTransport.start([
        '/bin/sh',
        '-c',
        'echo "Last login: Thu Dec 31 on ttys001"; sleep 5',
      ]),
      throwsA(
        isA<BackendBannerException>().having(
          (e) => e.banner,
          'banner',
          contains('Last login'),
        ),
      ),
    );
  });

  test('a child that never answers times out; it is not a banner', () async {
    // An unreachable host: ssh says nothing on stdout and keeps waiting.
    await expectLater(
      ProcessStdioTransport.start([
        '/bin/sh',
        '-c',
        'echo "connecting to node7" >&2; sleep 30',
      ], preambleTimeout: const Duration(seconds: 2)),
      throwsA(
        isA<BackendTimeoutException>()
            .having((e) => e.timeout, 'timeout', const Duration(seconds: 2))
            .having((e) => e.stderr, 'stderr', ['connecting to node7']),
      ),
    );
  });

  test('a child that exits mid-request fails the request', () async {
    // The preamble, then the child waits for one frame and exits.
    final t = await ProcessStdioTransport.start([
      '/bin/sh',
      '-c',
      r"printf 'WCXB\000\001\r\n'; head -c 4 >/dev/null; echo gone >&2; exit 3",
    ]);
    final client = BackendClient(t);
    await expectLater(
      client.request(BackendOp.ping, {}),
      throwsA(
        isA<BackendDisconnectedException>().having(
          (e) => e.detail,
          'detail',
          allOf(contains('exit code 3'), contains('gone')),
        ),
      ),
    );
    expect(t.exitCode, 3);
  });

  test('a child that cannot start is a process error', () async {
    await expectLater(
      ProcessStdioTransport.start(['/nonexistent/wavecrux-server']),
      throwsA(isA<ProcessException>()),
    );
  });

  // Declared only with a built CLI, so the suite's skip count does not move
  // (CI's cli-binary job builds one and runs this file).
  final bin = _serverBinary();
  if (bin == null) return;
  group('the built server', () {
    late Directory serverHome;
    setUp(() {
      serverHome = Directory.systemTemp.createTempSync('wcx_server_');
    });
    tearDown(() => serverHome.deleteSync(recursive: true));

    // The client's side of the guarantee is structural: the client code
    // imports no file API (remote_backend_client_no_io_test.dart).
    test('a session leaves no file in the server HOME or TMPDIR', () async {
      final fixture = File('test/fixtures/fst/vector_formats.fst').absolute;
      final t = await ProcessStdioTransport.start(
        [bin, 'serve', '--stdio'],
        environment: {
          'HOME': serverHome.path,
          'TMPDIR': serverHome.path,
          'CI': 'true',
        },
      );
      final client = BackendClient(t, compression: const [RawDeflate()]);
      final hello = await client.connect();
      expect(hello.caps, containsAll([BackendOp.open, BackendOp.range]));
      final remote = RemoteWaveformDataSource(client);
      await remote.openFile(fixture.path);
      final local = WellenProvider();
      await local.openFile(fixture.path);
      final refs = [
        for (final v in local.rootScopes.expand((s) => s.variables).take(4))
          v.signalRef,
      ];
      await remote.loadSignals(refs);
      await local.loadSignals(refs);
      for (final r in refs) {
        expect(
          remote.changesInRange(r, 0, local.endTime + 1).map((c) => c.value),
          local.changesInRange(r, 0, local.endTime + 1).map((c) => c.value),
        );
      }
      await remote.tiles(refs, 2, [0]).toList();
      await remote.valuesAtAsync(refs, local.endTime ~/ 2);
      final status = await client.request(BackendOp.status, {});
      expect(status.header['files'], 1);
      await local.closeAndRelease();
      await client.close();
      expect(serverHome.listSync(recursive: true), isEmpty);
      expect(t.bytesIn, greaterThan(0));
    });

    test('serve without --stdio is a usage error', () async {
      final r = await Process.run(bin, ['serve']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('--stdio'));
    });
  });
}
