// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:test/test.dart';
import 'package:wavecrux_ctl/src/client.dart';
import 'package:wavecrux_ctl/src/runner.dart';

// ── WCP mock server helpers ───────────────────────────────────────────────────

void _sendFrame(Socket socket, Map<String, dynamic> msg) {
  socket.add([...utf8.encode(jsonEncode(msg)), 0]);
}

typedef _Handler = Map<String, dynamic> Function(Map<String, dynamic> cmd);

/// Starts a WCP-conformant mock server.
///
/// On each connection: sends a server greeting, discards the client greeting,
/// then calls [handler] for each command frame and writes the result back.
Future<({ServerSocket server, List<Map<String, dynamic>> received})>
_startMockServer(_Handler handler) async {
  final received = <Map<String, dynamic>>[];
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) {
    _sendFrame(socket, {
      'type': 'greeting',
      'version': '0',
      'commands': <String>[],
    });
    final buf = <int>[];
    socket.cast<List<int>>().listen((chunk) {
      buf.addAll(chunk);
      while (true) {
        final idx = buf.indexOf(0);
        if (idx < 0) break;
        final bytes = buf.sublist(0, idx);
        buf.removeRange(0, idx + 1);
        final frame = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        if (frame['type'] == 'greeting') continue;
        received.add(frame);
        _sendFrame(socket, handler(frame));
      }
    });
  });
  return (server: server, received: received);
}

Map<String, dynamic> _wcpResponse(
  Map<String, dynamic> cmd,
  Map<String, dynamic> data,
) => {'type': 'response', 'id': cmd['id'], 'data': data};

Map<String, dynamic> _wcpError(
  Map<String, dynamic> cmd, {
  int? code,
  required String message,
}) => {'type': 'error', 'id': cmd['id'], 'code': code, 'message': message};

// ── Output capture ────────────────────────────────────────────────────────────

class _BufferSink implements IOSink {
  final StringBuffer _buf = StringBuffer();

  String get output => _buf.toString();

  @override
  void writeln([Object? obj = '']) => _buf.writeln(obj);

  @override
  void write(Object? obj) => _buf.write(obj);

  @override
  void writeAll(Iterable<dynamic> objs, [String separator = '']) {
    _buf.writeAll(objs, separator);
  }

  @override
  void writeCharCode(int charCode) => _buf.writeCharCode(charCode);

  @override
  void add(List<int> data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {}

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> get done async {}

  @override
  Encoding get encoding => utf8;

  @override
  set encoding(Encoding value) {}
}

// ── Tests ─────────────────────────────────────────────────────────────────────

void main() {
  // ── Argument parsing ──────────────────────────────────────────────────────

  group('argument parsing', () {
    test('runner has --host, --port, --json global options', () {
      final runner = WavecruxCtlRunner();
      final opts = runner.argParser.options;
      expect(opts.containsKey('host'), isTrue);
      expect(opts.containsKey('port'), isTrue);
      expect(opts.containsKey('json'), isTrue);
    });

    test('all 12 subcommands are registered', () {
      final runner = WavecruxCtlRunner();
      final names = runner.commands.keys.toSet();
      expect(
        names,
        containsAll([
          'load',
          'add',
          'remove',
          'cursor',
          'marker',
          'zoom',
          'fit',
          'signals',
          'value',
          'transitions',
          'hierarchy',
          'status',
        ]),
      );
    });

    test('transitions requires a signal path', () async {
      final runner = WavecruxCtlRunner(output: _BufferSink());
      await expectLater(
        runner.run(['transitions', '--from', '0', '--to', '10']),
        throwsA(isA<UsageException>()),
      );
    });

    test('transitions requires --from and --to', () async {
      final runner = WavecruxCtlRunner(output: _BufferSink());
      await expectLater(
        runner.run(['transitions', 'top.clk', '--from', '0']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        runner.run(['transitions', 'top.clk', '--to', '10']),
        throwsA(isA<UsageException>()),
      );
    });

    test('transitions requires integer ticks and limit', () async {
      final runner = WavecruxCtlRunner(output: _BufferSink());
      await expectLater(
        runner.run(['transitions', 'top.clk', '--from', '1ns', '--to', '10']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        runner.run([
          'transitions',
          'top.clk',
          '--from',
          '0',
          '--to',
          '10',
          '--limit',
          'many',
        ]),
        throwsA(isA<UsageException>()),
      );
    });

    test('load requires a file argument', () async {
      final runner = WavecruxCtlRunner();
      await expectLater(runner.run(['load']), throwsA(isA<UsageException>()));
    });

    test('add requires at least one path', () async {
      final runner = WavecruxCtlRunner();
      await expectLater(runner.run(['add']), throwsA(isA<UsageException>()));
    });

    test('cursor requires an integer time', () async {
      final runner = WavecruxCtlRunner(output: _BufferSink());
      await expectLater(
        runner.run(['cursor', 'notanumber']),
        throwsA(isA<UsageException>()),
      );
    });

    test('marker requires name and time', () async {
      final runner = WavecruxCtlRunner();
      await expectLater(
        runner.run(['marker', 'a']),
        throwsA(isA<UsageException>()),
      );
    });

    test('marker name must be single lowercase letter', () async {
      final runner = WavecruxCtlRunner();
      await expectLater(
        runner.run(['marker', 'AB', '1000']),
        throwsA(isA<UsageException>()),
      );
    });

    test('zoom requires a positive number', () async {
      final runner = WavecruxCtlRunner();
      await expectLater(
        runner.run(['zoom', '-5']),
        throwsA(isA<UsageException>()),
      );
    });

    test('value requires a signal path', () async {
      final runner = WavecruxCtlRunner();
      await expectLater(runner.run(['value']), throwsA(isA<UsageException>()));
    });
  });

  // ── WCP request construction ───────────────────────────────────────────────

  group('WCP request construction', () {
    test('load sends load with source path', () async {
      final mock = await _startMockServer((cmd) => _wcpResponse(cmd, {}));
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'load', '/tmp/x.vcd']);
      await mock.server.close();

      expect(mock.received, hasLength(1));
      expect(mock.received.first['command'], 'load');
      expect((mock.received.first['data'] as Map)['source'], '/tmp/x.vcd');
    });

    test('add sends add_items with paths list', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'items': [
            {'id': 1, 'path': 'top.clk'},
          ],
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'add', 'top.clk']);
      await mock.server.close();

      expect(mock.received.first['command'], 'add_items');
      expect((mock.received.first['data'] as Map)['paths'], ['top.clk']);
    });

    test('add with multiple signals sends add_items with all paths', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'items': [
            {'id': 1, 'path': 'top.clk'},
            {'id': 2, 'path': 'top.reset'},
          ],
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run([
        '--port',
        '${mock.server.port}',
        'add',
        'top.clk',
        'top.reset',
      ]);
      await mock.server.close();

      expect(mock.received.first['command'], 'add_items');
      expect((mock.received.first['data'] as Map)['paths'], [
        'top.clk',
        'top.reset',
      ]);
    });

    test('remove sends get_item_list then remove_items by id', () async {
      final mock = await _startMockServer((cmd) {
        if (cmd['command'] == 'get_item_list') {
          return _wcpResponse(cmd, {
            'items': [
              {'id': 7, 'path': 'top.clk'},
            ],
          });
        }
        return _wcpResponse(cmd, {});
      });
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'remove', 'top.clk']);
      await mock.server.close();

      expect(mock.received, hasLength(2));
      expect(mock.received[0]['command'], 'get_item_list');
      expect(mock.received[1]['command'], 'remove_items');
      expect((mock.received[1]['data'] as Map)['ids'], [7]);
    });

    test('remove unknown signal throws CliException with not found', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {'items': <dynamic>[]}),
      );
      final runner = WavecruxCtlRunner();
      await expectLater(
        runner.run(['--port', '${mock.server.port}', 'remove', 'top.unknown']),
        throwsA(
          isA<CliException>().having(
            (e) => e.message,
            'message',
            contains('not found'),
          ),
        ),
      );
      await mock.server.close();
    });

    test('cursor sends set_cursor with integer timestamp', () async {
      final mock = await _startMockServer((cmd) => _wcpResponse(cmd, {}));
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'cursor', '2500']);
      await mock.server.close();

      expect(mock.received.first['command'], 'set_cursor');
      expect((mock.received.first['data'] as Map)['timestamp'], 2500);
    });

    test('marker sends add_markers with name and time', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'items': [
            {'name': 'a', 'time': 1000},
          ],
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run([
        '--port',
        '${mock.server.port}',
        'marker',
        'a',
        '1000',
      ]);
      await mock.server.close();

      expect(mock.received.first['command'], 'add_markers');
      final markers = (mock.received.first['data'] as Map)['markers'] as List;
      expect((markers.first as Map)['name'], 'a');
      expect((markers.first as Map)['time'], 1000);
    });

    test('zoom sends set_viewport_to with integer timestamp', () async {
      final mock = await _startMockServer((cmd) => _wcpResponse(cmd, {}));
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'zoom', '5000']);
      await mock.server.close();

      expect(mock.received.first['command'], 'set_viewport_to');
      expect((mock.received.first['data'] as Map)['timestamp'], isA<int>());
    });

    test('fit sends zoom_to_fit with empty data', () async {
      final mock = await _startMockServer((cmd) => _wcpResponse(cmd, {}));
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'fit']);
      await mock.server.close();

      expect(mock.received.first['command'], 'zoom_to_fit');
      expect((mock.received.first['data'] as Map), isEmpty);
    });

    test('signals sends get_item_list', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {'items': <dynamic>[]}),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'signals']);
      await mock.server.close();

      expect(mock.received.first['command'], 'get_item_list');
    });

    test('hierarchy sends wavecrux.getHierarchy', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {'scopes': <dynamic>[]}),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'hierarchy']);
      await mock.server.close();

      expect(mock.received.first['command'], 'wavecrux.getHierarchy');
    });

    test('status sends wavecrux.getState', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'file': null,
          'is_loaded': false,
          'cursor': null,
          'ticks_per_pixel': 1.0,
          'signal_count': 0,
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'status']);
      await mock.server.close();

      expect(mock.received.first['command'], 'wavecrux.getState');
    });

    test(
      'value without time calls wavecrux.getState then wavecrux.getValueAt',
      () async {
        var callIndex = 0;
        final mock = await _startMockServer((cmd) {
          callIndex++;
          if (callIndex == 1) {
            return _wcpResponse(cmd, {
              'file': 'x.vcd',
              'is_loaded': true,
              'cursor': 750,
              'signal_count': 1,
            });
          } else {
            return _wcpResponse(cmd, {
              'signal_path': 'top.clk',
              'time': 750,
              'value': '1',
            });
          }
        });
        final out = _BufferSink();
        final runner = WavecruxCtlRunner(output: out);
        await runner.run(['--port', '${mock.server.port}', 'value', 'top.clk']);
        await mock.server.close();

        expect(mock.received, hasLength(2));
        expect(mock.received[0]['command'], 'wavecrux.getState');
        expect(mock.received[1]['command'], 'wavecrux.getValueAt');
        expect(
          (mock.received[1]['data'] as Map)['time'],
          750, // cursor time from getState
        );
        expect((mock.received[1]['data'] as Map)['signal_path'], 'top.clk');
      },
    );

    test('value with explicit time skips getState', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'signal_path': 'top.clk',
          'time': 300,
          'value': '0',
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run([
        '--port',
        '${mock.server.port}',
        'value',
        'top.clk',
        '300',
      ]);
      await mock.server.close();

      expect(mock.received, hasLength(1));
      expect(mock.received.first['command'], 'wavecrux.getValueAt');
      expect((mock.received.first['data'] as Map)['time'], 300);
    });

    test(
      'transitions sends wavecrux.getTransitionsInWindow with every path',
      () async {
        final mock = await _startMockServer(
          (cmd) => _wcpResponse(cmd, {'signals': <Object?>[]}),
        );
        final runner = WavecruxCtlRunner(output: _BufferSink());
        await runner.run([
          '--port',
          '${mock.server.port}',
          'transitions',
          'top.clk',
          'top.irq',
          '--from',
          '10',
          '--to',
          '20',
          '--limit',
          '5',
        ]);
        await mock.server.close();

        expect(
          mock.received.single['command'],
          'wavecrux.getTransitionsInWindow',
        );
        expect(mock.received.single['data'], {
          'signal_paths': ['top.clk', 'top.irq'],
          'start': 10,
          'end': 20,
          'limit': 5,
        });
      },
    );

    test(
      'transitions without --limit leaves the default to WaveCrux',
      () async {
        final mock = await _startMockServer(
          (cmd) => _wcpResponse(cmd, {'signals': <Object?>[]}),
        );
        final runner = WavecruxCtlRunner(output: _BufferSink());
        await runner.run([
          '--port',
          '${mock.server.port}',
          'transitions',
          'top.clk',
          '--from',
          '0',
          '--to',
          '40',
        ]);
        await mock.server.close();

        expect(
          (mock.received.single['data'] as Map).containsKey('limit'),
          isFalse,
        );
      },
    );
  });

  // ── Output formatting ──────────────────────────────────────────────────────

  group('output formatting', () {
    test('load prints loaded path in text mode', () async {
      final mock = await _startMockServer((cmd) => _wcpResponse(cmd, {}));
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run([
        '--port',
        '${mock.server.port}',
        'load',
        '/sim/test.fst',
      ]);
      await mock.server.close();

      expect(out.output, contains('/sim/test.fst'));
    });

    test('--json flag outputs raw JSON result', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {'loaded': true}),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run([
        '--port',
        '${mock.server.port}',
        '--json',
        'load',
        '/sim/test.fst',
      ]);
      await mock.server.close();

      final decoded = jsonDecode(out.output.trim()) as Map<String, dynamic>;
      expect(decoded['loaded'], isTrue);
    });

    test('status formats key-value output', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'file': '/a/b.vcd',
          'is_loaded': true,
          'cursor': 100,
          'ticks_per_pixel': 2.0,
          'signal_count': 2,
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'status']);
      await mock.server.close();

      expect(out.output, contains('/a/b.vcd'));
      expect(out.output, contains('100 ticks'));
      expect(out.output, contains('2'));
    });

    test('transitions prints each change and where to go on', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'window': {'start': 10, 'end': 20},
          'limit': 1,
          'truncated': true,
          'same_tick_split': <String>[],
          'signals': [
            {
              'signal': 'top.irq',
              'valueAtStart': '0',
              'transitionCount': 2,
              'returned': 1,
              'truncated': true,
              'transitions': [
                {'time': 12, 'value': '1'},
              ],
              'next_from': 13,
            },
          ],
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run([
        '--port',
        '${mock.server.port}',
        'transitions',
        'top.irq',
        '--from',
        '10',
        '--to',
        '20',
        '--limit',
        '1',
      ]);
      await mock.server.close();

      expect(
        out.output,
        'top.irq (at start: 0)\n'
        '  12  1\n'
        '  1 of 2; more from tick 13\n',
      );
    });

    test('signals formats as ID/PATH table', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {
          'items': [
            {'id': 1, 'path': 'top.cpu.clk'},
          ],
        }),
      );
      final out = _BufferSink();
      final runner = WavecruxCtlRunner(output: out);
      await runner.run(['--port', '${mock.server.port}', 'signals']);
      await mock.server.close();

      expect(out.output, contains('top.cpu.clk'));
      expect(out.output, contains('1'));
    });
  });

  // ── Error handling ─────────────────────────────────────────────────────────

  group('error handling', () {
    test(
      'connection refused throws CliException with helpful message',
      () async {
        final runner = WavecruxCtlRunner();
        await expectLater(
          runner.run(['--port', '19998', 'status']),
          throwsA(
            isA<CliException>().having(
              (e) => e.message,
              'message',
              contains('Is WaveCrux running with Remote Control enabled?'),
            ),
          ),
        );
      },
    );

    test('WCP error response throws CliException', () async {
      final mock = await _startMockServer(
        (cmd) =>
            _wcpError(cmd, code: -32603, message: 'No waveform file loaded'),
      );
      final runner = WavecruxCtlRunner();
      await expectLater(
        runner.run(['--port', '${mock.server.port}', 'signals']),
        throwsA(
          isA<CliException>().having(
            (e) => e.message,
            'message',
            contains('No waveform file loaded'),
          ),
        ),
      );
      await mock.server.close();
    });
  });

  // ── Decoders ───────────────────────────────────────────────────────────────

  group('decoders', () {
    Future<(List<Map<String, dynamic>>, String)> run(
      List<String> args,
      Map<String, dynamic> reply,
    ) async {
      final mock = await _startMockServer((cmd) => _wcpResponse(cmd, reply));
      final out = _BufferSink();
      await WavecruxCtlRunner(
        output: out,
      ).run(['--port', '${mock.server.port}', ...args]);
      await mock.server.close();
      return (mock.received, out.output);
    }

    test('the decoder commands are registered', () {
      expect(
        WavecruxCtlRunner().commands.keys,
        containsAll([
          'decoders',
          'decoder-add',
          'decoder-config',
          'decoder-remove',
          'transactions',
        ]),
      );
    });

    test('decoders sends wavecrux.listDecoders and lists both', () async {
      final (received, out) = await run(
        ['decoders'],
        {
          'instances': [
            {
              'instance': 'decoder_0',
              'label': 'UART #1',
              'transaction_count': 3,
              'withheld': false,
            },
          ],
          'available': [
            {'decoder': 'uart', 'name': 'UART'},
          ],
        },
      );
      expect(received.single['command'], 'wavecrux.listDecoders');
      expect(
        out,
        'decoder_0  UART #1  3 transaction(s)\n'
        'Available:\n'
        '  uart  UART\n',
      );
    });

    test('decoder-add sends the bindings, parameters and prefix', () async {
      final (received, out) = await run(
        [
          'decoder-add',
          'uart',
          '--bind',
          'tx=tb.tx',
          '--param',
          'baud_rate=1000000',
          '--param',
          'parity=none',
          '--prefix',
          'u0_',
        ],
        {
          'added': true,
          'instance': 'decoder_0',
          'label': 'UART #1',
          'transaction_count': 3,
          'bindings': [
            {'name': 'tx', 'signal': 'tb.tx', 'how': 'given'},
            {'name': 'clk', 'signal': null, 'how': null},
          ],
          'missing': <String>[],
        },
      );
      expect(received.single['command'], 'wavecrux.addDecoder');
      expect(received.single['data'], {
        'decoder': 'uart',
        'bindings': {'tx': 'tb.tx'},
        'parameters': {'baud_rate': '1000000', 'parity': 'none'},
        'prefix': 'u0_',
      });
      expect(
        out,
        'decoder_0  UART #1  3 transaction(s)\n'
        '  tx = tb.tx  (given)\n'
        '  clk = -\n',
      );
    });

    test('decoder-add --no-auto-bind turns auto-bind off', () async {
      final (received, out) = await run(
        ['decoder-add', 'uart', '--no-auto-bind'],
        {
          'added': false,
          'bindings': <Object?>[],
          'missing': ['tx'],
        },
      );
      expect(received.single['data'], {'decoder': 'uart', 'auto_bind': false});
      expect(out, contains('Missing: tx'));
    });

    test('decoder-add refuses a --bind without name=value', () async {
      await expectLater(
        WavecruxCtlRunner().run(['decoder-add', 'uart', '--bind', 'tx']),
        throwsA(isA<UsageException>()),
      );
    });

    test('color --decoder sends set_item_color with the instance', () async {
      final (received, out) = await run([
        'color',
        '--decoder',
        'decoder_0',
        '#ff8800',
      ], <String, dynamic>{});
      expect(received.single['command'], 'set_item_color');
      expect(received.single['data'], {
        'instance': 'decoder_0',
        'color': '#ff8800',
      });
      expect(out, 'Colored decoder decoder_0: #ff8800\n');

      final (reset, _) = await run([
        'color',
        '--decoder',
        'decoder_0',
        'inherit',
      ], <String, dynamic>{});
      expect(reset.single['data'], {
        'instance': 'decoder_0',
        'color': 'inherit',
      });
    });

    test(
      'color on a signal path finds its item, then colors it by id',
      () async {
        final mock = await _startMockServer((cmd) {
          if (cmd['command'] == 'get_item_list') {
            return _wcpResponse(cmd, {
              'items': [
                {'id': 4, 'path': 'top.tx'},
              ],
            });
          }
          return _wcpResponse(cmd, {});
        });
        final out = _BufferSink();
        await WavecruxCtlRunner(
          output: out,
        ).run(['--port', '${mock.server.port}', 'color', 'top.tx', 'orange']);
        await mock.server.close();
        expect(
          [for (final c in mock.received) c['command']],
          ['get_item_list', 'set_item_color'],
        );
        expect(mock.received.last['data'], {'id': 4, 'color': 'orange'});
        expect(out.output, 'Colored top.tx: orange\n');
      },
    );

    test('color needs a target and a color', () async {
      for (final args in [
        ['color'],
        ['color', 'top.tx'],
        ['color', '--decoder', 'decoder_0'],
        ['color', '--decoder', 'decoder_0', 'red', 'extra'],
      ]) {
        await expectLater(
          WavecruxCtlRunner(output: _BufferSink()).run(args),
          throwsA(isA<UsageException>()),
          reason: '$args',
        );
      }
    });

    test('decoder-config and decoder-remove send the instance', () async {
      final (configured, _) = await run(
        ['decoder-config', 'decoder_0', '--param', 'baud_rate=9600'],
        {'applied': true, 'bindings': <Object?>[], 'missing': <String>[]},
      );
      expect(configured.single['command'], 'wavecrux.configureDecoder');
      expect(configured.single['data'], {
        'instance': 'decoder_0',
        'parameters': {'baud_rate': '9600'},
      });
      final (removed, out) = await run(
        ['decoder-remove', 'decoder_0'],
        {'removed': 'decoder_0'},
      );
      expect(removed.single['command'], 'wavecrux.removeDecoder');
      expect(removed.single['data'], {'instance': 'decoder_0'});
      expect(out, 'Removed: decoder_0\n');
    });

    test('decoder-add --input sends inputs by name, with or without an '
        'output, and prints one line per input', () async {
      final (received, out) = await run(
        [
          'decoder-add',
          'vendor.tlp',
          '--input',
          'tlp=decoder_0',
          '--input',
          'peer=decoder_1:tlp',
        ],
        {
          'added': true,
          'instance': 'decoder_2',
          'label': 'TLP #1',
          'transaction_count': 4,
          'bindings': <Object?>[],
          'missing': <String>[],
          'inputs': [
            {
              'input': 'tlp',
              'instance': 'decoder_0',
              'output': 'tlp',
              'how': 'given',
            },
            {
              'input': 'peer',
              'instance': 'decoder_1',
              'output': 'tlp',
              'how': 'auto',
            },
            {'input': 'extra', 'instance': null, 'output': null, 'how': null},
          ],
          'missing_inputs': <String>[],
        },
      );
      expect(received.single['data'], {
        'decoder': 'vendor.tlp',
        'inputs': {
          'tlp': 'decoder_0',
          'peer': {'instance': 'decoder_1', 'output': 'tlp'},
        },
      });
      expect(
        out,
        'decoder_2  TLP #1  4 transaction(s)\n'
        '  input tlp <- decoder_0 (tlp) [given]\n'
        '  input peer <- decoder_1 (tlp) [auto]\n'
        '  input extra <- -\n',
      );
    });

    test('decoder-config takes a bare --input as the one input, and a '
        'missing input is reported', () async {
      final (received, out) = await run(
        ['decoder-config', 'decoder_3', '--input', 'decoder_0'],
        {
          'applied': false,
          'bindings': <Object?>[],
          'missing': <String>[],
          'inputs': [
            {'input': 'parent', 'instance': null, 'output': null, 'how': null},
          ],
          'missing_inputs': ['parent'],
        },
      );
      expect(received.single['data'], {
        'instance': 'decoder_3',
        'input': 'decoder_0',
      });
      expect(out, contains('  input parent <- -\n'));
      expect(out, contains('Missing: parent'));
    });

    test('--input refuses two bare instances and an empty name', () async {
      await expectLater(
        WavecruxCtlRunner().run([
          'decoder-add',
          'x',
          '--input',
          'decoder_0',
          '--input',
          'decoder_1',
        ]),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        WavecruxCtlRunner().run(['decoder-add', 'x', '--input', '=decoder_0']),
        throwsA(isA<UsageException>()),
      );
    });

    test('decoders lists each reader input, its status, and what each '
        'decoder reads and produces', () async {
      final (_, out) = await run(
        ['decoders'],
        {
          'instances': [
            {
              'instance': 'decoder_0',
              'label': 'Producer #1',
              'transaction_count': 3,
              'withheld': false,
            },
            {
              'instance': 'decoder_1',
              'label': 'Reader #1',
              'transaction_count': 0,
              'withheld': false,
              'inputs': {
                'a': {'instance': 'decoder_0', 'output': 'out'},
                'b': null,
              },
              'input_status': 'failed',
              'input_status_input': 'a',
            },
          ],
          'available': [
            {
              'decoder': 'reader',
              'name': 'Reader',
              'inputs': [
                {'name': 'a', 'stream': 'test.counter', 'optional': false},
                {'name': 'b', 'stream': 'test.counter', 'optional': true},
              ],
              'outputs': <Object?>[],
            },
            {
              'decoder': 'producer',
              'name': 'Producer',
              'inputs': <Object?>[],
              'outputs': [
                {'name': 'out', 'stream': 'test.counter'},
              ],
            },
          ],
        },
      );
      expect(
        out,
        'decoder_0  Producer #1  3 transaction(s)\n'
        'decoder_1  Reader #1  0 transaction(s)  (input a failed)\n'
        '  input a <- decoder_0 (out)\n'
        '  input b <- -\n'
        'Available:\n'
        '  reader  Reader\n'
        '    reads a: test.counter\n'
        '    reads b: test.counter, optional\n'
        '  producer  Producer\n'
        '    produces out: test.counter\n',
      );
    });

    test('transactions sends the range and prints each one and where to go '
        'on', () async {
      final (received, out) = await run(
        [
          'transactions',
          'decoder_0',
          '--from',
          '0',
          '--to',
          '60000',
          '--limit',
          '2',
        ],
        {
          'total': 3,
          'returned': 2,
          'truncated': true,
          'same_tick_split': false,
          'next_from': 32001,
          'transactions': [
            {
              'start': 1000,
              'end': 21000,
              'label': 'UART TX: Hi',
              'is_error': false,
              'error_message': null,
            },
            {
              'start': 32000,
              'end': 42000,
              'label': 'UART TX: U',
              'is_error': true,
              'error_message': 'Framing error: stop bit low',
            },
          ],
        },
      );
      expect(received.single['command'], 'wavecrux.getTransactions');
      expect(received.single['data'], {
        'instance': 'decoder_0',
        'start': 0,
        'end': 60000,
        'limit': 2,
      });
      expect(
        out,
        '1000  21000  UART TX: Hi\n'
        '32000  42000  UART TX: U  [error: Framing error: stop bit low]\n'
        '2 of 3; more from tick 32001\n',
      );
    });

    test('transactions requires --from and --to', () async {
      await expectLater(
        WavecruxCtlRunner().run(['transactions', 'decoder_0', '--from', '0']),
        throwsA(isA<UsageException>()),
      );
    });
  });

  // ── Rows, image export, session save ───────────────────────────────────────

  group('rows, export-image and save-session', () {
    /// Runs [args] against a server whose `get_item_list` shows top.tx (4)
    /// and top.rx (5), and whose every other command answers [reply].
    Future<(List<Map<String, dynamic>>, String)> run(
      List<String> args, [
      Map<String, dynamic> reply = const {},
    ]) async {
      final mock = await _startMockServer((cmd) {
        if (cmd['command'] == 'get_item_list') {
          return _wcpResponse(cmd, {
            'items': [
              {'id': 4, 'path': 'top.tx'},
              {'id': 5, 'path': 'top.rx'},
            ],
          });
        }
        return _wcpResponse(cmd, reply);
      });
      final out = _BufferSink();
      await WavecruxCtlRunner(
        output: out,
      ).run(['--port', '${mock.server.port}', ...args]);
      await mock.server.close();
      return (
        [
          for (final c in mock.received)
            if (c['command'] != 'get_item_list') c,
        ],
        out.output,
      );
    }

    test('the commands are registered', () {
      expect(
        WavecruxCtlRunner().commands.keys,
        containsAll([
          'move',
          'rename',
          'height',
          'export-image',
          'save-session',
        ]),
      );
    });

    test('move finds each row and sends wavecrux.moveItems', () async {
      final (sent, out) = await run(['move', 'top.rx', 'top.tx', '--to', '0']);
      expect(sent.single['command'], 'wavecrux.moveItems');
      expect(sent.single['data'], {
        'ids': [5, 4],
        'index': 0,
      });
      expect(out, 'Moved 2 row(s) to 0.\n');
    });

    test('rename sends the name, and --reset sends null', () async {
      final (named, out) = await run(
        ['rename', 'top.tx', 'serial out'],
        {'id': 4, 'name': 'serial out'},
      );
      expect(named.single['command'], 'wavecrux.renameItem');
      expect(named.single['data'], {'id': 4, 'name': 'serial out'});
      expect(out, 'Renamed top.tx: serial out\n');

      final (reset, _) = await run(
        ['rename', 'top.tx', '--reset'],
        {'id': 4, 'name': 'tx'},
      );
      expect(reset.single['data'], {'id': 4, 'name': null});
    });

    test('height sends wavecrux.setItemHeight', () async {
      final (sent, out) = await run(
        ['height', 'top.rx', '48'],
        {'id': 5, 'height': 48.0},
      );
      expect(sent.single['command'], 'wavecrux.setItemHeight');
      expect(sent.single['data'], {'id': 5, 'height': 48});
      expect(out, 'Height of top.rx: 48.0\n');
    });

    test('export-image sends an absolute path and the options', () async {
      final (sent, out) = await run(
        [
          'export-image',
          'out/view.png',
          '--width',
          '1600',
          '--from',
          '100',
          '--to',
          '200',
          '--no-annotations',
          '--overwrite',
        ],
        {'path': '/abs/out/view.png', 'width': 1600, 'height': 400},
      );
      expect(sent.single['command'], 'wavecrux.exportImage');
      expect(sent.single['data'], {
        'path': File('out/view.png').absolute.path,
        'width': 1600,
        'range': {'start': 100, 'end': 200},
        'annotations': false,
        'overwrite': true,
      });
      expect(out, 'Exported: /abs/out/view.png (1600 x 400)\n');
    });

    test('export-image of the view sends only the path and a given '
        'format', () async {
      final (sent, _) = await run(
        ['export-image', '/tmp/view.img.svg', '--format', 'svg'],
        {'path': '/tmp/view.img.svg', 'width': 1200.0, 'height': 200.0},
      );
      expect(sent.single['data'], {
        'path': '/tmp/view.img.svg',
        'format': 'svg',
      });
    });

    test('save-session sends an absolute path', () async {
      final (sent, out) = await run(
        ['save-session', 'view.wavecrux'],
        {'path': '/abs/view.wavecrux'},
      );
      expect(sent.single['command'], 'wavecrux.saveSession');
      expect(sent.single['data'], {
        'path': File('view.wavecrux').absolute.path,
      });
      expect(out, 'Saved: /abs/view.wavecrux\n');
    });

    test('a signal not in the viewer is an error before anything is '
        'sent', () async {
      final mock = await _startMockServer(
        (cmd) => _wcpResponse(cmd, {'items': <Object?>[]}),
      );
      await expectLater(
        WavecruxCtlRunner(
          output: _BufferSink(),
        ).run(['--port', '${mock.server.port}', 'height', 'top.zz', '40']),
        throwsA(isA<CliException>()),
      );
      await mock.server.close();
      expect([for (final c in mock.received) c['command']], ['get_item_list']);
    });

    test('bad arguments are usage errors', () async {
      for (final args in [
        ['move', 'top.tx'],
        ['move', '--to', '0'],
        ['move', 'top.tx', '--to', 'x'],
        ['rename', 'top.tx'],
        ['rename', 'top.tx', 'a', '--reset'],
        ['height', 'top.tx'],
        ['height', 'top.tx', 'tall'],
        ['export-image'],
        ['export-image', 'a.png', '--from', '0'],
        ['export-image', 'a.png', '--width', 'wide'],
        ['export-image', 'a.png', '--format', 'gif'],
        ['save-session'],
      ]) {
        await expectLater(
          WavecruxCtlRunner(output: _BufferSink()).run(args),
          throwsA(isA<UsageException>()),
          reason: '$args',
        );
      }
    });
  });
}
