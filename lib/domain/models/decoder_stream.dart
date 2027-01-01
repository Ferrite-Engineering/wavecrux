// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';

/// The type of one field of a typed record stream (decoder plugin ABI 1.4).
///
/// The manifest spells them `u64`, `i64`, `bool`, `bytes` and `string`
/// ([manifestName]).
enum StreamFieldType {
  /// Unsigned 64-bit; a Dart `int` holding the 64-bit pattern (compare
  /// unsigned).
  u64('u64'),

  /// Two's complement signed 64-bit; a Dart `int`.
  i64('i64'),

  /// A Dart `bool`.
  boolean('bool'),

  /// Raw bytes; a `Uint8List`.
  bytes('bytes'),

  /// UTF-8 text; a Dart `String`.
  string('string');

  const StreamFieldType(this.manifestName);

  /// The type's name in a manifest.
  final String manifestName;

  /// The type a manifest names [name], or null.
  static StreamFieldType? fromManifest(String name) {
    for (final t in values) {
      if (t.manifestName == name) return t;
    }
    return null;
  }
}

/// One field of a stream output or input.
@immutable
class StreamField {
  /// Creates a field.
  const StreamField({
    required this.name,
    required this.type,
    this.unit,
    this.optional = false,
    this.description = '',
  });

  /// The field's name, `[a-z][a-z0-9_]*`.
  final String name;

  /// The field's type.
  final StreamFieldType type;

  /// A free unit string (`"fs"`, `"byte"`), compared exactly, never
  /// converted; null for none.
  final String? unit;

  /// Whether a record may leave this field absent.
  final bool optional;

  /// What the field holds.
  final String description;

  /// The field as `wavecrux.listDecoders` describes it.
  Map<String, Object?> toJson() => {
    'name': name,
    'type': type.manifestName,
    'unit': ?unit,
    'optional': optional,
  };

  @override
  bool operator ==(Object other) =>
      other is StreamField &&
      other.name == name &&
      other.type == type &&
      other.unit == unit &&
      other.optional == optional &&
      other.description == description;

  @override
  int get hashCode => Object.hash(name, type, unit, optional, description);
}

/// One entry of a manifest's `outputs`: a stream a decoder produces.
@immutable
class StreamOutputSpec {
  /// Creates an output.
  const StreamOutputSpec({
    required this.name,
    required this.stream,
    required this.version,
    required this.fields,
  });

  /// The output's name, unique among the decoder's outputs.
  final String name;

  /// The stream name, two or more dot-separated lowercase segments.
  final String stream;

  /// The stream version, from 1.
  final int version;

  /// The fields of every record, in record order.
  final List<StreamField> fields;

  /// The output as `wavecrux.listDecoders` describes it.
  Map<String, Object?> toJson() => {
    'name': name,
    'stream': stream,
    'version': version,
    'fields': [for (final f in fields) f.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is StreamOutputSpec &&
      other.name == name &&
      other.stream == stream &&
      other.version == version &&
      listEquals(other.fields, fields);

  @override
  int get hashCode =>
      Object.hash(name, stream, version, Object.hashAll(fields));
}

/// One entry of a manifest's `inputs`: a stream a decoder reads.
@immutable
class StreamInputSpec {
  /// Creates an input.
  const StreamInputSpec({
    required this.name,
    required this.stream,
    required this.version,
    required this.fields,
    this.optional = false,
    this.displayName,
  });

  /// The input's name, unique among the decoder's inputs.
  final String name;

  /// The stream name it reads.
  final String stream;

  /// The stream version it reads.
  final int version;

  /// The fields it reads, in the order a record reaches it.
  final List<StreamField> fields;

  /// Whether the input may be left unbound.
  final bool optional;

  /// The input's user-facing name, or null to show [name].
  final String? displayName;

  /// The input as `wavecrux.listDecoders` describes it.
  Map<String, Object?> toJson() => {
    'name': name,
    'stream': stream,
    'version': version,
    'optional': optional,
    'display_name': ?displayName,
    'fields': [for (final f in fields) f.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is StreamInputSpec &&
      other.name == name &&
      other.stream == stream &&
      other.version == version &&
      other.optional == optional &&
      other.displayName == displayName &&
      listEquals(other.fields, fields);

  @override
  int get hashCode => Object.hash(
    name,
    stream,
    version,
    optional,
    displayName,
    Object.hashAll(fields),
  );
}

/// One record of a stream: exact femtosecond times, an error flag and one
/// value per field.
@immutable
class StreamRecord {
  /// Creates a record.
  const StreamRecord({
    required this.startFs,
    required this.endFs,
    required this.values,
    this.isError = false,
  });

  /// Start, femtoseconds; the u64 bit pattern (compare unsigned).
  final int startFs;

  /// End, femtoseconds; the u64 bit pattern (compare unsigned).
  final int endFs;

  /// One value per field of a spec, in its field order: an `int`, a `bool`,
  /// a `Uint8List`, a `String`, or null for an absent optional field.
  final List<Object?> values;

  /// Whether the record is a protocol error (`WC_RECORD_ERROR`).
  final bool isError;

  @override
  String toString() =>
      'StreamRecord($startFs..$endFs, $values${isError ? ', error' : ''})';
}

/// Which upstream output an input reads. Persisted in
/// `DecoderConfig.inputs`.
///
/// The upstream instance is named by its decoder id and instance number, not
/// its runtime id: runtime ids are renumbered on every restore, and the pair
/// is what a session persists and what the instance label shows.
@immutable
class DecoderInputRef {
  /// Creates a reference.
  const DecoderInputRef({
    required this.decoderId,
    required this.instanceNumber,
    this.output,
  });

  /// Reads a reference from [json], or null when it is malformed.
  static DecoderInputRef? fromJson(Object? json) {
    if (json is! Map) return null;
    final decoderId = json['decoderId'];
    final instanceNumber = json['instanceNumber'];
    final output = json['output'];
    if (decoderId is! String || decoderId.isEmpty) return null;
    if (instanceNumber is! int) return null;
    if (output != null && output is! String) return null;
    return DecoderInputRef(
      decoderId: decoderId,
      instanceNumber: instanceNumber,
      output: output as String?,
    );
  }

  /// The upstream instance's decoder id.
  final String decoderId;

  /// The upstream instance's instance number.
  final int instanceNumber;

  /// The upstream output's name; null for the legacy transactions input
  /// ([kParentInputName]).
  final String? output;

  /// Whether this names the instance with [decoderId] and [instanceNumber].
  bool names(String decoderId, int instanceNumber) =>
      this.decoderId == decoderId && this.instanceNumber == instanceNumber;

  /// The reference as a session stores it.
  Map<String, Object?> toJson() => {
    'decoderId': decoderId,
    'instanceNumber': instanceNumber,
    'output': ?output,
  };

  @override
  bool operator ==(Object other) =>
      other is DecoderInputRef &&
      other.decoderId == decoderId &&
      other.instanceNumber == instanceNumber &&
      other.output == output;

  @override
  int get hashCode => Object.hash(decoderId, instanceNumber, output);

  @override
  String toString() =>
      'DecoderInputRef($decoderId #$instanceNumber'
      '${output == null ? '' : ' · $output'})';
}

/// Why a decoder with inputs shows what it shows, set by every decode run.
enum DecoderInputStatus {
  /// The decoder has no inputs.
  none,

  /// Every required input is bound and every bound input's producer ran
  /// complete.
  ok,

  /// A required input is unbound.
  unbound,

  /// A bound input's producer is not available in this build.
  unavailable,

  /// A bound input's producer is not licensed on this seat.
  withheld,

  /// A bound input's producer stopped early or produced an invalid record.
  failed,

  /// The decoder's inputs form a loop.
  cycle,

  /// A bound input's producer no longer declares a matching output.
  incompatible,

  /// A bound signal of a remote waveform is too large to load whole (more
  /// changes than the analysis cap, or more bytes than the analysis
  /// budget): the decoder does not run on part of it.
  tooLarge,

  /// A bound signal could not be loaded (the remote link dropped, the server
  /// or the engine failed the read, or the load ended with the signal still
  /// not loaded): the decoder does not run on a missing input.
  loadFailed;

  /// The status as WCP spells it (snake_case).
  String get wireName => switch (this) {
    tooLarge => 'too_large',
    loadFailed => 'load_failed',
    _ => name,
  };
}

/// The input name of a legacy in-process `StackedDecoder`: it reads the
/// `DecodedTransaction`s of one instance of its parent decoder type.
const String kParentInputName = 'parent';
