import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'pointer_claim.dart';

/// 设置滑竿（背景/顶栏/底栏不透明度等）。
///
/// 不用 Material Slider，也不用 GestureDetector 横拖：
/// 真机两轮都是只能点按、拖不动（手势竞技场里横拖
/// 识别器始终没赢过滚动/返回手势）。改原始指针事件
/// Listener：按下即定位、移动连续跟随、抬起提交，
/// 不进竞技场，父级 onPreview 重建也不中断；遥控/键盘
/// 方向键在聚焦时调值（电视），无障碍增减同样可用。
class SliderTile extends StatefulWidget {
  const SliderTile({
    super.key,
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.onPreview,
    this.subtitle,
    this.divisions,
    this.label,
    this.padding = const EdgeInsets.fromLTRB(0, 10, 0, 6),
  });

  final String title;
  final String? subtitle;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final String Function(double value)? label;
  final ValueChanged<double> onChanged;
  final ValueChanged<double?>? onPreview;
  final EdgeInsetsGeometry padding;

  @override
  State<SliderTile> createState() => _SliderTileState();
}

class _SliderTileState extends State<SliderTile> {
  double? _draft;
  bool _dragging = false;
  int? _pointer;
  ScrollHoldController? _scrollHold;
  bool _focused = false;

  double get _value => (_draft ?? widget.value).clamp(widget.min, widget.max);

  double get _fraction => widget.max > widget.min
      ? ((_value - widget.min) / (widget.max - widget.min)).clamp(0.0, 1.0)
      : 0;

  double _snap(double value) {
    var next = value.clamp(widget.min, widget.max);
    final divisions = widget.divisions;
    if (divisions != null && divisions > 0) {
      final step = (widget.max - widget.min) / divisions;
      next = widget.min + ((next - widget.min) / step).round() * step;
      next = next.clamp(widget.min, widget.max);
    }
    return next;
  }

  void _preview(double value) {
    final next = _snap(value);
    if (next == _draft) return;
    setState(() => _draft = next);
    widget.onPreview?.call(next);
  }

  void _commit() {
    _dragging = false;
    final next = _draft;
    widget.onPreview?.call(null);
    if (next == null || next == widget.value) {
      setState(() => _draft = null);
    } else {
      widget.onChanged(next);
    }
  }

  void _adjust(int direction) {
    final divisions = widget.divisions;
    final step = divisions != null && divisions > 0
        ? (widget.max - widget.min) / divisions
        : (widget.max - widget.min) / 20;
    _dragging = true;
    _preview(_value + step * direction);
    _commit();
  }

  @override
  void didUpdateWidget(SliderTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dragging) _draft = null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final value = _value;
    final fraction = _fraction;
    final labelText =
        widget.label?.call(value) ?? '${(value * 100).round()}%';
    return Padding(
      padding: widget.padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 12,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(widget.title, style: theme.textTheme.bodyLarge),
                    if (widget.subtitle case final subtitle?)
                      Text(
                        subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              Text(
                labelText,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          Semantics(
            slider: true,
            label: widget.title,
            value: labelText,
            increasedValue: widget.label?.call(
              _snap(value + (widget.max - widget.min) / 20),
            ),
            decreasedValue: widget.label?.call(
              _snap(value - (widget.max - widget.min) / 20),
            ),
            onIncrease: () => _adjust(1),
            onDecrease: () => _adjust(-1),
            child: FocusableActionDetector(
              onShowFocusHighlight: (focused) =>
                  setState(() => _focused = focused),
              shortcuts: const {
                SingleActivator(LogicalKeyboardKey.arrowLeft):
                    _SliderAdjustIntent(-1),
                SingleActivator(LogicalKeyboardKey.arrowRight):
                    _SliderAdjustIntent(1),
              },
              actions: {
                _SliderAdjustIntent: CallbackAction<_SliderAdjustIntent>(
                  onInvoke: (intent) {
                    _adjust(intent.direction);
                    return null;
                  },
                ),
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  // 轨道左右各留拇指半径，拖到两端拇指不裁切。
                  const inset = 10.0;
                  double valueAt(double dx) {
                    final track = (width - inset * 2).clamp(1.0, width);
                    final f = ((dx - inset) / track).clamp(0.0, 1.0);
                    return widget.min + (widget.max - widget.min) * f;
                  }

                  return Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (event) {
                      _pointer = event.pointer;
                      // 认领指针：贴左边缘起拖时外层边缘返回
                      // 手势松手判定查表跳过，不双触发。
                      PointerClaim.claim(event.pointer);
                      _dragging = true;
                      // 按住滑竿期间冻结外层滚动，斜拖不串页。
                      _scrollHold =
                          Scrollable.maybeOf(context)?.position.hold(() {});
                      
                      _preview(valueAt(event.localPosition.dx));
                    },
                    onPointerMove: (event) {
                      if (event.pointer == _pointer) {
                        _preview(valueAt(event.localPosition.dx));
                      }
                    },
                    onPointerUp: (event) {
                      if (event.pointer == _pointer) {
                        PointerClaim.release(event.pointer);
                        _pointer = null;
                        _scrollHold?.cancel();
                        _scrollHold = null;
                        _commit();
                      }
                    },
                    onPointerCancel: (event) {
                      if (event.pointer == _pointer) {
                        PointerClaim.release(event.pointer);
                        _pointer = null;
                        _scrollHold?.cancel();
                        _scrollHold = null;
                        _commit();
                      }
                    },
                    child: SizedBox(
                      height: 40,
                      child: CustomPaint(
                        painter: _SliderPainter(
                          fraction: fraction,
                          activeColor: colors.primary,
                          inactiveColor: colors.surfaceContainerHighest,
                          thumbColor: colors.primary,
                          focused: _focused,
                          focusColor: colors.primary.withValues(alpha: 0.18),
                          inset: inset,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SliderAdjustIntent extends Intent {
  const _SliderAdjustIntent(this.direction);
  final int direction;
}

class _SliderPainter extends CustomPainter {
  const _SliderPainter({
    required this.fraction,
    required this.activeColor,
    required this.inactiveColor,
    required this.thumbColor,
    required this.focused,
    required this.focusColor,
    required this.inset,
  });

  final double fraction;
  final Color activeColor;
  final Color inactiveColor;
  final Color thumbColor;
  final bool focused;
  final Color focusColor;
  final double inset;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    final left = inset;
    final right = size.width - inset;
    final x = left + (right - left) * fraction;
    final trackPaint = Paint()
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(left, cy),
      Offset(right, cy),
      trackPaint..color = inactiveColor,
    );
    if (x > left) {
      canvas.drawLine(
        Offset(left, cy),
        Offset(x, cy),
        trackPaint..color = activeColor,
      );
    }
    if (focused) {
      canvas.drawCircle(Offset(x, cy), 16, Paint()..color = focusColor);
    }
    canvas.drawCircle(Offset(x, cy), 8, Paint()..color = thumbColor);
  }

  @override
  bool shouldRepaint(_SliderPainter old) =>
      fraction != old.fraction ||
      activeColor != old.activeColor ||
      inactiveColor != old.inactiveColor ||
      thumbColor != old.thumbColor ||
      focused != old.focused;
}
