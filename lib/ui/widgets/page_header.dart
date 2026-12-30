import 'package:flutter/material.dart';

import '../app_scope.dart';
import 'group_card.dart';

class PageHeader extends StatelessWidget {
  const PageHeader({
    super.key,
    required this.title,
    this.actions = const [],
    this.onTitleTap,
    this.titleTooltip,
    this.height,
    this.leading,
  });
  static const phoneHeight = 68.0;
  final double? height;
  final String title;
  final List<Widget> actions;

  /// 点标题的回调（如点播页点源名换源）；非空时标题带下拉箭头。
  final void Function(BuildContext anchor)? onTitleTap;
  final String? titleTooltip;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final titleText = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.headlineMedium,
    );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: AppScope.formFactorOf(context) == FormFactor.phone
            ? 16
            : 32,
      ),
      child: SizedBox(
        height:
            height ??
            (AppScope.formFactorOf(context) == FormFactor.phone
                ? phoneHeight
                : 80),
        child: Row(
          children: [
            if (leading != null) leading!,
            Expanded(
              // 标题贴合自身宽度靠左，不被 Expanded 拉满整行：
              // 换源按钮的 hover/胶囊背景只在源名后面，不拖长。
              child: Align(
                alignment: Alignment.centerLeft,
                child: Semantics(
                  header: true,
                  child: onTitleTap == null
                      ? titleText
                      : Builder(
                          builder: (anchor) {
                            final row = Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  fit: FlexFit.loose,
                                  child: titleText,
                                ),
                                const Icon(
                                  Icons.keyboard_arrow_down_rounded,
                                  size: 26,
                                ),
                              ],
                            );
                            return Tooltip(
                              message: titleTooltip ?? title,
                              child: macLayoutPlatform
                                  // macOS 顶栏透明，源名后加贴合胶囊
                                  // 背景（背景图开启时半透明毛玻璃）；
                                  // 左内距 14 使源名与分类首字对齐。
                                  ? Material(
                                      color: glassSurface(
                                        context,
                                        colors.surfaceContainer,
                                        alpha: 0.6,
                                      ),
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: colors.outlineVariant
                                              .withValues(alpha: 0.55),
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        onTap: () => onTitleTap!(anchor),
                                        child: Padding(
                                          padding: const EdgeInsets.fromLTRB(
                                            14,
                                            6,
                                            10,
                                            6,
                                          ),
                                          child: row,
                                        ),
                                      ),
                                    )
                                  : InkWell(
                                      borderRadius: BorderRadius.circular(12),
                                      onTap: () => onTitleTap!(anchor),
                                      child: row,
                                    ),
                            );
                          },
                        ),
                ),
              ),
            ),
            ...actions,
          ],
        ),
      ),
    );
  }
}
