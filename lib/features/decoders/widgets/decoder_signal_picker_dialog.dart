// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_ide_layout/crux_ide_layout.dart';
import 'package:crux_material/crux_material.dart';
import 'package:crux_theme/crux_theme.dart'
    show kCruxMonoFontFamily, kCruxMonoFontFamilyFallback;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';

/// One signal the decoder signal picker offers.
@immutable
class DecoderSignalChoice {
  const DecoderSignalChoice({required this.path, this.bitWidth});

  /// The full hierarchical path, which is what the picker matches and returns.
  final String path;

  /// The signal's width in bits, shown beside the path when known.
  final int? bitWidth;
}

/// What the picker returns when the user chose something: a signal path, or
/// `null` for the None row. A cancelled picker returns no outcome at all.
@immutable
class DecoderSignalPick {
  const DecoderSignalPick(this.path);

  final String? path;
}

/// Height of one row; fixed so arrow-key scrolling is exact arithmetic and a
/// bench with tens of thousands of signals stays cheap to lay out.
const double kDecoderSignalPickerRowExtent = 36;

/// Rows of the picker for [query], in display order.
///
/// An empty query lists, in order: the None row (when [noneRow]), the
/// [current] binding, then every other signal by path. A non-empty query keeps
/// only the signals whose full path contains it, case-insensitively, in path
/// order; the None row and the pinned current binding are not kept, so Enter
/// after typing always lands on a match.
List<DecoderSignalChoice?> decoderSignalPickerRows(
  List<DecoderSignalChoice> signals,
  String query, {
  required bool noneRow,
  String? current,
}) {
  final needle = query.trim().toLowerCase();
  if (needle.isNotEmpty) {
    return <DecoderSignalChoice?>[
      for (final s in signals)
        if (s.path.toLowerCase().contains(needle)) s,
    ];
  }
  final pinned = current == null
      ? null
      : signals.where((s) => s.path == current).firstOrNull ??
            DecoderSignalChoice(path: current);
  return <DecoderSignalChoice?>[
    if (noneRow) null,
    ?pinned,
    for (final s in signals)
      if (s.path != current) s,
  ];
}

/// Modal list of signals that narrows as the user types.
///
/// Typing matches any part of the full hierarchical path, ignoring case. Up
/// and Down move the highlight, Enter picks it, Escape keeps the old value.
/// The dialog takes the signals it lists as data, so it needs no provider
/// scope and opens on any navigator.
class DecoderSignalPickerDialog extends StatefulWidget {
  const DecoderSignalPickerDialog({
    required this.title,
    required this.hintText,
    required this.emptyLabel,
    required this.noneLabel,
    required this.signals,
    this.matchCountLabel,
    this.current,
    this.allowNone = false,
    super.key,
  });

  final String title;
  final String hintText;
  final String emptyLabel;

  /// Label of the None row, shown when [allowNone].
  final String noneLabel;

  /// Every signal that may be bound, already narrowed to the binding's width,
  /// sorted by path.
  final List<DecoderSignalChoice> signals;

  /// Spoken count of the matches after the query changes, such as "6
  /// signals"; no count is announced when null. No-match speaks [emptyLabel].
  final String Function(int count)? matchCountLabel;

  /// The current binding: listed first, and marked.
  final String? current;

  /// Whether the binding is optional, so the list starts with a None row.
  final bool allowNone;

  /// Opens the picker and returns the pick, or `null` when it was cancelled.
  static Future<DecoderSignalPick?> show(
    BuildContext context, {
    required String title,
    required String hintText,
    required String emptyLabel,
    required String noneLabel,
    required List<DecoderSignalChoice> signals,
    String Function(int count)? matchCountLabel,
    String? current,
    bool allowNone = false,
  }) {
    return showCruxDialog<DecoderSignalPick>(
      context: context,
      barrierDismissible: false,
      builder: (_) => DecoderSignalPickerDialog(
        title: title,
        hintText: hintText,
        emptyLabel: emptyLabel,
        noneLabel: noneLabel,
        signals: signals,
        matchCountLabel: matchCountLabel,
        current: current,
        allowNone: allowNone,
      ),
    );
  }

  @override
  State<DecoderSignalPickerDialog> createState() =>
      _DecoderSignalPickerDialogState();
}

class _DecoderSignalPickerDialogState extends State<DecoderSignalPickerDialog> {
  final ScrollController _scroll = ScrollController();
  String _query = '';
  int _highlighted = 0;
  late List<DecoderSignalChoice?> _rows = _compute();

  @override
  void initState() {
    super.initState();
    _highlighted = _initialHighlight();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<DecoderSignalChoice?> _compute() => decoderSignalPickerRows(
    widget.signals,
    _query,
    noneRow: widget.allowNone,
    current: widget.current,
  );

  /// The current binding's row when the list is unfiltered, so Enter keeps
  /// it; else the first row.
  int _initialHighlight() {
    final current = widget.current;
    if (current == null) return 0;
    final i = _rows.indexWhere((r) => r?.path == current);
    return i < 0 ? 0 : i;
  }

  void _onQuery(String query) {
    setState(() {
      _query = query;
      _rows = _compute();
      _highlighted = query.trim().isEmpty ? _initialHighlight() : 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    // Focus stays in the field, so the narrowing is spoken explicitly.
    if (query.trim().isNotEmpty) {
      announceCrux(
        context,
        _rows.isEmpty
            ? widget.emptyLabel
            : widget.matchCountLabel?.call(_rows.length) ?? '',
      );
    }
  }

  void _move(int delta) {
    if (_rows.isEmpty) return;
    final next = (_highlighted + delta).clamp(0, _rows.length - 1);
    if (next == _highlighted) return;
    setState(() => _highlighted = next);
    _reveal();
    // Focus stays in the field, so the moving highlight is spoken explicitly.
    announceCrux(context, _rows[next]?.path ?? widget.noneLabel);
  }

  void _reveal() {
    if (!_scroll.hasClients) return;
    final p = _scroll.position;
    final top = _highlighted * kDecoderSignalPickerRowExtent;
    final bottom = top + kDecoderSignalPickerRowExtent;
    final double target;
    if (top < p.pixels) {
      target = top;
    } else if (bottom > p.pixels + p.viewportDimension) {
      target = bottom - p.viewportDimension;
    } else {
      return;
    }
    _scroll.jumpTo(target.clamp(p.minScrollExtent, p.maxScrollExtent));
  }

  void _pick(int index) {
    Navigator.of(context).pop(DecoderSignalPick(_rows[index]?.path));
  }

  void _pickHighlighted() {
    if (_rows.isEmpty) return;
    _pick(_highlighted.clamp(0, _rows.length - 1));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return CruxDialog(
      title: widget.title,
      width: 560,
      scrollable: false,
      content: SizedBox(
        height: 420,
        // The shortcuts sit below the app-level text-editing shortcuts, which
        // resolve from the focused field outwards, so Up, Down and Enter
        // reach the list while focus stays in the field.
        child: CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1),
            const SingleActivator(LogicalKeyboardKey.enter): _pickHighlighted,
            const SingleActivator(LogicalKeyboardKey.numpadEnter):
                _pickHighlighted,
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              CruxTextField(
                key: const ValueKey<String>('decoderSignalPickerField'),
                autofocus: true,
                placeholder: widget.hintText,
                leading: const Icon(Icons.search),
                onChanged: _onQuery,
              ),
              const SizedBox(height: 8),
              Expanded(
                child: _rows.isEmpty
                    ? Center(
                        child: Text(
                          widget.emptyLabel,
                          style: theme.textTheme.bodySmall,
                        ),
                      )
                    : ScrollConfiguration(
                        // The app restricts drag devices to touch so a mouse
                        // drift cannot steal a tap; trackpad scrolling is
                        // added back here, the wheel is unaffected.
                        behavior: ScrollConfiguration.of(context).copyWith(
                          dragDevices: const <PointerDeviceKind>{
                            PointerDeviceKind.touch,
                            PointerDeviceKind.trackpad,
                          },
                        ),
                        child: ListView.builder(
                          controller: _scroll,
                          itemCount: _rows.length,
                          itemExtent: kDecoderSignalPickerRowExtent,
                          itemBuilder: (_, i) => _Row(
                            choice: _rows[i],
                            noneLabel: widget.noneLabel,
                            highlighted: i == _highlighted,
                            isCurrent:
                                _rows[i]?.path != null &&
                                _rows[i]?.path == widget.current,
                            onTap: () => _pick(i),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        CruxDialogAction(
          label: MaterialLocalizations.of(context).cancelButtonLabel,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.choice,
    required this.noneLabel,
    required this.highlighted,
    required this.isCurrent,
    required this.onTap,
  });

  final DecoderSignalChoice? choice;
  final String noneLabel;
  final bool highlighted;
  final bool isCurrent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final path = choice?.path;
    final width = choice?.bitWidth;
    // The row's text is the surface's (`onSurface`). The high-contrast scheme
    // turns the secondary container the other way (light on dark, dark on
    // light), so under it the highlight keeps the surface and is a 2 px ring
    // in the text colour instead of a container fill.
    final highContrast = MediaQuery.highContrastOf(context);
    return Semantics(
      button: true,
      selected: highlighted,
      label: path ?? noneLabel,
      excludeSemantics: true,
      onTap: onTap,
      child: Material(
        key: highlighted
            ? const ValueKey<String>('decoderSignalPickerHighlight')
            : null,
        color: highlighted && !highContrast
            ? scheme.secondaryContainer
            : Colors.transparent,
        shape: highlighted && highContrast
            ? RoundedRectangleBorder(
                side: BorderSide(color: scheme.onSurface, width: 2),
              )
            : null,
        child: InkWell(
          // The highlight is the only keyboard cursor: a focusable row would
          // let Enter (mapped to the highlight) disagree with Space (the
          // focused row).
          canRequestFocus: false,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    path ?? noneLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: path == null
                        ? theme.textTheme.bodyMedium
                        : const TextStyle(
                            fontFamily: kCruxMonoFontFamily,
                            fontFamilyFallback: kCruxMonoFontFamilyFallback,
                          ),
                  ),
                ),
                if (width != null)
                  Text('[$width]', style: theme.textTheme.labelSmall),
                if (isCurrent) ...<Widget>[
                  const SizedBox(width: 6),
                  const Icon(Icons.check, size: 16),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
