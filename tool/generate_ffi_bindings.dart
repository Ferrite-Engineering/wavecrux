// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// generate_ffi_bindings.dart: regenerate the committed `dart:ffi` bindings
// with ffigen, one run per config file at the repository root:
//
//   ffigen.yaml         native/wellen_ffi/wellen_ffi.h
//   ffigen_decoder.yaml include/wavecrux_decoder.h
//
// Run after changing either header, or after bumping ffigen:
//
//   dart run tool/generate_ffi_bindings.dart
//
// Prerequisite: libclang. Each config's `llvm-path` lists where ffigen looks
// (the Xcode Command Line Tools, then Homebrew's llvm).
//
// `native/lxt2fst` has no config: `lxt2fst_bindings.dart` is written by hand.
//
// ignore_for_file: avoid_print

import 'dart:io';

const _configs = ['ffigen.yaml', 'ffigen_decoder.yaml'];

Future<void> main() async {
  // ffigen resolves the configs' header and output paths against the working
  // directory, so run it from the package root wherever the caller stands.
  final root = File.fromUri(Platform.script).parent.parent.path;
  for (final config in _configs) {
    print('ffigen --config $config');
    final ffigen = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'ffigen', '--config', config],
      workingDirectory: root,
      mode: ProcessStartMode.inheritStdio,
    );
    final code = await ffigen.exitCode;
    if (code != 0) {
      stderr.writeln('ffigen failed for $config (exit $code).');
      exitCode = code;
      return;
    }
  }
}
