import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../content_translation.dart';
import '../../drama_feed.dart';
import '../../explore_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../cover_blur.dart';
import '../shell/app_shell.dart';
import '../theme/motion.dart';
import '../shell/page_transition.dart';
import '../../page_animation.dart';
import '../detail/detail_page.dart';
import '../reader/bookshelf_page.dart';
import '../widgets/bar_button.dart';
import '../widgets/category_tabs.dart';
import '../widgets/choice_panel.dart';
import '../widgets/drama_grid.dart';
import '../widgets/focus_ring.dart';
import '../widgets/follow_button.dart';
import '../widgets/group_card.dart' show glassSurface;
import '../widgets/motion/motion_widgets.dart';
import '../widgets/page_header.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/source_bar.dart';
import '../widgets/status_view.dart';
import 'explore_hero.dart';
import 'source_actions.dart';
import 'source_welcome.dart';

class ExplorePage extends StatefulWidget {
  const ExplorePage({super.key, required this.store});
  final LocalStore store;

  @override
  State<ExplorePage> createState() => ExplorePageState();
}

class ExplorePageState extends State<ExplorePage> {
  ExploreFeed? _explore;
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _tabsKey = GlobalKey();

  /// 电视顶行（换源+分类）在空/有内容时互斥地挂在两处：
  /// GlobalKey 保住元素与焦点节点，数据到达时焦点不被
  /// 换源按钮重挂载丢掉、再被首张海报 autofocus 抢走。
  final _televisionTabsKey = GlobalKey();
  final _refreshKey = GlobalKey<PullRefreshState>();
  final _pages = <String, _CategoryPageState>{};
  late final _translationListenable = Listenable.merge([
    contentTranslation.active,
    contentTranslation.revision,
  ]);
  PageController? _pager;
  String? _pagerSource;
  int? _pagerTarget;
  bool _paged = false;
  bool _dragging = false;
  String _shown = '';

  /// 平板收缩顶栏状态：内容上滑后源名称行缩小一号并上移一行，
  /// 分类行随之上移定格；滑回顶部恢复。只影响 pad 形态，
  /// 手机已有 SlideOnScroll 隐藏源名行，桌面源名与分类同行。
  final _headerCollapsed = ValueNotifier<bool>(false);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _explore ??= ExploreFeed(AppScope.of(context).repository, widget.store);
  }

  @override
  void dispose() {
    _explore?.dispose();
    _pager?.dispose();
    _headerCollapsed.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  ScrollController? get _activeScroll =>
      _paged ? _pages[_explore?.tab.id]?.scroll : _scroll;

  GlobalKey<PullRefreshState>? get _activeRefresh =>
      _paged ? _pages[_explore?.tab.id]?.refresh : _refreshKey;

  Future<void> refresh() async {
    final scroll = _activeScroll;
    if (scroll != null && scroll.hasClients) scroll.jumpTo(0);
    _headerCollapsed.value = false;
    await _explore?.refresh();
  }

  void reselect() {
    final scroll = _activeScroll;
    if (scroll == null || !scroll.hasClients) return;
    if (scroll.offset <= 0) {
      unawaited(_activeRefresh?.currentState?.show());
      return;
    }
    unawaited(
      scroll.animateTo(
        0,
        duration: Motion.of(context, Motion.long),
        curve: Motion.enter,
      ),
    );
  }

  void _selectTab(String id) {
    if (id != _explore!.tab.id) {
      _explore!.select(id);
      _syncHeaderCollapsed();
      return;
    }
    final scroll = _activeScroll;
    if (scroll == null || !scroll.hasClients || scroll.offset <= 0) return;
    unawaited(
      scroll.animateTo(
        0,
        duration: Motion.of(context, Motion.long),
        curve: Motion.enter,
      ),
    );
  }

  void _open(Drama drama, {bool autoplay = false}) =>
      openDramaDetail(context, widget.store, drama, autoplay: autoplay);

  void _openBookshelf() => unawaited(
    openPage<void>(context, (_) => BookshelfPage(store: widget.store)),
  );

  Widget get _bookshelfButton => BarButton(
    appearance: BarAppearance.plain,
    icon: Icons.menu_book_outlined,
    tooltip: tr('书架'),
    onPressed: _openBookshelf,
  );

  String _tabName(CatalogCategory tab) =>
      tab.id == CatalogCategory.all.id || tab.id == recommendTab.id
      ? tr(tab.name)
      : tab.name;

  String? _tabTranslation(CatalogCategory tab) =>
      contentTranslation.active.value
      ? contentTranslation.lookup(_tabName(tab))
      : null;

  String _tabLabel(CatalogCategory tab) {
    final name = _tabName(tab);
    final english = _tabTranslation(tab);
    return english == null ? name : '$name · $english';
  }

  /// 电视换源按钮：胶囊形与分类同高（44），遥控焦点环，
  /// 点开全部站源面板（与手机点源名同一 pickSource）。
  Widget _televisionSourceButton(SourceSite source) => Builder(
    builder: (context) {
      final colors = Theme.of(context).colorScheme;
      return FocusRing(
        radius: 22,
        scale: 1.05,
        child: Tooltip(
          message: tr('切换站源'),
          child: TextButton(
            key: const ValueKey('tv-source-switch'),
            onPressed: () => pickSource(context, widget.store),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 300),
              child: Text(
                source.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            style: TextButton.styleFrom(
              minimumSize: const Size(0, 44),
              padding: const EdgeInsets.symmetric(horizontal: 18),
              foregroundColor: colors.onSurface,
              backgroundColor: colors.surfaceContainer.withValues(alpha: 0.6),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
              ),
            ),
          ),
        ),
      );
    },
  );

  Future<void> _pickCategory(BuildContext anchor) async {
    final explore = _explore!;
    final value = await showChoicePanel<String>(
      context: anchor,
      title: tr('全部分类'),
      options: [
        for (final tab in explore.tabs)
          ChoiceOption(
            tab.id,
            _tabName(tab),
            translate: contentTranslation.active.value ? _tabName(tab) : null,
          ),
      ],
      selected: explore.tab.id,
      grid: ChoiceGrid.categories,
    );
    if (value != null) {
      explore.select(value);
      _syncHeaderCollapsed();
    }
  }

  void _searchSubmitted(SourceSite source, String query) {
    if (query.trim().isEmpty) return;
    _search.clear();
    openSearch(context, widget.store, source, query: query);
  }

  void _resetScroll(ExploreFeed explore, {required bool deferred}) {
    final source = '${explore.source?.id}|';
    final shown = '$source${explore.tab.id}';
    if (shown == _shown) return;
    final switched = _shown.startsWith(source);
    _shown = shown;
    if (deferred && switched) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _toTop());
  }

  /// 内容滚动驱动顶栏收缩。用阈值迟滞（>72 收、<12 放）而不是
  /// 跟随 offset 连续变形：顶栏在 Column 里占位，连续变形会让
  /// 内容区高度随滚动反复变化、底部附近来回抖。
  bool _padScrolled(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    final before = notification.metrics.extentBefore;
    if (before > 72) {
      _headerCollapsed.value = true;
    } else if (before < 12) {
      _headerCollapsed.value = false;
    }
    return false;
  }

  /// 切分类后按新分类页的滚动位置同步顶栏（新页在顶部则展开，
  /// 回到之前滑过的分类则保持收缩）。
  void _syncHeaderCollapsed() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final scroll = _activeScroll;
      final offset = scroll != null && scroll.hasClients ? scroll.offset : 0.0;
      _headerCollapsed.value = offset > 36;
    });
  }

  /// 平板顶栏：源名称行 80→52（字号 28→约 22，缩小一号，行中心
  /// 上移），分类行随之上移 28 定格在顶栏下方。顶栏本身不随内容
  /// 滚动（Column 占位），所以分类行始终 sticky 可点。
  Widget _padHeader(Widget sourceBar, Widget tabs) =>
      ValueListenableBuilder<bool>(
        valueListenable: _headerCollapsed,
        builder: (context, collapsed, _) => TweenAnimationBuilder<double>(
          tween: Tween(end: collapsed ? 1.0 : 0.0),
          duration: Motion.of(context, Motion.medium),
          curve: Motion.standard,
          builder: (context, factor, _) {
            final scaler = MediaQuery.textScalerOf(context);
            final base = scaler.scale(14) / 14;
            return ColoredBox(
              // macOS 顶栏（源名行+分类行）透明，背景图透出，
              // 不再整宽铺底色；源名背景只剩贴合胶囊（PageHeader）。
              color: macLayoutPlatform
                  ? Colors.transparent
                  : Theme.of(context).scaffoldBackgroundColor,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    height: 80 - 28 * factor,
                    child: ClipRect(
                      child: OverflowBox(
                        minHeight: 80,
                        maxHeight: 80,
                        alignment: Alignment.center,
                        child: MediaQuery(
                          data: MediaQuery.of(context).copyWith(
                            textScaler: TextScaler.linear(
                              base * (1 - 0.2 * factor),
                            ),
                          ),
                          child: sourceBar,
                        ),
                      ),
                    ),
                  ),
                  tabs,
                ],
              ),
            );
          },
        ),
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _explore!.structure,
    builder: (context, _) {
      final explore = _explore!;
      final source = explore.source;
      final form = AppScope.formFactorOf(context);
      final television = form == FormFactor.television;
      final desktop = form == FormFactor.window;
      _paged = !television;
      if (!_paged) _resetScroll(explore, deferred: false);
      if (source == null) {
        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: Column(
              children: [
                if (!television)
                  PageHeader(
                    title: tr('点播'),
                    // 桌面书架已进左侧竖栏，右上不再重复；
                    // 手机/平板保留右上书架按钮。
                    actions: [if (!macLayoutPlatform) _bookshelfButton],
                  ),
                Expanded(
                  child: !television
                      ? SourceWelcome(store: widget.store)
                      : SourceSite.values.isEmpty
                      ? StatusView(
                          title: tr('还没有安装站源'),
                          message: widget.store.profile.admin
                              ? tr('站源以模块的形式提供，请在 我的 › 模块 安装。')
                              : tr('请联系管理员安装站源模块。'),
                          icon: Icons.extension_off_rounded,
                          // 电视空状态给可聚焦的返回按钮，
                          // 方向键/确认键不全无反应。
                          action: tr('返回'),
                          autofocus: true,
                          onAction: () =>
                              Navigator.of(context).maybePop(),
                        )
                      : StatusView(
                          title: tr('暂无可用站源'),
                          message: tr('请在 我的 › 模块 中开启站源，或联系管理员开放权限。'),
                          icon: Icons.public_off_rounded,
                          action: tr('返回'),
                          autofocus: true,
                          onAction: () =>
                              Navigator.of(context).maybePop(),
                        ),
                ),
              ],
            ),
          ),
        );
      }
      final inset = switch (form) {
        FormFactor.phone => 16.0,
        FormFactor.pad || FormFactor.window => 32.0,
        FormFactor.television => televisionInset,
      };
      final categoryTabs = ListenableBuilder(
        listenable: _translationListenable,
        builder: (context, _) => Padding(
          // 电视分类行左端让给换源按钮（见下 tabs 行），
          // 分类整体右移，不再贴左上角；其余形态左距由
          // CategoryTabs.startInset 给。
          padding: EdgeInsets.only(
            right: form == FormFactor.phone || desktop ? 0 : inset,
          ),
          child: CategoryTabs<String>(
            key: _tabsKey,
            startInset: television || desktop ? 0 : inset,
            options: [
              for (final tab in explore.tabs)
                ChoiceOption(tab.id, _tabLabel(tab)),
            ],
            selected: explore.tab.id,
            pager: _swipes(form) ? _pagerFor(explore) : null,
            onSelected: _selectTab,
            onShowAll: _pickCategory,
          ),
        ),
      );
      // 电视点播顶行：换源按钮在左上角、与分类同行，分类
      // 右移占余宽。原电视不渲染 SourceBar，换源入口消失；
      // 空列表与有内容两种状态共用这一行（tabs 两处互斥）。
      final tabs = television
          ? Row(
              key: _televisionTabsKey,
              children: [
                Padding(
                  padding: EdgeInsets.only(left: inset, right: 12),
                  child: _televisionSourceButton(source),
                ),
                Expanded(child: categoryTabs),
              ],
            )
          : categoryTabs;
      final sourceBar = ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) => SourceBar(
          source: source.name,
          categories: desktop ? tabs : null,
          searchController: _search,
          recentSearches: widget.store.recentSearches,
          onForgetSearch: (query) =>
              widget.store.forgetSearch(query).catchError((Object _) {}),
          onSwitchSource: (anchor) => pickSource(anchor, widget.store),
          onOpenSearch: () => openSearch(context, widget.store, source),
          onSearchSubmitted: (query) => _searchSubmitted(source, query),
          leading: [
            if (widget.store.blurCoversButton)
              if (CoverBlurScope.of(context) case final blur?)
                BarButton(
                  appearance: BarAppearance.plain,
                  icon: blur.mode != CoverBlur.off
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  tooltip: blur.mode != CoverBlur.off ? tr('显示封面') : tr('模糊封面'),
                  onPressed: blur.onToggle,
                ),
          ],
          actions: [
            if (desktop)
              BarButton(
                appearance: BarAppearance.plain,
                icon: Icons.refresh_rounded,
                tooltip: tr('刷新'),
                onPressed: explore.refresh,
              ),
            if (!macLayoutPlatform) _bookshelfButton,
          ],
        ),
      );
      if (form == FormFactor.phone) {
        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(
                      top: CategoryTabs.phoneHeight,
                    ),
                    child: _pagerView(explore, inset, tabs),
                  ),
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: SlideOnScroll(
                      distance: -PageHeader.phoneHeight,
                      child: RepaintBoundary(
                        // 顶栏限高裁剪 + 高不透明底衬：壁纸开启时
                        // scaffold 底色透明，顶栏下滑重现会直接压在
                        // 滚到其下方的视频标题上重叠（lei 2027-01-02
                        // 截图）。底衬只铺满顶栏范围（源名行+分类行），
                        // 内容从顶栏下方露出，不再透出重叠；源名行
                        // 整体上移 6，按钮贴顶栏上沿、不溢出下沿。
                        child: ClipRect(
                          child: SizedBox(
                            height:
                                PageHeader.phoneHeight +
                                CategoryTabs.phoneHeight,
                            child: ColoredBox(
                              color: glassSurface(
                                context,
                                Theme.of(context).colorScheme.surface,
                                alpha: 0.92,
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Transform.translate(
                                    offset: const Offset(0, -6),
                                    child: sourceBar,
                                  ),
                                  tabs,
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      final pad = form == FormFactor.pad;
      // 当前分类无内容（状态页不可滚动）时顶栏必须展开，
      // 否则会卡在上一个分类的收缩状态。
      if (pad &&
          (explore.feed?.items.isEmpty ?? false) &&
          _headerCollapsed.value) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && (explore.feed?.items.isEmpty ?? false)) {
            _headerCollapsed.value = false;
          }
        });
      }
      return Scaffold(
        body: SafeArea(
          bottom: false,
          child: NotificationListener<ScrollNotification>(
            onNotification: pad ? _padScrolled : (_) => false,
            child: Column(
              children: [
                if (!television)
                  pad ? _padHeader(sourceBar, tabs) : sourceBar,
                if (!television && !desktop && !pad) tabs,
              if (television)
                ListenableBuilder(
                  listenable: explore.feed!,
                  builder: (context, _) => explore.feed!.items.isEmpty
                      ? tabs
                      : const SizedBox.shrink(),
                ),
              Expanded(
                child: desktop
                    ? _desktopPages(explore, inset, tabs)
                    : _paged
                    ? _pagerView(explore, inset, tabs)
                    : ListenableBuilder(
                        listenable: explore.feed!,
                        builder: (context, _) => _content(
                          explore,
                          explore.tab,
                          explore.feed!,
                          inset,
                          television,
                          tabs,
                          _scroll,
                          _refreshKey,
                        ),
                      ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  bool _swipes(FormFactor form) =>
      form == FormFactor.phone || form == FormFactor.pad;

  PageController _pagerFor(ExploreFeed explore) {
    final source = explore.source?.id;
    final pager = _pager;
    if (pager != null && source == _pagerSource) return pager;
    if (pager != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => pager.dispose());
    }
    _pagerSource = source;
    _pagerTarget = null;
    _dragging = false;
    final index = explore.tabs.indexWhere((tab) => tab.id == explore.tab.id);
    return _pager = PageController(initialPage: math.max(index, 0));
  }

  Widget _desktopPages(ExploreFeed explore, double inset, Widget tabs) {
    final pages = explore.tabs;
    final index = pages.indexWhere((tab) => tab.id == explore.tab.id);
    if (index < 0) return _categoryPage(explore, explore.tab, inset, tabs);
    return AnimatedPageStack(
      key: ValueKey(explore.source?.id),
      index: index,
      keepAlive: false,
      fullWidthSlide: true,
      animation: Motion.reduced(context)
          ? PageAnimation.none
          : PageAnimationScope.of(context),
      children: [
        for (final tab in pages) _categoryPage(explore, tab, inset, tabs),
      ],
    );
  }

  Widget _categoryPage(
    ExploreFeed explore,
    CatalogCategory tab,
    double inset,
    Widget tabs,
  ) {
    return _CategoryPage(
      key: ValueKey(tab.id),
      id: tab.id,
      pages: _pages,
      builder: (context, page) {
        final feed = explore.feedOf(tab);
        // 相邻分类页预建时也会发滚动指标通知，不能让它驱动顶栏
        // 收缩；只有当前分类页的滚动算数。
        return NotificationListener<ScrollNotification>(
          onNotification: (_) => tab.id != explore.tab.id,
          child: ListenableBuilder(
            listenable: feed,
            builder: (context, _) => _content(
              explore,
              tab,
              feed,
              inset,
              false,
              tabs,
              page.scroll,
              page.refresh,
            ),
          ),
        );
      },
    );
  }

  Widget _pagerView(ExploreFeed explore, double inset, Widget tabs) {
    final pager = _pagerFor(explore);
    final pages = explore.tabs;
    final index = pages.indexWhere((tab) => tab.id == explore.tab.id);
    if (index >= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _follow(index));
    }
    return NotificationListener<ScrollNotification>(
      onNotification: _pageScrolled,
      child: PageView.builder(
        key: ValueKey(explore.source?.id),
        controller: pager,
        dragStartBehavior: AppScope.dragStartOf(context),
        allowImplicitScrolling: false, // 相邻页不预建抢封面并发
        itemCount: pages.length,
        itemBuilder: (context, index) {
          final tab = pages[index];
          return _categoryPage(explore, tab, inset, tabs);
        },
      ),
    );
  }

  bool _pageScrolled(ScrollNotification notification) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _dragging = true;
      _pagerTarget = null;
    } else if (notification is ScrollEndNotification && _dragging) {
      _dragging = false;
      final explore = _explore!;
      final page = _pager?.page?.round();
      final pages = explore.tabs;
      if (page != null && page >= 0 && page < pages.length) {
        explore.select(pages[page].id);
        _syncHeaderCollapsed();
      }
    }
    return false;
  }

  void _follow(int index) {
    final pager = _pager;
    if (!mounted || pager == null || !pager.hasClients || _dragging) return;
    if (index < 0) return;
    final page = pager.page;
    if (page == null || _pagerTarget == index) return;
    if ((page - index).abs() < .01) {
      // 已在目标页：清掉可能残留的目标标记，别挡下一次切换。
      _pagerTarget = null;
      return;
    }
    // 非线性时长已归零（零时长直切防背景闪）：跨页先桥跳到
    // 相邻页再 animate 零时长不会推进，页面卡在桥页、分类
    // 错位。时长为零与 none/reduced 同路直跳目标页，不恢复
    // 旧的 320ms 滑动。
    final duration = PageMotion.nonlinearDuration;
    if (Motion.reduced(context) ||
        PageAnimationScope.of(context) == PageAnimation.none ||
        duration == Duration.zero) {
      _pagerTarget = null;
      pager.jumpToPage(index);
      return;
    }
    final from = page.round();
    if ((index - from).abs() > 1) {
      pager.jumpToPage(index > from ? index - 1 : index + 1);
    }
    _pagerTarget = index;
    unawaited(
      pager
          .animateToPage(
            index,
            duration: duration,
            curve: PageMotion.nonlinearCurve,
          )
          .whenComplete(() {
            if (_pagerTarget == index) _pagerTarget = null;
          }),
    );
  }

  void _toTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Widget _content(
    ExploreFeed explore,
    CatalogCategory tab,
    DramaFeed feed,
    double inset,
    bool television,
    Widget tabs,
    ScrollController scroll,
    GlobalKey<PullRefreshState> refreshKey,
  ) {
    final hero = _hero(explore, tab);
    final items = explore.itemsIn(tab);
    final phone = AppScope.formFactorOf(context) == FormFactor.phone;
    if (feed.items.isEmpty) {
      final status = _status(feed, inset);
      return _ExploreContent(
        status: phone
            ? Padding(
                key: status.key,
                padding: const EdgeInsets.only(top: PageHeader.phoneHeight),
                child: status,
              )
            : status,
      );
    }
    final desktop = AppScope.formFactorOf(context) == FormFactor.window;
    return _ExploreContent(
      grid: _grid(
        explore,
        tab,
        feed,
        hero,
        items,
        inset,
        television,
        tabs,
        phone,
        desktop,
        scroll,
        refreshKey,
      ),
    );
  }

  Widget _status(DramaFeed feed, double inset) {
    if (feed.loading) {
      final desktop = AppScope.formFactorOf(context) == FormFactor.window;
      return DramaGridSkeleton(
        key: const ValueKey('loading'),
        padding: EdgeInsets.fromLTRB(inset, desktop ? 20 : 16, inset, 0),
      );
    }
    if (feed.error.isNotEmpty) {
      return StatusView(
        key: const ValueKey('error'),
        title: tr('暂时无法加载'),
        message: feed.error,
        icon: Icons.cloud_off_rounded,
        action: tr('重试'),
        onAction: () => feed.reload(force: true),
      );
    }
    return StatusView(
      key: const ValueKey('empty'),
      title: tr('这里还没有剧'),
      message: tr('换一个分类看看'),
      icon: Icons.inbox_outlined,
      action: tr('刷新'),
      onAction: () => feed.reload(force: true),
    );
  }

  Widget _grid(
    ExploreFeed explore,
    CatalogCategory tab,
    DramaFeed feed,
    Widget? hero,
    List<Drama> items,
    double inset,
    bool television,
    Widget tabs,
    bool phone,
    bool desktop,
    ScrollController controller,
    GlobalKey<PullRefreshState> refreshKey,
  ) {
    final heroSection = hero == null
        ? const SizedBox(key: ValueKey('none'), width: double.infinity)
        : Padding(
            key: hero.key,
            padding: EdgeInsets.fromLTRB(inset, phone ? 12 : 16, inset, 0),
            child: hero,
          );
    final scroll = CustomScrollView(
      controller: controller,
      dragStartBehavior: AppScope.dragStartOf(context),
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (phone)
          const SliverToBoxAdapter(
            child: SizedBox(height: PageHeader.phoneHeight),
          ),
        if (television)
          SliverPadding(
            padding: const EdgeInsets.only(top: 8),
            sliver: SliverToBoxAdapter(child: tabs),
          ),
        SliverToBoxAdapter(
          child: television
              ? heroSection
              : _HeroSlot(
                  key: ValueKey(tab.id),
                  hasHero: hero != null,
                  child: FadeSwitcher(
                    alignment: Alignment.topCenter,
                    child: heroSection,
                  ),
                ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(inset, desktop ? 20 : 16, inset, 0),
          sliver: DramaSliverGrid(
            items: items,
            rankOf: (drama) => explore.rankIn(tab, drama),
            watchedOf: (drama) => widget.store.watched(drama.id) != null,
            autofocus:
                television && hero == null && ShellForeground.of(context),
            showScore: tab.id != recommendTab.id,
            exploreBlur: true,
            onOpen: _open,
            onMore: (drama) => quickFollow(context, widget.store, drama),
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            inset,
            8,
            inset,
            television ? 27 : 16 + MediaQuery.paddingOf(context).bottom,
          ),
          sliver: SliverToBoxAdapter(child: FeedFooter(feed: feed)),
        ),
      ],
    );
    return Stack(
      children: [
        AutoLoadMore(
          feed: feed,
          child: television
              ? scroll
              : PullRefresh(
                  key: refreshKey,
                  edgeOffset: phone ? PageHeader.phoneHeight : 0,
                  onRefresh: explore.refresh,
                  child: scroll,
                ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: phone ? PageHeader.phoneHeight : 0,
          child: SlideOnScroll(
            distance: -PageHeader.phoneHeight,
            child: IgnorePointer(
              child: ExcludeSemantics(
                excluding: !feed.loading,
                child: AnimatedOpacity(
                  opacity: feed.loading ? 1 : 0,
                  duration: Motion.of(context, Motion.medium),
                  curve: Motion.standard,
                  child: TickerMode(
                    enabled: feed.loading,
                    child: const LinearProgressIndicator(minHeight: 2),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget? _hero(ExploreFeed explore, CatalogCategory tab) {
    if (explore.resumeIn(tab) case final entry?) {
      final drama = entry.drama;
      final total = drama.episodes;
      final next = entry.finished && entry.episode < total
          ? entry.episode + 1
          : entry.episode;
      return ExploreHero(
        key: ValueKey(('resume', drama.id)),
        drama: drama,
        kicker: tr('继续观看'),
        meta: total > 0
            ? tr('看到第 {0} 集 · 共 {1} 集', [entry.episode, total])
            : tr('看到第 {0} 集', [entry.episode]),
        progress: total > 0 ? entry.episode / total : null,
        action: tr('继续第 {0} 集', [next]),
        onPlay: () => _open(drama, autoplay: true),
        onDetail: () => _open(drama),
      );
    }
    if (explore.featuredIn(tab) case final drama?) {
      return ExploreHero(
        key: ValueKey(('featured', drama.id)),
        drama: drama,
        kicker: tr('今日推荐'),
        meta: [
          if (drama.category.isNotEmpty) drama.category,
          if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
        ].join(' · '),
        action: tr('立即观看'),
        onPlay: () => _open(drama, autoplay: true),
        onDetail: () => _open(drama),
      );
    }
    return null;
  }
}

class _HeroSlot extends StatefulWidget {
  const _HeroSlot({super.key, required this.hasHero, required this.child});
  final bool hasHero;
  final Widget child;

  @override
  State<_HeroSlot> createState() => _HeroSlotState();
}

class _HeroSlotState extends State<_HeroSlot>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    value: widget.hasHero ? 1 : 0,
  );
  late final _curve = CurvedAnimation(
    parent: _controller,
    curve: Motion.enter,
    reverseCurve: Motion.exit,
  );

  @override
  void didUpdateWidget(covariant _HeroSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hasHero == widget.hasHero) return;
    final duration = Motion.of(context, Motion.long);
    if (duration == Duration.zero) {
      _controller.value = widget.hasHero ? 1 : 0;
      return;
    }
    _controller.duration = duration;
    if (widget.hasHero) {
      unawaited(_controller.forward());
    } else {
      unawaited(_controller.reverse());
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _curve,
    child: widget.child,
    builder: (context, child) {
      final factor = _curve.value.clamp(0.0, 1.0);
      return ClipRect(
        clipBehavior: factor >= 1 ? Clip.none : Clip.hardEdge,
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: factor >= 1 ? null : factor,
          child: child,
        ),
      );
    },
  );
}

class _ExploreContent extends StatefulWidget {
  const _ExploreContent({this.status, this.grid})
    : assert((status == null) != (grid == null));

  final Widget? status;
  final Widget? grid;

  @override
  State<_ExploreContent> createState() => _ExploreContentState();
}

class _ExploreContentState extends State<_ExploreContent>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  CurvedAnimation? _gridOpacity;
  CurvedAnimation? _statusCurve;
  Animation<double>? _statusOpacity;
  Widget? _leavingStatus;

  @override
  void didUpdateWidget(covariant _ExploreContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.status != null) {
      _clearReveal();
      return;
    }
    if (oldWidget.status != null && widget.grid != null) {
      _startReveal(oldWidget.status!);
    }
  }

  void _startReveal(Widget leaving) {
    _clearReveal();
    final duration = Motion.of(context, Motion.medium);
    if (duration == Duration.zero) return;
    _leavingStatus = leaving;
    final controller = _controller ??= (AnimationController(vsync: this)
      ..addStatusListener((status) {
        if (status != AnimationStatus.completed) return;
        _clearReveal();
        if (mounted) setState(() {});
      }));
    controller.duration = duration;
    _gridOpacity = CurvedAnimation(parent: controller, curve: Motion.enter);
    final statusCurve = _statusCurve = CurvedAnimation(
      parent: controller,
      curve: Motion.exit,
    );
    _statusOpacity = Tween(begin: 1.0, end: 0.0).animate(statusCurve);
    controller.forward(from: 0);
  }

  void _clearReveal() {
    _leavingStatus = null;
    _statusOpacity = null;
    _gridOpacity?.dispose();
    _gridOpacity = null;
    _statusCurve?.dispose();
    _statusCurve = null;
    _controller?.stop();
  }

  @override
  void dispose() {
    _clearReveal();
    _controller?.dispose();
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeStatus = widget.status ?? _leavingStatus;
    final revealing = _leavingStatus != null && widget.grid != null;
    final grid = widget.grid;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (activeStatus != null)
          KeyedSubtree(
            key: const ValueKey('status'),
            child: ExcludeFocus(
              excluding: revealing,
              child: IgnorePointer(
                ignoring: revealing,
                child: ExcludeSemantics(
                  excluding: revealing,
                  child: FadeTransition(
                    opacity: _statusOpacity ?? kAlwaysCompleteAnimation,
                    child: FadeSwitcher(child: activeStatus),
                  ),
                ),
              ),
            ),
          ),
        if (grid != null)
          KeyedSubtree(
            key: const ValueKey('grid'),
            child: FadeTransition(
              opacity: _gridOpacity ?? kAlwaysCompleteAnimation,
              child: grid,
            ),
          ),
      ],
    );
  }
}

class _CategoryPage extends StatefulWidget {
  const _CategoryPage({
    super.key,
    required this.id,
    required this.pages,
    required this.builder,
  });
  final String id;
  final Map<String, _CategoryPageState> pages;
  final Widget Function(BuildContext context, _CategoryPageState page) builder;

  @override
  State<_CategoryPage> createState() => _CategoryPageState();
}

class _CategoryPageState extends State<_CategoryPage> {
  final scroll = ScrollController();
  final refresh = GlobalKey<PullRefreshState>();

  @override
  void initState() {
    super.initState();
    widget.pages[widget.id] = this;
  }

  @override
  void dispose() {
    if (identical(widget.pages[widget.id], this)) {
      widget.pages.remove(widget.id);
    }
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, this);
}
