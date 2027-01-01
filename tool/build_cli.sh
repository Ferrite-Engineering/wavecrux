#!/usr/bin/env bash
# Copyright 2026 Ferrite Engineering LLC
# SPDX-License-Identifier: Apache-2.0

# Build the headless `wavecrux` binary: `info`, `search`, `values`,
# `transitions`, `unknowns` and `mcp`.
#
# The binary reads waveforms through the same native wellen library the app
# bundles, so the archive is the executable plus that library:
#
#   <output-dir>/bundle/bin/wavecrux        (wavecrux.exe on Windows)
#   <output-dir>/bundle/lib/libwellen_ffi.{dylib,so} (wellen_ffi.dll)
#
# `openWellenFfiLibrary` looks beside the executable and in `../lib/`, so the
# bundle runs from wherever it is unpacked. The library is taken from
# native/wellen_ffi/target/release, built there with cargo when it is missing.
#
# The build itself is crux-shared/tool/build-cli.sh, the suite's one CLI
# build (`dart build cli`, the library copied into the bundle, the binary run
# with --version and --help); its header says why `dart build cli` and not
# `dart compile exe`. That compile is also a proof that the binary's import
# closure is Flutter-free (`test/static/headless_cli_closure_test.dart`
# catches it sooner). Here: the entry point, the library and one smoke command
# that reads a waveform, so the bundled library is found and loads.
#
# Usage:
#   tool/build_cli.sh [output-dir]        # default: build/cli
set -euo pipefail

cd "$(dirname "$0")/.."

crux-shared/tool/build-cli.sh \
  --native-crate native/wellen_ffi --native-name wellen_ffi \
  --smoke "info spec/fixtures/handshake.vcd --json" \
  . bin/wavecrux.dart "${1:-build/cli}"
