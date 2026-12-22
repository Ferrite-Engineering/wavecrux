// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';

import 'package:crux_io/crux_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/services/remote/cxp/cxp_inbound_handlers.dart';

import '../../../helpers/platform_absolute_path.dart';

/// A CXP peer's `request_open_source` is answered once the editor command
/// returns. An editor that waits for its file to close (`code --wait`,
/// `subl -w`, `gvim -f`) never returns while it is open, so without a
/// deadline the peer never got its acknowledgement.
void main() {
  test('an editor still running at the deadline is reported as launched, '
      'and the answer comes at the deadline', () async {
    final never = Completer<ProcessResult>();
    final result = await runEditorCommand(
      'zqeditor --wait',
      platformAbsolute('/zqrtl/zqalu.sv:3:1'),
      host: const SpawnHost(windows: false),
      run: (executable, arguments) => never.future,
      deadline: const Duration(milliseconds: 20),
    ).timeout(const Duration(seconds: 5));
    expect(result.honored, isTrue);
  });

  test('the default deadline is bounded', () {
    expect(kCxpEditorLaunchDeadline, greaterThan(Duration.zero));
    expect(
      kCxpEditorLaunchDeadline,
      lessThanOrEqualTo(const Duration(seconds: 30)),
    );
  });
}
