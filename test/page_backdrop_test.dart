import 'package:duanju_app/ui/theme/motion.dart';
import 'package:duanju_app/ui/widgets/background_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('PageBackdrop pads an opaque surface under a transparent page', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: BackgroundImageScope(
          enabled: true,
          imagePath: '/nonexistent/background.png',
          opacity: 0.35,
          child: PageBackdrop(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: Text('page'),
            ),
          ),
        ),
      ),
    );
    // 不存在的图片走 errorBuilder，等异步加载失败落地再断言。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    final surface = Theme.of(
      tester.element(find.byType(PageBackdrop)),
    ).colorScheme.surface;
    final colored = tester.widgetList<ColoredBox>(find.byType(ColoredBox));
    expect(colored.any((box) => box.color == surface), isTrue);
    // 背景图层跟随全局锚点对齐，而不是随页裁剪错位。
    expect(find.byType(CompositedTransformFollower), findsOneWidget);
    expect(find.text('page'), findsOneWidget);
  });

  testWidgets('pushed route carries its backdrop during the transition', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          pageTransitionsTheme: pageTransitions(television: false),
          scaffoldBackgroundColor: Colors.transparent,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            backgroundColor: Colors.transparent,
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => const Scaffold(
                    backgroundColor: Colors.transparent,
                    body: Text('subpage'),
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 转场中途新页已自带不透底，前页不透过透明 scaffold 残影。
    expect(find.text('subpage'), findsOneWidget);
    expect(find.byType(PageBackdrop), findsWidgets);

    await tester.pumpAndSettle();
    expect(find.text('subpage'), findsOneWidget);
    expect(find.byType(PageBackdrop), findsWidgets);
  });
}
