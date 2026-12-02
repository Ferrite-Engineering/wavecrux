// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wavecrux/domain/enums/stage_widget_category.dart';
import 'package:wavecrux/domain/interfaces/compound_stage_widget.dart';
import 'package:wavecrux/domain/models/signal_binding.dart';
import 'package:wavecrux/domain/models/stage_instance.dart';
import 'package:wavecrux/domain/models/stage_widget_slot.dart';
import 'package:wavecrux/features/stage/widgets/boards/board_stage_renderer.dart';
import 'package:wavecrux/features/stage/widgets/primitives/led_stage_widget.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// Stage compound widget for the FPGAwars Alhambra II, an open-hardware
/// Lattice iCE40HX4K board in the Arduino form factor.
///
/// The board exposes eight user LEDs and two push buttons. Slot names follow
/// the board's own pin names (`LED0`–`LED7`, `SW1`, `SW2` in the Icestudio
/// and apio pinouts), lower-cased like the other boards, so a design whose
/// ports are `led[7:0]`, `sw1` and `sw2` auto-binds.
class AlhambraIIStageWidget extends CompoundStageWidget {
  const AlhambraIIStageWidget();

  static const String widgetId = 'alhambra_ii';

  static const int ledCount = 8;
  static const List<String> buttonNames = ['sw1', 'sw2'];

  @override
  String get id => widgetId;

  @override
  String get displayName => 'Alhambra II';

  @override
  String get description =>
      'Open-hardware iCE40 FPGA board: 8 LEDs, 2 push buttons.';

  @override
  StageWidgetCategory get category => StageWidgetCategory.board;

  @override
  (double, double) get defaultSize => (600, 440);

  @override
  (double, double) get minSize => (420, 300);

  @override
  List<StageWidgetSlot> get slots => _slots;

  @override
  List<SignalBinding> get requiredSignals => const [];

  @override
  List<SignalBinding> get optionalSignals => [
    for (final slot in _slots)
      SignalBinding(
        name: slot.name,
        description: slot.label ?? slot.name,
        bitWidth: 1,
      ),
  ];

  static final List<StageWidgetSlot> _slots = _buildSlots();

  static List<StageWidgetSlot> _buildSlots() {
    // The LED row runs across the upper left of the board, LED7 on the left
    // and LED0 on the right, so a binary count reads the usual way round.
    const rowLeft = 0.10;
    const rowRight = 0.66;
    const cellWidth = (rowRight - rowLeft) / ledCount;
    const ledY = 0.14;
    const ledHeight = 0.13;
    final ledSlots = <StageWidgetSlot>[
      for (var i = 0; i < ledCount; i++)
        StageWidgetSlot(
          name: 'led$i',
          childWidgetId: LedStageWidget.widgetId,
          x: rowRight - cellWidth * (i + 1) + cellWidth * 0.1,
          y: ledY,
          width: cellWidth * 0.8,
          height: ledHeight,
          label: 'LED$i',
        ),
    ];

    // Two push buttons at the top right, SW1 then SW2.
    const btnSize = 0.11;
    const btnY = 0.15;
    const buttonPositions = <String, double>{'sw1': 0.76, 'sw2': 0.88};
    final btnSlots = <StageWidgetSlot>[
      for (final name in buttonNames)
        StageWidgetSlot(
          name: name,
          childWidgetId: LedStageWidget.widgetId,
          x: buttonPositions[name]! - btnSize / 2,
          y: btnY,
          width: btnSize,
          height: btnSize,
          label: name.toUpperCase(),
        ),
    ];

    return [...ledSlots, ...btnSlots];
  }
}

/// Renderer for [AlhambraIIStageWidget].
class AlhambraIIStageRenderer extends ConsumerWidget {
  const AlhambraIIStageRenderer({required this.instance, super.key});

  final StageInstance instance;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10N.of(context);
    return BoardStageScaffold(
      instance: instance,
      compound: const AlhambraIIStageWidget(),
      backdropBuilder: (context) =>
          CustomPaint(painter: AlhambraIIBackdropPainter()),
      boardName: l10n.stageAlhambraIIDisplayName,
      trademarkDisclaimer: l10n.stageAlhambraIITrademarkDisclaimer,
    );
  }
}

/// Paints a stylised Alhambra II: Arduino-shaped board, USB on the left,
/// header strips along the top and bottom edges, the iCE40 in the middle.
class AlhambraIIBackdropPainter extends CustomPainter {
  AlhambraIIBackdropPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const palette = boardPalette;
    final w = size.width;
    final h = size.height;

    final body = RRect.fromRectAndRadius(
      (Offset.zero & size).deflate(2),
      const Radius.circular(10),
    );
    canvas
      ..drawRRect(body, Paint()..color = palette.pcb)
      ..drawRRect(
        body,
        Paint()
          ..color = palette.pcbBorder
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );

    final connector = Paint()..color = palette.connector;

    // Two micro-USB connectors on the left edge (PC and power).
    for (final cy in [0.30, 0.72]) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(0, h * cy - h * 0.05, w * 0.05, h * 0.10),
          const Radius.circular(2),
        ),
        connector,
      );
    }

    // Arduino-style header strips: digital along the top right, analog and
    // power along the bottom.
    canvas
      ..drawRect(
        Rect.fromLTWH(w * 0.40, h * 0.035, w * 0.55, h * 0.045),
        connector,
      )
      ..drawRect(
        Rect.fromLTWH(w * 0.30, h * 0.915, w * 0.60, h * 0.045),
        connector,
      );

    // The FPGA.
    final chip = Rect.fromCenter(
      center: Offset(w * 0.50, h * 0.60),
      width: w * 0.24,
      height: w * 0.24,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(chip, const Radius.circular(3)),
      Paint()..color = const Color(0xFF2B2B2E),
    );
    final pin = Paint()..color = const Color(0xFFB8B8B8);
    const pins = 14;
    for (var i = 0; i < pins; i++) {
      final t = chip.left + chip.width * (i + 0.5) / pins;
      final u = chip.top + chip.height * (i + 0.5) / pins;
      final len = w * 0.012;
      final thick = w * 0.004;
      canvas
        ..drawRect(
          Rect.fromLTWH(t - thick / 2, chip.top - len, thick, len),
          pin,
        )
        ..drawRect(Rect.fromLTWH(t - thick / 2, chip.bottom, thick, len), pin)
        ..drawRect(
          Rect.fromLTWH(chip.left - len, u - thick / 2, len, thick),
          pin,
        )
        ..drawRect(Rect.fromLTWH(chip.right, u - thick / 2, len, thick), pin);
    }
    _label(
      canvas,
      size,
      'iCE40HX4K',
      chip.center.dx,
      chip.center.dy / h,
      const Color(0xFFE0E0E0),
    );

    _label(canvas, size, 'LEDs', w * 0.38, 0.33, palette.silkscreen);
    _label(canvas, size, 'SW1   SW2', w * 0.82, 0.33, palette.silkscreen);
    _label(
      canvas,
      size,
      'Alhambra II',
      w * 0.81,
      0.62,
      palette.silkscreenStrong,
      scale: 1.25,
    );
    _label(canvas, size, 'Open FPGA', w * 0.81, 0.69, palette.silkscreen);
    _label(canvas, size, 'PC', w * 0.10, 0.30, palette.silkscreen);
    _label(canvas, size, 'PWR', w * 0.10, 0.72, palette.silkscreen);
  }

  void _label(
    Canvas canvas,
    Size size,
    String text,
    double cx,
    double cyFraction,
    Color color, {
    double scale = 1,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: (size.height * 0.03 * scale).clamp(8, 22),
          letterSpacing: 1.1,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: size.width * 0.9);
    tp.paint(
      canvas,
      Offset(cx - tp.width / 2, size.height * cyFraction - tp.height / 2),
    );
  }

  @override
  bool shouldRepaint(covariant AlhambraIIBackdropPainter old) => false;
}
