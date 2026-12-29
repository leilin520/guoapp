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
  ) => _wrapEdgeBack(context, route.settings.name, child);
}

/// 手机/平板左边缘右滑返回包裹（见 [_EdgeBackGesture]）：
/// 零时长直切取消了系统滑动返回手势，这里补回——滑过
/// 阈值直接返回，不带滑动动画，与直切兼容、不闪背景。
/// 电视（遥控）与桌面（鼠标）不启用；直播播放页左边缘
/// 是频道抽屉呼出区，同样不启用。
Widget _wrapEdgeBack(
  BuildContext context,
  String? routeName,
  Widget child,
) {
  final page = PageBackdrop(child: child);
  final platform = defaultTargetPlatform;
  final touchPlatform =
      platform == TargetPlatform.android || platform == TargetPlatform.iOS;
  final television =
      context.getInheritedWidgetOfExactType<AppScope>()?.television ?? false;
  if (!touchPlatform ||
      television ||
      routeName == livePlaybackRouteName) {
    return page;
  }
  return _EdgeBackGesture(child: page);
}

/// 直播播放页路由名：左边缘右滑归频道抽屉，不做返回。
const livePlaybackRouteName = 'live-playback';

/// 左边缘 28px 内起滑、右移过 64px 且纵移不过半时返回。
/// 用 Listener 原始指针（translucent）不进手势竞技场，
/// 不抢页面内横滑列表/滑竿；触发后零时长直切返回。
class _EdgeBackGesture extends StatefulWidget {
  const _EdgeBackGesture({required this.child});
  final Widget child;

  @override
  State<_EdgeBackGesture> createState() => _EdgeBackGestureState();
}

class _EdgeBackGestureState extends State<_EdgeBackGesture> {
  int? _pointer;
  Offset? _start;
  var _fired = false;

  void _down(PointerDownEvent event) {
    if (_pointer != null || event.position.dx > 28) return;
    _pointer = event.pointer;
    _start = event.position;
    _fired = false;
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer != _pointer || _fired) return;
    final start = _start;
    if (start == null) return;
    final delta = event.position - start;
    if (delta.dx < 64 || delta.dy.abs() > delta.dx / 2) return;
    _fired = true;
    final navigator = Navigator.maybeOf(context);
    if (navigator != null && navigator.canPop()) {
      navigator.maybePop();
    }
  }

  void _end(PointerEvent event) {
    if (event.pointer == _pointer) {
      _pointer = null;
      _start = null;
    }
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: _down,
    onPointerMove: _move,
    onPointerUp: _end,
    onPointerCancel: _end,
    child: widget.child,
  );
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
          _wrapEdgeBack(context, settings?.name, child),
    );

