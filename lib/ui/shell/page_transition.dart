import 'package:flutter/material.dart';

import '../../page_animation.dart';
import '../widgets/background_scope.dart';

// Adapted from LimbusCalc's lib/shell/page_transition.dart (GPL-3.0).

abstract final class PageMotion {
  // 页栈切换极短时长（原 220/320）：标签/分类/设置分组
  // 进出近秒切，旧页垫底逻辑不变，背景内容同步不闪；
  // 电视另由 PageAnimationScope 强制 none 直切。
  static const Duration entranceDuration = Duration(milliseconds: 120);
  static const Curve entranceCurve = Curves.easeOutCubic;

  static const double entranceDistance = 24;

  static const Duration nonlinearDuration = Duration(milliseconds: 160);
  static const Curve nonlinearCurve = Curves.easeInOutCubic;

  static const Duration railIndicatorDuration = Duration(milliseconds: 200);
  static const Curve railIndicatorCurve = Curves.easeInOutCubic;

  static Duration durationFor(PageAnimation mode) =>
      mode == PageAnimation.nonlinear ? nonlinearDuration : entranceDuration;
}

class PageAnimationScope extends InheritedWidget {
  const PageAnimationScope({
    super.key,
    required this.animation,
    required super.child,
  });

  final PageAnimation animation;

  static PageAnimation of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<PageAnimationScope>()
          ?.animation ??
      PageAnimation.defaultMode;

  @override
  bool updateShouldNotify(PageAnimationScope oldWidget) =>
      oldWidget.animation != animation;
}

class _Motion {
  const _Motion(this.index, this.from, this.to);

  final int index;
  final double from;
  final double to;

  double at(double t) => from + (to - from) * t;
}

class AnimatedPageStack extends StatefulWidget {
  const AnimatedPageStack({
    super.key,
    required this.index,
    required this.animation,
    required this.children,
    this.keepAlive = true,
    this.fullWidthSlide = false,
    this.fadeLeadingEdge = false,
    this.pageBackdrop = true,
  });

  final int index;
  final PageAnimation animation;
  final List<Widget> children;

  final bool keepAlive;
  final bool fullWidthSlide;
  final bool fadeLeadingEdge;

  /// 每页垫不透底（PageBackdrop）：背景图开启时页面透明，
  /// 滑动切换时滑出页会透过滑入页残影。子页本身是路由时
  /// （外壳标签页）路由转场已垫底，关掉避免叠两层。
  final bool pageBackdrop;

  @override
  State<AnimatedPageStack> createState() => _AnimatedPageStackState();
}

class _AnimatedPageStackState extends State<AnimatedPageStack>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PageMotion.durationFor(widget.animation),
    value: 1,
  )..addStatusListener(_onStatus);

  double _direction = 1;

  _Motion? _incoming;
  _Motion? _outgoing;

  /// 非全宽入场（fadeSlide/fade）期间垫在入场页之下的旧页：
  /// 入场页只平移 24px 且自带不透底，旧页留着填平移露出的
  /// 边缘缝，转场中不先露全局背景、内容随后才到。入场结束
  /// 时缝已闭合，移除旧页不闪。
  int? _leaving;

  Curve get _slideCurve => widget.animation == PageAnimation.nonlinear
      ? PageMotion.nonlinearCurve
      : PageMotion.entranceCurve;

  double get _t => _slideCurve.transform(_controller.value);

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        (_outgoing != null || _leaving != null)) {
      setState(() {
        _outgoing = null;
        _leaving = null;
      });
    }
  }

  @override
  void didUpdateWidget(AnimatedPageStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation ||
        oldWidget.fullWidthSlide != widget.fullWidthSlide) {
      _incoming = _outgoing = null;
      _leaving = null;
      _controller.value = 1;
    }
    if (oldWidget.index == widget.index) return;
    final next = widget.index;
    _direction = next > oldWidget.index ? 1 : -1;

    switch (widget.animation) {
      case PageAnimation.none:
        _incoming = _outgoing = null;
        _leaving = null;
        _controller.value = 1;
        return;
      case PageAnimation.fadeSlide when widget.fullWidthSlide:
        _leaving = null;
        _retargetSlide(oldWidget.index, next);
        _controller.duration = PageMotion.entranceDuration;
      case PageAnimation.fadeSlide || PageAnimation.fade:
        _incoming = _outgoing = null;
        // 旧页垫底到入场结束（见 _leaving），不先露背景。
        _leaving = oldWidget.index;
        _controller.duration = widget.keepAlive
            ? PageMotion.entranceDuration
            : const Duration(milliseconds: 100);
      case PageAnimation.nonlinear:
        _leaving = null;
        _retargetSlide(oldWidget.index, next);
        _controller.duration = PageMotion.nonlinearDuration;
    }
    _controller.forward(from: 0);
  }

  void _retargetSlide(int previous, int next) {
    final visible = <int, double>{};
    if (_controller.isAnimating && _incoming != null) {
      visible[_incoming!.index] = _incoming!.at(_t);
      if (_outgoing case final out?) visible[out.index] = out.at(_t);
    } else {
      visible[previous] = 0;
    }
    int? leaving;
    for (final MapEntry(key: i, value: x) in visible.entries) {
      if (i == next) continue;
      if (leaving == null || x.abs() < visible[leaving]!.abs()) leaving = i;
    }
    final direction = leaving == null || next > leaving ? 1.0 : -1.0;
    _incoming = _Motion(next, visible[next] ?? direction, 0);
    _outgoing = leaving == null
        ? null
        : _Motion(leaving, visible[leaving]!, -direction);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 旧页（_leaving）排最底，入场页在其上平移盖住；
    // 槽位带 key，重排不丢各页状态。
    final leaving = _leaving != widget.index ? _leaving : null;
    final order = [
      if (leaving != null) leaving,
      for (var i = 0; i < widget.children.length; i++)
        if (i != leaving) i,
    ];
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          for (final i in order)
            _PageSlot(
              key: ValueKey(i),
              active: i == widget.index,
              visible:
                  i == widget.index || i == _outgoing?.index || i == _leaving,
              child: _SlotTransition(
                animation: _controller,
                slideCurve: _slideCurve,
                motion: switch (i) {
                  _ when _incoming?.index == i => _incoming,
                  _ when _outgoing?.index == i => _outgoing,
                  _ => null,
                },
                entering: i == widget.index && _incoming == null,
                mode: widget.animation,
                direction: _direction,
                distance: widget.keepAlive ? PageMotion.entranceDistance : 12,
                child: switch (i) {
                  _
                      when !widget.keepAlive &&
                          i != widget.index &&
                          i != _outgoing?.index &&
                          i != _leaving =>
                    const SizedBox.shrink(),
                  _ when widget.pageBackdrop => PageBackdrop(
                    child: widget.children[i],
                  ),
                  _ => widget.children[i],
                },
              ),
            ),
          if (widget.fadeLeadingEdge && _outgoing != null)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 32,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    // 背景图开启时 scaffold 底色透明，用 surface
                    // 才能遮住滑出页的左缘残影（与 PageBackdrop 底色一致）。
                    gradient: LinearGradient(
                      colors: [
                        Theme.of(context).colorScheme.surface,
                        Theme.of(context).colorScheme.surface.withAlpha(0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _PageSlot extends StatelessWidget {
  const _PageSlot({
    super.key,
    required this.active,
    required this.visible,
    required this.child,
  });

  final bool active;
  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Offstage(
      offstage: !visible,
      child: TickerMode(
        enabled: active,
        child: ExcludeFocus(
          excluding: !active,
          child: ExcludeSemantics(
            excluding: !active,
            child: IgnorePointer(ignoring: !active, child: child),
          ),
        ),
      ),
    );
  }
}

class _SlotTransition extends AnimatedWidget {
  const _SlotTransition({
    required Animation<double> animation,
    required this.motion,
    required this.slideCurve,
    required this.entering,
    required this.mode,
    required this.direction,
    required this.distance,
    required this.child,
  }) : super(listenable: animation);

  final _Motion? motion;
  final Curve slideCurve;

  final bool entering;
  final PageAnimation mode;
  final double direction;
  final double distance;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final value = (listenable as Animation<double>).value;
    var dx = 0.0;
    var fraction = 0.0;
    if (motion case final m?) {
      fraction = m.at(slideCurve.transform(value));
    } else if (entering && mode != PageAnimation.none) {
      // 入场只位移、不淡入：Opacity<1 时下层透过入场页显形，
      // 结束又突然消失闪一下。fade 档位移减半，与左右滑动区分。
      final t = PageMotion.entranceCurve.transform(value);
      final travel = mode == PageAnimation.fade ? distance / 2 : distance;
      dx = (1 - t) * travel * direction;
    }
    return Transform.translate(
      offset: Offset(dx, 0),
      child: FractionalTranslation(
        translation: Offset(fraction, 0),
        child: child,
      ),
    );
  }
}
