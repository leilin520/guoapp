import 'package:duanju_app/ui/theme/app_theme.dart';
import 'package:duanju_app/ui/widgets/background_scope.dart';
import 'package:duanju_app/ui/widgets/contained_slider.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:duanju_app/ui/widgets/group_card.dart';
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

  test('television selection frames are pure white in theme', () {
    final theme = AppTheme.build(
      Colors.orange,
      Brightness.light,
      television: true,
    );
    expect(theme.focusColor, Colors.white.withValues(alpha: 0.16));
    expect(
      theme.inputDecorationTheme.focusedBorder?.borderSide.color,
      Colors.white,
    );
    expect(
      theme.chipTheme.side?.resolve({WidgetState.focused})?.color,
      Colors.white,
    );
    expect(
      theme.chipTheme.side?.resolve({WidgetState.selected})?.color,
      Colors.white,
    );
  });
}
