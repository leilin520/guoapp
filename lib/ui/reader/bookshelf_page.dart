import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../shell/app_shell.dart' show openPage;
import '../widgets/bar_button.dart';
import '../widgets/cover_image.dart';
import '../widgets/focus_ring.dart';
import '../widgets/status_view.dart';
import 'comic_detail_page.dart';

Future<void> _toggleBookshelf(
  BuildContext context,
  LocalStore store,
  Drama drama,
) => store.toggleBookshelf(drama).catchError((Object failure) {
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('$failure')));
  }
});

/// 加入/移出书架胶囊按钮，与开始阅读、收藏同一行（漫画/图集详情）。
/// [fillWidth] 时撑满外层给的宽度（Expanded 槽位），文字强制一行
/// 不换行，槽位放不下时图标+文字整体等比缩小。
class BookshelfPill extends StatelessWidget {
  const BookshelfPill({
    super.key,
    required this.store,
    required this.drama,
    this.height = 50,
    this.fillWidth = false,
    this.white = false,
  });
  final LocalStore store;
  final Drama drama;
  final double height;
  final bool fillWidth;

  /// 纯白底深色字（详情页电视/平板/桌面，lei 2027-01-02）。
  final bool white;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final shelved = store.isOnBookshelf(drama.id);
      final style = FilledButton.styleFrom(
        minimumSize: Size(0, height),
        padding: fillWidth
            ? const EdgeInsets.symmetric(horizontal: 10)
            : EdgeInsets.fromLTRB(height / 4, 0, height * 0.35, 0),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(height / 2),
        ),
        backgroundColor: white ? Colors.white : null,
        foregroundColor: white ? const Color(0xFF121216) : null,
        iconSize: height * 0.45,
        textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
          fontSize: height >= 44 ? 15 : 14,
          fontWeight: FontWeight.w600,
        ),
      );
      final icon = Icon(
        shelved ? Icons.bookmark_rounded : Icons.bookmark_add_outlined,
        key: ValueKey(shelved),
      );
      final label = Stack(
        alignment: Alignment.center,
        children: [
          Visibility(
            visible: false,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: Text(tr('加入书架'), maxLines: 1, softWrap: false),
          ),
          Text(
            shelved ? tr('已在书架') : tr('加入书架'),
            key: ValueKey(shelved),
            maxLines: 1,
            softWrap: false,
          ),
        ],
      );
      void toggle() => unawaited(_toggleBookshelf(context, store, drama));
      return FocusRing(
        radius: height / 2,
        child: fillWidth
            ? FilledButton.tonal(
                key: const ValueKey('bookshelf-toggle'),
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
                key: const ValueKey('bookshelf-toggle'),
                onPressed: toggle,
                style: style,
                icon: icon,
                label: label,
              ),
      );
    },
  );
}

/// 书架：漫画/图集加入书架的列表，点条目进详情，
/// 右侧按钮直接续读，长按/菜单可移出。按最近阅读倒序。
class BookshelfPage extends StatefulWidget {
  const BookshelfPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<BookshelfPage> createState() => _BookshelfPageState();
}

class _BookshelfPageState extends State<BookshelfPage> {
  Future<void> _open(BookshelfEntry entry, {bool autoplay = false}) async {
    await openPage<void>(
      context,
      (_) => ComicDetailPage(
        store: widget.store,
        drama: entry.drama,
        autoplay: autoplay,
      ),
    );
    // 阅读进度页码级变化不发 store 通知，返回时自刷新一遍。
    if (mounted) setState(() {});
  }

  Future<void> _remove(BookshelfEntry entry) async {
    final messenger = ScaffoldMessenger.of(context);
    await _toggleBookshelf(context, widget.store, entry.drama);
    if (!mounted || widget.store.isOnBookshelf(entry.drama.id)) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: Text(tr('已移出书架「{0}」', [entry.drama.title])),
          action: SnackBarAction(
            label: tr('撤销'),
            onPressed: () =>
                unawaited(_toggleBookshelf(context, widget.store, entry.drama)),
          ),
        ),
      );
  }

  String _progress(BookshelfEntry entry) {
    if (!entry.started) return tr('未读');
    if (SourceSite.byId(entry.drama.source).image) {
      return tr('读到第 {0} 页', [entry.page + 1]);
    }
    return entry.page > 0
        ? tr('读到第 {0} 话 · 第 {1} 页', [entry.episode, entry.page + 1])
        : tr('读到第 {0} 话', [entry.episode]);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 16, 4),
              child: Row(
                children: [
                  BarButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: tr('返回'),
                    // 电视推二级页进入先落焦点，方向键才可达书目。
                    autofocus: AppScope.of(context).television,
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      tr('书架'),
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  ListenableBuilder(
                    listenable: widget.store,
                    builder: (context, _) {
                      final count = widget.store.bookshelf.length;
                      return count == 0
                          ? const SizedBox.shrink()
                          : Text(
                              tr('共 {0} 本', [count]),
                              style: TextStyle(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                                fontSize: 13,
                              ),
                            );
                    },
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: widget.store,
                builder: (context, _) {
                  final entries = widget.store.bookshelf;
                  if (entries.isEmpty) {
                    return StatusView(
                      title: tr('书架还是空的'),
                      message: tr('在漫画或图集详情页点「加入书架」，就会出现在这里。'),
                      icon: Icons.menu_book_outlined,
                    );
                  }
                  return ListView.separated(
                    padding: EdgeInsets.fromLTRB(
                      16,
                      8,
                      16,
                      24 + MediaQuery.paddingOf(context).bottom,
                    ),
                    itemCount: entries.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) =>
                        _tile(entries[index]),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile(BookshelfEntry entry) {
    final colors = Theme.of(context).colorScheme;
    final drama = entry.drama;
    final source = SourceSite.byId(drama.source);
    return Material(
      color: colors.surfaceContainer,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => unawaited(_open(entry)),
        onLongPress: () => unawaited(_remove(entry)),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              SizedBox(
                width: 96,
                height: 96,
                child: Center(
                  child: SizedBox(
                    width: source.image ? 96 : 72,
                    height: source.image ? 72 : 96,
                    child: DramaCover(drama: drama, details: false, radius: 10),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      drama.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      [
                        source.name,
                        source.image ? tr('图集') : tr('漫画'),
                        if (drama.category.isNotEmpty) drama.category,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _progress(entry),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: entry.started
                            ? colors.primary
                            : colors.onSurfaceVariant,
                        fontSize: 13,
                        fontWeight: entry.started
                            ? FontWeight.w600
                            : FontWeight.normal,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: entry.started ? tr('继续阅读') : tr('开始阅读'),
                icon: const Icon(Icons.menu_book_rounded),
                onPressed: () => unawaited(_open(entry, autoplay: true)),
              ),
              PopupMenuButton<String>(
                tooltip: tr('更多'),
                onSelected: (value) {
                  if (value == 'detail') unawaited(_open(entry));
                  if (value == 'remove') unawaited(_remove(entry));
                },
                itemBuilder: (context) => [
                  PopupMenuItem(value: 'detail', child: Text(tr('详情'))),
                  PopupMenuItem(value: 'remove', child: Text(tr('移出书架'))),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
