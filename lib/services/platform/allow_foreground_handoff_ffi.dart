// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:ffi';
import 'dart:io' show Platform;

/// `ASFW_ANY`, `(DWORD)-1`: any process may set the foreground window.
const int _asfwAny = 0xFFFFFFFF;

/// Calls `AllowSetForegroundWindow(ASFW_ANY)` on Windows; nothing elsewhere.
///
/// Any process, not only the running instance, because the advert the launch
/// reads does not name the running instance's process id. Windows ends the
/// grant at the next input, and grants it at all only while this process
/// holds the foreground.
void allowRunningInstanceForeground() {
  if (!Platform.isWindows) return;
  try {
    final allow = DynamicLibrary.open('user32.dll')
        .lookupFunction<Int32 Function(Uint32), int Function(int)>(
          'AllowSetForegroundWindow',
        );
    allow(_asfwAny);
  } on Object {
    // Raising the window is a courtesy; the hand-over happens either way.
  }
}
