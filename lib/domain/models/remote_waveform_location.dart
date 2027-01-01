// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:meta/meta.dart';

/// Where a remote waveform lives: a host the desktop app reaches through a
/// remote backend, and the file's path on that host.
///
/// A tab opened from a remote host keeps this in its workspace payload
/// instead of a local file path, so a restored workspace can name the file
/// and offer to reconnect without connecting at startup. The host is the
/// string the user typed or picked (an alias, `user@host`, an address); how
/// it is reached is the remote backend's business, not this model's.
///
/// Pure Dart, immutable, with manual `==` / `hashCode` and a JSON round trip
/// as the other domain models.
@immutable
class RemoteWaveformLocation {
  /// A location on [host] at [path].
  const RemoteWaveformLocation({required this.host, required this.path});

  /// The host, as the user named it.
  final String host;

  /// The file's path on [host].
  final String path;

  /// `host:path`, the form a tooltip or a banner names the file by.
  String get display => '$host:$path';

  /// The JSON map a workspace document stores.
  Map<String, Object?> toJson() => {'host': host, 'path': path};

  /// The location in [json], or null when it is not a map holding a
  /// non-empty `host` and `path` (a corrupt or foreign document).
  static RemoteWaveformLocation? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final host = json['host'];
    final path = json['path'];
    if (host is! String || host.isEmpty) return null;
    if (path is! String || path.isEmpty) return null;
    return RemoteWaveformLocation(host: host, path: path);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RemoteWaveformLocation &&
          other.host == host &&
          other.path == path;

  @override
  int get hashCode => Object.hash(host, path);

  @override
  String toString() => 'RemoteWaveformLocation($display)';
}
