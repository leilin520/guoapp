import 'dart:ui';

import 'package:flutter/material.dart';

import '../../cover_loader.dart';
import '../../models.dart';
import '../app_scope.dart';
import 'cover_image.dart';
import 'motion/motion_widgets.dart';

/// 真 smoothstep alpha 渐变（dstIn 羽化用）：[from]→[to] 区间
/// alpha 按五次 smootherstep 平滑变化，两端斜率/曲率均为 0，
/// 区间外恒定。[invert] 时由不透明渐隐到透明。33 个停靠点逼近，
/// 相邻段斜率差极小，不会在停靠点/渐隐末端叠出马赫带竖线
/// （lei 2026-12-30 桌面详情封面左边有线：旧手写 6 停靠点
/// 在 0.36/0.64 等拐点斜率突变，与毛玻璃背景叠出硬线，
/// 不是封面本身的问题）。
LinearGradient smoothAlphaGradient({
  required Alignment begin,
  required Alignment end,
  required double from,
  required double to,
  bool invert = false,
}) {
  const steps = 32;
  final stops = <double>[];
  final colors = <Color>[];
  for (var i = 0; i <= steps; i++) {
    final t = i / steps;
    stops.add(t);
    final x = ((t - from) / (to - from)).clamp(0.0, 1.0);
    final s = x * x * x * (x * (x * 6 - 15) + 10);
    colors.add(Colors.white.withValues(alpha: invert ? 1 - s : s));
  }
  return LinearGradient(
    begin: begin,
    end: end,
    stops: stops,
    colors: colors,
  );
}

class CoverBackdrop extends StatelessWidget {
  const CoverBackdrop({
    super.key,
    required this.drama,
    required this.overlay,
    this.sigma = 32,
    this.opacity = 0.85,
  });
  static const _blurSize = Size(160, 90);
  static const _blurScale = 5.0;
  final Drama drama;
  final Gradient overlay;
  final double sigma;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: Theme.of(context).colorScheme.surface,
    );
    final scaledSigma = sigma / _blurScale;
    return Stack(
      fit: StackFit.expand,
      children: [
        // 不透底：模糊层半透明时下层自定义背景花纹会透过
        // 遮罩与清晰封面交界的缝显形（lei 2026-12-30 竖线）。
        fallback,
        ClipRect(
          child: FittedBox(
            fit: BoxFit.cover,
            child: SizedBox.fromSize(
              size: _blurSize,
              child: RepaintBoundary(
                child: Opacity(
                  opacity: opacity,
                  child: ImageFiltered(
                    imageFilter: ImageFilter.blur(
                      sigmaX: scaledSigma,
                      sigmaY: scaledSigma,
                      tileMode: TileMode.clamp,
                    ),
                    child: FadeSwitcher(
                      child: SizedBox.expand(
                        key: ValueKey(drama.id),
                        child: DramaCover.imagesDisabled || drama.id.isEmpty
                            ? fallback
                            : CoverImage(
                                key: ValueKey(CoverLoader.stableKey(drama)),
                                drama: drama,
                                repository: AppScope.of(context).repository,
                                placeholder: fallback,
                                retryable: false,
                                decodeWidth: 96,
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        IgnorePointer(
          child: DecoratedBox(decoration: BoxDecoration(gradient: overlay)),
        ),
      ],
    );
  }
}
