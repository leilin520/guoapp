import 'package:duanju_app/page_animation.dart';
import 'package:duanju_app/ui/shell/page_transition.dart';
import 'package:duanju_app/ui/theme/motion.dart';
import 'package:duanju_app/ui/widgets/motion/motion_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('page transitions are instant on television, near-instant else', () {
    expect(Motion.pageEnter, const Duration(milliseconds: 120));
    expect(Motion.pageExit, const Duration(milliseconds: 100));
    expect(PageMotion.entranceDuration, Motion.pageEnter);
    expect(
      PageMotion.nonlinearDuration,
      lessThanOrEqualTo(const Duration(milliseconds: 160)),
    );
    for (final builder in pageTransitions(television: true).builders.values) {
      expect(builder.transitionDuration, Duration.zero);
      expect(builder.reverseTransitionDuration, Duration.zero);
    }
    for (final builder
        in pageTransitions(television: false).builders.values) {
      expect(builder.transitionDuration, Motion.pageEnter);
      expect(builder.reverseTransitionDuration, Motion.pageExit);
    }
  });

  testWidgets('PageAnimation.none swaps pages on the first frame', (
    tester,
  ) async {
    Widget stack(int index) => MaterialApp(
      home: AnimatedPageStack(
        index: index,
        animation: PageAnimation.none,
        children: const [Text('page-a'), Text('page-b')],
      ),
    );
    await tester.pumpWidget(stack(0));
    await tester.pumpWidget(stack(1));
    await tester.pump();
    expect(find.text('page-a'), findsNothing);
    expect(find.text('page-b'), findsOneWidget);
  });

  testWidgets('EnterOnce shows content on the first frame, no stagger fade', (
    tester,
  ) async {
    final played = <Object>{};
    await tester.pumpWidget(
      MaterialApp(
        home: EnterOnce(
          id: 'section-3',
          played: played,
          index: 3,
          child: const Text('content'),
        ),
      ),
    );
    // 首帧即全不透明显示，不等交错延迟/淡入。
    expect(find.text('content'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(EnterOnce),
        matching: find.byType(FadeTransition),
      ),
      findsNothing,
    );
    expect(played, contains('section-3'));
  });

  testWidgets('tab entrance keeps previous page under incoming page', (
    tester,
  ) async {
    Widget stack(int index) => MaterialApp(
      home: AnimatedPageStack(
        index: index,
        animation: PageAnimation.fadeSlide,
        children: const [Text('page-a'), Text('page-b')],
      ),
    );
    await tester.pumpWidget(stack(0));
    await tester.pumpWidget(stack(1));
    await tester.pump(const Duration(milliseconds: 50));
    // 入场中途旧页仍垫底填边缘缝，不先露背景。
    expect(find.text('page-a'), findsOneWidget);
    expect(find.text('page-b'), findsOneWidget);
    await tester.pumpAndSettle();
    // 入场结束旧页移除，只剩当前页。
    expect(find.text('page-a'), findsNothing);
    expect(find.text('page-b'), findsOneWidget);
  });
}
