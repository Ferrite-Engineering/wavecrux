// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_workspace/crux_workspace.dart';

/// An iOS app container's `Documents` folder and what follows it:
/// `…/Data/Application/<container UUID>/Documents[/<rest>]`, the shape on a
/// device (`/var/mobile/Containers/…`) and on the simulator
/// (`…/CoreSimulator/Devices/<device>/data/Containers/…`).
final RegExp _kContainerDocuments = RegExp(
  '^(.*/Data/Application/)'
  '([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-'
  '[0-9A-Fa-f]{12})'
  r'/Documents(/.*)?$',
);

/// [stored], a path inside an iOS app container's `Documents` folder, moved
/// onto [currentDocumentsDir], the `Documents` folder of the container the
/// app runs in now; null when there is nothing to move.
///
/// iOS can give an app a new container (`…/Data/Application/<UUID>/`) when
/// it is updated or reinstalled. A file the app copied into its own
/// `Documents` (an `Inbox` or `SharedImports` copy of a file opened from
/// another app) moves with it, but an absolute path stored before the move
/// still names the old container.
///
/// Returns `<currentDocumentsDir>/<rest>` when [stored] is
/// `…/Data/Application/<old UUID>/Documents/<rest>` and
/// [currentDocumentsDir] is the `Documents` folder of a container with
/// another UUID. Returns null for a path in the current container, a path
/// in a container but outside its `Documents`, the `Documents` folder
/// itself, any path that is not in an iOS container (a macOS, Windows, Linux
/// or Android path), and when [currentDocumentsDir] is not a container's
/// `Documents` folder. Pure: it reads no file system.
String? rebaseSandboxPath(String stored, String currentDocumentsDir) {
  final old = _kContainerDocuments.firstMatch(stored);
  final now = _kContainerDocuments.firstMatch(currentDocumentsDir);
  if (old == null || now == null) return null;
  // The current folder is the Documents folder itself, nothing below it.
  if (now.group(3) != null && now.group(3) != '/') return null;
  final rest = old.group(3);
  if (rest == null || rest == '/') return null;
  if (old.group(2)!.toUpperCase() == now.group(2)!.toUpperCase()) return null;
  final base = currentDocumentsDir.endsWith('/')
      ? currentDocumentsDir.substring(0, currentDocumentsDir.length - 1)
      : currentDocumentsDir;
  return '$base$rest';
}

/// A Recent list store that moves entries stranded in an old iOS app
/// container onto the current one when the list is read, and saves the
/// moved list, so Recent Files keeps the traces the app had copied into its
/// `Documents` after an update or a reinstall instead of dropping them as
/// missing.
///
/// An entry is moved only when it is missing and the moved path is there
/// ([rebaseSandboxPath]). Every other entry is kept as it is, so a file
/// outside the sandbox keeps its path, and with it its security-scoped
/// bookmark. [documentsDir] answers the current `Documents` folder, or null
/// where there are no containers to move between (every platform but iOS):
/// the list is then read unchanged.
class SandboxRebasingRecentStore implements CruxRecentStore {
  /// Wraps [inner].
  SandboxRebasingRecentStore(
    this._inner, {
    required Future<String?> Function() documentsDir,
    CruxRecentEntryExists exists = cruxRecentEntryExists,
    String? Function(String stored, String currentDocumentsDir) rebase =
        rebaseSandboxPath,
  }) : _documentsDir = documentsDir,
       _exists = exists,
       _rebase = rebase;

  final CruxRecentStore _inner;
  final Future<String?> Function() _documentsDir;
  final CruxRecentEntryExists _exists;
  final String? Function(String, String) _rebase;

  @override
  Future<List<String>> load() async {
    final entries = await _inner.load();
    String? documents;
    try {
      documents = await _documentsDir();
    } on Object {
      // No documents folder to ask about: read the list as it is stored.
      documents = null;
    }
    if (documents == null || entries.isEmpty) return entries;
    var moved = false;
    final out = <String>[];
    for (final entry in entries) {
      var path = entry;
      if (!_exists(entry)) {
        final rebased = _rebase(entry, documents);
        if (rebased != null && _exists(rebased)) {
          path = rebased;
          moved = true;
        }
      }
      // A moved entry can meet the same file opened again since the move.
      if (!out.contains(path)) out.add(path);
    }
    if (!moved) return entries;
    try {
      await _inner.save(out);
    } on Object {
      // The list is still right for this run; the next read moves it again.
    }
    return List<String>.unmodifiable(out);
  }

  @override
  Future<void> save(List<String> entries) => _inner.save(entries);
}
