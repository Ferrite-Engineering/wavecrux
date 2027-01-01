// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

/// Lets the running WaveCrux take the foreground from a launch that is about
/// to hand it a link, files or a request to come forward (Windows).
///
/// Windows gives the foreground only to a process the user is working with.
/// The launch the user just started may have it; the running instance, which
/// raises its window when the launch's delivery arrives, does not, so without
/// this its window would only flash on the taskbar. The launch calls
/// `AllowSetForegroundWindow(ASFW_ANY)` before it connects; Windows grants
/// the right only while the caller holds the foreground itself, and ends it at
/// the next keyboard or mouse input.
///
/// A no-op everywhere else, and behind this conditional export so `dart:ffi`
/// never reaches the web build. Never throws.
library;

export 'allow_foreground_handoff_stub.dart'
    if (dart.library.ffi) 'allow_foreground_handoff_ffi.dart';
