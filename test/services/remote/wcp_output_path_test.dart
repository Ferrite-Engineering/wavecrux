// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The rule for the file a WCP command writes (`wavecrux.exportImage`,
// `wavecrux.saveSession`), as a table: what may be written, and the error
// code each refusal carries. And the PNG header reader the export's reply
// takes its size from, against a header written by hand from the PNG
// specification (section 11.2.2, IHDR).

@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wavecrux/services/remote/remote_control_notifier.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('wcp_output_path_'));
  tearDown(() => dir.deleteSync(recursive: true));

  int? code(String path, {String extension = '.png', bool overwrite = false}) =>
      wcpOutputPathRefusal(
        path,
        extension: extension,
        overwrite: overwrite,
      )?.code;

  group('wcpOutputPathRefusal', () {
    test('a new file in a folder that exists may be written', () {
      expect(code(p.join(dir.path, 'view.png')), isNull);
      // The extension in any case, as the session loader reads it.
      expect(code(p.join(dir.path, 'VIEW.PNG')), isNull);
    });

    test('the CXP floor: relative, blank-edged, NUL or a network path is '
        'refused (3)', () {
      for (final path in [
        'view.png',
        ' ${p.join(dir.path, 'view.png')}',
        '${p.join(dir.path, 'view.png')} ',
        p.join(dir.path, 'a\x00.png'),
        r'\\server\share\view.png',
        '',
      ]) {
        expect(code(path), 3, reason: path);
      }
    });

    test('another extension is refused (3)', () {
      expect(code(p.join(dir.path, 'view.svg')), 3);
      expect(code(p.join(dir.path, 'view')), 3);
      expect(code(p.join(dir.path, 'view.png.txt')), 3);
    });

    test('a folder that is not there is not found (6)', () {
      expect(code(p.join(dir.path, 'missing', 'view.png')), 6);
      // A file in the folder's place is no folder either.
      File(p.join(dir.path, 'file')).writeAsStringSync('');
      expect(code(p.join(dir.path, 'file', 'view.png')), 6);
    });

    test('an existing file is refused (4) unless overwrite', () {
      final file = File(p.join(dir.path, 'old.png'))..writeAsStringSync('');
      expect(code(file.path), 4);
      expect(code(file.path, overwrite: true), isNull);
    });

    test('a folder is never written, overwrite or not (3)', () {
      final folder = Directory(p.join(dir.path, 'shots.png'))..createSync();
      expect(code(folder.path), 3);
      expect(code(folder.path, overwrite: true), 3);
    });

    test('a link to a file of the same kind is a file; a link to anything '
        'else is refused (3)', () {
      final png = File(p.join(dir.path, 'real.png'))..writeAsStringSync('');
      final notes = File(p.join(dir.path, 'notes.txt'))..writeAsStringSync('');
      final folder = Directory(p.join(dir.path, 'folder'))..createSync();
      final toPng = Link(p.join(dir.path, 'a.png'))..createSync(png.path);
      final toNotes = Link(p.join(dir.path, 'b.png'))..createSync(notes.path);
      final toFolder = Link(p.join(dir.path, 'c.png'))..createSync(folder.path);
      final dangling = Link(p.join(dir.path, 'd.png'))
        ..createSync(p.join(dir.path, 'gone.png'));

      expect(code(toPng.path), 4);
      expect(code(toPng.path, overwrite: true), isNull);
      for (final link in [toNotes, toFolder, dangling]) {
        expect(code(link.path, overwrite: true), 3, reason: link.path);
      }
    });
  });

  group('wcpPngSize', () {
    // Signature, then the IHDR chunk: length 13, "IHDR", width 0x00000320
    // (800) and height 0x000000C8 (200), big-endian.
    const header = [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x03, 0x20, 0x00, 0x00, 0x00, 0xC8,
    ];

    test('reads the width and height of the IHDR chunk', () {
      expect(wcpPngSize(header), (width: 800, height: 200));
    });

    test("is null for a header that is short or not a PNG's", () {
      expect(wcpPngSize(header.sublist(0, 23)), isNull);
      expect(wcpPngSize([0, ...header.sublist(1)]), isNull);
    });
  });
}
