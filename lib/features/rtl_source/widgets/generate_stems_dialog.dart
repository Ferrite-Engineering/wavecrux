// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_settings_ui/crux_settings_ui.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/models/stems_file.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/host_bridge/editor_host_bridge.dart';
import 'package:wavecrux/services/host_bridge/host_bridge_messages.dart';
import 'package:wavecrux/services/rtl_source/stems_generator.dart';
import 'package:wavecrux/services/rtl_source/stems_writer.dart';
import 'package:wavecrux/shared/widgets/confirm_discard_changes.dart';

/// HDL source extensions the generator understands.
const List<String> kHdlSourceExtensions = [
  'v',
  'sv',
  'vh',
  'svh',
  'vhd',
  'vhdl',
];

/// What the dialog returns to its caller on success: the written stems path
/// plus a summary the caller surfaces (the caller owns the per-tab load).
@immutable
class GenerateStemsOutcome {
  const GenerateStemsOutcome({
    required this.stemsPath,
    required this.mappingCount,
    required this.topModule,
    required this.warningCount,
    this.stems = const StemsFile(),
    this.savedByHost = false,
  });

  /// Where the stems file was written. Under an editor host this is the
  /// host's path, for display only: this build cannot read it back.
  final String stemsPath;
  final int mappingCount;
  final String topModule;
  final int warningCount;

  /// The generated stems, so the caller can check them against the open
  /// waveform without reading the file it just wrote.
  final StemsFile stems;

  /// Whether the editor host wrote the file ([StemsHostIo]), in which case
  /// the host's own stems index loads it and the caller must not try to.
  final bool savedByHost;
}

/// The dialog's file reads and its save, when an editor host does them.
///
/// Under an editor host this build has no filesystem: the host shows its own
/// open and save dialogs, reads what the user picked and writes where they
/// chose. Nothing here names a path to the host. Injectable for tests.
abstract interface class StemsHostIo {
  /// Asks the host for HDL sources: individual files, or a [folder] it walks.
  Future<HostBridgeStemsPickResult> pickSources({required bool folder});

  /// Asks the host to save [text], pre-filling [suggestedName].
  Future<HostBridgeStemsSaveResult> save({
    required String suggestedName,
    required String text,
  });
}

/// [StemsHostIo] over the editor-host bridge.
class EditorHostStemsIo implements StemsHostIo {
  /// Creates the adapter over [bridge].
  const EditorHostStemsIo(this._bridge);

  final EditorHostBridge _bridge;

  @override
  Future<HostBridgeStemsPickResult> pickSources({required bool folder}) =>
      _bridge.requestStemsSources(folder: folder);

  @override
  Future<HostBridgeStemsSaveResult> save({
    required String suggestedName,
    required String text,
  }) => _bridge.requestStemsSave(suggestedName: suggestedName, text: text);
}

/// Picks HDL source files. Injectable for tests.
typedef SourceFilesPicker = Future<List<String>> Function();

/// Picks a folder to scan recursively. Injectable for tests.
typedef SourceFolderPicker = Future<String?> Function();

/// Picks the output stems path. Injectable for tests.
typedef StemsSavePicker = Future<String?> Function(String suggestedName);

/// Writes [contents] to [path]. Injectable for tests.
typedef StemsFileSink = Future<void> Function(String path, String contents);

/// A dialog that generates a GTKWave-compatible stems file from an HDL
/// (Verilog/SystemVerilog/VHDL) source tree, so RTL source annotation works
/// without GTKWave's `xml2stems` / `vermin`.
///
/// On the desktop it reads and writes with `dart:io`. Given a [StemsHostIo]
/// (the build is inside an editor host, which has the filesystem this build
/// lacks) every read and the save go through the host instead, and the
/// sources it returns are parsed with the pure [StemsGenerator.generate];
/// [StemsGenerator.generateFromPaths], which reads with `dart:io`, is never
/// called.
///
/// On success it pops a [GenerateStemsOutcome]; the caller loads the written
/// stems file into the active tab (keeping per-tab scoping correct) and surfaces
/// the result. Pickers/generator/sink are injectable so the flow is testable
/// without touching `FilePicker.platform` or the disk.
class GenerateStemsDialog extends ConsumerStatefulWidget {
  const GenerateStemsDialog({
    super.key,
    StemsGenerator generator = const StemsGenerator(),
    SourceFilesPicker? filesPicker,
    SourceFolderPicker? folderPicker,
    StemsSavePicker? savePicker,
    StemsFileSink? fileSink,
    StemsHostIo? hostIo,
  }) : _generator = generator,
       _filesPicker = filesPicker,
       _folderPicker = folderPicker,
       _savePicker = savePicker,
       _fileSink = fileSink,
       _hostIo = hostIo;

  final StemsGenerator _generator;
  final SourceFilesPicker? _filesPicker;
  final SourceFolderPicker? _folderPicker;
  final StemsSavePicker? _savePicker;
  final StemsFileSink? _fileSink;
  final StemsHostIo? _hostIo;

  /// Opens the dialog modally; resolves to the [GenerateStemsOutcome] on a
  /// successful generate, or null if the user cancelled.
  static Future<GenerateStemsOutcome?> show(
    BuildContext context, {
    StemsGenerator generator = const StemsGenerator(),
    SourceFilesPicker? filesPicker,
    SourceFolderPicker? folderPicker,
    StemsSavePicker? savePicker,
    StemsFileSink? fileSink,
    StemsHostIo? hostIo,
  }) {
    return showCruxDialog<GenerateStemsOutcome>(
      context: context,
      // Editor dialogs hold in-progress user input: closing must be a
      // deliberate act (Cancel / Save, or Escape, which asks first), never a
      // stray scrim click — the suite-wide dialog rule.
      barrierDismissible: false,
      builder: (_) => GenerateStemsDialog(
        generator: generator,
        filesPicker: filesPicker,
        folderPicker: folderPicker,
        savePicker: savePicker,
        fileSink: fileSink,
        hostIo: hostIo,
      ),
    );
  }

  @override
  ConsumerState<GenerateStemsDialog> createState() =>
      _GenerateStemsDialogState();
}

class _GenerateStemsDialogState extends ConsumerState<GenerateStemsDialog> {
  // Desktop-only modal; a fixed content width is the house style for dialogs.
  static const double _contentWidth = 580;

  final _sources = <String>[];

  /// Under an editor host, the text the host read for each entry of
  /// [_sources]; empty on the desktop, which reads at generate time.
  final _hostTexts = <String, String>{};
  final _topController = TextEditingController();
  bool _busy = false;

  /// A host dialog is up (pick or save). Disables the actions that would ask
  /// again, but not Cancel: a host that never answers must not trap the user.
  bool _awaitingHost = false;
  String? _error;

  bool get _hosted => widget._hostIo != null;

  @override
  void dispose() {
    _topController.dispose();
    super.dispose();
  }

  /// The dialog always opens empty, so any accumulated source or a
  /// typed top module counts as unsaved input. Clean forms close
  /// without a prompt; dirty ones confirm first (suite unsaved-changes
  /// canon — see [confirmDiscardChanges]).
  bool get _isDirty =>
      _sources.isNotEmpty || _topController.text.trim().isNotEmpty;

  Future<void> _onCancel() async {
    if (!_isDirty) {
      Navigator.of(context).pop();
      return;
    }
    final confirmed = await confirmDiscardChanges(context);
    if (!confirmed || !mounted) return;
    Navigator.of(context).pop();
  }

  Future<List<String>> _pickFiles() async {
    if (widget._filesPicker != null) return await widget._filesPicker!();
    final result = await FilePicker.pickFiles(
      // file_picker 12: pickFiles selects multiple by default; allowMultiple
      // is deprecated, so it is dropped here while preserving multi-select.
      dialogTitle: L10N.of(context).rtlGenerateSourcesPickerTitle,
      type: FileType.custom,
      allowedExtensions: kHdlSourceExtensions,
    );
    return result?.files.map((f) => f.path).whereType<String>().toList() ??
        const [];
  }

  Future<String?> _pickFolder() async {
    if (widget._folderPicker != null) return await widget._folderPicker!();
    return await FilePicker.getDirectoryPath(
      dialogTitle: L10N.of(context).rtlGenerateFolderPickerTitle,
    );
  }

  Future<String?> _pickSave(String suggested) async {
    if (widget._savePicker != null) return await widget._savePicker!(suggested);
    return await FilePicker.saveFile(
      // file_picker 12 requires bytes & writes the file itself; pass empty so
      // it only returns the chosen path and we write via _write below.
      bytes: Uint8List(0),
      dialogTitle: L10N.of(context).rtlGenerateSavePickerTitle,
      fileName: suggested,
      type: FileType.custom,
      allowedExtensions: const ['stems'],
    );
  }

  Future<void> _write(String path, String contents) {
    if (widget._fileSink != null) return widget._fileSink!(path, contents);
    return File(path).writeAsString(contents);
  }

  /// The message for a host refusal. [saving] picks the cap a `too_large`
  /// refusal refers to.
  String _refusalMessage(L10N l10n, String? reason, {required bool saving}) {
    const mib = 1024 * 1024;
    return switch (reason) {
      kHostBridgeStemsReasonTooManyFiles => l10n.rtlGenerateHostTooManyFiles(
        kHostBridgeMaxStemsSourceFiles,
      ),
      kHostBridgeStemsReasonTooLarge when saving =>
        l10n.rtlGenerateHostStemsTooLarge(kHostBridgeMaxStemsSaveBytes ~/ mib),
      kHostBridgeStemsReasonTooLarge => l10n.rtlGenerateHostSourcesTooLarge(
        kHostBridgeMaxStemsSourceBytes ~/ mib,
      ),
      _ => l10n.rtlGenerateHostRefused(
        reason ?? kHostBridgeStemsReasonMalformed,
      ),
    };
  }

  /// Adds sources the editor host read from its own open dialog.
  Future<void> _addFromHost({required bool folder}) async {
    final l10n = L10N.of(context);
    setState(() {
      _awaitingHost = true;
      _error = null;
    });
    final result = await widget._hostIo!.pickSources(folder: folder);
    if (!mounted) return;
    setState(() {
      _awaitingHost = false;
      switch (result.outcome) {
        case HostBridgeStemsOutcome.done:
          for (final source in result.sources) {
            if (!_hostTexts.containsKey(source.path)) _sources.add(source.path);
            _hostTexts[source.path] = source.text;
          }
        case HostBridgeStemsOutcome.cancelled:
          break;
        case HostBridgeStemsOutcome.refused:
          _error = _refusalMessage(l10n, result.reason, saving: false);
      }
    });
  }

  void _removeSource(int index) {
    _hostTexts.remove(_sources.removeAt(index));
  }

  void _clearSources() {
    _sources.clear();
    _hostTexts.clear();
  }

  Future<void> _addFiles() async {
    if (_hosted) return await _addFromHost(folder: false);
    final picked = await _pickFiles();
    // The picker is its own window; where the app stays live behind it, the
    // dialog may have closed before the answer arrives.
    if (picked.isEmpty || !mounted) return;
    setState(() {
      for (final p in picked) {
        if (!_sources.contains(p)) _sources.add(p);
      }
      _error = null;
    });
  }

  Future<void> _addFolder() async {
    if (_hosted) return await _addFromHost(folder: true);
    final dir = await _pickFolder();
    if (dir == null) return;
    final found = <String>[];
    try {
      await for (final entity in Directory(dir).list(recursive: true)) {
        if (entity is! File) continue;
        final ext = entity.path.split('.').last.toLowerCase();
        if (kHdlSourceExtensions.contains(ext)) found.add(entity.path);
      }
    } on Object {
      // Best-effort directory walk; ignore unreadable entries.
    }
    // Both the picker and the walk are awaited, and the dialog may have
    // closed during either.
    if (found.isEmpty || !mounted) return;
    setState(() {
      for (final p in found) {
        if (!_sources.contains(p)) _sources.add(p);
      }
      _error = null;
    });
  }

  Future<void> _generate() async {
    final l10n = L10N.of(context);
    if (_sources.isEmpty) {
      setState(() => _error = l10n.rtlGenerateNoSourcesYet);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final top = _topController.text.trim();
      final topModule = top.isEmpty ? null : top;
      // Hosted: the host already read the sources, and `generateFromPaths`
      // would read them again with dart:io, which a webview does not have.
      final result = _hosted
          ? widget._generator.generate(
              sources: <String, String>{
                for (final path in _sources) path: _hostTexts[path] ?? '',
              },
              topModule: topModule,
            )
          : await widget._generator.generateFromPaths(
              _sources,
              topModule: topModule,
            );
      if (!mounted) return;

      if (result.stems.isEmpty || result.resolvedTop == null) {
        // Surface the most actionable reason inline; keep the dialog open.
        setState(() {
          _busy = false;
          _error = result.availableTops.length > 1
              ? l10n.rtlGenerateNoTop(result.availableTops.join(', '))
              : l10n.rtlGenerateNoModules;
        });
        return;
      }

      final suggested = '${result.resolvedTop}.stems';
      if (_hosted) {
        await _saveThroughHost(result, suggested);
        return;
      }
      final savePath = await _pickSave(suggested);
      if (!mounted) return;
      if (savePath == null) {
        setState(() => _busy = false);
        return;
      }

      await _write(savePath, const StemsWriter().write(result.stems));
      if (!mounted) return;
      Navigator.of(context).pop(
        GenerateStemsOutcome(
          stemsPath: savePath,
          mappingCount: result.stems.length,
          topModule: result.resolvedTop!,
          warningCount: result.warnings.length,
          stems: result.stems,
        ),
      );
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _awaitingHost = false;
        _error = l10n.rtlGenerateError(e.toString());
      });
    }
  }

  /// Hands the generated text to the editor host, which shows its own save
  /// dialog and writes the file.
  ///
  /// `_busy` is dropped while the host's dialog is up so Cancel stays live:
  /// a host that never answers must not leave the dialog unclosable. An
  /// answer that arrives after the user cancelled finds the dialog unmounted
  /// and is dropped.
  Future<void> _saveThroughHost(
    StemsGenerationResult result,
    String suggested,
  ) async {
    final l10n = L10N.of(context);
    setState(() {
      _busy = false;
      _awaitingHost = true;
    });
    final saved = await widget._hostIo!.save(
      suggestedName: suggested,
      text: const StemsWriter().write(result.stems),
    );
    if (!mounted) return;
    switch (saved.outcome) {
      case HostBridgeStemsOutcome.done:
        Navigator.of(context).pop(
          GenerateStemsOutcome(
            stemsPath: saved.path ?? suggested,
            mappingCount: result.stems.length,
            topModule: result.resolvedTop!,
            warningCount: result.warnings.length,
            stems: result.stems,
            savedByHost: true,
          ),
        );
      case HostBridgeStemsOutcome.cancelled:
        setState(() => _awaitingHost = false);
      case HostBridgeStemsOutcome.refused:
        setState(() {
          _awaitingHost = false;
          _error = _refusalMessage(l10n, saved.reason, saving: true);
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10N.of(context);
    final theme = Theme.of(context);
    // Generating, or waiting on a host dialog: nothing may ask again. Cancel
    // is held only by `_busy`, never by `_awaitingHost` (see that field).
    final blocked = _busy || _awaitingHost;
    // Escape asks to discard unsaved input, as Cancel does, and does nothing
    // while a generate is running.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) unawaited(_onCancel());
      },
      child: CruxDialog(
        title: l10n.rtlGenerateDialogTitle,
        width: _contentWidth,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.rtlGenerateDialogDescription),
            const SizedBox(height: 16),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: blocked ? null : _addFiles,
                  icon: const Icon(Icons.note_add_outlined, size: 18),
                  label: Text(l10n.rtlGenerateAddFilesButton),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: blocked ? null : _addFolder,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                  label: Text(l10n.rtlGenerateAddFolderButton),
                ),
                const Spacer(),
                if (_sources.isNotEmpty)
                  TextButton(
                    onPressed: blocked ? null : () => setState(_clearSources),
                    child: Text(l10n.rtlGenerateClearButton),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            _sourceList(theme, l10n),
            const SizedBox(height: 16),
            CruxFormRow(
              label: l10n.rtlGenerateTopModuleLabel,
              child: TextField(
                controller: _topController,
                enabled: !_busy,
                decoration: InputDecoration(
                  hintText: l10n.rtlGenerateTopModuleHint,
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
              ),
            ],
          ],
        ),
        actions: [
          CruxDialogAction(
            label: MaterialLocalizations.of(context).cancelButtonLabel,
            onPressed: _busy ? null : _onCancel,
          ),
          if (blocked)
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          CruxDialogAction(
            label: l10n.rtlGenerateButton,
            role: CruxDialogActionRole.primary,
            onPressed: blocked ? null : _generate,
          ),
        ],
      ),
    );
  }

  Widget _sourceList(ThemeData theme, L10N l10n) {
    if (_sources.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          border: Border.all(color: theme.dividerColor),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          l10n.rtlGenerateNoSourcesYet,
          style: TextStyle(
            color: theme.colorScheme.onSurfaceVariant,
            fontSize: 12,
          ),
        ),
      );
    }
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 160),
      decoration: BoxDecoration(
        border: Border.all(color: theme.dividerColor),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Text(
              l10n.rtlGenerateSourcesCount(_sources.length),
              style: TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 12,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: _sources.length,
              itemBuilder: (context, i) {
                final path = _sources[i];
                // Split on either separator rather than `Platform`'s: under an
                // editor host the path is the host's, and `Platform` throws
                // in a web build.
                final name = path.split(RegExp(r'[/\\]')).last;
                return ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  title: Text(name, style: const TextStyle(fontSize: 12)),
                  subtitle: Text(
                    path,
                    style: const TextStyle(fontSize: 10),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.close, size: 16),
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).deleteButtonTooltip,
                    onPressed: _busy || _awaitingHost
                        ? null
                        : () => setState(() => _removeSource(i)),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
