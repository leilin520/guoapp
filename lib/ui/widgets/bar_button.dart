import 'package:flutter/material.dart';

import '../app_scope.dart';
import 'focus_ring.dart';
import 'group_card.dart';

enum BarAppearance { standard, plain, accent }

class BarButton extends StatelessWidget {
  const BarButton({
    super.key,
    required this.icon,
    this.appearance = BarAppearance.standard,
    required this.tooltip,
    required this.onPressed,
    this.autofocus = false,
    this.focusColor,
  });
  final IconData icon;
  final BarAppearance appearance;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool autofocus;

  /// 焦点环颜色覆盖（电视主页统一纯白，不用主题黑框）。
  final Color? focusColor;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final standard = appearance == BarAppearance.standard;
    final accent = appearance == BarAppearance.accent;
    return FocusRing(
      radius: 999,
      color: focusColor,
      child: IconButton(
        tooltip: tooltip,
        autofocus: autofocus,
        onPressed: onPressed,
        icon: Icon(
          icon,
          size: television
              ? 20
              : standard
              ? 22
              : 23,
        ),
        style: IconButton.styleFrom(
          fixedSize: television ? const Size.square(40) : null,
          minimumSize: television ? const Size.square(40) : null,
          shape: standard ? null : const CircleBorder(),
          backgroundColor: switch (appearance) {
            BarAppearance.standard => glassSurface(
              context,
              television
                  ? colors.surfaceContainerHigh
                  : colors.surfaceContainer,
              alpha: 0.6,
            ),
            BarAppearance.plain => Colors.transparent,
            BarAppearance.accent => colors.secondaryContainer,
          },
          foregroundColor: accent
              ? colors.primary
              : television || !standard
              ? colors.onSurface
              : colors.onSurfaceVariant,
        ),
      ),
    );
  }
}
