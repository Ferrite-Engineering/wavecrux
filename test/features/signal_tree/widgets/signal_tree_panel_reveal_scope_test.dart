// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'package:crux_material/crux_material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavecrux/domain/enums/scope_type.dart';
import 'package:wavecrux/domain/enums/var_direction.dart';
import 'package:wavecrux/domain/enums/var_type.dart';
import 'package:wavecrux/domain/models/scope.dart';
import 'package:wavecrux/domain/models/variable.dart';
import 'package:wavecrux/features/signal_tree/providers/signal_tree_providers.dart';
import 'package:wavecrux/features/signal_tree/widgets/scope_tree_node.dart';
import 'package:wavecrux/features/signal_tree/widgets/signal_tree_panel.dart';
import 'package:wavecrux/l10n/generated/l10n.dart';

/// Revealing a scope in the tree: what the editor host's terminal links do
/// with a scope name.
void main() {
  Scope module(String path, {List<Scope> children = const []}) => Scope(
    name: path.split('.').last,
    type: ScopeType.module,
    path: path,
    childScopes: children,
    variables: [
      Variable(
        name: 'clk',
        varType: VarType.wire,
        direction: VarDirection.unknown,
        signalRef: '$path.clk',
        scopePath: path,
        bitWidth: 1,
      ),
    ],
  );

  // `top` holds 40 modules; the last holds `core`, far below the fold.
  final scopes = [
    module(
      'top',
      children: [
        for (var i = 0; i < 39; i++) module('top.mod$i'),
        module('top.last', children: [module('top.last.core')]),
      ],
    ),
  ];

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hierarchyProvider.overrideWith((_) => AsyncData(scopes)),
        ],
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: L10N.localizationsDelegates,
          supportedLocales: L10N.supportedLocales,
          home: const Scaffold(body: SignalTreePanel()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(SignalTreePanel)),
    );
  }

  Finder row(String name) => find.widgetWithText(ScopeTreeNode, name);

  bool selected(WidgetTester tester, String name) => tester
      .widget<Semantics>(
        find.descendant(of: row(name), matching: find.byType(Semantics)).first,
      )
      .properties
      .selected!;

  Color? background(WidgetTester tester, String name) => tester
      .widget<Container>(
        find.descendant(of: row(name), matching: find.byType(Container)).first,
      )
      .color;

  for (final locale in const [
    Locale('en'),
    Locale('zh', 'CN'),
    Locale('ja'),
    Locale('ko'),
  ]) {
    testWidgets('reveals a scope in $locale', (tester) async {
      final container = await pump(tester, locale: locale);
      container.read(revealedScopeProvider.notifier).request('top.last');
      await tester.pumpAndSettle();
      expect(selected(tester, 'last'), isTrue);
      // The selection is visible, not only announced.
      expect(background(tester, 'last'), isNot(Colors.transparent));
      expect(background(tester, 'mod38'), Colors.transparent);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('expands the scopes above it, scrolls to it and selects it', (
    tester,
  ) async {
    final container = await pump(tester);
    expect(row('core'), findsNothing);

    container.read(revealedScopeProvider.notifier).request('top.last.core');
    await tester.pumpAndSettle();

    expect(row('core'), findsOneWidget);
    expect(selected(tester, 'core'), isTrue);
    // Its ancestors are open, and the scope itself is not.
    expect(container.read(expandedScopesProvider), {'top', 'top.last'});
  });

  testWidgets('a search that would hide the scope is cleared', (tester) async {
    final container = await pump(tester);
    container
        .read(signalSearchQueryProvider.notifier)
        .setQuery(query: 'nothing-matches-this');
    await tester.pumpAndSettle();

    container.read(revealedScopeProvider.notifier).request('top.last.core');
    await tester.pumpAndSettle();

    expect(container.read(signalSearchQueryProvider), isEmpty);
    expect(row('core'), findsOneWidget);
  });

  testWidgets('selecting a signal or clicking a scope drops the selection', (
    tester,
  ) async {
    final container = await pump(tester);
    container.read(revealedScopeProvider.notifier).request('top.mod0');
    await tester.pumpAndSettle();
    expect(selected(tester, 'mod0'), isTrue);

    container
        .read(selectedVariablesProvider.notifier)
        .selectOnly('top.mod0.clk');
    await tester.pumpAndSettle();
    expect(selected(tester, 'mod0'), isFalse);

    container.read(revealedScopeProvider.notifier).request('top.mod0');
    await tester.pumpAndSettle();
    await tester.tap(row('mod1'));
    await tester.pumpAndSettle();
    expect(container.read(revealedScopeProvider), isNull);
  });

  testWidgets('a scope the waveform does not have changes nothing', (
    tester,
  ) async {
    final container = await pump(tester);
    container.read(revealedScopeProvider.notifier).request('top.nope');
    await tester.pumpAndSettle();
    expect(container.read(expandedScopesProvider), isEmpty);
    expect(tester.takeException(), isNull);
  });
}
