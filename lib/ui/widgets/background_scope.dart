import 'dart:io';

import 'package:flutter/material.dart';

/// 自定义背景图是否开启。开启时卡片走毛玻璃（半透明 + 背景模糊），
/// 让背景图透出来；关闭时卡片保持原样不透明。
/// 由 app.dart 的背景层在所有页面之上注入，弹窗/底栏同样在作用域内。
/// [imagePath]/[opacity] 供每条路由的 [PageBackdrop] 复刻同一张背景图。
class BackgroundImageScope extends InheritedWidget {
  const BackgroundImageScope({
    super.key,
    required this.enabled,
    this.imagePath = '',
    this.opacity = 0,
    this.provider,
    required super.child,
  });
  final bool enabled;
  final String imagePath;
  final double opacity;

  /// 全局背景层与每页 PageBackdrop 共用的同一个已缩放
  /// ImageProvider：全 app 只解码一份屏幕尺寸位图，新页
  /// 首帧同步命中缓存出图，不再每页新建 Image.file 全尺寸
  /// 解码/重栅格，背景图在转场首帧闪现/变亮。
  final ImageProvider? provider;

  static BackgroundImageScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BackgroundImageScope>();

  static bool enabledOf(BuildContext context) =>
      maybeOf(context)?.enabled ?? false;

  @override
  bool updateShouldNotify(BackgroundImageScope oldWidget) =>
      enabled != oldWidget.enabled ||
      imagePath != oldWidget.imagePath ||
      opacity != oldWidget.opacity ||
      provider != oldWidget.provider;
}

/// 背景图与 surface 预混成完全不透明的一次绘制。
///
/// 旧 modulate 半透明图叠在 surface 上，视觉虽不透，但每条
/// 路由、全局层各画一份，转场重叠/被盖页重露时栅格层
/// 增减会让背景亮度跳一帧（背景图闪烁）。颜色矩阵把
/// opacity*图+(1-opacity)*surface 烘进单次绘制且 alpha
/// 恒 255：叠几层结果都一样，转场前后像素不变。
ColorFilter backgroundBlendFilter(double opacity, Color surface) {
  final a = opacity.clamp(0.0, 1.0);
  final b = 1 - a;
  return ColorFilter.matrix([
    a, 0, 0, 0, b * surface.r * 255,
    0, a, 0, 0, b * surface.g * 255,
    0, 0, a, 0, b * surface.b * 255,
    0, 0, 0, 0, 255,
  ]);
}

/// app.dart 全局背景图层（Navigator 之下、全屏）的锚点。
/// 每条路由的 [PageBackdrop] 用 follower 跟随它，背景图在
/// 每一页里都与全局层像素对齐，静止时看不出是两层。
final pageBackgroundLink = LayerLink();

/// 路由不透底：垫在每条页面路由内容之下，随页一起转场。
///
/// 背景图开启时 scaffold 底色透明、全局背景层在 Navigator 之下，
/// 新页本身没有不透底：滑动/淡入转场期间前页会透过新页显出来
/// （残影），转场结束前页被 opaque 路由遮蔽又突然消失（闪一下）。
/// 这里给新页补一层与全局背景完全一致的不透底（surface +
/// 同一张背景图同不透明度），转场期间只露出新页本身；
/// 静止时与全局层对齐，毛玻璃卡片照常透出背景图。
/// 无背景图时只有 surface 一层，与原 scaffold 底色一致。
class PageBackdrop extends StatelessWidget {
  const PageBackdrop({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scope = BackgroundImageScope.maybeOf(context);
    final path = scope?.imagePath ?? '';
    final screen = MediaQuery.sizeOf(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: Theme.of(context).colorScheme.surface),
        if (path.isNotEmpty)
          // 图片跟随全局背景层定位（不随页滑动），Stack 裁剪到
          // 本页范围：转场时背景图静止、内容滑动，前页不透出；
          // 宽屏内容区偏离全屏原点时也与侧栏背景连续对齐。
          Positioned(
            left: 0,
            top: 0,
            width: screen.width,
            height: screen.height,
            child: CompositedTransformFollower(
              link: pageBackgroundLink,
              // 首帧 leader 尚未挂上时也先按本页原点画图，
              // 不等下一帧链接才出背景（前进/后退闪一下的来源之一）；
              // 链接后与全局层对齐，全屏页两者位置一致不跳。
              showWhenUnlinked: true,
              child: IgnorePointer(
                child: RepaintBoundary(
                  // 预混不透明绘制（见 backgroundBlendFilter）：
                  // 多层叠画像素不变，转场不闪。
                  // Image 无 colorFilter 参数，用 ColorFiltered 包裹。
                  child: ColorFiltered(
                    colorFilter: backgroundBlendFilter(
                      scope!.opacity,
                      Theme.of(context).colorScheme.surface,
                    ),
                    child: Image(
                      image:
                          scope.provider ??
                          ResizeImage(
                            FileImage(File(path)),
                            width: (screen.width *
                                    MediaQuery.devicePixelRatioOf(context))
                                .round(),
                          ),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        // 内容单独成层：转场滑动只移动已栅格的图层，
        // 不逐帧重画整页（被盖页重露时同理），
        // 背景与内容同帧出现、不先闪背景。
        RepaintBoundary(child: child),
      ],
    );
  }
}
