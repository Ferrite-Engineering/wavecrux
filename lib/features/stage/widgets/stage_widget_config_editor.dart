// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_a11y/crux_a11y.dart';
import 'package:crux_ide_layout/crux_ide_layout.dart'
    show CruxPopUpButton, CruxPopUpItem, announceCrux;
import 'package:crux_material/crux_material.dart';
import 'package:crux_settings_ui/crux_settings_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/core/mobile_metrics.dart';
import 'package:wavecrux/domain/models/config_param.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/features/stage/providers/stage_workspace_provider.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/shared/layouts/device_class_provider.dart';

/// Resolves a [ConfigParam.labelKey] (or any other ARB key on the schema)
/// to a user-visible string. Pro widgets supply their own resolver that
/// switches on the key and returns the matching `L10NPro.<keyName>`;
/// open-core's default resolver returns the key unchanged so a widget
/// that ships without a resolver still renders something readable
/// (config keys are typically short identifier-style strings like
/// `'fftSize'` that work as fallback labels).
typedef ConfigLabelResolver = String Function(String key);

/// Generic, schema-driven editor for [ConfigParam]s declared on a
/// [StageWidget]. Two-way binds against [StageInstance.configuration]
/// via [StageWorkspaceNotifier.setConfigurationValue] so each user
/// edit produces one minimal state transition.
///
/// The editor groups params by [ConfigParam.groupId] (rendering each
/// group's localized [ConfigParamGroup.labelKey] as a section header),
/// honors [ConfigParam.visibleWhenKey] / `visibleWhenValue` so widgets
/// can hide irrelevant params (e.g., stereo-display when the channel
/// mode is mono), and renders one of four sub-widgets per type:
///
/// - [ConfigParamType.toggle]      → [SwitchListTile]
/// - [ConfigParamType.integer]     → a numeric [TextField]; with
///                                   [ConfigParam.presets], a presets
///                                   [CruxPopUpButton] beside it; else a
///                                   [Slider] under it when both `min` and
///                                   `max` are set
/// - [ConfigParamType.decimal]     → same as integer, parsed as `double`
/// - [ConfigParamType.text]        → [TextField]
/// - [ConfigParamType.enumChoice]  → [CruxPopUpButton]
///
/// A typed numeric value is checked by [ConfigParam.parseEntry]: an empty,
/// malformed or out-of-range entry shows an error under the field, is
/// announced with `announceCrux`, is read as the field's hint, and is never
/// saved (never clamped). A stored value outside the bounds is shown with
/// the same error; one the editor cannot read shows the default.
///
/// Widgets needing bespoke editing UI (palette tables, layout grids)
/// should leave [StageWidget.configParams] empty and supply their own
/// editor — see ARCHITECTURE.md §10 (Pro Overlay Seams).
class StageWidgetConfigEditor extends ConsumerWidget {
  const StageWidgetConfigEditor({
    required this.instance,
    required this.params,
    this.groups = const [],
    this.labelResolver,
    super.key,
  });

  /// Instance whose configuration map the editor binds to.
  final StageInstance instance;

  /// Schema. Sourced from [StageWidget.configParams] of the instance's
  /// widget definition.
  final List<ConfigParam> params;

  /// Optional grouping. Sourced from [StageWidget.configGroups]. Render
  /// order is the declaration order of this list.
  final List<ConfigParamGroup> groups;

  /// Optional ARB resolver for [ConfigParam.labelKey] /
  /// [ConfigParam.descriptionKey] / [ConfigParamGroup.labelKey] /
  /// [ConfigParamChoice.labelKey]. Defaults to `(key) => key` when
  /// omitted.
  final ConfigLabelResolver? labelResolver;

  String _resolve(String key) => labelResolver?.call(key) ?? key;

  /// Returns the live value for [param]: the instance's configuration
  /// entry for [ConfigParam.id] when set, otherwise the schema default.
  Object? _liveValue(ConfigParam param) {
    if (instance.configuration.containsKey(param.id)) {
      return instance.configuration[param.id];
    }
    return param.defaultValue;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (params.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final deviceClass = ref.watch(deviceClassProvider);
    final metrics = MobileMetrics.of(context, deviceClass);

    // Filter to visible params, then group.
    final visible = [
      for (final p in params)
        if (p.isVisibleIn(instance.configuration)) p,
    ];
    final byGroup = <String?, List<ConfigParam>>{};
    for (final p in visible) {
      byGroup.putIfAbsent(p.groupId, () => []).add(p);
    }

    // Order: ungrouped params first (groupId == null), then groups in
    // their declaration order.
    return ListView(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      children: [
        if (byGroup[null] != null)
          for (final p in byGroup[null]!)
            _buildParamRow(context, ref, p, metrics, theme),
        for (final group in groups) ...[
          if (byGroup[group.id] != null) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              child: Text(
                _resolve(group.labelKey),
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontSize: metrics.labelText,
                ),
              ),
            ),
            for (final p in byGroup[group.id]!)
              _buildParamRow(context, ref, p, metrics, theme),
          ],
        ],
      ],
    );
  }

  Widget _buildParamRow(
    BuildContext context,
    WidgetRef ref,
    ConfigParam param,
    MobileMetrics metrics,
    ThemeData theme,
  ) {
    final live = _liveValue(param);

    void commit(Object? value) => ref
        .read(stageWorkspaceProvider.notifier)
        .setConfigurationValue(instance.id, param.id, value: value);

    switch (param.type) {
      case ConfigParamType.toggle:
        return _ToggleRow(
          key: ValueKey('configParam:${param.id}'),
          param: param,
          value: (live as bool?) ?? false,
          metrics: metrics,
          resolveLabel: _resolve,
          onChanged: commit,
        );
      case ConfigParamType.enumChoice:
        return _EnumChoiceRow(
          key: ValueKey('configParam:${param.id}'),
          param: param,
          value: live as String?,
          metrics: metrics,
          resolveLabel: _resolve,
          onChanged: commit,
        );
      case ConfigParamType.integer:
      case ConfigParamType.decimal:
        return _NumericRow(
          key: ValueKey('configParam:${param.id}'),
          param: param,
          // readNumber, not a cast: a param that used to be an enumChoice
          // of numeric ids left a String in old sessions ('22050'). A stored
          // value it cannot read (16000.5 for an integer) shows the default,
          // which is what a widget's own parser falls back to.
          value: param.readNumber(live) ?? param.readNumber(param.defaultValue),
          metrics: metrics,
          resolveLabel: _resolve,
          onChanged: commit,
        );
      case ConfigParamType.text:
        return _TextRow(
          key: ValueKey('configParam:${param.id}'),
          param: param,
          value: live as String?,
          metrics: metrics,
          resolveLabel: _resolve,
          onChanged: commit,
        );
    }
  }
}

// ── Per-type rows ────────────────────────────────────────────────────────────

class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.param,
    required this.value,
    required this.metrics,
    required this.resolveLabel,
    required this.onChanged,
    super.key,
  });

  final ConfigParam param;
  final bool value;
  final MobileMetrics metrics;
  final ConfigLabelResolver resolveLabel;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    // A live panel toggle: the widget takes the change at once, so a switch.
    // The row paints no ListTile background, so the bindings pane's
    // ColoredBox shows through.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: CruxFormRow.toggle(
        label: resolveLabel(param.labelKey),
        help: param.descriptionKey == null
            ? null
            : resolveLabel(param.descriptionKey!),
        value: value,
        onChanged: onChanged,
      ),
    );
  }
}

class _EnumChoiceRow extends StatelessWidget {
  const _EnumChoiceRow({
    required this.param,
    required this.value,
    required this.metrics,
    required this.resolveLabel,
    required this.onChanged,
    super.key,
  });

  final ConfigParam param;
  final String? value;
  final MobileMetrics metrics;
  final ConfigLabelResolver resolveLabel;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final choices = param.choices ?? const <ConfigParamChoice>[];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            resolveLabel(param.labelKey),
            style: TextStyle(fontSize: metrics.labelText),
          ),
          const SizedBox(height: 4),
          CruxPopUpButton<String>(
            value: value,
            // expand sizes the control to the column width and ellipsizes its
            // closed-state value, rather than sizing to the widest menu item's
            // intrinsic width, which overflows the bindings pane's narrow
            // column when a Pro pack widget has long enum-choice labels (e.g.
            // the orientation widget's "Accelerometer + gyroscope (fusion)").
            // The full text is still visible when the menu is opened.
            expand: true,
            items: [
              for (final c in choices)
                CruxPopUpItem<String>(
                  value: c.id,
                  label: resolveLabel(c.labelKey),
                ),
            ],
            onChanged: onChanged,
            semanticLabel: resolveLabel(param.labelKey),
            valueStyle: TextStyle(fontSize: metrics.bodyText),
          ),
        ],
      ),
    );
  }
}

class _NumericRow extends StatefulWidget {
  const _NumericRow({
    required this.param,
    required this.value,
    required this.metrics,
    required this.resolveLabel,
    required this.onChanged,
    super.key,
  });

  final ConfigParam param;
  final num? value;
  final MobileMetrics metrics;
  final ConfigLabelResolver resolveLabel;
  final ValueChanged<num?> onChanged;

  @override
  State<_NumericRow> createState() => _NumericRowState();
}

class _NumericRowState extends State<_NumericRow> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;

  /// The value the row last committed or was given: what the presets
  /// pop-up names.
  num? _current;

  /// Why the field's text was rejected, or null when it was not. Also set
  /// for a stored value outside the bounds (a hand-edited session), so the
  /// field never shows such a value as if it were in use.
  ConfigEntryError? _error;

  /// The rejected text last announced, so Enter (which also drops focus)
  /// announces its error once, not twice.
  String? _announcedText;

  @override
  void initState() {
    super.initState();
    _current = widget.value;
    _controller = TextEditingController(
      text: widget.value?.toString() ?? '',
    );
    _error = _storedError(widget.value);
    _focusNode = FocusNode()..addListener(_handleFocusChange);
  }

  ConfigEntryError? _storedError(num? value) =>
      value == null ? null : widget.param.boundsError(value);

  /// Commits the field's current text whenever it loses focus — tabbing
  /// to the next field, clicking elsewhere, or any focus traversal — so
  /// a typed value isn't silently discarded when the user doesn't press
  /// Enter. (Previously only `onSubmitted` committed, so tab/blur lost
  /// the edit.)
  void _handleFocusChange() {
    if (!_focusNode.hasFocus) _commit();
  }

  /// Validates and pushes the field's current text. Shared by the Enter
  /// (`onSubmitted`) and focus-loss paths. An empty, malformed or
  /// out-of-range entry shows its error and writes nothing: the value is
  /// never clamped, so what is stored is always what the user typed.
  ///
  /// The error is also announced: the message under the row is a live
  /// region, which the desktop accessibility bridges never read.
  void _commit() {
    if (!mounted) return;
    final text = _controller.text;
    final result = widget.param.parseEntry(text);
    final value = result.value;
    if (value == null) {
      setState(() => _error = result.error);
      if (_announcedText != text) {
        _announcedText = text;
        announceCrux(context, _errorMessage(L10N.of(context))!);
      }
      return;
    }
    setState(() {
      _error = null;
      _announcedText = null;
      _current = value;
    });
    widget.onChanged(value);
  }

  /// Fills the field with a picked preset and stores it.
  void _pickPreset(num preset) {
    final value = _isInt ? preset.toInt() : preset.toDouble();
    setState(() {
      _error = null;
      _announcedText = null;
      _current = value;
      _controller.text = value.toString();
    });
    widget.onChanged(value);
  }

  @override
  void didUpdateWidget(covariant _NumericRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Sync only when the stored value itself changed (an undo, a preset, a
    // slider drag, another editor): an unrelated rebuild must not wipe a
    // rejected entry the user is still correcting.
    if (widget.value == oldWidget.value) return;
    _current = widget.value;
    final newText = widget.value?.toString() ?? '';
    if (_controller.text != newText && !_controller.value.composing.isValid) {
      _controller.text = newText;
      _error = _storedError(widget.value);
      _announcedText = null;
    }
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocusChange)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  bool get _isInt => widget.param.type == ConfigParamType.integer;

  List<ConfigParamPreset> get _presets =>
      widget.param.presets ?? const <ConfigParamPreset>[];

  String? _errorMessage(L10N l10n) => switch (_error) {
    null => null,
    ConfigEntryError.notANumber =>
      _isInt
          ? l10n.stageConfigEntryWholeNumberError
          : l10n.stageConfigEntryNumberError,
    // parseEntry and boundsError report a side only when it has a bound.
    // The bound is formatted for the locale ("1,000,000,000", "-120").
    ConfigEntryError.belowMin => l10n.stageConfigEntryBelowMinError(
      widget.param.min!,
    ),
    ConfigEntryError.aboveMax => l10n.stageConfigEntryAboveMaxError(
      widget.param.max!,
    ),
  };

  /// The numeric field, one semantics node named by the row's [label] and
  /// carrying the current [error] as its hint, so focusing it reads both.
  Widget _field(ThemeData theme, String label, String? error) {
    final hasError = _error != null;
    final errorSide = BorderSide(color: theme.colorScheme.error);
    return Semantics(
      container: true,
      label: label,
      hint: error,
      child: _textField(theme, hasError: hasError, errorSide: errorSide),
    );
  }

  Widget _textField(
    ThemeData theme, {
    required bool hasError,
    required BorderSide errorSide,
  }) {
    return TextField(
      controller: _controller,
      focusNode: _focusNode,
      keyboardType: TextInputType.numberWithOptions(
        decimal: !_isInt,
        signed: true,
      ),
      inputFormatters: [
        if (_isInt)
          FilteringTextInputFormatter.allow(RegExp(r'-?\d*'))
        else
          FilteringTextInputFormatter.allow(RegExp(r'-?\d*\.?\d*')),
      ],
      textAlign: TextAlign.end,
      style: TextStyle(fontSize: widget.metrics.monoText),
      decoration: InputDecoration(
        isDense: true,
        border: const OutlineInputBorder(),
        // The message goes under the whole row (the field can be 80 px
        // wide); the field itself takes the error border.
        enabledBorder: hasError
            ? OutlineInputBorder(borderSide: errorSide)
            : null,
        focusedBorder: hasError
            ? OutlineInputBorder(borderSide: errorSide.copyWith(width: 2))
            : null,
        contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      ),
      onSubmitted: (_) => _commit(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10N.of(context);
    final label = widget.resolveLabel(widget.param.labelKey);
    final hasPresets = _presets.isNotEmpty;
    final useSlider =
        !hasPresets && widget.param.min != null && widget.param.max != null;
    final error = _errorMessage(l10n);
    // The field carries the label as its name; the visible text would be a
    // second copy of it.
    final labelText = ExcludeSemantics(
      child: Text(label, style: TextStyle(fontSize: widget.metrics.labelText)),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasPresets) ...[
            labelText,
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(child: _field(theme, label, error)),
                const SizedBox(width: 8),
                // Half the row each: in the narrow bindings pane the pop-up
                // ellipsizes its closed value rather than overflowing; the
                // menu still shows every label in full.
                Expanded(
                  child: CruxPopUpButton<num>(
                    value: widget.param.presetFor(_current)?.value,
                    placeholder: l10n.stageConfigPresetCustom,
                    expand: true,
                    items: [
                      for (final p in _presets)
                        CruxPopUpItem<num>(
                          value: p.value,
                          label: widget.resolveLabel(p.labelKey),
                        ),
                    ],
                    onChanged: _pickPreset,
                    semanticLabel: l10n.stageConfigPresetsLabel(label),
                    valueStyle: TextStyle(fontSize: widget.metrics.bodyText),
                  ),
                ),
              ],
            ),
          ] else
            Row(
              children: [
                Expanded(child: labelText),
                SizedBox(width: 80, child: _field(theme, label, error)),
              ],
            ),
          if (error != null) ...[
            const SizedBox(height: 4),
            // Its own node, so it does not merge into the field's name. A
            // live region for the mobile readers; desktop hears it through
            // announceCrux and the field's hint.
            Semantics(
              container: true,
              liveRegion: true,
              child: Text(
                error,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          ],
          if (useSlider) ...[
            const SizedBox(height: 4),
            CruxSlider(
              min: widget.param.min!.toDouble(),
              max: widget.param.max!.toDouble(),
              divisions: widget.param.step == null
                  ? null
                  : ((widget.param.max! - widget.param.min!) /
                            widget.param.step!)
                        .round()
                        .clamp(1, 1000),
              value: (widget.value ?? widget.param.min!).toDouble().clamp(
                widget.param.min!.toDouble(),
                widget.param.max!.toDouble(),
              ),
              onChanged: (v) {
                final value = _isInt ? v.round() : v;
                setState(() {
                  _error = null;
                  _announcedText = null;
                  _current = value;
                });
                widget.onChanged(value);
                _controller.text = value.toString();
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _TextRow extends StatefulWidget {
  const _TextRow({
    required this.param,
    required this.value,
    required this.metrics,
    required this.resolveLabel,
    required this.onChanged,
    super.key,
  });

  final ConfigParam param;
  final String? value;
  final MobileMetrics metrics;
  final ConfigLabelResolver resolveLabel;
  final ValueChanged<String> onChanged;

  @override
  State<_TextRow> createState() => _TextRowState();
}

class _TextRowState extends State<_TextRow> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.value ?? '');
  }

  @override
  void didUpdateWidget(covariant _TextRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_controller.text != (widget.value ?? '') &&
        !_controller.value.composing.isValid) {
      _controller.text = widget.value ?? '';
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.resolveLabel(widget.param.labelKey),
            style: TextStyle(fontSize: widget.metrics.labelText),
          ),
          const SizedBox(height: 4),
          TextField(
            controller: _controller,
            style: TextStyle(fontSize: widget.metrics.bodyText),
            decoration: const InputDecoration(
              isDense: true,
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            ),
            onSubmitted: widget.onChanged,
          ),
        ],
      ),
    );
  }
}
