import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../theme/motion.dart';
import 'focus_ring.dart';
import 'motion/motion_widgets.dart';

Future<void> _toggle(BuildContext context, LocalStore store, Drama drama) =>
    store.toggleFavorite(drama).catchError((Object failure) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
    });

Future<void> quickFollow(
  BuildContext context,
  LocalStore store,
  Drama drama,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final followed = store.isFavorite(drama.id);
  try {
    await store.toggleFavorite(drama);
  } catch (failure) {
    messenger.showSnackBar(SnackBar(content: Text('$failure')));
    return;
  }
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        persist: false,
        content: Text(
          followed
              ? tr('已取消收藏「{0}」', [drama.title])
              : tr('已收藏「{0}」', [drama.title]),
        ),
        action: SnackBarAction(
          label: tr('撤销'),
          onPressed: () => store
              .toggleFavorite(drama)
              .catchError(
                (Object failure) =>
                    messenger.showSnackBar(SnackBar(content: Text('$failure'))),
              ),
        ),
      ),
    );
}

/// 收藏胶囊按钮。[fillWidth] 时撑满外层给的宽度（Expanded 槽位），
/// 文字强制一行不换行，槽位放不下时图标+文字整体等比缩小
/// （漫画/图集详情三按钮一行用）；不传时按内容宽度排版不变。
class FollowPill extends StatelessWidget {
  const FollowPill({
    super.key,
    required this.store,
    required this.drama,
    this.height = 40,
    this.radius,
    this.onToggled,
    this.focusNode,
    this.fillWidth = false,
    this.iconOnly = false,
    this.white = false,
  });
  final LocalStore store;
  final Drama drama;
  final double height;
  final double? radius;
  final VoidCallback? onToggled;
  final FocusNode? focusNode;
  final bool fillWidth;

  /// 只留图标不显示文字（桌面/电视详情，lei 2026-12-30）；
  /// 语义标签保留收藏/已收藏，读屏与 tooltip 不丢。
  final bool iconOnly;

  /// 纯白底深色字（详情页电视/平板/桌面，lei 2027-01-02）。
  final bool white;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final followed = store.isFavorite(drama.id);
      final corner = radius ?? height / 2;
      final style = FilledButton.styleFrom(
        minimumSize: Size(0, height),
        padding: fillWidth
            ? const EdgeInsets.symmetric(horizontal: 10)
            : EdgeInsets.fromLTRB(height / 4, 0, height * 0.35, 0),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(corner),
        ),
        backgroundColor: white ? Colors.white : null,
        foregroundColor: white ? const Color(0xFF121216) : null,
        iconSize: height * 0.45,
        textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
          fontSize: height >= 44 ? 15 : 14,
          fontWeight: FontWeight.w600,
        ),
      );
      final icon = ToggleIconSwitcher(
        child: Icon(
          followed ? Icons.favorite_rounded : Icons.favorite_border_rounded,
          key: ValueKey(followed),
        ),
      );
      final label = Stack(
        alignment: Alignment.center,
        children: [
          Visibility(
            visible: false,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: Text(tr('已收藏'), maxLines: 1, softWrap: false),
          ),
          FadeSwitcher(
            duration: Motion.short,
            child: Text(
              followed ? tr('已收藏') : tr('收藏'),
              key: ValueKey(followed),
              maxLines: 1,
              softWrap: false,
            ),
          ),
        ],
      );
      void toggle() {
        _toggle(context, store, drama);
        onToggled?.call();
      }

      if (iconOnly) {
        return FocusRing(
          radius: corner,
          child: Tooltip(
            message: followed ? tr('已收藏') : tr('收藏'),
            child: Semantics(
              label: followed ? tr('已收藏，轻点取消') : tr('收藏'),
              button: true,
              excludeSemantics: true,
              child: FilledButton.tonal(
                key: const ValueKey('follow-toggle'),
                focusNode: focusNode,
                onPressed: toggle,
                style: FilledButton.styleFrom(
                  minimumSize: Size(height * 1.35, height),
                  padding: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(corner),
                  ),
                  backgroundColor: white ? Colors.white : null,
                  foregroundColor: white ? const Color(0xFF121216) : null,
                  iconSize: height * 0.45,
                ),
                child: icon,
              ),
            ),
          ),
        );
      }
      return FocusRing(
        radius: corner,
        child: fillWidth
            ? FilledButton.tonal(
                key: const ValueKey('follow-toggle'),
                focusNode: focusNode,
                onPressed: toggle,
                style: style,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [icon, const SizedBox(width: 8), label],
                  ),
                ),
              )
            : FilledButton.tonalIcon(
                key: const ValueKey('follow-toggle'),
                focusNode: focusNode,
                onPressed: toggle,
                style: style,
                icon: icon,
                label: label,
              ),
      );
    },
  );
}

class FollowIcon extends StatelessWidget {
  const FollowIcon({
    super.key,
    required this.store,
    required this.drama,
    required this.color,
    required this.activeColor,
    this.size = 24,
    this.extent = 48,
  });
  final LocalStore store;
  final Drama drama;
  final Color color;
  final Color activeColor;
  final double size;
  final double extent;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final followed = store.isFavorite(drama.id);
      return Semantics(
        label: followed ? tr('已收藏，轻点取消') : tr('收藏'),
        button: true,
        excludeSemantics: true,
        child: IconButton(
          key: const ValueKey('follow-toggle'),
          onPressed: () => _toggle(context, store, drama),
          style: IconButton.styleFrom(fixedSize: Size.square(extent)),
          icon: ToggleIconSwitcher(
            child: Icon(
              followed ? Icons.bookmark_rounded : Icons.bookmark_add_outlined,
              key: ValueKey(followed),
              size: size,
              color: followed ? activeColor : color,
            ),
          ),
        ),
      );
    },
  );
}
