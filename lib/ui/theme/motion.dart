import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_scope.dart';
import '../widgets/background_scope.dart';

abstract final class Motion {
  static const short = Duration(milliseconds: 150);
  static const medium = Duration(milliseconds: 250);
  static const long = Duration(milliseconds: 300);

  /// 整页路由进/出时长（非电视）：极短滑动保留边缘/预测返回
  /// 手势，观感近秒切；电视走零时长直切（见 pageTransitions）。
  /// 原 300/250（iOS 甚至走 Cupertino 默认更长）是进出页
  /// 延迟感的主源，详情回点播在电视上零时长无此问题。
  static const pageEnter = Duration(milliseconds: 120);
  static const pageExit = Duration(milliseconds: 100);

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

/// 不透明滑动转场：新页全宽从右滑入，前页轻微视差左移。
///
/// 旧 Fade+Scale 转场中新页半透明且缩放留边，前页透过显形，
/// 转场结束又被 opaque 路由遮蔽，闪一下消失。滑动转场里新页
/// 始终不透明（PageBackdrop 垫不透底，背景图开启时 scaffold
/// 透明也不透出前页），未覆盖区露出的前页随滑入自然收窄，
/// 结束时严丝合缝，无残留闪烁。
Widget _slideTransition(
  Animation<double> animation,
  Animation<double> secondaryAnimation,
  Widget child,
) {
  final enter = CurvedAnimation(
    parent: animation,
    curve: Motion.enter,
    reverseCurve: Motion.exit,
  );
  final parallax = CurvedAnimation(
    parent: secondaryAnimation,
    curve: Motion.enter,
    reverseCurve: Motion.exit,
  );
  return SlideTransition(
    position: Tween(
      begin: const Offset(1, 0),
      end: Offset.zero,
    ).animate(enter),
    child: SlideTransition(
      // 被新页覆盖时本页左移三成视差；新页全宽不透明，
      // 两页覆盖范围始终重叠，不露底缝。
      position: Tween(
        begin: Offset.zero,
        end: const Offset(-0.3, 0),
      ).animate(parallax),
      child: DecoratedBox(
        // 左缘投影区分同底色两页；静止时投影在屏外不可见。
        decoration: const BoxDecoration(
          boxShadow: [
            BoxShadow(
              color: Color(0x2E000000),
              blurRadius: 16,
              offset: Offset(-4, 0),
            ),
          ],
        ),
        child: PageBackdrop(child: child),
      ),
    ),
  );
}

class _SlidePageTransitionsBuilder extends PageTransitionsBuilder {
  const _SlidePageTransitionsBuilder();

  @override
  Duration get transitionDuration => Motion.pageEnter;

  @override
  Duration get reverseTransitionDuration => Motion.pageExit;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final reduced = Motion.reduced(context);
    Widget transition() => reduced
        ? PageBackdrop(child: child)
        : _slideTransition(animation, secondaryAnimation, child);

    if (defaultTargetPlatform != TargetPlatform.android || reduced) {
      return transition();
    }
    return _BackGesture(route: route, child: transition());
  }
}

class _BackGesture extends StatefulWidget {
  const _BackGesture({required this.route, required this.child});
  final PageRoute<dynamic> route;
  final Widget child;

  @override
  State<_BackGesture> createState() => _BackGestureState();
}

class _BackGestureState extends State<_BackGesture>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  static const _held = .9999;

  late final _progress = AnimationController(vsync: this);
  var _edge = SwipeEdge.left;
  var _active = false;
  var _committed = false;

  PageRoute<dynamic> get _route => widget.route;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _route.animation?.removeStatusListener(_opened);
    _progress.dispose();
    super.dispose();
  }

  bool get _canPop {
    final route = _route;
    final navigator = route.navigator;
    return navigator != null &&
        !navigator.userGestureInProgress &&
        route.isCurrent &&
        !route.isFirst &&
        !route.fullscreenDialog &&
        !route.willHandlePopInternally &&
        route.popDisposition != RoutePopDisposition.doNotPop;
  }

  void _opened(AnimationStatus status) {
    if (!status.isCompleted) return;
    _route.animation?.removeStatusListener(_opened);
    if (_active && !_committed) {
      _route.handleUpdateBackGestureProgress(progress: _held);
    }
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (backEvent.isButtonEvent) return false;
    if (_active && !_committed) {
      _progress.value = backEvent.progress;
      return true;
    }
    if (!_canPop) return false;
    _route.navigator!.didStartUserGesture();
    final animation = _route.animation!;
    if (animation.isCompleted) {
      _route.handleUpdateBackGestureProgress(progress: _held);
    } else {
      animation.addStatusListener(_opened);
    }
    _active = true;
    _committed = false;
    setState(() => _edge = backEvent.swipeEdge);
    _progress.value = backEvent.progress;
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    if (_active && !_committed) _progress.value = backEvent.progress;
  }

  @override
  void handleCancelBackGesture() {
    if (!_active || _committed) return;
    _progress
        .animateTo(
          0,
          duration: Motion.of(context, Motion.medium),
          curve: Motion.standard,
        )
        .whenCompleteOrCancel(() {
          if (!mounted || !_active || _committed || _progress.value > 0) {
            return;
          }
          _route.animation?.removeStatusListener(_opened);
          _active = false;
          _route.handleCancelBackGesture();
        });
  }

  @override
  void handleCommitBackGesture() {
    if (!_active || _committed) return;
    _route.animation?.removeStatusListener(_opened);
    _committed = true;
    final navigator = _route.navigator!;
    final animation = _route.animation!;
    navigator.pop();
    if (!animation.isAnimating) return navigator.didStopUserGesture();
    late final AnimationStatusListener closed;
    closed = (status) {
      if (status.isAnimating) return;
      animation.removeStatusListener(closed);
      navigator.didStopUserGesture();
    };
    animation.addStatusListener(closed);
  }

  @override
  Widget build(BuildContext context) => _BackGestureTransition(
    progress: _progress,
    edge: _edge,
    child: widget.child,
  );
}

class _BackGestureTransition extends AnimatedWidget {
  const _BackGestureTransition({
    required Animation<double> progress,
    required this.edge,
    required this.child,
  }) : super(listenable: progress);
  final SwipeEdge edge;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final progress = (listenable as Animation<double>).value;
    final width = MediaQuery.sizeOf(context).width;
    final shift = (width / 20 - 8) * progress;
    return Transform.translate(
      offset: Offset(edge == SwipeEdge.left ? shift : -shift, 0),
      child: Transform.scale(
        scale: 1 - 0.1 * progress,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(32 * progress),
          clipBehavior: progress > 0 ? Clip.antiAlias : Clip.none,
          child: child,
        ),
      ),
    );
  }
}

/// 电视转场：不透明直切，无淡入无滑动。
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

/// iOS/macOS 滑动转场同样先给新页垫不透底再滑动，
/// 否则透明 scaffold 让前页透过新页残影、转场结束闪一下消失。
class _CupertinoPageTransitionsBuilder
    extends CupertinoPageTransitionsBuilder {
  const _CupertinoPageTransitionsBuilder();

  // 不覆写时长会走 Cupertino 默认长转场（进出页明显拖沓），
  // 与 Android 滑动统一极短时长，边缘滑动返回手势保留。
  @override
  Duration get transitionDuration => Motion.pageEnter;

  @override
  Duration get reverseTransitionDuration => Motion.pageExit;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => super.buildTransitions(
    route,
    context,
    animation,
    secondaryAnimation,
    PageBackdrop(child: child),
  );
}

PageTransitionsTheme pageTransitions({required bool television}) {
  if (television) {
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
  const slide = _SlidePageTransitionsBuilder();
  return const PageTransitionsTheme(
    builders: {
      TargetPlatform.android: slide,
      TargetPlatform.iOS: _CupertinoPageTransitionsBuilder(),
      TargetPlatform.macOS: _CupertinoPageTransitionsBuilder(),
      TargetPlatform.windows: slide,
      TargetPlatform.linux: slide,
      TargetPlatform.fuchsia: slide,
    },
  );
}

/// 整页路由（原淡入实现已改不透明滑动，理由见 [_slideTransition]；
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
          Motion.reduced(context)
              ? PageBackdrop(child: child)
              : _slideTransition(animation, secondaryAnimation, child),
    );
