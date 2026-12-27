import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../drama_details.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../shell/app_shell.dart' show openPage;
import '../widgets/bar_button.dart';
import '../widgets/cover_image.dart';
import '../widgets/follow_button.dart';
import '../widgets/status_view.dart';
import 'comic_reader_page.dart';

/// 漫画/图集详情：封面/简介/收藏 + 章节列表，点章节进阅读器。
/// 数据复用 [DramaDetails]（章节即 Episode，无播放线路探活）。
class ComicDetailPage extends StatefulWidget {
  const ComicDetailPage({
    super.key,
    required this.store,
    required this.drama,
    this.autoplay = false,
  });
  final LocalStore store;
  final Drama drama;

  /// 从继续观看等入口进来时，章节加载完直接进阅读器续读。
  final bool autoplay;

  @override
  State<ComicDetailPage> createState() => _ComicDetailPageState();
}

class _ComicDetailPageState extends State<ComicDetailPage> {
  DramaDetails? _details;
  var _reversed = false;
  var _autoOpened = false;

  bool get _gallery => SourceSite.byId(widget.drama.source).image;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _details ??= DramaDetails(
      AppScope.of(context).repository,
      widget.store,
      widget.drama,
    );
  }

  @override
  void dispose() {
    _details?.dispose();
    super.dispose();
  }

  void _openReader(int index) {
    final details = _details;
    if (details == null || details.episodes.isEmpty) return;
    final watch = details.watch;
    final resumePage =
        watch != null &&
            index < details.episodes.length &&
            watch.episode == details.episodes[index].number &&
            !watch.finished
        ? watch.position.round()
        : 0;
    unawaited(
      openPage<void>(
        context,
        (_) => ComicReaderPage(
          store: widget.store,
          drama: details.drama,
          episodes: details.episodes,
          initialIndex: index,
          initialPage: resumePage,
        ),
      ),
    );
  }

  String _chapterLabel(Episode episode) => episode.named
      ? episode.title.trim()
      : tr('第{0}话', [episode.number]);

  @override
  Widget build(BuildContext context) {
    final details = _details;
    if (details == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return ListenableBuilder(
      listenable: details,
      builder: (context, _) {
        final drama = details.drama;
        final episodes = details.episodes;
        final resume = episodes.isEmpty
            ? 0
            : details.resumeIndex.clamp(0, episodes.length - 1);
        final started = details.watch != null;
        if (widget.autoplay &&
            !_autoOpened &&
            !details.loading &&
            episodes.isNotEmpty) {
          _autoOpened = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _openReader(resume);
          });
        }
        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: _header(drama)),
                if (details.loading && episodes.isEmpty)
                  const SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (details.error != null && episodes.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: StatusView(
                      title: tr('加载失败，请重试'),
                      message: details.error,
                      icon: Icons.menu_book_outlined,
                      action: tr('重试'),
                      onAction: () => unawaited(details.load()),
                    ),
                  )
                else ...[
                  SliverToBoxAdapter(
                    child: _actions(drama, episodes, resume, started),
                  ),
                  if (!_gallery && episodes.isNotEmpty) ...[
                    SliverToBoxAdapter(child: _chapterHeader(episodes)),
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 110),
                      sliver: SliverGrid.builder(
                        gridDelegate:
                            const SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: 168,
                              mainAxisExtent: 48,
                              mainAxisSpacing: 10,
                              crossAxisSpacing: 10,
                            ),
                        itemCount: episodes.length,
                        itemBuilder: (context, displayIndex) {
                          final index = _reversed
                              ? episodes.length - 1 - displayIndex
                              : displayIndex;
                          final episode = episodes[index];
                          final current =
                              started && index == details.currentIndex;
                          return OutlinedButton(
                            onPressed: () => _openReader(index),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              foregroundColor: current
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                              side: current
                                  ? BorderSide(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.primary,
                                    )
                                  : null,
                            ),
                            child: Text(
                              _chapterLabel(episode),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          );
                        },
                      ),
                    ),
                  ] else
                    const SliverToBoxAdapter(child: SizedBox(height: 110)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _header(Drama drama) {
    final colors = Theme.of(context).colorScheme;
    final source = SourceSite.byId(drama.source);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              BarButton(
                icon: Icons.arrow_back_rounded,
                tooltip: tr('返回'),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _gallery ? tr('图集') : tr('漫画'),
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: _gallery ? 150 : 118,
                  height: _gallery ? 112 : 158,
                  child: DramaCover(drama: drama, details: false, radius: 14),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        drama.title,
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                          height: 1.25,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        [
                          source.name,
                          if (drama.category.isNotEmpty) drama.category,
                          if (!_gallery && drama.episodes > 0)
                            tr('共 {0} 话', [drama.episodes]),
                        ].join(' · '),
                        style: TextStyle(
                          color: colors.onSurfaceVariant,
                          fontSize: 13,
                        ),
                      ),
                      if (drama.tags.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final tag in drama.tags.take(12))
                              Chip(
                                label: Text(tag),
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (drama.description.trim().isNotEmpty) ...[
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                drama.description.trim(),
                style: TextStyle(
                  color: colors.onSurfaceVariant,
                  fontSize: 14,
                  height: 1.55,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _actions(
    Drama drama,
    List<Episode> episodes,
    int resume,
    bool started,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Row(
        children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: episodes.isEmpty ? null : () => _openReader(resume),
              icon: const Icon(Icons.menu_book_rounded),
              label: Text(
                _gallery
                    ? tr('开始阅读')
                    : started
                    ? tr('继续阅读')
                    : tr('开始阅读'),
              ),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 50),
                textStyle: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          FollowPill(store: widget.store, drama: drama, height: 50),
        ],
      ),
    );
  }

  Widget _chapterHeader(List<Episode> episodes) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${tr('章节')} · ${episodes.length}',
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
            ),
          ),
          TextButton.icon(
            onPressed: () => setState(() => _reversed = !_reversed),
            icon: const Icon(Icons.swap_vert_rounded, size: 18),
            label: Text(_reversed ? tr('倒序') : tr('正序')),
          ),
        ],
      ),
    );
  }
}
