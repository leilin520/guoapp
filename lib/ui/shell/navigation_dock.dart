import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../dock_preferences.dart';
import '../theme/motion.dart';
import 'dock_glass.dart';
import 'dock_motion.dart';
import 'page_transition.dart';

/// 移动端（IPA/APK）底栏固定为浮动毛玻璃胶囊气泡：不管之前存的是传统
/// 全宽底栏还是纯色材质，都归一成悬浮 + 磨砂/液态玻璃（BackdropFilter
/// 半透明模糊），其余偏好（不透明度、滚动自动收起）原样保留。
DockPreferences capsuleDockPreferences(DockPreferences prefs) {
  final chosen = prefs.style == DockStyle.floating
      ? prefs.floatingMaterial
      : prefs.classicMaterial;
  final material = chosen == DockMaterial.solid ? DockMaterial.frosted : chosen;
  if (prefs.style == DockStyle.floating &&
      prefs.floatingMaterial == material) {
    return prefs;
  }
  return prefs.copyWith(style: DockStyle.floating, material: material);
}

class NavigationDock extends StatefulWidget {
  const NavigationDock({
    super.key,
    this.translation,
    this.preferences = const DockPreferences(),
    this.bottomInset = 0,
    this.preview = false,
    required this.destinations,
    required this.selectedIndex,
    required this.onSelected,
    this.transientIndexes = const {},
  });

  static double _barHeight(BuildContext context) =>
      64.0 + (MediaQuery.textScalerOf(context).scale(12) - 12).clamp(0.0, 3.6);
  // 底栏整体下移：贴近屏幕底边，只留一小段间距（安全区只取一部分，
  // 不再整段垫高）。
  static const _bottomGap = 4.0;
  static const _floatingItemWidth = 68.0;
  static const _floatingSideGap = 16.0;
  static const _classicHeight = 72.0;

  static double _bottomPadding(double safeBottom) =>
      _bottomGap + (safeBottom - 18).clamp(0.0, double.infinity);

  static double extentOf(
    BuildContext context, {
    DockStyle style = DockStyle.floating,
  }) => style == DockStyle.classic
      ? _classicHeight
      : DockGlass.bleed +
            _barHeight(context) +
            _bottomPadding(MediaQuery.paddingOf(context).bottom);

  final Animation<double>? translation;
  final DockPreferences preferences;
  final double bottomInset;
  final bool preview;
  final List<NavigationDestination> destinations;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  /// 瞬时动作按钮（如直播直达播放器）：点选不改变选中标签，
  /// 透镜滑过去给反馈后滑回 [selectedIndex]。
  final Set<int> transientIndexes;

  @override
  State<NavigationDock> createState() => _NavigationDockState();
}

class _NavigationDockState extends State<NavigationDock>
    with SingleTickerProviderStateMixin {
  static const _inset = 4.0;
  bool get _isLiquid => widget.preferences.material == DockMaterial.liquidGlass;
  late final _motion = DockMotion(this, widget.selectedIndex, liquid: _isLiquid)
    ..addListener(_syncHighlight);
  late int _highlighted = widget.selectedIndex;
  int? _pointer;
  Offset _downAt = Offset.zero;
  Offset _touch = Offset.zero;
  int? _preview;
  bool _dragging = false;
  Timer? _transientReturn;
  VelocityTracker? _velocity;
  bool _reduced = false;

  void _syncHighlight() {
    final nearest = _motion.position.round().clamp(
      0,
      widget.destinations.length - 1,
    );
    if (!_dragging && nearest != (_preview ?? widget.selectedIndex)) return;
    if (_highlighted != nearest) setState(() => _highlighted = nearest);
  }

  void _jump(int index) {
    _highlighted = index;
    _motion.jump(index);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    _reduced =
        !active ||
        Motion.reduced(context) ||
        MediaQuery.highContrastOf(context);
    if (!active) _clearTouch();
    if (_reduced) _jump(_preview ?? widget.selectedIndex);
  }

  @override
  void didUpdateWidget(NavigationDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.preferences.material != oldWidget.preferences.material) {
      _motion.setLiquid(_isLiquid);
    }
    if (widget.preferences.style != oldWidget.preferences.style ||
        widget.destinations.length != oldWidget.destinations.length) {
      _clearTouch();
      _jump(widget.selectedIndex);
    } else if (widget.preferences.style == DockStyle.floating &&
        _pointer == null &&
        widget.selectedIndex != oldWidget.selectedIndex) {
      _moveLens(widget.selectedIndex.toDouble());
    }
  }

  @override
  void dispose() {
    _transientReturn?.cancel();
    _motion.dispose();
    super.dispose();
  }

  void _clearTouch() {
    _pointer = null;
    _preview = null;
    _velocity = null;
    _dragging = false;
  }

  double _index(double dx, double pitch, double leftEdge) {
    final raw = (dx - leftEdge) / pitch - .5;
    final edge = raw.clamp(0.0, widget.destinations.length - 1.0);
    if (!_isLiquid) return edge;
    final over = raw - edge;
    return edge + over / (1 + over.abs() * 8);
  }

  void _moveLens(double index, {double? releaseSpeed}) {
    if (_reduced) {
      _jump(index.round());
    } else {
      _motion.move(index, held: _pointer != null, releaseSpeed: releaseSpeed);
    }
  }

  void _down(PointerDownEvent event, double pitch, double leftEdge) {
    if (_pointer != null || event.buttons != kPrimaryButton) return;
    _transientReturn?.cancel();
    _pointer = event.pointer;
    _downAt = _touch = event.localPosition;
    _velocity = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, _touch);
    setState(() => _preview = _index(_touch.dx, pitch, leftEdge).round());
    _moveLens(_preview!.toDouble());
  }

  void _move(PointerMoveEvent event, double pitch, double leftEdge) {
    if (event.pointer != _pointer) return;
    _touch = event.localPosition;
    _velocity!.addPosition(event.timeStamp, _touch);
    if (!_dragging && (_touch.dx - _downAt.dx).abs() < 4) return;
    _dragging = true;
    final next = _index(_touch.dx, pitch, leftEdge);
    if (next.round() != _preview && event.kind == PointerDeviceKind.touch) {
      HapticFeedback.selectionClick();
    }
    setState(() => _preview = next.round());
    _moveLens(next);
  }

  void _release(PointerEvent event, double pitch, double leftEdge) {
    if (event.pointer != _pointer) return;
    final point = event.localPosition;
    final cancel =
        event is PointerCancelEvent || point.dy > 110 || point.dy < -48;
    double? speed;
    if (_dragging && !cancel) {
      _velocity!.addPosition(event.timeStamp, point);
      speed = _velocity!.getVelocity().pixelsPerSecond.dx;
    }
    final travel = speed != null && speed.abs() > 650
        ? (speed * .06).clamp(-pitch, pitch)
        : 0.0;
    final target = cancel
        ? widget.selectedIndex
        : _index(point.dx + travel, pitch, leftEdge).round();
    setState(_clearTouch);
    _moveLens(
      target.toDouble(),
      releaseSpeed: speed == null ? null : speed / pitch,
    );
    if (!cancel && widget.transientIndexes.contains(target)) {
      _transientReturn?.cancel();
      _transientReturn = Timer(const Duration(milliseconds: 220), () {
        if (mounted && _pointer == null) {
          _moveLens(widget.selectedIndex.toDouble());
        }
      });
    }
    if (!cancel) widget.onSelected(target);
  }

  Widget _glass(
    double width,
    double pitch,
    double barHeight,
    double leftEdge,
    Widget buttons,
  ) {
    final liquid = _isLiquid;
    final lift = liquid ? _motion.lift.clamp(0.0, 1.05) : 0.0;
    final stretch = liquid ? _motion.stretch.clamp(-.05, .22) : 0.0;
    final drag = (_touch.dx - _downAt.dx) / width;
    final pull = (drag * 8).clamp(-2.5, 2.5) * lift;
    final center = leftEdge + (_motion.position + .5) * pitch;
    final rest = Rect.fromCenter(
      center: Offset(center, barHeight / 2),
      width: pitch,
      height: barHeight - 2 * _inset,
    );
    final Rect lens;
    if (liquid) {
      final lensWidth = (pitch * (1 + stretch) + 12 * lift).clamp(1.0, width);
      final half = lensWidth / 2;
      lens = Rect.fromCenter(
        center: Offset(
          center.clamp(half - 2 - pull, width - half + 2 - pull),
          barHeight / 2 - lift,
        ),
        width: lensWidth,
        height: rest.height + 16 * lift - 23 * stretch,
      );
    } else {
      lens = rest;
    }
    return Transform.translate(
      offset: Offset(pull, 0),
      child: DockGlass(
        selection: rest,
        lens: lens,
        focusOffset:
            lens.center -
            Offset(
              leftEdge + (_motion.position.round() + .5) * pitch,
              barHeight / 2,
            ),
        lift: lift,
        touch: _touch - Offset(pull, 0),
        leftEdge: leftEdge,
        material: widget.preferences.material,
        opacity: widget.preferences.opacity,
        child: buttons,
      ),
    );
  }

  Widget _classicBar(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final media = MediaQuery.of(context);
    final padding = widget.preview
        ? EdgeInsets.zero
        : media.padding.copyWith(top: 0, bottom: widget.bottomInset);
    final frosted = widget.preferences.material == DockMaterial.frosted;
    // 不透明度 0 时背景完全透明、只留顶边框：不能再被非激活态的
    // 实色兜底或磨砂模糊盖回去（高对比度除外）。
    final transparent = widget.preferences.opacity <= 0 && !media.highContrast;
    final opacity =
        media.highContrast ||
            (!transparent &&
                frosted &&
                !TickerMode.valuesOf(context).enabled)
        ? 1.0
        : widget.preferences.opacity;
    final bar = Theme(
      data: theme.copyWith(splashFactory: NoSplash.splashFactory),
      child: NavigationBar(
        height: NavigationDock._classicHeight,
        indicatorColor: Colors.transparent,
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        backgroundColor: colors.surfaceContainer.withValues(alpha: opacity),
        surfaceTintColor: transparent ? Colors.transparent : null,
        shadowColor: transparent ? Colors.transparent : null,
        elevation: transparent ? 0 : null,
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return theme.textTheme.labelMedium?.copyWith(
            fontSize: 12,
            height: 1.33,
            letterSpacing: .5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? colors.onSurface : colors.onSurfaceVariant,
          );
        }),
        selectedIndex: widget.selectedIndex,
        onDestinationSelected: widget.onSelected,
        destinations: widget.destinations,
      ),
    );
    return ClipRect(
      child: BackdropFilter(
        enabled: frosted && opacity > 0 && opacity < .995,
        filter: DockGlass.frostedBlur,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: transparent
                ? Border(
                    top: BorderSide(
                      color: colors.outline.withValues(alpha: .5),
                    ),
                  )
                : null,
          ),
          child: MediaQuery(
            data: media.copyWith(padding: padding),
            child: bar,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.preferences.style == DockStyle.classic) {
      return _classicBar(context);
    }
    final count = widget.destinations.length;
    assert(count >= 2);
    final padding = widget.preview
        ? EdgeInsets.zero
        : MediaQuery.paddingOf(context);
    final barHeight = NavigationDock._barHeight(context);
    final Listenable? translation = widget.preview
        ? Scrollable.maybeOf(context, axis: Axis.vertical)?.position
        : widget.translation;

    final dockBox = RepaintBoundary(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final pitch = (width - 2 * _inset) / count;
          if (pitch < 12) return const SizedBox.shrink();
          return Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) => _down(event, pitch, _inset),
            onPointerMove: (event) => _move(event, pitch, _inset),
            onPointerUp: (event) => _release(event, pitch, _inset),
            onPointerCancel: (event) => _release(event, pitch, _inset),
            child: AnimatedBuilder(
              animation: _isLiquid && translation != null
                  ? Listenable.merge([_motion, translation])
                  : _motion,
              builder: (context, child) =>
                  _glass(width, pitch, barHeight, _inset, child!),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: _inset),
                child: Row(
                  children: [
                    for (final (index, item) in widget.destinations.indexed)
                      Expanded(
                        child: _DockButton(
                          key: item.key,
                          item: item,
                          active: _highlighted == index,
                          selected: widget.selectedIndex == index,
                          onTap: () => widget.onSelected(index),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          NavigationDock._floatingSideGap + padding.left,
          DockGlass.bleed,
          NavigationDock._floatingSideGap + padding.right,
          NavigationDock._bottomPadding(padding.bottom),
        ),
        child: Center(
          heightFactor: 1,
          child: SizedBox(
            width: count * NavigationDock._floatingItemWidth + 2 * _inset,
            height: barHeight,
            child: dockBox,
          ),
        ),
      ),
    );
  }
}

class _DockButton extends StatefulWidget {
  const _DockButton({
    super.key,
    required this.item,
    required this.active,
    required this.selected,
    required this.onTap,
  });
  final NavigationDestination item;
  final bool active;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_DockButton> createState() => _DockButtonState();
}

class _DockButtonState extends State<_DockButton> {
  bool _highlight = false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final item = widget.item;
    final color = widget.active
        ? Color.lerp(colors.onSurface, colors.primary, .64)!
        : Color.lerp(colors.onSurface, colors.onSurfaceVariant, .46)!;
    final duration = Motion.of(context, Motion.short);
    return Semantics(
      button: true,
      selected: widget.selected,
      onTap: widget.onTap,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowFocusHighlight: (value) => setState(() => _highlight = value),
        onShowHoverHighlight: (value) => setState(() => _hover = value),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: AnimatedContainer(
          duration: duration,
          margin: const EdgeInsets.all(4),
          decoration: ShapeDecoration(
            color: _hover && !widget.active
                ? colors.onSurface.withValues(alpha: .06)
                : Colors.transparent,
            shape: StadiumBorder(
              side: _highlight
                  ? BorderSide(color: colors.primary, width: 2)
                  : BorderSide.none,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 2,
            children: [
              TweenAnimationBuilder<Color?>(
                duration: duration,
                tween: ColorTween(end: color),
                builder: (context, value, child) => IconTheme(
                  data: IconThemeData(color: value, size: 24),
                  child: child!,
                ),
                child: widget.active
                    ? item.selectedIcon ?? item.icon
                    : item.icon,
              ),
              Flexible(
                child: AnimatedDefaultTextStyle(
                  duration: duration,
                  curve: PageMotion.nonlinearCurve,
                  style: Theme.of(context).textTheme.labelSmall!.copyWith(
                    color: color,
                    fontWeight: widget.active
                        ? FontWeight.w600
                        : FontWeight.w500,
                  ),
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
