import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../discover_feed.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../search/global_search_page.dart';
import '../shell/app_shell.dart' show openPage;
import '../widgets/bar_button.dart';
import '../widgets/page_header.dart';
import '../widgets/status_view.dart';

/// 发现页（底栏「发现」）：豆瓣榜单刮削的横幅轮播 + 横滑分区
/// （今日剧集/热门电影/剧集/综艺/正在热映等），评分角标。
/// 背景与其它界面一致（全局自定义背景/毛玻璃透出）。
/// 右上角搜索按钮进全局搜索、旁边刷新按钮；点条目按片名全局搜索播放。
class DiscoverPage extends StatefulWidget {
  const DiscoverPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  DiscoverFeed? _feed;
  var _loading = true;
  var _bannerIndex = 0;
  final _bannerController = PageController();
  Timer? _bannerTimer;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _bannerTimer?.cancel();
    _bannerController.dispose();
    super.dispose();
  }

  Future<void> _load({bool force = false}) async {
    setState(() {
      _loading = true;
    });
    try {
      final feed = await loadDiscoverFeed(force: force);
      if (!mounted) return;
      setState(() {
        _feed = feed;
        _loading = false;
      });
      _armBanner();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
      });
    }
  }

  void _armBanner() {
    _bannerTimer?.cancel();
    final count = _feed?.banner.length ?? 0;
    if (count < 2) return;
    _bannerTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || !_bannerController.hasClients) return;
      final next = (_bannerIndex + 1) % count;
      _bannerController.animateToPage(
        next,
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _openSearch([String query = '']) {
    openPage<void>(
      context,
      (_) => GlobalSearchPage(
        store: widget.store,
        initialQuery: query,
        showBack: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final inset = form == FormFactor.phone ? 16.0 : 32.0;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            PageHeader(
              height: form == FormFactor.phone ? 52 : null,
              title: tr('发现'),
              actions: [
                BarButton(
                  icon: Icons.refresh_rounded,
                  tooltip: tr('刷新'),
                  onPressed: _loading ? null : () => _load(force: true),
                ),
                const SizedBox(width: 8),
                BarButton(
                  icon: Icons.search_rounded,
                  tooltip: tr('搜索'),
                  onPressed: () => _openSearch(),
                ),
              ],
            ),
            if (_loading && _feed != null)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            Expanded(child: _body(inset)),
          ],
        ),
      ),
    );
  }

  Widget _body(double inset) {
    final feed = _feed;
    if (feed == null) {
      if (_loading) return StatusView.loading(title: tr('正在加载'));
      return StatusView(
        title: tr('发现内容加载失败'),
        message: tr('检查网络后重试'),
        icon: Icons.cloud_off_rounded,
        action: tr('重试'),
        onAction: () => _load(force: true),
      );
    }
    return ListView(
      padding: EdgeInsets.only(bottom: 110),
      children: [
        if (feed.banner.isNotEmpty) _banner(feed.banner, inset),
        for (final section in feed.sections) ...[
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 22, inset, 12),
            child: Text(
              tr(section.title),
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
            ),
          ),
          SizedBox(
            height: 218,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.symmetric(horizontal: inset),
              itemCount: section.items.length,
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (_, i) => _posterCard(section.items[i]),
            ),
          ),
        ],
      ],
    );
  }

  Widget _banner(List<DiscoverItem> items, double inset) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(inset, 4, inset, 0),
      child: Column(
        children: [
          AspectRatio(
            aspectRatio: 16 / 10,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(24),
              child: PageView.builder(
                controller: _bannerController,
                itemCount: items.length,
                onPageChanged: (i) => setState(() => _bannerIndex = i),
                itemBuilder: (_, i) {
                  final item = items[i];
                  return InkWell(
                    onTap: () => _openSearch(item.title),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _cover(item, decodeWidth: 900),
                        const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Color(0x33000000),
                                Color(0x00000000),
                                Color(0xCC000000),
                              ],
                              stops: [0, 0.45, 1],
                            ),
                          ),
                        ),
                        Positioned(
                          left: 20,
                          right: 20,
                          bottom: 18,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 30,
                                  fontWeight: FontWeight.w800,
                                  shadows: [
                                    Shadow(
                                      color: Color(0x99000000),
                                      blurRadius: 10,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  if (item.rating > 0) ...[
                                    _ratingChip(item),
                                    const SizedBox(width: 8),
                                  ],
                                  Expanded(
                                    child: Text(
                                      item.subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Color(0xE6FFFFFF),
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (item.actors.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  item.actors.take(3).join(' / '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Color(0xB3FFFFFF),
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < items.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 250),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: i == _bannerIndex ? 18 : 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: i == _bannerIndex
                        ? colors.primary
                        : colors.onSurfaceVariant.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _ratingChip(DiscoverItem item) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: const Color(0xFF00B51D),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      '${tr('豆')} ${item.ratingLabel}',
      style: const TextStyle(
        color: Colors.white,
        fontSize: 12,
        fontWeight: FontWeight.w700,
        height: 1.2,
      ),
    ),
  );

  Widget _posterCard(DiscoverItem item) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: 116,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => _openSearch(item.title),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: SizedBox(
                width: 116,
                height: 154,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _cover(item, decodeWidth: 360),
                    if (item.rating > 0)
                      Positioned(
                        left: 6,
                        bottom: 6,
                        child: _ratingChip(item),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(
              [
                if (item.year.isNotEmpty) item.year,
                if (item.rating > 0) '${tr('豆')} ${item.ratingLabel}',
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _cover(DiscoverItem item, {required int decodeWidth}) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.movie_creation_outlined,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
    if (item.cover.isEmpty) return placeholder;
    return Image.network(
      item.cover,
      // 刷新后同一条目封面 URL 不变命中缓存同步出图；URL 变了
      // 也先保留旧图到新图首帧，不闪占位图标。
      key: ValueKey('discover-cover-${item.id}-$decodeWidth'),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      cacheWidth: decodeWidth,
      // 豆瓣图床无 Referer 返回 418，必须带。
      headers: const {
        'Referer': 'https://movie.douban.com/',
        'User-Agent':
            'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
            'AppleWebKit/605.1.15',
      },
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          frame == null && !wasSynchronouslyLoaded ? placeholder : child,
      errorBuilder: (_, _, _) => placeholder,
    );
  }
}
