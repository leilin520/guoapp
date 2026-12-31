import 'dart:ui';

import 'package:flutter/material.dart';

import '../../cover_loader.dart';
import '../../models.dart';
import '../app_scope.dart';
import 'cover_image.dart';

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

/// 表面色遮罩渐变（多停靠点 smootherstep）：旧三色渐变在
/// 中点斜率突变，会在背景上叠出竖直拐点线；此版无拐点。
LinearGradient smoothOverlayGradient({
  required Color color,
  required Alignment begin,
  required Alignment end,
  required double fromAlpha,
  required double toAlpha,
}) {
  const steps = 32;
  final stops = <double>[];
  final colors = <Color>[];
  for (var i = 0; i <= steps; i++) {
    final t = i / steps;
    stops.add(t);
    final e = t * t * t * (t * (t * 6 - 15) + 10);
    colors.add(
      color.withValues(alpha: fromAlpha + (toAlpha - fromAlpha) * e),
    );
  }
  return LinearGradient(begin: begin, end: end, stops: stops, colors: colors);
}

/// 右上大封面，左/下边缘羽化融入毛玻璃背景。
///
/// 竖线根因（lei 2026-12-30 三轮未消）：线恰在清晰封面
/// 图层左边界。ShaderMask dstIn 的 saveLayer 边界在
/// Windows 上留 1px 漏边——羽化再平滑、背景再不透，
/// 边界列仍与相邻列差一阶，肉眼即细竖线。
/// 换实现：遮罩层向左/向下各延伸一段**空边**（子图只占
/// 右上原位），saveLayer 边界移到封面外 192/128 处，
/// 边界下无任何像素可漏；羽化带位置与视觉不变，
/// 只虚化封面左缘 14%。空边不挡点按（无子命中）。
class FadedEdgeCover extends StatelessWidget {
  const FadedEdgeCover({
    super.key,
    required this.drama,
    required this.width,
    required this.height,
    required this.decodeWidth,
    required this.placeholderColor,
    this.mirror = false,
  });
  static const _padX = 192.0;
  static const _padY = 128.0;
  final Drama drama;
  final double width;
  final double height;
  final int decodeWidth;
  final Color placeholderColor;

  /// 镜像（电视详情封面在左抵边）：右/下边缘羽化，
  /// 空边改垫在封面右侧，saveLayer 边界同样移出封面外。
  final bool mirror;

  @override
  Widget build(BuildContext context) {
    final totalW = width + _padX;
    final totalH = height + _padY;
    return SizedBox(
      width: totalW,
      height: totalH,
      child: ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) => mirror
            ? smoothAlphaGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                from: width * 0.86 / totalW,
                to: width / totalW,
                invert: true,
              ).createShader(rect)
            : smoothAlphaGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                from: _padX / totalW,
                to: (_padX + width * 0.14) / totalW,
              ).createShader(rect),
        child: ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (rect) => smoothAlphaGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            from: height * 0.72 / totalH,
            to: height * 0.98 / totalH,
            invert: true,
          ).createShader(rect),
          child: Stack(
            children: [
              Positioned(
                top: 0,
                left: mirror ? 0 : null,
                right: mirror ? null : 0,
                width: width,
                height: height,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    DramaCover(
                      drama: drama,
                      radius: 0,
                      details: false,
                      placeholderColor: placeholderColor,
                      placeholderIcon: false,
                      fadeIn: false,
                    ),
                    DramaCover(
                      drama: drama,
                      radius: 0,
                      details: false,
                      decodeWidth: decodeWidth,
                      placeholderColor: Colors.transparent,
                      placeholderIcon: false,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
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
                    // 首帧同步出图、不淡入：旧版 decodeWidth 96
                    // 与列表 380 不同解码缓存键，首帧只有纯底色
                    // +遮罩，模糊封面异步到达再淡入，左侧遮罩
                    // 进页瞬间闪一下（lei 2026-12-30）。改用列表
                    // 同款 decodeWidth 命中缓存同步出图，去掉
                    // FadeSwitcher 交叉淡入。
                    child: SizedBox.expand(
                      key: ValueKey(drama.id),
                      child: DramaCover.imagesDisabled || drama.id.isEmpty
                          ? fallback
                          : CoverImage(
                              key: ValueKey(CoverLoader.identityKey(drama)),
                              drama: drama,
                              repository: AppScope.of(context).repository,
                              placeholder: fallback,
                              retryable: false,
                              fadeIn: false,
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
