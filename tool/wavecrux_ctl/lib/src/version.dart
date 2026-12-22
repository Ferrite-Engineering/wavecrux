// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// `wavecrux-ctl --version`: this package's `pubspec.yaml` version without a
/// build number. A plain constant because a compiled Dart executable has no
/// pubspec to read; `test/version_test.dart` fails when the two disagree.
const String kWavecruxCtlVersion = '1.0.0';
