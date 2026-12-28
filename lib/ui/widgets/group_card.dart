import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'background_scope.dart';
import 'focus_ring.dart';

export 'background_scope.dart';

/// 背景图开启时把不透明表面色换成半透明毛玻璃色，关闭时原样返回。
/// 高对比度下保持不透明，保证文字可读。
Color glassSurface(BuildContext context, Color color, {double? alpha}) {
  if (!BackgroundImageScope.enabledOf(context) ||
      MediaQuery.highContrastOf(context)) {
    return color;
  }
  final dark = Theme.of(context).brightness == Brightness.dark;
  return color.withValues(alpha: alpha ?? (dark ? 0.55 : 0.52));
}

/// 卡片容器：背景图开启时为半透明纱面 + 细边框，背景图透出；
/// 关闭时与原 Material 卡片完全一致。
///
/// 不用 BackdropFilter 模糊：大面积卡片逐张 backdrop blur 在
/// 转场（新页首帧/被盖页重露）与 overscroll 时栅格化跟不上，
/// 原始背景图先闪现一帧、毛玻璃随后才到（手机后退、电视
/// 前进、外观滑到底再滑都闪，根因在此）。半透明纱面同帧
/// 绘制、无重栅格化，背景与内容一起出现。底栏/顶栏等小
/// 面积常驻毛玻璃保留 BackdropFilter。
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.radius = AppRadius.card,
    this.color,
    this.side = BorderSide.none,
    this.smooth = true,
  });
  final Widget child;
  final double radius;

  /// 卡片底色，默认 surfaceContainer。
  final Color? color;
  final BorderSide side;

  /// true 用超椭圆圆角（smoothShape），false 用普通圆角。
  final bool smooth;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final glass =
        BackgroundImageScope.enabledOf(context) &&
        !MediaQuery.highContrastOf(context);
    final dark = theme.brightness == Brightness.dark;
    final shape = smooth
        ? smoothShape(
            radius,
            side: glass && side == BorderSide.none
                ? BorderSide(
                    color: Colors.white.withValues(alpha: dark ? 0.14 : 0.45),
                  )
                : side,
          )
        : RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: glass && side == BorderSide.none
                ? BorderSide(
                    color: Colors.white.withValues(alpha: dark ? 0.14 : 0.45),
                  )
                : side,
          );
    // 无模糊时纱面略加厚（0.52→0.72）保文字可读，背景仍透出。
    return Material(
      color: glassSurface(
        context,
        color ?? colors.surfaceContainer,
        alpha: glass ? 0.72 : null,
      ),
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class GroupCard extends StatelessWidget {
  const GroupCard({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => GlassCard(
    child: ListTileTheme.merge(
      titleTextStyle: Theme.of(context).textTheme.titleSmall,
      child: Column(children: children),
    ),
  );
}

class SettingsTile extends StatelessWidget {
  const SettingsTile({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.value,
    this.trailing,
    this.onTap,
    this.enabled = true,
  });
  final String title;
  final String? subtitle;
  final IconData? icon;
  final String? value;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return TileFocus(
      builder: (focusNode) => ListTile(
        focusNode: focusNode,
        minTileHeight: subtitle == null ? 60 : 72,
        contentPadding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
        horizontalTitleGap: 14,
        leading: icon == null
            ? null
            : Container(
                width: 40,
                height: 40,
                decoration: ShapeDecoration(
                  color: glassSurface(
                    context,
                    colors.surfaceContainerHighest,
                    alpha: 0.6,
                  ),
                  shape: smoothShape(AppRadius.control),
                ),
                child: Icon(icon, size: 21, color: colors.onSurfaceVariant),
              ),
        titleTextStyle:
            ListTileTheme.of(context).titleTextStyle ??
            Theme.of(context).textTheme.titleSmall,
        title: Text(title),
        subtitle: subtitle == null ? null : Text(subtitle!),
        trailing:
            trailing ??
            (value == null && onTap == null
                ? null
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4,
                    children: [
                      if (value case final value?)
                        Text(
                          value,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                      if (onTap != null)
                        Icon(
                          Icons.chevron_right_rounded,
                          color: colors.onSurfaceVariant,
                        ),
                    ],
                  )),
        onTap: onTap,
        enabled: enabled,
      ),
    );
  }
}

class SectionHeader extends StatelessWidget {
  const SectionHeader({
    super.key,
    required this.title,
    this.action,
    this.onAction,
    this.padding = const EdgeInsets.fromLTRB(20, 12, 8, 0),
  });
  final String title;
  final String? action;
  final VoidCallback? onAction;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Padding(
    padding: padding,
    child: SizedBox(
      height: 40,
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text(title, style: Theme.of(context).textTheme.titleLarge),
            ),
          ),
          if (action != null)
            FocusRing(
              radius: 999,
              child: TextButton(onPressed: onAction, child: Text(action!)),
            ),
        ],
      ),
    ),
  );
}
