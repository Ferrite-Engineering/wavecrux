// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Static guard: `scripts/build_android.sh` cross-compiles libwellen_ffi.so with
// the NDK that `android/app/build.gradle.kts` pins as `ndkVersion`, not with
// whichever NDK is newest in the SDK. Gradle builds the app with the pin, so a
// newer NDK on the build machine used to compile the Rust library with a
// different compiler than the rest of the APK.
//
// The script's `BUILD_ANDROID_RESOLVE_NDK_ONLY` hook stops it right after the
// NDK is chosen, so these tests run the real discovery against a synthetic SDK
// tree without needing Rust or an NDK.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _script = 'scripts/build_android.sh';
const _pin = '28.2.13676358';
const _newer = '29.0.14206865';

void main() {
  group(
    _script,
    skip: Platform.isWindows
        ? 'the Android build runs on macOS and Linux; bash is not assumed here'
        : false,
    () {
      late Directory tmp;

      setUp(() => tmp = Directory.systemTemp.createTempSync('ndk_pin_'));
      tearDown(() => tmp.deleteSync(recursive: true));

      /// A pin file declaring [version] (with a decoy comment and a leading
      /// indent, as the real file has).
      String pinFile(String version) {
        final file = File(p.join(tmp.path, 'build.gradle.kts'))
          ..writeAsStringSync('''
android {
    // ndkVersion = "1.0.0" in a comment is not the pin.
    ndkVersion = "$version"
}
''');
        return file.path;
      }

      /// An SDK tree with one `ndk/<version>` directory per entry, each with a
      /// `source.properties` naming its own revision.
      String sdk(List<String> versions) {
        final root = p.join(tmp.path, 'sdk');
        for (final v in versions) {
          final dir = Directory(p.join(root, 'ndk', v))
            ..createSync(recursive: true);
          File(
            p.join(dir.path, 'source.properties'),
          ).writeAsStringSync('Pkg.Desc = Android NDK\nPkg.Revision = $v\n');
        }
        Directory(root).createSync(recursive: true);
        return root;
      }

      Future<ProcessResult> resolve({
        required String sdkRoot,
        required String pin,
        String? ndkHome,
      }) => Process.run(
        'bash',
        [_script],
        environment: {
          'ANDROID_HOME': sdkRoot,
          'NDK_PIN_GRADLE': pin,
          'BUILD_ANDROID_RESOLVE_NDK_ONLY': '1',
          'ANDROID_NDK_HOME': ?ndkHome,
        },
        includeParentEnvironment: false,
      );

      test(
        'chooses the pinned NDK although a newer one is installed',
        () async {
          final root = sdk([_pin, _newer]);
          final result = await resolve(sdkRoot: root, pin: pinFile(_pin));
          expect(result.exitCode, 0, reason: '${result.stderr}');
          expect(
            '${result.stdout}',
            contains('NDK:     ${p.join(root, 'ndk', _pin)}'),
          );
          expect('${result.stdout}', isNot(contains(_newer)));
        },
      );

      test(
        'names the SDK Manager path when the pinned NDK is missing',
        () async {
          final result = await resolve(
            sdkRoot: sdk([_newer]),
            pin: pinFile(_pin),
          );
          expect(result.exitCode, 1);
          final out = '${result.stdout}';
          expect(out, contains(_pin));
          expect(out, contains('SDK Manager'));
          expect(out, isNot(contains('NDK:     ')));
        },
      );

      test('fails clearly when the pin file has no ndkVersion', () async {
        final file = File(p.join(tmp.path, 'empty.gradle.kts'))
          ..writeAsStringSync('android { }\n');
        final result = await resolve(
          sdkRoot: sdk([_pin]),
          pin: file.path,
        );
        expect(result.exitCode, 1);
        expect('${result.stdout}', contains('ndkVersion'));
      });

      test('ANDROID_NDK_HOME wins, silently when it matches the pin', () async {
        final root = sdk([_pin, _newer]);
        final home = p.join(root, 'ndk', _pin);
        final result = await resolve(
          sdkRoot: root,
          pin: pinFile(_pin),
          ndkHome: home,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect('${result.stdout}', contains('NDK:     $home'));
        expect('${result.stderr}', isNot(contains('WARNING')));
      });

      test('ANDROID_NDK_HOME wins, with a warning when it differs', () async {
        final root = sdk([_pin, _newer]);
        final home = p.join(root, 'ndk', _newer);
        final result = await resolve(
          sdkRoot: root,
          pin: pinFile(_pin),
          ndkHome: home,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect('${result.stdout}', contains('NDK:     $home'));
        expect('${result.stderr}', contains('WARNING'));
        expect('${result.stderr}', contains(_newer));
        expect('${result.stderr}', contains(_pin));
      });

      test(
        'ANDROID_NDK_HOME without source.properties warns of an unknown '
        'revision and still resolves',
        () async {
          final root = sdk([_pin]);
          final home = Directory(p.join(tmp.path, 'bare_ndk'))..createSync();
          final result = await resolve(
            sdkRoot: root,
            pin: pinFile(_pin),
            ndkHome: home.path,
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
          expect('${result.stdout}', contains('NDK:     ${home.path}'));
          expect('${result.stderr}', contains('WARNING'));
          expect('${result.stderr}', contains('unknown revision'));
        },
      );

      test('reads this checkout: the real pin is one it can name', () async {
        final gradle = File('android/app/build.gradle.kts').readAsStringSync();
        final pin = RegExp(
          r'^\s*ndkVersion\s*=\s*"([^"]+)"',
          multiLine: true,
        ).firstMatch(gradle)?.group(1);
        expect(pin, isNotNull, reason: 'build.gradle.kts lost its ndkVersion.');
        final root = sdk([pin!, _newer]);
        final result = await Process.run(
          'bash',
          [_script],
          environment: {
            'ANDROID_HOME': root,
            'BUILD_ANDROID_RESOLVE_NDK_ONLY': '1',
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect('${result.stdout}', contains(p.join(root, 'ndk', pin)));
      });
    },
  );
}
