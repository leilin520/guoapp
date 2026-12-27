import 'package:flutter/material.dart';

import '../../theme/motion.dart';

Widget _switcherLayout(
  Widget? current,
  List<Widget> previous,
  AlignmentGeometry alignment,
) => Stack(
  alignment: alignment,
  children: [
    for (final child in previous) _presence(child, leaving: true),
    if (current != null) _presence(current, leaving: false),
  ],
);

Widget _presence(Widget child, {required bool leaving}) => KeyedSubtree(
  key: child.key,
  child: HeroMode(
    enabled: !leaving,
    child: ExcludeFocus(
      excluding: leaving,
      child: IgnorePointer(
        ignoring: leaving,
        child: ExcludeSemantics(excluding: leaving, child: child),
      ),
    ),
  ),
);

/// Cross-fades between children keyed by identity. Outgoing children are
/// excluded from focus, pointer input and semantics.
class FadeSwitcher extends StatelessWidget {
  const FadeSwitcher({
    super.key,
    required this.child,
    this.duration = Motion.medium,
    this.scale = false,
    this.alignment = Alignment.center,
  });

  final Widget child;
  final Duration duration;
  final bool scale;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: Motion.of(context, duration),
    switchInCurve: Motion.enter,
    switchOutCurve: Motion.exit,
    layoutBuilder: (current, previous) =>
        _switcherLayout(current, previous, alignment),
    transitionBuilder: (child, animation) {
      final fade = FadeTransition(opacity: animation, child: child);
      if (!scale) return fade;
      return ScaleTransition(
        scale: Tween(begin: 0.96, end: 1.0).animate(animation),
        child: fade,
      );
    },
    child: child,
  );
}

/// Swaps an icon or small widget with a scale and fade. [child] must carry a
/// key that changes with its state.
class ToggleIconSwitcher extends StatelessWidget {
  const ToggleIconSwitcher({
    super.key,
    required this.child,
    this.duration = Motion.short,
  });

  final Widget child;
  final Duration duration;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: Motion.of(context, duration),
    switchInCurve: Motion.enter,
    switchOutCurve: Motion.exit,
    layoutBuilder: (current, previous) =>
        _switcherLayout(current, previous, Alignment.center),
    transitionBuilder: (child, animation) => ScaleTransition(
      scale: Tween(begin: 0.7, end: 1.0).animate(animation),
      child: FadeTransition(opacity: animation, child: child),
    ),
    child: child,
  );
}

/// 图片帧就绪即上图，不再淡入：转场/切页时背景先到、
/// 内容淡入跟上会闪一下（背景与内容须同帧出现）。
/// 未就绪时显示占位（无占位则空）。
Widget fadeInFrameBuilder(
  BuildContext context,
  Widget child,
  int? frame,
  bool wasSynchronouslyLoaded, {
  Widget? placeholder,
}) {
  if (wasSynchronouslyLoaded || frame != null) return child;
  return placeholder ?? const SizedBox.shrink();
}

/// 内容入场不再从透明淡入：页面转场时不透底（背景）首帧
/// 就在，内容再淡入等于背景先出现、内容后出现闪一下。
/// 保留组件 API，首帧直接显示子内容，与背景同帧出现。
class FadeIn extends StatelessWidget {
  const FadeIn({super.key, this.enabled = true, required this.child});
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// 列表/分区入场不再交错延迟淡入（原 30ms×序号延迟 +
/// 250ms 淡入上滑）：进详情/切标签时背景与页框首帧已在，
/// 内容却逐块晚到，观感是背景先出现、内容后闪出来。
/// 首帧直接显示，与背景同帧出现；[played] 记账保留，
/// 调用方语义不变。
class EnterOnce extends StatefulWidget {
  const EnterOnce({
    super.key,
    required this.id,
    required this.played,
    required this.child,
    this.index = 0,
  });

  static const maxStagger = 8;

  final Object id;
  final Set<Object> played;
  final int index;
  final Widget child;

  @override
  State<EnterOnce> createState() => _EnterOnceState();
}

class _EnterOnceState extends State<EnterOnce> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    widget.played.add(widget.id);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
