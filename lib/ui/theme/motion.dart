import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../widgets/background_scope.dart';

abstract final class Motion {
  static const short = Duration(milliseconds: 150);
  static const medium = Duration(milliseconds: 250);
  static const long = Duration(milliseconds: 300);

  /// 整页路由进/出时长：全平台零时长直切（秒转场）。
  /// 滑动转场在手机/平板真机始终伴随背景图闪一帧
  /// （新旧页背景层增减+被盖页重栅格），两轮修毛玻璃/
  /// 背景共用未根治；直切无重叠帧，背景与内容同帧。
  /// 代价：无边缘滑动/预测返回动画，返回键/按钮照常。
  static const pageEnter = Duration.zero;
  static const pageExit = Duration.zero;

  static const enter = Easing.emphasizedDecelerate;
  static const exit = Easing.emphasizedAccelerate;
  static const standard = Curves.easeInOutCubic;

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration of(BuildContext context, Duration duration) {
    if (reduced(context)) return Duration.zero;
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    // 电视全部秒切：内容淡入/面板/指示器不再拖 150ms，
    // 与零时长路由一致，背景与内容同帧出现不闪。
    if (scope?.television ?? false) return Duration.zero;
    return duration;
  }
}

/// 全平台转场：不透明直切，无淡入无滑动。
/// 淡入时前页透过半透明新页显形、结束闪消；电视性能也
/// 不宜整页滑动。时长归零，遥控返回不拖泥带水。
class _OpaquePageTransitionsBuilder extends PageTransitionsBuilder {
  const _OpaquePageTransitionsBuilder();

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => PageBackdrop(child: child);
}

PageTransitionsTheme pageTransitions({required bool television}) {
  // 全平台不透明直切：滑动转场是背景闪烁的载体（见 pageEnter）。
  const opaque = _OpaquePageTransitionsBuilder();
  return const PageTransitionsTheme(
    builders: {
      TargetPlatform.android: opaque,
      TargetPlatform.iOS: opaque,
      TargetPlatform.macOS: opaque,
      TargetPlatform.windows: opaque,
      TargetPlatform.linux: opaque,
      TargetPlatform.fuchsia: opaque,
    },
  );
}

/// 整页路由（零时长直切，理由见 [Motion.pageEnter]；
/// 函数名保留，避免调用方改动）。
Route<T> fadeRoute<T>(WidgetBuilder builder, {RouteSettings? settings}) =>
    PageRouteBuilder<T>(
      settings: settings,
      // opaque 与 MaterialPageRoute 一致：转场结束前页被遮蔽，
      // 配合 PageBackdrop 不透底，前页不在转场中透出、结束不闪。
      opaque: true,
      transitionDuration: Motion.pageEnter,
      reverseTransitionDuration: Motion.pageExit,
      pageBuilder: (context, _, _) => builder(context),
      transitionsBuilder: (context, animation, secondaryAnimation, child) =>
          PageBackdrop(child: child),
    );
