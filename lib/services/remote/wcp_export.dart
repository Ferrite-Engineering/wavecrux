// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// WCP's commands that write a file: `wavecrux.exportImage` and
// `wavecrux.saveSession`. Each writes what the app's own menu command writes,
// from the same code: the image File > Export Waveform… captures or emits
// (`ExportNotifier`'s shared PNG and SVG writers) and the session File > Save
// Session As… saves (`SessionNotifier.saveToPath`). Neither opens a dialog. A
// part file, so the handlers keep the notifier's private access.

part of 'remote_control_notifier.dart';

/// `wavecrux.exportImage`: the PNG pixel ratio when `width` is not given, the
/// export dialog's default (2x).
const double kWcpPngPixelRatioDefault = 2;

/// `wavecrux.exportImage`: the largest PNG pixel ratio, the export dialog's
/// largest (3x).
const double kWcpPngPixelRatioMax = 3;

/// `wavecrux.exportImage`: the narrowest SVG, in user units: the signal name
/// column (160) and as much again for the traces.
const int kWcpSvgWidthMin = 320;

/// `wavecrux.exportImage`: the widest SVG, in user units.
const int kWcpSvgWidthMax = 16384;

/// `wavecrux.exportImage`: how long a PNG export waits for the viewer to draw
/// a frame before it says the viewer did not draw one. A minimised or covered
/// window draws no frames, and the connection's commands run one at a time.
const Duration kWcpFrameTimeout = Duration(seconds: 2);

/// Waits until the viewer has drawn a frame, at most [kWcpFrameTimeout].
///
/// A PNG is a capture of the layers the last frame painted. A command that
/// changed the view just before (rows, names, colours, the zoom) has not been
/// drawn yet: on localhost its reply comes back well inside one frame. So
/// every capture first waits for the next frame (`endOfFrame` asks for one
/// when none is coming), or the image would silently show the state before.
Future<void> _wcpDrawnFrame() async {
  try {
    await WidgetsBinding.instance.endOfFrame.timeout(kWcpFrameTimeout);
  } on TimeoutException {
    throw const WcpException('The viewer did not draw a frame', code: 4);
  }
}

/// The problem with [path] as the file a WCP command is about to write, or
/// null when it may be written.
///
/// The path must pass the CXP floor rule (`CxpPathContainment` without
/// roots, the check every path a peer or a link hands WaveCrux passes:
/// absolute, no NUL, no surrounding white space, no network or device
/// spelling), end in [extension], and sit in a folder that exists. An
/// existing file is replaced only with [overwrite]; a folder, or a link to
/// anything but a file ending in [extension], is never written.
///
/// Returns the error to send: code 3 for a path that can never be written,
/// 6 for a folder that is not there, 4 for a file that exists.
WcpException? wcpOutputPathRefusal(
  String path, {
  required String extension,
  required bool overwrite,
}) {
  final floor = const CxpPathContainment().refuse(path);
  if (floor != null) {
    return WcpException(
      '"path" is refused: ${floor.replaceFirst('file_path', 'the path')}',
      code: 3,
    );
  }
  if (p.extension(path).toLowerCase() != extension) {
    return WcpException('"path" must end in $extension: $path', code: 3);
  }
  final folder = p.dirname(path);
  if (FileSystemEntity.typeSync(folder) != FileSystemEntityType.directory) {
    return WcpException('The folder $folder does not exist', code: 6);
  }
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return null;
  if (type == FileSystemEntityType.directory) {
    return WcpException('$path is a folder, not a file', code: 3);
  }
  if (type == FileSystemEntityType.link) {
    final target = _linkTarget(path);
    if (target == null ||
        FileSystemEntity.typeSync(target) != FileSystemEntityType.file ||
        p.extension(target).toLowerCase() != extension) {
      return WcpException(
        '$path is a link to something other than a $extension file',
        code: 3,
      );
    }
  } else if (type != FileSystemEntityType.file) {
    return WcpException('$path is not a regular file', code: 3);
  }
  if (!overwrite) {
    return WcpException(
      '$path exists; send "overwrite": true to replace it',
      code: 4,
    );
  }
  return null;
}

/// Where the link [path] leads, or null when it leads nowhere.
String? _linkTarget(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return null;
  }
}

/// The width and height a PNG's header gives, or null when [header] (its
/// first 24 bytes at least) is not a PNG's.
({int width, int height})? wcpPngSize(List<int> header) {
  const signature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  if (header.length < 24) return null;
  for (var i = 0; i < signature.length; i++) {
    if (header[i] != signature[i]) return null;
  }
  int word(int at) =>
      (header[at] << 24) |
      (header[at + 1] << 16) |
      (header[at + 2] << 8) |
      header[at + 3];
  return (width: word(16), height: word(20));
}

extension _WcpExport on RemoteControlNotifier {
  /// The checked output path of [data], or the error (see
  /// [wcpOutputPathRefusal]).
  String _outputPath(Map<String, dynamic> data, String extension) {
    final path = data['path'];
    if (path is! String || path.isEmpty) {
      throw const WcpException('"path" must be an absolute file path', code: 3);
    }
    final overwrite = data['overwrite'] ?? false;
    if (overwrite is! bool) {
      throw const WcpException('"overwrite" must be true or false', code: 3);
    }
    final refusal = wcpOutputPathRefusal(
      path,
      extension: extension,
      overwrite: overwrite,
    );
    if (refusal != null) throw refusal;
    return path;
  }

  /// The `range` of [data] as whole ticks, or null for the current view.
  ({int start, int end})? _exportRange(Map<String, dynamic> data) {
    final range = data['range'];
    if (range == null) return null;
    if (range is! Map<String, dynamic>) {
      throw const WcpException(
        '"range" must be {"start": tick, "end": tick}',
        code: 3,
      );
    }
    final start = range['start'];
    final end = range['end'];
    if (start is! int || end is! int || start < 0 || end <= start) {
      throw const WcpException(
        '"range" needs whole ticks, "start" not negative and "end" after it',
        code: 3,
      );
    }
    return (start: start, end: end);
  }

  /// `wavecrux.exportImage`: writes the active tab's waveform to `path` as
  /// File > Export Waveform… writes it, in the `format` the path's extension names
  /// (`png` or `svg`; given, it must agree).
  ///
  /// A PNG is a capture of the view on screen, as the dialog's is, taken
  /// after the viewer draws its next frame (so it shows what the commands
  /// before it changed; code 4 when no frame comes): with a `range` the
  /// view is first moved to it, as `set_viewport_range` moves it, and stays
  /// there. `width` is the image's width in pixels; it sets
  /// the pixel ratio, at most the dialog's 3x (default 2x). An SVG draws the
  /// tab's signal rows over the `range`, or over the view without one,
  /// `width` user units wide (default the dialog's). `annotations` (default
  /// true) is the dialog's Include annotations. The image is open to every
  /// tier, as the dialog is, and carries the educational mark under an
  /// educational licence, as the dialog's does.
  Future<Map<String, dynamic>?> _handleExportImage(
    Map<String, dynamic> data,
  ) async {
    final rawPath = data['path'];
    final fromPath = rawPath is String
        ? p.extension(rawPath).toLowerCase()
        : '';
    final format = data['format'] ?? fromPath.replaceFirst('.', '');
    if (format != 'png' && format != 'svg') {
      throw const WcpException(
        '"format" must be "png" or "svg", or "path" end in .png or .svg',
        code: 3,
      );
    }
    final range = _exportRange(data);
    final width = data['width'];
    if (width != null && (width is! int || width < 1)) {
      throw const WcpException('"width" must be a whole number', code: 3);
    }
    final annotations = data['annotations'] ?? true;
    if (annotations is! bool) {
      throw const WcpException('"annotations" must be true or false', code: 3);
    }
    final path = _outputPath(data, '.$format');
    final tab = _activeTab;
    final source = tab.read(waveformSourceProvider).value;
    if (source == null) {
      throw const WcpException('No waveform file loaded', code: 5);
    }
    final host = _root.read(waveformExportHostProvider).host;
    if (host == null) {
      throw const WcpException(
        'No viewer is on screen, so there is no view to export',
        code: 4,
      );
    }
    final exporter = tab.read(exportProvider.notifier);
    try {
      if (format == 'png') {
        return await _exportPng(
          tab,
          exporter,
          host,
          path,
          range: range,
          width: width as int?,
          annotations: annotations,
        );
      }
      return await _exportSvg(
        tab,
        exporter,
        host,
        source,
        path,
        range: range,
        width: width as int?,
        annotations: annotations,
      );
    } on ImageCaptureException catch (e) {
      throw WcpException('Image export failed: ${e.message}', code: 4);
    } on ImageWriteException catch (e) {
      throw WcpException('Image export failed: ${e.reason}', code: 4);
    }
  }

  Future<Map<String, dynamic>> _exportPng(
    ProviderContainer tab,
    ExportNotifier exporter,
    WaveformExportHost host,
    String path, {
    required ({int start, int end})? range,
    required int? width,
    required bool annotations,
  }) async {
    if (range != null) {
      await _requireViewport(tab);
      tab.read(navigationProvider.notifier).fitRange(range.start, range.end);
    }
    // One frame for the canvas to draw the range, and whatever the commands
    // before this one changed, before it is captured.
    await _wcpDrawnFrame();
    final key = host.activeTabRepaintKey;
    var pixelRatio = kWcpPngPixelRatioDefault;
    if (width != null) {
      final viewWidth = key.currentContext?.size?.width;
      if (viewWidth == null || viewWidth <= 0) {
        throw const WcpException(
          'The waveform is not displayed in a pane yet',
          code: 4,
        );
      }
      pixelRatio = width / viewWidth;
      if (pixelRatio > kWcpPngPixelRatioMax) {
        throw WcpException(
          '"width" $width is more than ${kWcpPngPixelRatioMax.toInt()} times '
          'the view, which is ${viewWidth.round()} pixels wide',
          code: 3,
        );
      }
    }
    await exporter.writePngImage(
      path,
      key,
      pixelRatio: pixelRatio,
      background: host.colorScheme.surface,
      includeAnnotations: annotations,
    );
    final header = await _readHead(path, 24);
    final size = wcpPngSize(header);
    return {
      'path': path,
      'format': 'png',
      'width': size?.width,
      'height': size?.height,
    };
  }

  Future<Map<String, dynamic>> _exportSvg(
    ProviderContainer tab,
    ExportNotifier exporter,
    WaveformExportHost host,
    WaveformDataSource source,
    String path, {
    required ({int start, int end})? range,
    required int? width,
    required bool annotations,
  }) async {
    if (width != null && (width < kWcpSvgWidthMin || width > kWcpSvgWidthMax)) {
      throw const WcpException(
        '"width" of an SVG must be from $kWcpSvgWidthMin to $kWcpSvgWidthMax',
        code: 3,
      );
    }
    final TimeMapper timeMapper;
    if (range == null) {
      await _requireViewport(tab);
      timeMapper = tab.read(timeMapperProvider);
    } else {
      // The mapper the dialog's Full simulation builds, over the range.
      final live = tab.read(timeMapperProvider).viewportWidth;
      timeMapper = TimeMapper.fitAll(
        startTime: range.start,
        endTime: range.end,
        viewportWidth: live > 0 ? live : (width ?? kWcpSvgWidthMin).toDouble(),
      );
    }
    await exporter.writeSvgDocument(
      path,
      source: source,
      signalGroup: tab.read(signalGroupsProvider),
      timeMapper: timeMapper,
      colorScheme: host.colorScheme,
      includeAnnotations: annotations,
      svgWidth: width?.toDouble(),
    );
    final head = String.fromCharCodes(await _readHead(path, 512));
    double? attribute(String name) {
      final match = RegExp('<svg[^>]* $name="([0-9.]+)"').firstMatch(head);
      return match == null ? null : double.tryParse(match.group(1)!);
    }

    return {
      'path': path,
      'format': 'svg',
      'width': attribute('width'),
      'height': attribute('height'),
    };
  }

  /// The first [count] bytes of the file [path], or fewer if it is shorter.
  Future<List<int>> _readHead(String path, int count) async {
    final file = await File(path).open();
    try {
      return await file.read(count);
    } finally {
      await file.close();
    }
  }

  /// `wavecrux.saveSession`: saves the active tab's session to `path` as
  /// File > Save Session As… does, through the same `saveToPath`: the same
  /// bytes, the waveform's path written relative to the session's folder
  /// when the waveform is under it, and the tab's session file is `path`
  /// from then on.
  Future<Map<String, dynamic>?> _handleSaveSession(
    Map<String, dynamic> data,
  ) async {
    final path = _outputPath(data, SessionService.fileExtension);
    final tab = _activeTab;
    if (tab.read(waveformSourceProvider).value == null) {
      throw const WcpException('No waveform file loaded', code: 5);
    }
    try {
      await tab.read(sessionProvider.notifier).saveToPath(path, trigger: 'wcp');
    } on SessionSaveException catch (e) {
      throw WcpException('Session save failed: ${e.reason}', code: 4);
    }
    return {'path': path};
  }
}
