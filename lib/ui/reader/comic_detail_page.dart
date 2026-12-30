import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../drama_details.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../player/docked_playback_bar.dart';
import '../shell/app_shell.dart' show AppShellState, AppTab, openPage;
import '../theme/motion.dart' show comicReaderRouteName;
import '../shell/navigation_dock.dart';
import '../widgets/bar_button.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/cover_image.dart';
import '../widgets/follow_button.dart';
import '../widgets/status_view.dart';
import 'bookshelf_page.dart';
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
        // 阅读器左边缘右滑是翻上一页，排除边缘返回手势。
        routeName: comicReaderRouteName,
      ),
    );
  }

  bool get _padDock =>
      mobilePlatform && AppScope.formFactorOf(context) == FormFactor.pad;

  void _dockTap(AppTab tab) {
    AppShellState.switchTab(tab);
    Navigator.of(
      context,
      rootNavigator: true,
    ).popUntil((route) => route.isFirst);
  }

  Widget? _padDockBar() {
    if (!_padDock) return null;
    final tabs = AppShellState.visibleTabs;
    final selected = tabs.indexOf(AppShellState.activeTab ?? tabs.first);
    return SafeArea(
      top: false,
      left: false,
      right: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DockedPlaybackBar(store: widget.store),
          NavigationDock(
            preferences: capsuleDockPreferences(widget.store.dockPreferences),
            selectedIndex: selected < 0 ? 0 : selected,
            onSelected: (index) => _dockTap(tabs[index]),
            destinations: [
              for (final tab in tabs)
                NavigationDestination(
                  key: ValueKey('comic-detail-nav-${tab.name}'),
                  icon: Icon(tab.icon),
                  selectedIcon: Icon(tab.selectedIcon),
                  label: tab.label,
                ),
            ],
          ),
        ],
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
        // Mac/Windows/Linux 桌面漫画/图集详情与视频详情同款
        // 参考图布局：封面靠右渐隐、信息与按钮在左、简介在
        // 封面下、章节全宽在下边。其余形态保持原排版。
        final desktop = macLayoutPlatform &&
            AppScope.formFactorOf(context) == FormFactor.pad;
        return Scaffold(
          // 小平板（竖屏落本页/横屏同理）详情自带胶囊底栏，
          // 与视频详情一致；手机/电视/桌面不加。
          extendBody: _padDock,
          bottomNavigationBar: _padDockBar(),
          body: Stack(
            fit: StackFit.expand,
            children: [
              // 桌面详情背景保留封面毛玻璃（同视频详情）。
              if (desktop)
                Positioned.fill(
                  child: CoverBackdrop(
                    drama: drama,
                    sigma: 36,
                    opacity: Theme.of(context).brightness ==
                            Brightness.dark
                        ? 0.78
                        : 0.68,
                    overlay: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        Theme.of(context)
                            .colorScheme
                            .surface
                            .withValues(alpha: 0.62),
                        Theme.of(context)
                            .colorScheme
                            .surface
                            .withValues(alpha: 0.36),
                        Theme.of(context)
                            .colorScheme
                            .surface
                            .withValues(alpha: 0.10),
                      ],
                    ),
                  ),
                ),
              SafeArea(
                bottom: false,
                child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: desktop
                      ? _desktopHeader(drama, episodes, resume, started)
                      : _header(drama),
                ),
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
                  // 桌面按钮已排进头部左列，不再重复一行。
                  if (!desktop)
                    SliverToBoxAdapter(
                      child: _actions(drama, episodes, resume, started),
                    ),
                  if (!_gallery && episodes.isNotEmpty) ...[
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: desktop ? 16 : 0,
                        ),
                        child: _chapterHeader(episodes),
                      ),
                    ),
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(
                        desktop ? 32 : 16,
                        4,
                        desktop ? 32 : 16,
                        110,
                      ),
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
            ],
          ),
        );
      },
    );
  }

  /// 桌面漫画/图集头部：返回+类型左上（Mac 下移 36 让
  /// 红绿灯，Win/Linux 不套）；剧名/信息/开始阅读·加入
  /// 书架·收藏按钮在封面左边，封面大图靠右、左边与下边
  /// 渐隐融入背景，简介在封面下边。窄窗口上下堆叠滚动。
  Widget _desktopHeader(
    Drama drama,
    List<Episode> episodes,
    int resume,
    bool started,
  ) {
    final colors = Theme.of(context).colorScheme;
    final source = SourceSite.byId(drama.source);
    final top = macOSPlatform ? 36.0 : 8.0;
    return LayoutBuilder(
      builder: (context, box) {
        final gutter = (box.maxWidth * .035).clamp(20.0, 48.0);
        final narrow = box.maxWidth < 620;
        // lei 2026-12-30 与视频详情同款：封面放大抵拢右/上
        // 边缘，剧名放大下移，简介移到按钮下方，章节上移。
        final coverWidth = narrow
            ? (box.maxWidth * .72).clamp(200.0, 340.0)
            : (box.maxWidth * .40).clamp(300.0, 480.0);
        final coverHeight = _gallery ? coverWidth * .75 : coverWidth * 1.5;
        final info = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              drama.title,
              style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                fontSize: 42,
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
              style: TextStyle(color: colors.onSurfaceVariant, fontSize: 14),
            ),
            if (drama.tags.isNotEmpty) ...[
              const SizedBox(height: 12),
              _tags(drama),
            ],
            const SizedBox(height: 20),
            _actions(
              drama,
              episodes,
              resume,
              started,
              padding: EdgeInsets.zero,
            ),
            if (drama.description.trim().isNotEmpty) ...[
              const SizedBox(height: 20),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('简介'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      drama.description.trim(),
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 14,
                        height: 1.55,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        );
        return Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              top: 0,
              right: 0,
              child: _fadedCover(drama, coverWidth),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(gutter, top, gutter, 8),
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
                      style: Theme.of(context).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              SizedBox(
                height: narrow
                    ? coverHeight
                    : (coverHeight * .30).clamp(90.0, 170.0),
              ),
              if (narrow)
                info
              else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: info),
                    SizedBox(width: coverWidth * .78),
                  ],
                ),
              ],
              ),
            ),
          ],
        );
      },
    );
  }

  /// 桌面右封面：左边与下边 alpha 渐隐（两层 dstIn 相乘），
  /// 图集横版比例、漫画竖版比例，低清垫底防闪。
  Widget _fadedCover(Drama drama, double width) {
    final surface = Theme.of(context).colorScheme.surface;
    return SizedBox(
      width: width,
      height: _gallery ? width * .75 : width * 1.5,
      child: ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          // 平滑 S 曲线渐隐（lei 2026-12-30 封面左边有条线）：
          // 旧两段线性在左缘与 0.38 拐点斜率突变，与毛玻璃
          // 背景叠出一条竖直硬线；多停靠点 smoothstep 且
          // 渐隐带放宽到 0.64，左缘斜率近 0、无拐点。
          stops: [0, 0.10, 0.22, 0.36, 0.50, 0.64],
          colors: [
            Colors.transparent,
            Color(0x0DFFFFFF),
            Color(0x2EFFFFFF),
            Color(0x6BFFFFFF),
            Color(0xB8FFFFFF),
            Colors.white,
          ],
        ).createShader(rect),
        child: ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (rect) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0.45, 0.62, 0.78, 0.90, 1],
            colors: [
              Colors.white,
              Color(0xF0FFFFFF),
              Color(0xB8FFFFFF),
              Color(0x61FFFFFF),
              Colors.transparent,
            ],
          ).createShader(rect),
          child: Stack(
            fit: StackFit.expand,
            children: [
              DramaCover(
                drama: drama,
                radius: 0,
                details: false,
                placeholderColor: surface,
                placeholderIcon: false,
              ),
              DramaCover(
                drama: drama,
                radius: 0,
                details: false,
                decodeWidth:
                    (width * MediaQuery.devicePixelRatioOf(context))
                        .round()
                        .clamp(380, 1200),
                placeholderColor: Colors.transparent,
                placeholderIcon: false,
              ),
            ],
          ),
        ),
      ),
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
                      // 图集标签不在封面右侧列里排（会被封面挤到右侧、
                      // 左边空起），移到封面行下方整行排；漫画仍在标题下。
                      if (!_gallery && drama.tags.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        _tags(drama),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (_gallery && drama.tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            // 与封面行同左距：整行宽度、左对齐贴边，三列排。
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: _tags(drama),
            ),
          ],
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

  /// 分类标签：图集在封面行下方整行宽度三列等宽、左对齐贴边，
  /// 漫画在标题下按内容宽度 Wrap。
  Widget _tags(Drama drama) {
    final tags = drama.tags.take(12).toList();
    Chip chip(String tag, [double? width]) => Chip(
      label: width == null
          ? Text(tag)
          : SizedBox(
              width: width,
              child: Text(
                tag,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
            ),
      padding: width == null ? null : EdgeInsets.zero,
      labelPadding: width == null
          ? null
          : const EdgeInsets.symmetric(horizontal: 4),
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    if (!_gallery) {
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [for (final tag in tags) chip(tag)],
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final width = (box.maxWidth - 12) / 3;
        return Wrap(
          alignment: WrapAlignment.start,
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final tag in tags)
              SizedBox(width: width, child: chip(tag, width - 8)),
          ],
        );
      },
    );
  }

  /// 开始阅读胶囊：文字强制一行不换行，槽位放不下时
  /// 图标+文字整体等比缩小（FittedBox scaleDown）。
  Widget _startButton(List<Episode> episodes, int resume, bool started) =>
      FilledButton(
        onPressed: episodes.isEmpty ? null : () => _openReader(resume),
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 50),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(25),
          ),
          iconSize: 22,
          textStyle: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.menu_book_rounded),
              const SizedBox(width: 8),
              Text(
                _gallery
                    ? tr('开始阅读')
                    : started
                    ? tr('继续阅读')
                    : tr('开始阅读'),
                maxLines: 1,
                softWrap: false,
              ),
            ],
          ),
        ),
      );

  /// 开始阅读 / 加入书架（已在书架）/ 收藏三胶囊强制一行：
  /// 电视模式三钮等宽等高（各 Expanded 一份、高度同为 50），
  /// 与影视详情按钮一致；窄屏按三钮自然宽度比例 Expanded
  /// 分配，放不下时各钮内容等比缩小、文字不换行；其余宽屏
  /// （平板/横屏/桌面）保持开始阅读撑满剩余、另两钮按内容
  /// 宽度的原排版。
  Widget _actions(
    Drama drama,
    List<Episode> episodes,
    int resume,
    bool started, {
    EdgeInsets padding = const EdgeInsets.fromLTRB(16, 14, 16, 6),
  }) {
    final television =
        AppScope.formFactorOf(context) == FormFactor.television;
    return Padding(
      padding: padding,
      child: LayoutBuilder(
        builder: (context, box) {
          if (television) {
            return Row(
              children: [
                Expanded(child: _startButton(episodes, resume, started)),
                const SizedBox(width: 10),
                Expanded(
                  child: BookshelfPill(
                    store: widget.store,
                    drama: drama,
                    height: 50,
                    fillWidth: true,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FollowPill(
                    store: widget.store,
                    drama: drama,
                    height: 50,
                    fillWidth: true,
                  ),
                ),
              ],
            );
          }
          if (box.maxWidth >= 440) {
            return Row(
              children: [
                Expanded(child: _startButton(episodes, resume, started)),
                const SizedBox(width: 10),
                BookshelfPill(store: widget.store, drama: drama, height: 50),
                const SizedBox(width: 10),
                FollowPill(store: widget.store, drama: drama, height: 50),
              ],
            );
          }
          return Row(
            children: [
              Expanded(
                flex: 37,
                child: _startButton(episodes, resume, started),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 34,
                child: BookshelfPill(
                  store: widget.store,
                  drama: drama,
                  height: 50,
                  fillWidth: true,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 30,
                child: FollowPill(
                  store: widget.store,
                  drama: drama,
                  height: 50,
                  fillWidth: true,
                ),
              ),
            ],
          );
        },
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
