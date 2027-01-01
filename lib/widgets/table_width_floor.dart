// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:math' as math;

import 'package:crux_material/crux_material.dart';

/// Keeps a table at least [floor] wide, and scrolls it sideways in a
/// narrower pane.
///
/// [child] holds the header and the rows together, so the one scroll view
/// moves both. It is laid out at the pane's height, which lets it be a
/// `Column` with an `Expanded` list.
class TableWidthFloor extends StatefulWidget {
  /// Creates the floor of [floor] logical pixels around [child].
  const TableWidthFloor({required this.floor, required this.child, super.key});

  /// The narrowest the table is laid out.
  final double floor;

  /// The header and rows.
  final Widget child;

  @override
  State<TableWidthFloor> createState() => _TableWidthFloorState();
}

class _TableWidthFloorState extends State<TableWidthFloor> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Scrollbar(
      controller: _controller,
      child: SingleChildScrollView(
        controller: _controller,
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: math.max(widget.floor, constraints.maxWidth),
          height: constraints.maxHeight,
          child: widget.child,
        ),
      ),
    ),
  );
}
