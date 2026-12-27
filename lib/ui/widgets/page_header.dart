import 'package:flutter/material.dart';

import '../app_scope.dart';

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
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.symmetric(
      horizontal: AppScope.formFactorOf(context) == FormFactor.phone ? 16 : 32,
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
            child: Semantics(
              header: true,
              child: onTitleTap == null
                  ? Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.headlineMedium,
                    )
                  : Builder(
                      builder: (anchor) => Tooltip(
                        message: titleTooltip ?? title,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => onTitleTap!(anchor),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(
                                    context,
                                  ).textTheme.headlineMedium,
                                ),
                              ),
                              const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 26,
                              ),
                            ],
                          ),
                        ),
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
