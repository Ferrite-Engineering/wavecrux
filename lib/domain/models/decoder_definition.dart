// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_license/crux_license.dart';
import 'package:meta/meta.dart';
import 'package:wavecrux/domain/enums/decoder_category.dart';
import 'package:wavecrux/domain/models/decoder_parameter.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/signal_binding.dart';

/// Static metadata that describes a protocol decoder plugin.
///
/// Each concrete [ProtocolDecoder] implementation provides one
/// [DecoderDefinition] that tells the UI:
/// - which signals to ask the user to bind,
/// - which configuration knobs to expose, and
/// - human-readable names and descriptions for each.
@immutable
class DecoderDefinition {
  const DecoderDefinition({
    required this.id,
    required this.displayName,
    required this.description,
    required this.requiredSignals,
    this.optionalSignals = const [],
    this.parameters = const [],
    this.requiredTier = LicenseTier.openCore,
    this.category = DecoderCategory.custom,
    this.parentDecoderId,
    this.inputs = const [],
    this.outputs = const [],
  });

  /// Stable, unique identifier used to look up this decoder in the registry.
  ///
  /// Use lower-snake-case (e.g. `"spi"`, `"i2c"`, `"axi4_lite"`).
  final String id;

  /// Short, user-visible name (e.g. `"SPI"`, `"I²C"`, `"AXI4-Lite"`).
  final String displayName;

  /// One-sentence description of what the decoder does.
  final String description;

  /// Signal inputs the user **must** bind before the decoder can run.
  final List<SignalBinding> requiredSignals;

  /// Signal inputs that improve decoding quality but are not mandatory.
  final List<SignalBinding> optionalSignals;

  /// Configurable parameters exposed in the decoder setup UI.
  final List<DecoderParameter> parameters;

  /// Minimum product tier required to activate this decoder.
  ///
  /// Open-core decoders default to [LicenseTier.openCore]. Pro and Enterprise
  /// decoders shipped via the closed-source overlay set this to the tier they
  /// require; the picker UI renders a `FeatureTierBadge` next to gated entries and
  /// routes activation through `FeatureGate.isAvailable` (which short-circuits
  /// to allow during the public-beta period — see `kBetaPeriod`).
  final LicenseTier requiredTier;

  /// Broad category used to group decoders in the picker.
  ///
  /// Decoders that ship with WaveCrux declare a specific category (`serial`,
  /// `amba`, `highSpeed`, `testManagement`, `ethernet`). Dynamically loaded
  /// plugins use [DecoderCategory.userPlugin]. The default
  /// ([DecoderCategory.custom]) keeps third-party decoders compiling without
  /// forcing them to pick a built-in group.
  final DecoderCategory category;

  /// When non-null, this decoder stacks on top of the decoder whose [id]
  /// matches [parentDecoderId].
  ///
  /// Stacked decoders implement [StackedDecoder] and receive the
  /// [DecodedTransaction] output of one bound instance of the parent type
  /// rather than raw signal data: the definition has one implicit required
  /// input named `parent` (`kParentInputName`), bound per instance in
  /// `DecoderConfig.inputs`. `ActiveDecodersNotifier.decodeAll()` runs the
  /// bound parent first.
  ///
  /// `null` for all non-stacked (base) decoders.
  final String? parentDecoderId;

  /// The typed record streams this decoder reads (plugin ABI 1.4 manifest
  /// `inputs`), in declaration order. A decoder with inputs declares no
  /// signals.
  final List<StreamInputSpec> inputs;

  /// The typed record streams this decoder produces (plugin ABI 1.4
  /// manifest `outputs`), in declaration order.
  final List<StreamOutputSpec> outputs;

  /// The names of this decoder's input ports, in declaration order: the
  /// stream [inputs], or `parent` for a legacy stacked decoder.
  List<String> get inputNames => [
    if (parentDecoderId != null) kParentInputName,
    for (final i in inputs) i.name,
  ];

  /// Whether this decoder reads another decoder's output.
  bool get hasInputs => parentDecoderId != null || inputs.isNotEmpty;

  /// The stream input named [name], or null.
  StreamInputSpec? inputNamed(String name) {
    for (final i in inputs) {
      if (i.name == name) return i;
    }
    return null;
  }

  /// The stream output named [name], or null.
  StreamOutputSpec? outputNamed(String name) {
    for (final o in outputs) {
      if (o.name == name) return o;
    }
    return null;
  }

  /// Whether the input port [name] must be bound: the legacy `parent`, or a
  /// stream input not declared optional.
  bool isInputRequired(String name) {
    if (name == kParentInputName && parentDecoderId != null) return true;
    final input = inputNamed(name);
    return input != null && !input.optional;
  }

  // ── copyWith ───────────────────────────────────────────────────────────────

  DecoderDefinition copyWith({
    String? id,
    String? displayName,
    String? description,
    List<SignalBinding>? requiredSignals,
    List<SignalBinding>? optionalSignals,
    List<DecoderParameter>? parameters,
    LicenseTier? requiredTier,
    DecoderCategory? category,
    Object? parentDecoderId = _sentinel,
    List<StreamInputSpec>? inputs,
    List<StreamOutputSpec>? outputs,
  }) => DecoderDefinition(
    id: id ?? this.id,
    displayName: displayName ?? this.displayName,
    description: description ?? this.description,
    requiredSignals: requiredSignals ?? this.requiredSignals,
    optionalSignals: optionalSignals ?? this.optionalSignals,
    parameters: parameters ?? this.parameters,
    requiredTier: requiredTier ?? this.requiredTier,
    category: category ?? this.category,
    parentDecoderId: parentDecoderId == _sentinel
        ? this.parentDecoderId
        : parentDecoderId as String?,
    inputs: inputs ?? this.inputs,
    outputs: outputs ?? this.outputs,
  );

  static const Object _sentinel = Object();

  // ── equality ───────────────────────────────────────────────────────────────

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! DecoderDefinition) return false;
    if (id != other.id) return false;
    if (displayName != other.displayName) return false;
    if (description != other.description) return false;
    if (requiredTier != other.requiredTier) return false;
    if (category != other.category) return false;
    if (parentDecoderId != other.parentDecoderId) return false;
    if (!_listEqual(requiredSignals, other.requiredSignals)) return false;
    if (!_listEqual(optionalSignals, other.optionalSignals)) return false;
    if (!_listEqual(inputs, other.inputs)) return false;
    if (!_listEqual(outputs, other.outputs)) return false;
    return _listEqual(parameters, other.parameters);
  }

  @override
  int get hashCode => Object.hash(
    id,
    displayName,
    description,
    requiredTier,
    category,
    parentDecoderId,
    Object.hashAll(requiredSignals),
    Object.hashAll(optionalSignals),
    Object.hashAll(parameters),
    Object.hashAll(inputs),
    Object.hashAll(outputs),
  );

  @override
  String toString() => 'DecoderDefinition(id: $id, displayName: $displayName)';

  // ── private helpers ────────────────────────────────────────────────────────

  static bool _listEqual<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
