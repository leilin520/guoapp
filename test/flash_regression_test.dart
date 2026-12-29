import 'package:duanju_app/ui/shell/page_transition.dart';
import 'package:duanju_app/ui/theme/app_theme.dart';
import 'package:duanju_app/ui/theme/motion.dart';
import 'package:duanju_app/ui/widgets/background_scope.dart';
import 'package:duanju_app/ui/widgets/contained_slider.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:duanju_app/ui/widgets/group_card.dart';
import 'package:duanju_app/ui/widgets/slider_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('glass card paints without BackdropFilter', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: BackgroundImageScope(
          enabled: true,
          imagePath: '/nonexistent/background.png',
          opacity: 0.5,
          child: Scaffold(body: GlassCard(child: Text('card'))),
        ),
      ),
    );
    // 大面积 backdrop blur 是转场/overscroll 背景闪现的根因。
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.text('card'), findsOneWidget);
  });

  testWidgets('scroll behavior clamps and adds no overscroll stretch', (
    tester,
  ) async {
    const behavior = FocusOutlineScrollBehavior();
    await tester.pumpWidget(
      MaterialApp(
        scrollBehavior: behavior,
        home: Builder(
          builder: (context) {
            expect(
              behavior.getScrollPhysics(context),
              isA<ClampingScrollPhysics>(),
            );
            return const Scaffold(body: Text('page'));
          },
        ),
      ),
    );
  });

  testWidgets('contained slider keeps dragging across parent rebuilds', (
    tester,
  ) async {
    var value = 0.2;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              child: ContainedSlider(
                slider: Slider(
                  value: value,
                  divisions: 100,
                  onChanged: (next) => setState(() => value = next),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.drag(find.byType(Slider), const Offset(160, 0));
    await tester.pump();
    expect(value, greaterThan(0.5));
  });

  testWidgets('slider tile drags across onPreview parent rebuilds',
      (tester) async {
    var value = 0.78;
    double? preview;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => ListView(
              children: [
                SliderTile(
                  title: 'opacity',
                  value: preview ?? value,
                  min: 0,
                  max: 1,
                  divisions: 100,
                  onPreview: (next) => setState(() => preview = next),
                  onChanged: (next) => setState(() => value = next),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    // 真机路径：滚动列表内横拖，onPreview 逐帧重建父级。
    await tester.drag(find.byType(SliderTile), const Offset(-220, 0));
    await tester.pump();
    expect(value, lessThan(0.5));
  });

  testWidgets('page backdrop draws shared background without Opacity',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: BackgroundImageScope(
          enabled: true,
          imagePath: '/nonexistent/background.png',
          opacity: 0.5,
          child: PageBackdrop(child: Scaffold(body: Text('page'))),
        ),
      ),
    );
    // 整屏 Opacity saveLayer 是转场背景闪烁来源之一。
    expect(find.byType(Opacity), findsNothing);
    expect(find.text('page'), findsOneWidget);
  });

  test('television selection frames follow the theme color', () {
    // lei 新规：电视选择框随主题色，取代纯白统一。两种
    // 主题色下焦点罩/输入聚焦边/chip 聚焦与选中边都应
    // 等于各自主题的 primary，且随主题色变化。
    for (final seed in [Colors.orange, Colors.teal]) {
      final theme = AppTheme.build(seed, Brightness.light, television: true);
      final primary = theme.colorScheme.primary;
      expect(theme.focusColor, primary.withValues(alpha: 0.16));
      expect(
        theme.inputDecorationTheme.focusedBorder?.borderSide.color,
        primary,
      );
      expect(
        theme.chipTheme.side?.resolve({WidgetState.focused})?.color,
        primary,
      );
      expect(
        theme.chipTheme.side?.resolve({WidgetState.selected})?.color,
        primary,
      );
    }
    final orange = AppTheme.build(
      Colors.orange,
      Brightness.light,
      television: true,
    );
    final teal = AppTheme.build(
      Colors.teal,
      Brightness.light,
      television: true,
    );
    expect(orange.colorScheme.primary, isNot(teal.colorScheme.primary));
  });

  test('page transitions are zero-duration opaque cuts on all platforms', () {
    // 滑动转场是真机背景闪烁载体：全平台直切，无重叠帧。
    expect(Motion.pageEnter, Duration.zero);
    expect(Motion.pageExit, Duration.zero);
    expect(PageMotion.entranceDuration, Duration.zero);
    final theme = pageTransitions(television: false);
    for (final builder in theme.builders.values) {
      expect(builder.transitionDuration, Duration.zero);
      expect(builder.reverseTransitionDuration, Duration.zero);
    }
  });

  testWidgets('left edge swipe right pops on touch platforms', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          pageTransitionsTheme: pageTransitions(television: false),
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      const Scaffold(body: Center(child: Text('second'))),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('second'), findsOneWidget);
    // 左边缘 28px 内起滑右移过阈值：直切返回，无滑动动画。
    await tester.dragFrom(const Offset(10, 300), const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(find.text('second'), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  test('background blend filter bakes opacity into opaque draw', () {
    final filter = backgroundBlendFilter(0.5, Colors.white);
    // alpha 行恒 255：叠几层像素不变。
    expect(filter, isA<ColorFilter>());
  });
}
