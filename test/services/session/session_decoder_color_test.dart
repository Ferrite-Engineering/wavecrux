// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A decoder row's own color in the `.wavecrux` session: written as the
// entry's `color` in the ARGB integer form a signal entry's `color` takes,
// read back, omitted when the row has none, and absent from every session
// written before decoder rows had one.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/domain/models/session_state.dart';
import 'package:wavecrux/services/session/session_service.dart';

const _service = SessionService();

Future<T> _withTempDir<T>(Future<T> Function(Directory dir) fn) async {
  final dir = await Directory.systemTemp.createTemp('wavecrux_dec_color_');
  try {
    return await fn(dir);
  } finally {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException catch (_) {}
  }
}

void main() {
  const tx = PersistedDecoder(
    decoderId: 'uart',
    instanceNumber: 1,
    config: DecoderConfig(signalBindings: {'tx': 'top.tx'}),
    argbColor: 0xFFFF8800,
  );
  const rx = PersistedDecoder(
    decoderId: 'uart',
    instanceNumber: 2,
    config: DecoderConfig(signalBindings: {'rx': 'top.rx'}),
  );

  test('a decoder row color survives save and load, and the row without one '
      'comes back without one', () async {
    await _withTempDir((dir) async {
      final path = '${dir.path}/s.wavecrux';
      await _service.saveSession(
        const SessionState(decoders: [tx, rx]),
        path,
      );
      final loaded = await _service.loadSession(path);
      expect(loaded.decoders, [tx, rx]);
      expect(loaded.decoders[0].argbColor, 0xFFFF8800);
      expect(loaded.decoders[1].argbColor, isNull);
    });
  });

  test('on disk it is the entry\'s "color", the signal entry\'s form, and '
      'only on the row that has one', () async {
    await _withTempDir((dir) async {
      final path = '${dir.path}/s.wavecrux';
      await _service.saveSession(
        const SessionState(decoders: [tx, rx]),
        path,
      );
      final json =
          jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
      final entries = (json['decoders']! as List).cast<Map<String, Object?>>();
      // 0xFFFF8800 as JSON: the integer a signal entry's "color" is written
      // as for the same color.
      expect(entries[0]['color'], 4294936576);
      expect(entries[1].containsKey('color'), isFalse);
    });
  });

  test('a session written before decoder rows had a color loads with none, '
      'and saves again unchanged', () async {
    await _withTempDir((dir) async {
      final legacy = File('${dir.path}/legacy.wavecrux');
      final legacyDecoders = [
        {
          'decoderId': 'uart',
          'instanceNumber': 1,
          'config': {
            'bindings': {'tx': 'top.tx'},
            'parameters': <String, Object?>{},
          },
        },
      ];
      await legacy.writeAsString(
        jsonEncode({
          'version': 4,
          'signals': <Object?>[],
          'decoders': legacyDecoders,
        }),
      );
      final loaded = await _service.loadSession(legacy.path);
      expect(loaded.decoders.single.decoderId, 'uart');
      expect(loaded.decoders.single.argbColor, isNull);

      final resaved = '${dir.path}/resaved.wavecrux';
      await _service.saveSession(loaded, resaved);
      final json =
          jsonDecode(await File(resaved).readAsString())
              as Map<String, Object?>;
      final entry = (json['decoders']! as List).single as Map<String, Object?>;
      expect(entry.containsKey('color'), isFalse);
    });
  });
}
