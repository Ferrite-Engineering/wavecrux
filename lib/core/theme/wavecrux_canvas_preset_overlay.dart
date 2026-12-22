// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_material/crux_material.dart' show Color;
import 'package:crux_theme/crux_theme.dart';

/// WaveCrux's waveform-canvas values for each shared built-in
/// preset.
///
/// These tokens live here, behind the `PresetTokenOverlay` seam,
/// rather than inside `crux_theme`'s `builtinPresets()`: a palette in
/// the shared package would ship NetCrux, LintCrux and SimCrux a full
/// waveform palette they can never paint with (and would expose it in
/// their Settings -> Appearance).
///
/// Cursors, markers and the time ruler:
///
/// - Crux Dark and Crux Light paint the per-brightness cursor palette the
///   app has always used, on the preset's panel surface behind the ruler.
/// - Solarized Dark, High Contrast Dark, Oscilloscope and OLED XR paint
///   their own designed cursor, marker and ruler colors (OLED XR, for
///   example, avoids a fine blue cursor line on birdbath optics).
/// - `marker.flagText` equals `marker.flag` in every preset: the letter is
///   drawn on the ruler below its triangle, not on the triangle, so it takes
///   the triangle's color to stay legible on the ruler background.
/// - `cursor.delta` and `marker.line` are transparent, so the overlays they
///   color stay off until a theme pack or a Color override sets them.
const PresetTokenOverlay waveCruxCanvasPresetOverlay = PresetTokenOverlay(
  categoryId: 'canvas',
  byPresetId: <String, Map<String, Color>>{
    'crux-dark': <String, Color>{
      'background': Color(0xFF1A1A1A),
      'lane.backgroundOdd': Color(0xFF1A1A1A),
      'lane.backgroundEven': Color(0xFF1F1F1F),
      'lane.divider': Color(0xFF2D2D2D),
      'group.header': Color(0xFF252525),
      'signal.x.fill': Color(0xFFFF2222),
      'signal.x.hatch': Color(0xFFFF4444),
      'signal.z.line': Color(0xFF888888),
      'cursor.primary': Color(0xFFFFEE58),
      'cursor.secondary': Color(0xFF29B6F6),
      'cursor.delta': Color(0x00000000),
      'marker.line': Color(0x00000000),
      'marker.flag': Color(0xFFF48FB1),
      'marker.flagText': Color(0xFFF48FB1),
      'ruler.background': Color(0xFF141418),
      'ruler.tick': Color(0xFF565668),
      'ruler.tickMajor': Color(0xFF999999),
      'ruler.label': Color(0xFF8888A0),
      'ruler.cursorTime': Color(0xFF29B6F6),
      'selection': Color(0x22FFFFFF),
    },
    'crux-light': <String, Color>{
      'background': Color(0xFFF5F5F5),
      'lane.backgroundOdd': Color(0xFFF5F5F5),
      'lane.backgroundEven': Color(0xFFEFEFEF),
      'lane.divider': Color(0xFFCCCCCC),
      'group.header': Color(0xFFE8E8E8),
      'signal.x.fill': Color(0xFFCC1111),
      'signal.x.hatch': Color(0xFF991111),
      'signal.z.line': Color(0xFF888888),
      'cursor.primary': Color(0xFFE65100),
      'cursor.secondary': Color(0xFF0277BD),
      'cursor.delta': Color(0x00000000),
      'marker.line': Color(0x00000000),
      'marker.flag': Color(0xFFC2185B),
      'marker.flagText': Color(0xFFC2185B),
      'ruler.background': Color(0xFFFFFFFF),
      'ruler.tick': Color(0xFF8888A0),
      'ruler.tickMajor': Color(0xFF555555),
      'ruler.label': Color(0xFF565668),
      'ruler.cursorTime': Color(0xFF0277BD),
      'selection': Color(0x220066CC),
    },
    'solarized-dark': <String, Color>{
      'background': Color(0xFF002B36),
      'lane.backgroundOdd': Color(0xFF002B36),
      'lane.backgroundEven': Color(0xFF073642),
      'lane.divider': Color(0xFF0A4652),
      'group.header': Color(0xFF073642),
      'signal.x.fill': Color(0xFFDC322F),
      'signal.x.hatch': Color(0xFFFF4444),
      'signal.z.line': Color(0xFF586E75),
      'cursor.primary': Color(0xFFB58900),
      'cursor.secondary': Color(0xFFCB4B16),
      'cursor.delta': Color(0x00000000),
      'marker.line': Color(0x00000000),
      'marker.flag': Color(0xFF268BD2),
      'marker.flagText': Color(0xFF268BD2),
      'ruler.background': Color(0xFF073642),
      'ruler.tick': Color(0xFF586E75),
      'ruler.tickMajor': Color(0xFF839496),
      'ruler.label': Color(0xFF93A1A1),
      'ruler.cursorTime': Color(0xFFB58900),
      'selection': Color(0x22268BD2),
    },
    'high-contrast-dark': <String, Color>{
      'background': Color(0xFF000000),
      'lane.backgroundOdd': Color(0xFF000000),
      'lane.backgroundEven': Color(0xFF0D0D0D),
      'lane.divider': Color(0xFF444444),
      'group.header': Color(0xFF1A1A1A),
      'signal.x.fill': Color(0xFFFF0000),
      'signal.x.hatch': Color(0xFFFF6666),
      'signal.z.line': Color(0xFFAAAAAA),
      'cursor.primary': Color(0xFFFFFF00),
      'cursor.secondary': Color(0xFF00FFFF),
      'cursor.delta': Color(0x00000000),
      'marker.line': Color(0x00000000),
      'marker.flag': Color(0xFF00FFFF),
      'marker.flagText': Color(0xFF00FFFF),
      'ruler.background': Color(0xFF000000),
      'ruler.tick': Color(0xFF666666),
      'ruler.tickMajor': Color(0xFFAAAAAA),
      'ruler.label': Color(0xFFFFFFFF),
      'ruler.cursorTime': Color(0xFFFFFF00),
      'selection': Color(0x44FFFFFF),
    },
    'oscilloscope': <String, Color>{
      'background': Color(0xFF000000),
      'lane.backgroundOdd': Color(0xFF000000),
      'lane.backgroundEven': Color(0xFF030A03),
      'lane.divider': Color(0xFF0F2A0F),
      'group.header': Color(0xFF071507),
      'signal.x.fill': Color(0xFFFF3300),
      'signal.x.hatch': Color(0xFFFF6644),
      'signal.z.line': Color(0xFF445544),
      'cursor.primary': Color(0xFF00FF41),
      'cursor.secondary': Color(0xFF66FF88),
      'cursor.delta': Color(0x00000000),
      'marker.line': Color(0x00000000),
      'marker.flag': Color(0xFF66FF88),
      'marker.flagText': Color(0xFF66FF88),
      'ruler.background': Color(0xFF000000),
      'ruler.tick': Color(0xFF1A4A1A),
      'ruler.tickMajor': Color(0xFF2A7A2A),
      'ruler.label': Color(0xFF00FF41),
      'ruler.cursorTime': Color(0xFF00FF41),
      'selection': Color(0x2200FF41),
    },
    'oled-xr': <String, Color>{
      'background': Color(0xFF000000),
      'lane.backgroundOdd': Color(0xFF000000),
      'lane.backgroundEven': Color(0xFF0A0A0A),
      'lane.divider': Color(0xFF1C1C1C),
      'group.header': Color(0xFF101010),
      'signal.x.fill': Color(0xFFFF3B3B),
      'signal.x.hatch': Color(0xFFFF7070),
      'signal.z.line': Color(0xFF9AA0A6),
      'cursor.primary': Color(0xFFFFD400),
      'cursor.secondary': Color(0xFF00E5FF),
      'cursor.delta': Color(0x00000000),
      'marker.line': Color(0x00000000),
      'marker.flag': Color(0xFF34FF8A),
      'marker.flagText': Color(0xFF34FF8A),
      'ruler.background': Color(0xFF000000),
      'ruler.tick': Color(0xFF5A5A5A),
      'ruler.tickMajor': Color(0xFF9AA0A6),
      'ruler.label': Color(0xFFE8E8E8),
      'ruler.cursorTime': Color(0xFFFFD400),
      'selection': Color(0x2AFFFFFF),
    },
  },
);
