// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// generate_ffi_bindings.dart: regenerate the committed `dart:ffi` bindings
// with ffigen, one generator per C header:
//
//   native/wellen_ffi/wellen_ffi.h
//       -> lib/native/bindings/wellen_ffi_bindings.g.dart
//   include/wavecrux_decoder.h
//       -> lib/services/decoders/ffi/decoder_abi_bindings.g.dart
//
// Run after changing either header, or after bumping ffigen:
//
//   dart run tool/generate_ffi_bindings.dart
//
// Prerequisite: libclang. ffigen finds it in its default locations (on macOS
// the Xcode Command Line Tools or Homebrew's llvm).
//
// A symbol is bound only when a pattern below names it. `native/lxt2fst` has
// no generator: `lxt2fst_bindings.dart` is written by hand.

import 'dart:io';

import 'package:ffigen/ffigen.dart';

Future<void> main() async {
  // Resolved against this script, so it runs from any working directory.
  final root = Platform.script.resolve('../');
  await _wellenFfi(root).generate();
  await _decoderAbi(root).generate();
}

/// The bindings for the `wellen_ffi` Rust crate.
FfiGenerator _wellenFfi(Uri root) => _generator(
  root,
  header: 'native/wellen_ffi/wellen_ffi.h',
  output: 'lib/native/bindings/wellen_ffi_bindings.g.dart',
  className: 'WellenFfi',
  description:
      'Auto-generated Dart FFI bindings for the wellen_ffi Rust crate. '
      'Re-generate with: dart run tool/generate_ffi_bindings.dart\n',
  preamble:
      '// Copyright 2026 Ferrite Engineering LLC\n'
      '// SPDX-License-Identifier: Apache-2.0\n\n',
  functions: 'wellen_.*',
  structs: 'WellenHandle',
  // The WELLEN_SCOPE_* / WELLEN_VAR_* / WELLEN_DIR_* #define constants.
  macros: 'WELLEN_.*',
  typedefs: 'WellenHandle',
);

/// The bindings for the user-contributed decoder plugin C ABI.
FfiGenerator _decoderAbi(Uri root) => _generator(
  root,
  header: 'include/wavecrux_decoder.h',
  output: 'lib/services/decoders/ffi/decoder_abi_bindings.g.dart',
  className: 'WavecruxDecoderAbi',
  description:
      'Auto-generated Dart FFI bindings for the user-contributed decoder '
      'plugin C ABI declared in `include/wavecrux_decoder.h`. '
      'Re-generate with: dart run tool/generate_ffi_bindings.dart\n',
  functions: 'wavecrux_decoder_.*',
  structs:
      'WcSample|WcTransaction|WcValue|WcRecord|WcDecoderStreams|WcDecoderDef',
  // The WAVECRUX_DECODER_* / WC_DECODER_* #define constants.
  macros: 'WAVECRUX_DECODER_.*|WC_DECODER_.*|WC_VALUE_.*|WC_RECORD_.*',
  typedefs:
      'WcDecoderHandle|WcDecoderCreateFn|WcDecoderFeedFn|WcDecoderFlushFn|'
      'WcDecoderDestroyFn|WcDecoderDrainRecordsFn|WcDecoderFeedRecordFn|'
      'WcSample|WcTransaction|WcValue|WcRecord|WcDecoderStreams|WcDecoderDef',
);

/// A generator for one header: a `DynamicLibrary` wrapper class holding the
/// declarations of that header alone whose whole names match the patterns.
FfiGenerator _generator(
  Uri root, {
  required String header,
  required String output,
  required String className,
  required String description,
  required String functions,
  required String structs,
  required String macros,
  required String typedefs,
  String preamble = '',
}) {
  final entry = root.resolve(header);
  bool Function(String) matching(String pattern) {
    final expression = RegExp('^(?:$pattern)\$');
    return expression.hasMatch;
  }

  final isFunction = matching(functions);
  final isStruct = matching(structs);
  final isMacro = matching(macros);
  final isTypedef = matching(typedefs);
  return FfiGenerator(
    input: Input(
      entryPoints: [entry],
      include: (uri) => uri.toFilePath() == entry.toFilePath(),
    ),
    output: Output(
      dart: DartOutput(path: root.resolve(output)),
      preamble: preamble,
      style: DynamicLibraryBindings(
        wrapperName: className,
        wrapperDocComment: description,
      ),
    ),
    visitors: [
      Visitor(
        func: (node) => node.isIncluded = isFunction(node.originalName),
        struct: (node) => node.isIncluded = isStruct(node.originalName),
        macroConstant: (node) => node.isIncluded = isMacro(node.originalName),
        typealias: (node) => node.isIncluded = isTypedef(node.originalName)
            ? TypealiasInclude.ifUsed
            : TypealiasInclude.never,
      ),
    ],
  );
}
