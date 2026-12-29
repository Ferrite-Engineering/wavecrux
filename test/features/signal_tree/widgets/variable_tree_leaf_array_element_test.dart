// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// A signal-tree row for an array element (wavecrux#139): the row reads the
// element's own name (`cam_dphy_dat[0]`, not `[0]`) and drags like any other
// signal, carrying its signal reference to a drop target with its full path
// on the drag chip. The variable comes from the hierarchy rewrite applied to
// the shape wellen builds for Verilator's `cam_dphy_dat[0]` under scope
// `cam_dphy_dat`.

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/signal_tree/widgets/variable_tree_leaf.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';
import 'package:wavecrux/services/waveform/array_element_names.dart';
import 'package:wavecrux/shared/widgets/signal_drag_chip.dart';

Variable _element() {
  const split = 'top.cam_dphy_dat.cam_dphy_dat';
  final roots = nameArrayElements(const [
    Scope(
      name: 'top',
      type: ScopeType.module,
      path: 'top',
      childScopes: [
        Scope(
          name: 'cam_dphy_dat',
          type: ScopeType.module,
          path: 'top.cam_dphy_dat',
          childScopes: [
            Scope(
              name: 'cam_dphy_dat',
              type: ScopeType.vhdlArray,
              path: split,
              variables: [
                Variable(
                  name: '[0]',
                  varType: VarType.wire,
                  direction: VarDirection.unknown,
                  signalRef: '17',
                  scopePath: split,
                  bitWidth: 2,
                ),
              ],
            ),
          ],
        ),
      ],
    ),
  ]);
  return roots.single.childScopes.single.variables.single;
}

void main() {
  // The element name is the dump's, in every locale.
  for (final locale in L10N.supportedLocales) {
    testWidgets('the row reads the element name and drags its ref '
        '(${locale.toLanguageTag()})', (tester) async {
      await _rowDrags(tester, locale);
    });
  }
}

Future<void> _rowDrags(WidgetTester tester, Locale locale) async {
  final element = _element();
  String? dropped;
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: L10N.localizationsDelegates,
        supportedLocales: L10N.supportedLocales,
        home: Scaffold(
          body: Column(
            children: [
              VariableTreeLeaf(variable: element),
              const SizedBox(height: 80),
              DragTarget<String>(
                onAcceptWithDetails: (d) => dropped = d.data,
                builder: (_, _, _) => const SizedBox(
                  key: Key('drop'),
                  width: 300,
                  height: 80,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();

  expect(find.text('cam_dphy_dat[0]'), findsOneWidget);
  expect(find.text('[0]'), findsNothing);

  // Pull sideways to pick it up (horizontal affinity), then drop.
  final start = tester.getCenter(find.text('cam_dphy_dat[0]'));
  final gesture = await tester.startGesture(start);
  await gesture.moveBy(const Offset(40, 0));
  await tester.pump();
  expect(
    find.descendant(
      of: find.byType(SignalDragChip),
      matching: find.text('top.cam_dphy_dat.cam_dphy_dat[0]'),
    ),
    findsOneWidget,
  );
  await gesture.moveTo(tester.getCenter(find.byKey(const Key('drop'))));
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();

  expect(dropped, '17');
}
