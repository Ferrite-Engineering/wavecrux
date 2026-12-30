// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';

/// An active instance of a protocol decoder in the waveform viewer.
///
/// Binds a specific decoder plugin (identified by [decoderId]) to a
/// [DecoderConfig] and accumulates the decoded [transactions] after
/// [ActiveDecodersNotifier.decodeAll] runs.
///
/// [instanceNumber] is a per-decoder-type monotonically increasing counter
/// (never reused after removal) so that two SPI instances show as "SPI #1"
/// and "SPI #2" rather than both showing as "SPI".
@immutable
class ActiveDecoder {
  const ActiveDecoder({
    required this.id,
    required this.decoderId,
    required this.config,
    required this.instanceNumber,
    this.transactions = const [],
    this.argbColor,
    this.inputStatus = DecoderInputStatus.none,
    this.inputStatusInput,
  });

  /// Unique instance identifier assigned when this decoder is added.
  final String id;

  /// Registry key of the decoder plugin (e.g., `"spi"`, `"uart"`).
  final String decoderId;

  /// Signal bindings and parameter values for this decoder instance.
  final DecoderConfig config;

  /// Transactions produced by the last [ActiveDecodersNotifier.decodeAll] run.
  final List<DecodedTransaction> transactions;

  /// Per-decoder-type sequence number (1-based, never reused after removal).
  ///
  /// Used to disambiguate multiple instances of the same decoder type:
  /// "SPI #1", "SPI #2", etc.
  final int instanceNumber;

  /// The color the user gave this decoder's row, as a 32-bit ARGB value (the
  /// form a signal row's `SignalEntry.argbColor` takes), or null when the row
  /// has none of its own and takes it from its signals: see
  /// `decoderRowColors` for the rule.
  final int? argbColor;

  /// For a decoder that reads another decoder's output, why its transactions
  /// are what they are; [DecoderInputStatus.none] for one without inputs.
  /// Set by every decode run; never persisted.
  final DecoderInputStatus inputStatus;

  /// The input [inputStatus] is about: the first input, in declaration
  /// order, that caused a status other than none or ok. Null otherwise.
  final String? inputStatusInput;

  /// Returns a display label combining [baseName] and [instanceNumber].
  ///
  /// Used by providers that lack a [BuildContext] for localisation. Widgets
  /// with a [BuildContext] should use the `decoderInstanceLabel` ARB string.
  String instanceLabel(String baseName) => '$baseName #$instanceNumber';

  /// A copy with the given fields replaced. [argbColor] is replaced only when
  /// passed, so `copyWith(argbColor: null)` clears the row's own color and
  /// `copyWith()` keeps it.
  ActiveDecoder copyWith({
    String? id,
    String? decoderId,
    DecoderConfig? config,
    List<DecodedTransaction>? transactions,
    int? instanceNumber,
    Object? argbColor = _keep,
    DecoderInputStatus? inputStatus,
    Object? inputStatusInput = _sentinel,
  }) {
    return ActiveDecoder(
      id: id ?? this.id,
      decoderId: decoderId ?? this.decoderId,
      config: config ?? this.config,
      transactions: transactions ?? this.transactions,
      instanceNumber: instanceNumber ?? this.instanceNumber,
      argbColor: identical(argbColor, _keep)
          ? this.argbColor
          : argbColor as int?,
      inputStatus: inputStatus ?? this.inputStatus,
      inputStatusInput: identical(inputStatusInput, _sentinel)
          ? this.inputStatusInput
          : inputStatusInput as String?,
    );
  }

  static const Object _keep = Object();
  static const Object _sentinel = Object();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ActiveDecoder &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          decoderId == other.decoderId &&
          config == other.config &&
          instanceNumber == other.instanceNumber &&
          argbColor == other.argbColor &&
          inputStatus == other.inputStatus &&
          inputStatusInput == other.inputStatusInput &&
          listEquals(transactions, other.transactions);

  @override
  int get hashCode =>
      Object.hash(id, decoderId, config, instanceNumber, argbColor);

  @override
  String toString() =>
      'ActiveDecoder(id: $id, decoderId: $decoderId, '
      'instanceNumber: $instanceNumber, argbColor: $argbColor, '
      'transactions: ${transactions.length})';
}
