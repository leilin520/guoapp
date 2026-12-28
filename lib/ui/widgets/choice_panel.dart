import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../page_animation.dart';
import '../app_scope.dart';
import '../shell/page_transition.dart';
import '../theme/motion.dart';
import 'focus_ring.dart';
import 'group_card.dart';
import 'translated_text.dart';

class ChoiceOption<T> {
  const ChoiceOption(this.value, this.label, {this.translate, this.group});
  final T value;
  final String label;
  final String? translate;

  /// 分类筛选归属（见 [showChoicePanel] 的 filters）；null 表示
  /// 只出现在「全部」里。
  final String? group;
}

class ChoiceGrid {
  const ChoiceGrid({
    required this.phone,
    required this.wide,
    required this.television,
    required this.wideWidth,
    required this.televisionWidth,
  });
  final int phone;
  final int wide;
  final int television;
  final double wideWidth;
  final double televisionWidth;

  static const sources = ChoiceGrid(
    phone: 3,
    wide: 3,
    television: 2,
    wideWidth: 420,
    televisionWidth: 400,
  );
  static const categories = ChoiceGrid(
    phone: 4,
    wide: 5,
    television: 4,
    wideWidth: 520,
    televisionWidth: 440,
  );
}

typedef ChoiceAction = ({String label, IconData icon, VoidCallback onPressed});

/// [filters] 非空时标题下多一行分类筛选胶囊：首项是「全部」
/// （显示名自定），其余每项既是显示名、也与 [ChoiceOption.group]
/// 匹配，点哪类只列哪类。默认打开停在「全部」。
/// [belowAnchor]（桌面/Mac 换源）：面板左缘对齐锚点左缘、弹在
/// 按钮正下方；默认右缘对齐锚点右缘（锚点是整行标题区时面板
/// 会跑到右侧/中间，手机底 sheet、平板、电视不走这条或保持原样）。
Future<T?> showChoicePanel<T>({
  required BuildContext context,
  required String title,
  required List<ChoiceOption<T>> options,
  required T? selected,
  required ChoiceGrid grid,
  ChoiceAction? action,
  List<String>? filters,
  bool belowAnchor = false,
}) {
  final form = AppScope.formFactorOf(context);
  final twoLine = options.any((option) => option.translate != null);
  final columns = switch (form) {
    FormFactor.phone => grid.phone,
    FormFactor.pad || FormFactor.window => grid.wide,
    FormFactor.television => grid.television,
  };
  Widget panel(BuildContext context) => _ChoicePanel<T>(
    form: form,
    title: title,
    options: options,
    selected: selected,
    twoLine: twoLine,
    columns: twoLine ? math.max(2, columns - 1) : columns,
    action: action,
    filters: filters,
  );
  switch (form) {
    case FormFactor.phone:
      return showModalBottomSheet<T>(
        context: context,
        useRootNavigator: true,
        sheetAnimationStyle:
            Motion.reduced(context) ||
                PageAnimationScope.of(context) == PageAnimation.none
            ? AnimationStyle.noAnimation
            : const AnimationStyle(
                duration: Motion.short,
                curve: Curves.easeInOutCubic,
                reverseCurve: Curves.easeInOutCubic,
              ),
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        constraints: const BoxConstraints(maxHeight: 640),
        backgroundColor: glassSurface(
          context,
          Theme.of(context).colorScheme.surfaceContainerLow,
          alpha: 0.8,
        ),
        builder: panel,
      );
    case FormFactor.pad || FormFactor.window:
      return showAnchoredPanel<T>(
        context: context,
        width: grid.wideWidth,
        belowAnchor: belowAnchor,
        builder: panel,
      );
    case FormFactor.television:
      return showGeneralDialog<T>(
        context: context,
        barrierDismissible: true,
        barrierLabel: MaterialLocalizations.of(
          context,
        ).modalBarrierDismissLabel,
        barrierColor: Colors.black54,
        // 电视面板秒开秒关，与零时长路由一致（原 220ms 滑入）。
        transitionDuration: Duration.zero,
        pageBuilder: (context, _, _) => Align(
          alignment: Alignment.centerRight,
          child: Material(
            color: glassSurface(
              context,
              Theme.of(context).colorScheme.surfaceContainerLow,
              alpha: 0.8,
            ),
            elevation: 8,
            child: SizedBox(
              width: grid.televisionWidth,
              height: double.infinity,
              child: panel(context),
            ),
          ),
        ),
        transitionBuilder: (_, _, _, child) => child,
      );
  }
}

Future<T?> showAnchoredPanel<T>({
  required BuildContext context,
  required double width,
  required WidgetBuilder builder,
  ThemeData? theme,
  bool belowAnchor = false,
}) {
  final navigator = Navigator.of(context);
  final overlay = navigator.overlay!.context.findRenderObject()! as RenderBox;
  final anchor = context.findRenderObject()! as RenderBox;
  return navigator.push(
    _AnchoredRoute<T>(
      anchor:
          anchor.localToGlobal(Offset.zero, ancestor: overlay) & anchor.size,
      width: width,
      builder: builder,
      theme: theme,
      belowAnchor: belowAnchor,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    ),
  );
}

class _ChoicePanel<T> extends StatefulWidget {
  const _ChoicePanel({
    required this.form,
    required this.title,
    required this.options,
    required this.selected,
    required this.twoLine,
    required this.columns,
    required this.action,
    required this.filters,
  });
  final FormFactor form;
  final String title;
  final List<ChoiceOption<T>> options;
  final T? selected;
  final bool twoLine;
  final int columns;
  final ChoiceAction? action;
  final List<String>? filters;

  @override
  State<_ChoicePanel<T>> createState() => _ChoicePanelState<T>();
}

class _ChoicePanelState<T> extends State<_ChoicePanel<T>> {
  // 当前分类下标（0 = 全部）；_filterTouched 后格子不再 autofocus，
  // 免得切分类时焦点从胶囊被新出现的已选格子抢走（电视/桌面）。
  int _filter = 0;
  bool _filterTouched = false;

  List<ChoiceOption<T>> get _visible {
    final filters = widget.filters;
    if (filters == null || _filter == 0) return widget.options;
    final group = filters[_filter];
    return [
      for (final option in widget.options)
        if (option.group == group) option,
    ];
  }

  Widget _filterChip(String label, int index, bool television) {
    final colors = Theme.of(context).colorScheme;
    final selected = index == _filter;
    return FocusRing(
      radius: 999,
      child: Material(
        color: selected ? colors.secondaryContainer : Colors.transparent,
        shape: StadiumBorder(
          side: selected
              ? BorderSide.none
              : BorderSide(color: colors.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusColor: Colors.transparent,
          onTap: () => setState(() {
            _filter = index;
            _filterTouched = true;
          }),
          child: Semantics(
            button: true,
            selected: selected,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: television ? 18 : 14,
                vertical: television ? 9 : 7,
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: television ? 15 : 13.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? colors.onSecondaryContainer
                      : colors.onSurface,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final form = widget.form;
    final title = widget.title;
    final options = _visible;
    final selected = widget.selected;
    final twoLine = widget.twoLine;
    final columns = widget.columns;
    final action = widget.action;
    final text = Theme.of(context).textTheme;
    final colors = Theme.of(context).colorScheme;
    final television = form == FormFactor.television;
    final spacing = television ? 12.0 : 8.0;
    final header = Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: (television ? text.headlineSmall : text.titleLarge)
                    ?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontSize: television || form == FormFactor.phone
                          ? null
                          : 17,
                    ),
              ),
              Text(
                tr('{0} 个', [options.length]),
                style: (television ? text.bodyMedium : text.bodySmall)
                    ?.copyWith(color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
        if (form == FormFactor.phone)
          IconButton(
            tooltip: tr('关闭'),
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
          ),
      ],
    );
    return Padding(
      padding: switch (form) {
        FormFactor.phone => const EdgeInsets.fromLTRB(16, 0, 4, 20),
        FormFactor.pad ||
        FormFactor.window => const EdgeInsets.fromLTRB(16, 12, 16, 12),
        FormFactor.television => const EdgeInsets.fromLTRB(32, 36, 48, 32),
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          if (widget.filters case final filters?) ...[
            SizedBox(height: television ? 16 : 10),
            Padding(
              padding: EdgeInsets.only(
                right: form == FormFactor.phone ? 12 : 0,
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var i = 0; i < filters.length; i++)
                    _filterChip(filters[i], i, television),
                ],
              ),
            ),
          ],
          SizedBox(height: television ? 20 : 12),
          if (options.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 6, 12),
              child: Text(
                tr('该分类暂无站源'),
                style: (television ? text.bodyLarge : text.bodyMedium)
                    ?.copyWith(color: colors.onSurfaceVariant),
              ),
            )
          else
            Flexible(
              child: Padding(
                padding: EdgeInsets.only(
                  right: form == FormFactor.phone ? 12 : 0,
                ),
                child: GridView.builder(
                  shrinkWrap: true,
                  padding: EdgeInsets.all(television ? 12 : 6),
                  itemCount: options.length,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: spacing,
                    crossAxisSpacing: spacing,
                    mainAxisExtent: switch ((form, twoLine)) {
                      (FormFactor.phone, false) => 44,
                      (FormFactor.phone, true) => 58,
                      (FormFactor.pad || FormFactor.window, false) => 36,
                      (FormFactor.pad || FormFactor.window, true) => 50,
                      (FormFactor.television, false) => 48,
                      (FormFactor.television, true) => 64,
                    },
                  ),
                  itemBuilder: (context, index) => _ChoiceCell<T>(
                    option: options[index],
                    selected: options[index].value == selected,
                    form: form,
                    autofocus: !_filterTouched,
                  ),
                ),
              ),
            ),
          if (action case final action?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: FocusRing(
                radius: 999,
                child: TextButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    action.onPressed();
                  },
                  icon: Icon(action.icon),
                  label: Text(action.label),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ChoiceCell<T> extends StatelessWidget {
  const _ChoiceCell({
    required this.option,
    required this.selected,
    required this.form,
    this.autofocus = true,
  });
  final ChoiceOption<T> option;
  final bool selected;
  final FormFactor form;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final radius = switch (form) {
      FormFactor.phone => 12.0,
      FormFactor.pad || FormFactor.window => 10.0,
      FormFactor.television => 14.0,
    };
    return FocusRing(
      radius: radius,
      child: Material(
        color: selected ? colors.secondaryContainer : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: selected
              ? BorderSide.none
              : BorderSide(color: colors.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          autofocus: autofocus && selected,
          focusColor: Colors.transparent,
          onTap: () => Navigator.pop(context, option.value),
          child: Semantics(
            selected: selected,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      option.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: form == FormFactor.television ? 15 : 14,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected
                            ? colors.onSecondaryContainer
                            : colors.onSurface,
                      ),
                    ),
                    if (option.translate case final source?)
                      TranslatedText(
                        source,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: form == FormFactor.television ? 13 : 11,
                          color: selected
                              ? colors.onSecondaryContainer
                              : colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AnchoredRoute<T> extends PopupRoute<T> {
  _AnchoredRoute({
    required this.anchor,
    required this.width,
    required this.builder,
    this.theme,
    this.belowAnchor = false,
    required this.barrierLabel,
  });
  final Rect anchor;
  final double width;
  final WidgetBuilder builder;
  final ThemeData? theme;
  final bool belowAnchor;
  @override
  final String barrierLabel;

  @override
  Color? get barrierColor => null;
  @override
  bool get barrierDismissible => true;
  @override
  Duration get transitionDuration => Motion.pageEnter;

  @override
  Widget buildPage(BuildContext context, _, _) {
    final activeTheme = theme ?? Theme.of(context);
    final colors = activeTheme.colorScheme;
    final panel = Material(
      color: glassSurface(context, colors.surfaceContainerHigh, alpha: 0.8),
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Builder(builder: builder),
    );
    return CustomSingleChildLayout(
      delegate: _AnchoredLayout(anchor, width, belowAnchor: belowAnchor),
      child: theme != null ? Theme(data: activeTheme, child: panel) : panel,
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    _,
    Widget child,
  ) => FadeTransition(
    opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
    child: child,
  );
}

class _AnchoredLayout extends SingleChildLayoutDelegate {
  const _AnchoredLayout(this.anchor, this.width, {this.belowAnchor = false});
  final Rect anchor;
  final double width;

  /// true 时面板左缘对齐锚点左缘（按钮正下方）；false 时右缘
  /// 对齐锚点右缘（原行为）。两种都钳在窗口边距内，下方空间
  /// 不够时仍翻到锚点上方（见 _placeAbove）。
  final bool belowAnchor;
  static const _margin = 16.0;
  static const _gap = 6.0;

  bool _placeAbove(double maxHeight) {
    final below = maxHeight - anchor.bottom - _gap - _margin;
    final above = anchor.top - _gap - _margin;
    return below < 220 && above > below;
  }

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxWidth = math.min(width, constraints.maxWidth - _margin * 2);
    final above = _placeAbove(constraints.maxHeight);
    final available = above
        ? anchor.top - _gap - _margin
        : constraints.maxHeight - anchor.bottom - _gap - _margin;
    return BoxConstraints(
      maxWidth: maxWidth,
      minWidth: maxWidth,
      maxHeight: math.max(0, available),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final x = (belowAnchor ? anchor.left : anchor.right - childSize.width)
        .clamp(
          _margin,
          math.max(_margin, size.width - childSize.width - _margin),
        );
    final y = _placeAbove(size.height)
        ? math.max(_margin, anchor.top - _gap - childSize.height)
        : anchor.bottom + _gap;
    return Offset(x.toDouble(), y.toDouble());
  }

  @override
  bool shouldRelayout(_AnchoredLayout oldDelegate) =>
      anchor != oldDelegate.anchor ||
      width != oldDelegate.width ||
      belowAnchor != oldDelegate.belowAnchor;
}
