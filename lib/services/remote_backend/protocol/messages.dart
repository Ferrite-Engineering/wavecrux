// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// Operation names, error codes and the exceptions a client raises for them
// (spec/remote-backend/protocol.md §3 and §4).

/// The operations of protocol 1.0. A client sends only the operations the
/// server listed in its `hello` capabilities.
abstract final class BackendOp {
  static const hello = 'hello';
  static const open = 'open';
  static const close = 'close';
  static const hierarchy = 'hierarchy';
  static const range = 'range';
  static const signal = 'signal';
  static const window = 'window';
  static const valuesAt = 'values_at';
  static const transition = 'transition';
  static const search = 'search';
  static const list = 'list';
  static const status = 'status';
  static const cancel = 'cancel';
  static const ping = 'ping';

  /// Every operation the protocol names, in the order `hello` lists them:
  /// what a client may speak. A server lists in its `caps` only the ones it
  /// answers ([served]); a 1.0 server does not list [search].
  static const all = <String>[
    open,
    close,
    hierarchy,
    range,
    signal,
    window,
    valuesAt,
    transition,
    search,
    list,
    status,
    cancel,
    ping,
  ];

  /// The operations this build's server answers, in [all]'s order: every
  /// one of [all] (protocol 1.1). [list] is listed only by a server that has
  /// a directory lister. A test sends each one and expects none to come back
  /// `unsupported`.
  static const served = <String>[
    open,
    close,
    hierarchy,
    range,
    signal,
    window,
    valuesAt,
    transition,
    search,
    list,
    status,
    cancel,
    ping,
  ];
}

/// The `error.code` of a failed reply. The client localizes by code; the
/// message is the engine's English text.
enum BackendErrorCode {
  badRequest('bad_request'),
  openFailed('open_failed'),
  notFound('not_found'),
  tooLarge('too_large'),
  cancelled('cancelled'),
  unsupported('unsupported'),
  internal('internal');

  const BackendErrorCode(this.wire);

  /// The code as it travels.
  final String wire;

  /// The code for [wire]; an unknown code reads as [internal].
  static BackendErrorCode fromWire(String? wire) => values.firstWhere(
    (c) => c.wire == wire,
    orElse: () => BackendErrorCode.internal,
  );
}

/// A request the server answered with an error.
class BackendRequestException implements Exception {
  const BackendRequestException(this.code, this.message, {this.changes});

  final BackendErrorCode code;

  /// The server's English text.
  final String message;

  /// For [BackendErrorCode.tooLarge]: the change count that passed the cap.
  final int? changes;

  @override
  String toString() => message;
}

/// The connection to the server ended (the process exited, the link
/// dropped) before the request was answered.
class BackendDisconnectedException implements Exception {
  const BackendDisconnectedException([this.detail]);

  /// What the transport knows: the server's last stderr lines, an exit code.
  final String? detail;

  @override
  String toString() => detail == null
      ? 'The connection to the waveform server ended'
      : 'The connection to the waveform server ended: $detail';
}
