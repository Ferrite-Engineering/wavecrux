// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Static guard: every CI step that installs Rust names an exact version.
//
// `dtolnay/rust-toolchain` is pinned by commit, but that commit is the head of
// its `stable` branch, so without a `toolchain:` input it installs whatever
// stable Rust is current on the day. A new release then brings new clippy
// lints into a build nobody changed, and a red job cannot be told apart from a
// real regression. Each step outside `toolchain-canary.yml` therefore passes
// `toolchain: <major.minor.patch>` and all steps pass the same one. A
// repository with a toolchain canary keeps it on floating stable so it keeps
// warning about the next release. Dependabot keeps ignoring the action:
// moving it off the `stable` branch head would drop the default toolchain the
// canary relies on.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _action = 'dtolnay/rust-toolchain@';
const _canary = 'toolchain-canary.yml';

// Quoted or not, in any letter case: GitHub resolves `uses:` either way, so a
// step written `uses: "dtolnay/rust-toolchain@..."` must not slip past.
final _usesRe = RegExp(
  r'''^\s*(?:-\s+)?uses:\s*['"]?dtolnay/rust-toolchain@''',
  caseSensitive: false,
);
final _dashRe = RegExp(r'^(\s*)-\s');
final _toolchainRe = RegExp(r'''^\s*toolchain:\s*['"]?([^'"#\s]+)''');
final _exactRe = RegExp(r'^\d+\.\d+\.\d+$');

/// One `dtolnay/rust-toolchain` step: its workflow file, the 1-based line of
/// its `uses:` and the `toolchain:` input it passes, or null when it has none.
class _Step {
  _Step(this.file, this.line, this.toolchain);

  final String file;
  final int line;
  final String? toolchain;

  @override
  String toString() => '$file:$line (toolchain: ${toolchain ?? 'none'})';
}

/// The repository root: the nearest ancestor holding `.github/workflows`.
Directory _repoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (Directory('${dir.path}/.github/workflows').existsSync()) return dir;
    final parent = dir.parent;
    if (parent.path == dir.path) {
      fail(
        '.github/workflows was not found in ${Directory.current.path} '
        'or above.',
      );
    }
    dir = parent;
  }
}

/// The steps of [lines] that use the action. A step runs from its `- ` line
/// to the next line indented no deeper than that dash.
List<_Step> _stepsIn(String file, List<String> lines) {
  final steps = <_Step>[];
  for (var i = 0; i < lines.length; i++) {
    if (!_usesRe.hasMatch(lines[i])) continue;
    var start = i;
    while (start > 0 && !_dashRe.hasMatch(lines[start])) {
      start--;
    }
    final dash = _dashRe.firstMatch(lines[start]);
    final dashIndent = dash == null ? -1 : dash.group(1)!.length;
    var end = i + 1;
    while (end < lines.length) {
      final text = lines[end].trimLeft();
      if (text.isNotEmpty && !text.startsWith('#')) {
        if (lines[end].length - text.length <= dashIndent) break;
      }
      end++;
    }
    String? toolchain;
    for (var j = start; j < end; j++) {
      final m = _toolchainRe.firstMatch(lines[j]);
      if (m != null) toolchain = m.group(1);
    }
    steps.add(_Step(file, i + 1, toolchain));
  }
  return steps;
}

List<_Step> _allSteps(Directory root) {
  final files =
      Directory('${root.path}/.github/workflows')
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.yml') || f.path.endsWith('.yaml'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final f in files)
      ..._stepsIn(f.uri.pathSegments.last, f.readAsLinesSync()),
  ];
}

void main() {
  // The reader itself, on hand-written workflow text: the checks below are
  // only as good as its idea of which steps use the action and what they pin.
  group('the step reader', () {
    List<String?> toolchains(String yaml) => [
      for (final s in _stepsIn('w.yml', yaml.split('\n'))) s.toolchain,
    ];

    test('finds a step with no pin, quoted or not, in any case', () {
      expect(
        toolchains('''
    steps:
      - name: A
        uses: dtolnay/rust-toolchain@abc
      - name: B
        uses: "dtolnay/rust-toolchain@abc"
      - uses: 'Dtolnay/Rust-Toolchain@abc'
      - name: C
        run: cargo build
'''),
        [null, null, null],
      );
    });

    test('reads the pin of each step and no other', () {
      expect(
        toolchains('''
    steps:
      - name: A
        uses: "dtolnay/rust-toolchain@abc" # stable branch head
        with:
          targets: wasm32-unknown-unknown
          toolchain: "1.2.3"
      - name: B
        uses: dtolnay/rust-toolchain@abc
      - name: C
        uses: other/action@abc
        with:
          toolchain: 9.9.9
      - uses: dtolnay/rust-toolchain@abc
        with:
          # a comment between the inputs
          toolchain: 4.5.6
'''),
        ['1.2.3', null, '4.5.6'],
      );
    });

    test('does not count another action or a commented-out step', () {
      expect(
        toolchains('''
    steps:
      # - uses: dtolnay/rust-toolchain@abc
      - uses: actions-rust-lang/setup-rust-toolchain@abc
      - run: echo dtolnay/rust-toolchain@abc
'''),
        isEmpty,
      );
    });
  });

  late Directory root;
  late List<_Step> steps;

  setUpAll(() {
    root = _repoRoot();
    steps = _allSteps(root);
  });

  List<_Step> pinned() => steps.where((s) => s.file != _canary).toList();

  test('the workflows install Rust through the action', () {
    expect(
      pinned(),
      isNotEmpty,
      reason:
          'No $_action step was found outside $_canary, so this guard '
          'checks nothing. Update it if Rust is installed another way.',
    );
  });

  test('every step outside the canary names an exact toolchain version', () {
    final unpinned = [
      for (final s in pinned())
        if (s.toolchain == null || !_exactRe.hasMatch(s.toolchain!)) '$s',
    ];
    expect(
      unpinned,
      isEmpty,
      reason:
          'Each $_action step outside $_canary needs '
          '`toolchain: <major.minor.patch>`; without it CI installs the '
          'current stable Rust.',
    );
  });

  test('every pinned step names the same version', () {
    final versions = {for (final s in pinned()) s.toolchain};
    expect(
      versions,
      hasLength(1),
      reason: 'Move every step to one Rust version at once: $versions',
    );
  });

  test('a canary, where the repository has one, stays on floating stable', () {
    final canaryFile = File('${root.path}/.github/workflows/$_canary');
    final canary = steps.where((s) => s.file == _canary).toList();
    if (canaryFile.existsSync()) {
      expect(
        canary,
        isNotEmpty,
        reason: '$_canary installs Rust through $_action.',
      );
    }
    for (final s in canary) {
      expect(
        s.toolchain == null || s.toolchain == 'stable',
        isTrue,
        reason:
            '$s: the canary is the early warning for the next stable '
            'release and must not be pinned.',
      );
    }
  });

  test('Dependabot keeps ignoring the action', () {
    final file = File('${root.path}/.github/dependabot.yml');
    expect(file.existsSync(), isTrue, reason: '${file.path} is missing.');
    final ignored = file
        .readAsLinesSync()
        .where((line) => !line.trimLeft().startsWith('#'))
        .any(
          (line) => RegExp(
            r'''dependency-name:\s*['"]?dtolnay/rust-toolchain['"]?\s*$''',
          ).hasMatch(line.trim()),
        );
    expect(
      ignored,
      isTrue,
      reason:
          'dtolnay/rust-toolchain must stay on the ignore list in '
          '.github/dependabot.yml: its stable branch head is what the canary '
          'runs on.',
    );
  });
}
