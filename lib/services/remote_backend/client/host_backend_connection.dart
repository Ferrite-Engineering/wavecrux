// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:wavecrux/services/host_bridge/host_bridge_transport.dart';
import 'package:wavecrux/services/remote_backend/client/backend_client.dart';
import 'package:wavecrux/services/remote_backend/client/display_tiles.dart';
import 'package:wavecrux/services/remote_backend/client/remote_waveform_data_source.dart';
import 'package:wavecrux/services/remote_backend/transport/post_message_transport.dart';

/// Opens [path] through the backend the editor host runs beside it: one
/// connection over [channel] ([PostMessageTransport]), `hello`, then `open`
/// and `hierarchy`.
///
/// The webview's client asks for uncompressed bodies (`z: ["none"]`): the
/// browser has no raw deflate this code can call synchronously, and the relay
/// is a local channel (under Remote SSH, VS Code's own connection carries it).
/// The returned source owns the connection: closing it ends the connection
/// and the host stops the process. A failure closes the connection and
/// rethrows, so no process outlives a failed open.
Future<RemoteWaveformDataSource> openHostBackendWaveform(
  HostBridgeTransport channel,
  String path,
) async {
  final client = BackendClient(PostMessageTransport(channel));
  try {
    await client.connect(product: 'wavecrux webview');
    final source = RemoteWaveformDataSource(
      client,
      analysisBudgetBytes: RemoteWaveformDataSource.kWebviewAnalysisBudgetBytes,
      tileBudgetBytes: TileCache.kWebviewBudgetBytes,
      ownsClient: true,
    );
    await source.openFile(path);
    return source;
  } on Object {
    await client.close();
    rethrow;
  }
}
