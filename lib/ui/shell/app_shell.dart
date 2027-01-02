import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../../page_animation.dart';
import '../theme/app_theme.dart';
import 'page_transition.dart';
import '../../app_language.dart';
import '../../cover_loader.dart';
import '../../dock_preferences.dart';
import '../settings/settings_page.dart';
import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../follow_updater.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../explore/explore_page.dart';
import '../follow/follow_page.dart';
import '../live/live_page.dart';
import '../mine/mine_page.dart';
import '../discover/discover_page.dart';
import '../player/docked_playback_bar.dart';
import '../reader/bookshelf_page.dart';
import '../update_prompt.dart';
import '../widgets/page_header.dart';
import '../modules/module_install.dart';
import '../modules/modules_page.dart';
import 'navigation_dock.dart';
import 'television_home.dart';
import '../theme/motion.dart';
import '../widgets/focus_ring.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/notice_bar.dart';

enum AppTab {
  explore('点播', Icons.explore_outlined, Icons.explore),
  live('直播', Icons.live_tv_outlined, Icons.live_tv_rounded),
  discover('音乐', Icons.music_note_outlined, Icons.music_note_rounded),
  follow('收藏', Icons.bookmark_border_rounded, Icons.bookmark_rounded),
  mine('我的', Icons.person_outline_rounded, Icons.person_rounded);

  const AppTab(this._label, this.icon, this.selectedIcon);
  final String _label;
  String get label => tr(_label);
  final IconData icon;
  final IconData selectedIcon;
}

Future<T?> openPage<T>(
  BuildContext context,
  WidgetBuilder builder, {
  // 路由名（边缘返回手势排除等按名判定，见 theme/motion.dart）。
  String? routeName,
}) =>
    Navigator.of(
      context,
      // macOS 左侧竖栏常驻，详情页开在右侧内容区；移动端底部胶囊气泡
      // 不盖详情页，详情走根导航全屏打开（平板同理）。
      rootNavigator: switch (AppScope.formFactorOf(context)) {
        FormFactor.television => true,
        _ when macLayoutPlatform => false,
        _ when mobilePlatform => true,
        FormFactor.phone => true,
        FormFactor.pad || FormFactor.window => false,
      },
    ).push(
      MaterialPageRoute<T>(
        builder: builder,
        settings: routeName == null
            ? null
            : RouteSettings(name: routeName),
      ),
    );

class ShellForeground extends InheritedWidget {
  const ShellForeground({
    super.key,
    required this.foreground,
    required super.child,
  });
  final bool foreground;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ShellForeground>()
          ?.foreground ??
      true;

  @override
  bool updateShouldNotify(ShellForeground oldWidget) =>
      foreground != oldWidget.foreground;
}

class ShellBars extends InheritedWidget {
  const ShellBars({super.key, required this.hidden, required super.child});

  final Animation<double> hidden;

  @override
  bool updateShouldNotify(ShellBars oldWidget) => hidden != oldWidget.hidden;
}

class SlideOnScroll extends StatelessWidget {
  const SlideOnScroll({super.key, required this.distance, required this.child});

  final double distance;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final hidden = context
        .dependOnInheritedWidgetOfExactType<ShellBars>()
        ?.hidden;
    if (hidden == null) return child;
    return AnimatedBuilder(
      animation: hidden,
      child: child,
      builder: (context, child) => Transform.translate(
        offset: Offset(0, distance * hidden.value),
        child: child,
      ),
    );
  }
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.store});
  final LocalStore store;

  @override
  State<AppShell> createState() => AppShellState();
}

class AppShellState extends State<AppShell>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  /// 当前 Shell 实例：根导航上打开的页面（如平板详情页自带
  /// 胶囊底栏）不在 Shell 子树里，靠这里读当前标签/切标签。
  static AppShellState? _current;

  static AppTab? get activeTab => _current?._tab;

  static List<AppTab> get visibleTabs => _current?._tabs ?? AppTab.values;

  /// 切到 [tab]（不可见标签返回 false 不切）。调用方负责
  /// 把根导航上的页面弹回 Shell。直播不是页面标签：点它
  /// 直接进横屏直播播放器，延到下一帧启动，等调用方先把
  /// 根导航弹回 Shell，免得播放器路由被一起弹掉。
  static bool switchTab(AppTab tab) {
    final shell = _current;
    if (shell == null || !shell._tabs.contains(tab)) return false;
    if (tab == AppTab.live) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (shell.mounted) shell._openLive();
      });
      return true;
    }
    if (shell._isTelevision) {
      // 电视只有主页一个一级界面：切标签改为弹回主页，
      // 直播仍直达播放器（上面分支）。调用方随后也会
      // popUntil，重复弹到首路由无副作用。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!shell.mounted) return;
        Navigator.of(
          shell.context,
          rootNavigator: true,
        ).popUntil((route) => route.isFirst);
      });
      return true;
    }
    if (shell._tab != tab) shell._select(tab);
    return true;
  }

  /// 手机点播切分类/刷新回顶部时把源名行放出来（滚动通知
  /// 不会为新分类页的零偏移补发）。
  static void showBars() => _current?._settleBars(0);

  bool get _isTelevision =>
      mounted && AppScope.formFactorOf(context) == FormFactor.television;

  final _navigators = [
    for (final _ in AppTab.values) GlobalKey<NavigatorState>(),
  ];
  final _tabScrolls = [for (final _ in AppTab.values) ScrollController()];
  final _pagesKey = GlobalKey();
  final _explore = GlobalKey<ExplorePageState>();
  late final _bars = AnimationController(vsync: this);
  late var _tab = widget.store.canBrowse ? AppTab.explore : AppTab.follow;
  late final _visitedTabs = <AppTab>{_tab};
  Timer? _exitWindow;
  Timer? _startupTimer;

  /// 强制清除缓存退出进行中：期间返回键一律忽略，
  /// 防止重复触发清缓存或凑出新的双击窗口。
  var _exiting = false;
  DownloadOverview? _downloads;
  DownloadConverter? _converter;
  MergeQueue? _merges;
  FollowUpdater? _followUpdater;

  NavigatorState? get _navigator => _navigators[_tab.index].currentState;

  bool get canPopCurrentTab => _navigator?.canPop() ?? false;

  Future<bool> popCurrentTab() async {
    final navigator = _navigator;
    if (navigator == null || !navigator.canPop()) return false;
    return navigator.maybePop();
  }

  @override
  void initState() {
    super.initState();
    _current = this;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        await offerRestoredModules(context, widget.store);
      } catch (_) {}
      if (!mounted) return;
      _startupTimer = Timer(const Duration(seconds: 2), () {
        if (!mounted) return;
        unawaited(runStartupChecks(context, widget.store));
      });
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_downloads == null) {
      final overview = DownloadOverview(
        AppScope.of(context).repository,
        widget.store,
      );
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
        overview.setForeground(false);
      }
      _downloads = overview;
    }
    _converter ??= DownloadConverter(
      AppScope.of(context).repository,
      _downloads!,
    );
    _merges ??= MergeQueue(AppScope.of(context).repository)
      ..onFinished = _mergeFinished;
    _followUpdater ??= FollowUpdater(
      AppScope.of(context).repository,
      widget.store,
    )..start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _downloads?.setForeground(true);
        _followUpdater?.trigger(delay: const Duration(seconds: 3));
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _downloads?.setForeground(false);
    }
  }

  @override
  void dispose() {
    if (identical(_current, this)) _current = null;
    WidgetsBinding.instance.removeObserver(this);
    for (final scroll in _tabScrolls) {
      scroll.dispose();
    }
    _bars.dispose();
    _exitWindow?.cancel();
    _startupTimer?.cancel();
    _converter?.dispose();
    _merges?.dispose();
    _downloads?.dispose();
    _followUpdater?.dispose();
    super.dispose();
  }

  List<AppTab> get _tabs => [
    for (final tab in AppTab.values)
      if (switch (tab) {
        AppTab.explore || AppTab.live || AppTab.discover =>
          widget.store.canBrowse,
        AppTab.follow || AppTab.mine => true,
      })
        tab,
  ];

  var _liveOpening = false;

  /// 底栏直播：不切标签，直接进横屏直播播放器续播上次
  /// 频道；无直播源时引导去我的 → 模块 → IPTV 添加。
  void _openLive() {
    if (_liveOpening || !widget.store.canBrowse) return;
    _liveOpening = true;
    unawaited(() async {
      try {
        await openLivePlayer(
          context,
          store: widget.store,
          onAddSource: () => openPage<void>(
            context,
            (_) => ModulesPage(
              store: widget.store,
              initialTab: ModulesPage.iptvTabIndex,
            ),
          ),
        );
      } catch (_) {
        // 直播源读取/解析失败不打断底栏操作，下次点按可重试。
      } finally {
        _liveOpening = false;
      }
    }());
  }

  /// 桌面左侧竖栏书架入口（lei 指定，与点播同一列）：
  /// 书架页开在右侧内容区当前标签的导航栈上，不盖侧栏；
  /// 点播页右上原书架按钮桌面已去掉避免重复，手机平板保留。
  void _openBookshelf() {
    final navigator = _navigator;
    if (navigator == null) return;
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => BookshelfPage(store: widget.store),
        ),
      ),
    );
  }

  void _select(AppTab tab) {
    if (tab == AppTab.live) return _openLive();
    _settleBars(0);
    _visitedTabs.add(tab);
    // 切标签即作废双击退出窗口，不能跨导航凑满双击。
    _exitWindow?.cancel();
    setState(() {
      _tab = tab;
      _exitWindow = null;
    });
    if (tab == AppTab.follow) _followUpdater?.trigger();
  }

  bool _scrolled(ScrollNotification notification) {
    final metrics = notification.metrics;
    // 手机点播（lei 2027-01-02）：往下滑与往上滑一样，封面不进
    // 分类栏——下滑不露源名行（切换按钮），分类栏钉在顶部，
    // 直到滑回顶部、第一行封面完全显示才把源名行放出来。
    final phoneExplore =
        _tab == AppTab.explore &&
        AppScope.formFactorOf(context) == FormFactor.phone;
    // 只认点播页自身的滚动：搜索最近下拉、详情页等同标签内
    // 其他滚动不驱动顶栏，免得选最近搜索时源名行被藏掉。
    if (phoneExplore &&
        notification.context?.findAncestorWidgetOfExactType<ExplorePage>() ==
            null) {
      return false;
    }
    if (metrics.axis != Axis.vertical) {
      // 横滑切分类不直接放出源名行：新分类页在顶部时由
      // ExplorePage 调 showBars，滑过的分类保持隐藏。
      if (!phoneExplore &&
          notification is ScrollStartNotification &&
          metrics is PageMetrics) {
        _settleBars(0);
      }
      return false;
    }
    if (notification is ScrollStartNotification) {
      _bars.stop();
    } else if (notification is ScrollUpdateNotification) {
      final delta = notification.scrollDelta ?? 0;
      final before = metrics.extentBefore;
      if (phoneExplore && delta < 0) {
        if (before <= 0.5) _settleBars(0);
        return false;
      }
      final next = (_bars.value + delta / PageHeader.phoneHeight).clamp(
        0.0,
        (before / PageHeader.phoneHeight).clamp(0.0, 1.0),
      );
      if (next != _bars.value) _bars.value = next;
    } else if (notification is ScrollEndNotification) {
      if (phoneExplore) {
        _settleBars(metrics.extentBefore <= 0.5 ? 0 : 1);
        return false;
      }
      final hide =
          _bars.value >= .5 && metrics.extentBefore >= PageHeader.phoneHeight;
      _settleBars(hide ? 1 : 0);
    }
    return false;
  }

  void _settleBars(double target) {
    if (_bars.value == target) {
      _bars.stop();
      return;
    }
    _bars.animateTo(
      target,
      duration: PageAnimationScope.of(context) == PageAnimation.none
          ? Duration.zero
          : Motion.of(context, Motion.short),
      curve: Curves.easeOutCubic,
    );
  }

  void _tap(AppTab tab) {
    if (tab == AppTab.live) return _openLive();
    if (tab != _tab) return _select(tab);
    final navigator = _navigator;
    if (navigator != null && navigator.canPop()) {
      return navigator.popUntil((route) => route.isFirst);
    }
    if (tab == AppTab.explore) return _explore.currentState?.reselect();
    for (final position in _tabScrolls[tab.index].positions) {
      if (position.pixels <= position.minScrollExtent) continue;
      unawaited(
        position.animateTo(
          position.minScrollExtent,
          duration: Motion.of(context, Motion.long),
          curve: Motion.enter,
        ),
      );
    }
  }

  void _mergeFinished(MergeTask task) {
    if (task.state == MergeState.cancelled) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          task.state == MergeState.done
              ? '「${task.fileName}」${task.message}'
              : tr('「{0}」合并失败：{1}', [task.fileName, task.message]),
        ),
      ),
    );
  }

  Future<void> _back() async {
    // 电视主页的返回在 build 的 PopScope 里单独处理
    // （双击退出）；二级页是根导航路由，逐级弹出回主页。
    final navigator = _navigator;
    if (navigator != null && await navigator.maybePop()) return;
    if (!mounted) return;
    final home = _tabs.first;
    if (_tab == home) {
      _armExit();
      return;
    }
    if (_tab == AppTab.explore) _explore.currentState?.refresh();
    _select(home);
  }

  void _clearExitWindow() {
    _exitWindow?.cancel();
    if (mounted && _exitWindow != null) {
      setState(() => _exitWindow = null);
    }
  }

  void _armExit() {
    const window = Duration(seconds: 2);
    // 旧 timer 必须先取消，否则它会在原定时刻提前清掉新窗口。
    _exitWindow?.cancel();
    setState(() {
      _exitWindow = Timer(window, () {
        if (mounted) setState(() => _exitWindow = null);
      });
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(noticeBar(tr('再按一次返回退出应用'), duration: window));
  }

  /// 「强制清除缓存」开启时的退出：先 await 清缓存
  /// （Go 只清应用缓存目录，不碰源/收藏/历史/下载/设置；
  /// 失败/超时由 clearCacheForExit 吞掉，绝不卡死退出），
  /// 再清 Dart 内存封面/图片缓存，最后真正退出。
  /// SystemNavigator.pop 在个别平台不生效（iOS/桌面）：
  /// 2 秒后仍挂载则非 iOS 直接 exit(0) 兜底，iOS 复位
  /// 状态等用户划掉应用，不能把人锁在退出流程里。
  Future<void> _exitApp() async {
    if (_exiting) return;
    _exiting = true;
    _exitWindow?.cancel();
    if (mounted) setState(() => _exitWindow = null);
    final repository = AppScope.of(context).repository;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        noticeBar(
          tr('正在清理缓存…'),
          duration: const Duration(seconds: 10),
        ),
      );
    await repository.clearCacheForExit();
    CoverLoader.clear();
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    if (!Platform.isIOS) {
      // 直接杀进程：SystemNavigator.pop 只关 Activity，进程常驻
      // 后台时 Go 后台任务（目录落盘/封面预取/收藏更新）会把
      // 刚清的缓存回填，重进看已用没变（lei 真机 11.6MB 不变）。
      exit(0);
    }
    await SystemNavigator.pop();
    Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _exiting = false);
    });
  }

  Widget _root(AppTab tab) => switch (tab) {
    AppTab.explore => ExplorePage(key: _explore, store: widget.store),
    AppTab.discover => DiscoverPage(store: widget.store),
    AppTab.follow => FollowPage(
      store: widget.store,
      updater: _followUpdater,
    ),
    // 直播无标签页：底栏直达播放器，源管理在模块 IPTV 标签。
    AppTab.live => const SizedBox.shrink(),
    AppTab.mine => MinePage(
      store: widget.store,
      downloads: _downloads!,
      converter: _converter!,
      merges: _merges!,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    if (form == FormFactor.television) {
      // 电视唯一一级界面就是主页：不建标签页栈，点播/收藏/
      // 历史/我的/书架/搜索/详情都推根导航二级页，返回逐级
      // 弹回主页；主页上返回第一次提示、第二次（2 秒内）退出。
      // Shell 服务（下载/合并/收藏更新）下传主页再转二级页。
      // 推二级页后主页被盖住：作废双击退出窗口，回主页再按
      // 返回必须重新提示，不能跨导航凑满双击直接退出。
      if (_exitWindow != null &&
          !(ModalRoute.isCurrentOf(context) ?? true)) {
        scheduleMicrotask(_clearExitWindow);
      }
      // 强制清除缓存开启时 canPop 恒假：第二次返回先
      // await 清缓存再退出（_exitApp），不能让系统先弹掉。
      final forceClear = widget.store.forceClearCacheOnExit;
      return PopScope(
        canPop: _exitWindow != null && !forceClear && !_exiting,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop || _exiting) return;
          if (forceClear && _exitWindow != null) {
            unawaited(_exitApp());
          } else {
            _armExit();
          }
        },
        child: TelevisionHomePage(
          store: widget.store,
          downloads: _downloads!,
          converter: _converter!,
          merges: _merges!,
          followUpdater: _followUpdater,
          onOpenLive: _openLive,
        ),
      );
    }
    final tabs = _tabs;
    final home = tabs.first;
    if (!tabs.contains(_tab)) _tab = home;
    _visitedTabs.add(_tab);
    final stack = NotificationListener<NavigationNotification>(
      onNotification: (_) {
        setState(() {});
        return false;
      },
      child: AnimatedPageStack(
        key: _pagesKey,
        // 标签页子页是路由，路由转场已垫 PageBackdrop，不再叠一层。
        pageBackdrop: false,
        fullWidthSlide: AppScope.formFactorOf(context) == FormFactor.window,
        animation: PageAnimationScope.of(context),
        fadeLeadingEdge: switch (AppScope.formFactorOf(context)) {
          FormFactor.window || FormFactor.pad => true,
          _ => false,
        },
        index: _tab.index,
        children: [
          for (final tab in AppTab.values)
            if ((tab == AppTab.explore && !widget.store.canBrowse) ||
                !_visitedTabs.contains(tab))
              const SizedBox.shrink()
            else
              _FreezeOffstage(
                frozen: tab != _tab,
                child: Navigator(
                  key: _navigators[tab.index],
                  routeTraversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
                  routeDirectionalTraversalEdgeBehavior:
                      TraversalEdgeBehavior.parentScope,
                  onGenerateInitialRoutes: (_, _) => [
                    MaterialPageRoute<void>(
                      builder: (_) => PrimaryScrollController(
                        controller: _tabScrolls[tab.index],
                        child: _root(tab),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
    final foreground = ModalRoute.isCurrentOf(context) ?? true;
    final pages = ShellForeground(foreground: foreground, child: stack);
    final covered = _navigator?.canPop() ?? false;
    if ((covered || !(ModalRoute.isCurrentOf(context) ?? true)) &&
        _exitWindow != null) {
      scheduleMicrotask(_clearExitWindow);
    }
    // 同电视：强制清除缓存开启时第二次返回先清缓存再退出。
    // 开关只在电视模式显示，但开启后切到其它界面模式，
    // 退出仍按设置清缓存（设置本身随备份走）。
    final forceClear = widget.store.forceClearCacheOnExit;
    final exitArmed = _exitWindow != null && _tab == home && !covered;
    return PopScope(
      canPop: exitArmed && !forceClear && !_exiting && !EdgeBackGuard.justReturned,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || _exiting) return;
        // 边缘右滑刚返回、系统手势 back 紧随：同一次手势
        // 不再计数，避免武装/执行退出误回桌面。
        if (EdgeBackGuard.justReturned) return;
        if (forceClear && exitArmed) {
          unawaited(_exitApp());
        } else {
          _back();
        }
      },
      // 导航形态先按平台定（电视模式除外）：macOS 左侧竖栏、移动端
      // 底部胶囊气泡；其余平台（Windows/Linux）保持原有界面模式逻辑。
      child: switch (form) {
        _ when macLayoutPlatform && form != FormFactor.television =>
          _wide(pages, forceExpanded: true),
        _ when mobilePlatform && form != FormFactor.television =>
          _phone(pages, foreground: foreground, covered: covered),
        FormFactor.phone =>
          _phone(pages, foreground: foreground, covered: covered),
        FormFactor.window when !widget.store.desktopSidebar => _desktop(pages),
        FormFactor.pad || FormFactor.window => _wide(pages),
        // 电视形态已在 build 开头单独返回主页，不进标签页栈。
        FormFactor.television => const SizedBox.shrink(),
      },
    );
  }

  /// 底部导航：移动端（IPA/APK，含平板）固定浮动毛玻璃胶囊气泡；
  /// 桌面窄窗口的手机模式仍按用户存的底栏偏好。extendBody 让内容
  /// 滚到胶囊下方透出毛玻璃，Scaffold 注入的底部 padding 给各页
  /// 列表留白，末尾内容不会被胶囊遮住。
  Widget _phone(
    Widget pages, {
    required bool foreground,
    required bool covered,
  }) {
    final tabs = _tabs;
    final stored = widget.store.dockPreferences;
    final dockPrefs = mobilePlatform ? capsuleDockPreferences(stored) : stored;
    return ShellBars(
      hidden: _bars,
      child: Scaffold(
        extendBody: true,
        body: NotificationListener<ScrollNotification>(
          onNotification: foreground && !covered ? _scrolled : null,
          child: pages,
        ),
        bottomNavigationBar: _PhoneBottomBar(
          foreground: foreground,
          covered: covered,
          store: widget.store,
          preferences: dockPrefs,
          dockBuilder: (bottomInset) => NavigationDock(
            translation: dockPrefs.autoHide ? _bars : null,
            preferences: dockPrefs,
            bottomInset: bottomInset,
            selectedIndex: tabs.indexOf(_tab),
            // 直播是瞬时动作按钮：透镜滑过去再滑回当前标签。
            transientIndexes: {
              if (tabs.contains(AppTab.live)) tabs.indexOf(AppTab.live),
            },
            onSelected: (index) => _tap(tabs[index]),
            destinations: [
              for (final tab in tabs)
                NavigationDestination(
                  key: ValueKey('nav-${tab.name}'),
                  icon: _badged(tab, Icon(tab.icon)),
                  selectedIcon: _badged(tab, Icon(tab.selectedIcon)),
                  label: tab.label,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _badged(AppTab tab, Widget icon) => tab == AppTab.mine
      ? _DownloadBadge(downloads: _downloads!, child: icon)
      : icon;

  Widget _desktop(Widget pages) {
    final line = Theme.of(context).colorScheme.onSurface;
    final edge = line.withValues(alpha: 0);
    final middle = line.withValues(alpha: .16);
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Material(
              key: const ValueKey('desktop-navigation'),
              type: MaterialType.transparency,
              child: LayoutBuilder(
                builder: (context, box) {
                  final roomy = box.maxWidth >= 840;
                  final tabs = _tabs;
                  return Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: roomy ? 32 : 12,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        const Spacer(),
                        for (final tab in tabs)
                          SizedBox(
                            width: roomy
                                ? (box.maxWidth * .09).clamp(112.0, 156.0)
                                : ((box.maxWidth - 112) / tabs.length).clamp(
                                    44.0,
                                    96.0,
                                  ),
                            child: _DesktopTab(
                              tab: tab,
                              selected: tab == _tab,
                              icon: _badged(
                                tab,
                                Icon(
                                  tab == _tab ? tab.selectedIcon : tab.icon,
                                  size: 21,
                                ),
                              ),
                              onTap: () => _tap(tab),
                              showIcon: box.maxWidth >= 540,
                            ),
                          ),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: IconButton(
                              key: const ValueKey('desktop-settings'),
                              tooltip: tr('设置'),
                              icon: const Icon(Icons.settings_outlined),
                              onPressed: () =>
                                  openSettings(context, widget.store),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            FractionallySizedBox(
              widthFactor: .56,
              child: Container(
                height: 1,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [edge, middle, middle, edge],
                    stops: const [0, .18, .82, 1],
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: RepaintBoundary(
                  key: const ValueKey('wide-layout'),
                  child: pages,
                ),
              ),
            ),
            DockedPlaybackBar(store: widget.store, bottomInset: true),
          ],
        ),
      ),
    );
  }

  /// 左侧竖排导航栏 + 右侧内容区。macOS（DMG）forceExpanded：侧栏
  /// 始终展开显示图标+文字、不可收起成纯图标；平板/桌面窗口仍按
  /// 原有展开偏好与宽度判断。
  Widget _wide(Widget pages, {bool forceExpanded = false}) {
    final roomy = AppScope.roomyOf(context);
    final expanded = forceExpanded || (roomy && widget.store.sideBarExpanded);
    final bodyContent = Column(
      children: [
        Expanded(child: pages),
        DockedPlaybackBar(store: widget.store, bottomInset: true),
      ],
    );
    final inset = MediaQuery.paddingOf(context).left;
    final animate =
        !forceExpanded &&
        roomy &&
        PageAnimationScope.of(context) != PageAnimation.none;
    return Scaffold(
      body: LayoutBuilder(
        builder: (context, constraints) {
          final targetWidth = math.max(
            0.0,
            constraints.maxWidth -
                inset -
                _RailMetrics.compactWidth -
                (expanded ? _RailMetrics.labelWidth : 0),
          );
          return TweenAnimationBuilder<double>(
            tween: Tween(end: expanded ? 1 : 0),
            duration: animate ? Motion.of(context, Motion.long) : Duration.zero,
            curve: PageMotion.nonlinearCurve,
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: targetWidth,
              maxWidth: targetWidth,
              child: RepaintBoundary(
                key: const ValueKey('wide-layout'),
                child: Builder(
                  builder: (body) => MediaQuery.removePadding(
                    context: body,
                    removeLeft: true,
                    child: bodyContent,
                  ),
                ),
              ),
            ),
            builder: (context, progress, content) {
              final edge =
                  inset +
                  _RailMetrics.compactWidth +
                  _RailMetrics.labelWidth * progress;
              return Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    left: edge,
                    child: _SlidingContent(
                      key: const ValueKey('wide-content'),
                      expanded: expanded,
                      progress: progress,
                      child: content!,
                    ),
                  ),
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: edge,
                    child: _SideBar(
                      tabs: _tabs,
                      selected: _tab,
                      expanded: expanded,
                      progress: progress,
                      badged: _badged,
                      onSelect: _tap,
                      onBookshelf: macLayoutPlatform ? _openBookshelf : null,
                      onToggle: roomy && !forceExpanded
                          ? () => widget.store.setSideBarExpanded(!expanded)
                          : null,
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _DesktopTab extends StatelessWidget {
  const _DesktopTab({
    required this.tab,
    required this.selected,
    required this.icon,
    required this.showIcon,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final Widget icon;
  final bool showIcon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ink = selected ? colors.onPrimary : colors.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Semantics(
        selected: selected,
        button: true,
        child: Material(
          color: selected ? colors.primary : Colors.transparent,
          animationDuration: Duration.zero,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('nav-${tab.name}'),
            overlayColor: AppTheme.overlay(ink),
            onTap: onTap,
            child: SizedBox(
              height: 44,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 7,
                children: [
                  if (showIcon)
                    IconTheme.merge(
                      data: IconThemeData(color: ink),
                      child: icon,
                    ),
                  Flexible(
                    child: Text(
                      tab.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(
                        context,
                      ).textTheme.titleSmall?.copyWith(color: ink),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PhoneBottomBar extends StatelessWidget {
  const _PhoneBottomBar({
    required this.foreground,
    required this.covered,
    required this.store,
    required this.preferences,
    required this.dockBuilder,
  });

  final bool foreground;
  final bool covered;
  final LocalStore store;
  final DockPreferences preferences;
  final Widget Function(double bottomInset) dockBuilder;

  @override
  Widget build(BuildContext context) {
    final classic = preferences.style == DockStyle.classic;
    final hidden = preferences.autoHide
        ? context.dependOnInheritedWidgetOfExactType<ShellBars>()!.hidden
        : const AlwaysStoppedAnimation<double>(0.0);
    final extent = NavigationDock.extentOf(context, style: preferences.style);
    final animate = PageAnimationScope.of(context) != PageAnimation.none;
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final reserveDock = !covered && !keyboardOpen;
    final visible = foreground && reserveDock;
    final playback = DockedPlaybackBar(store: store);
    final bottomInset = keyboardOpen
        ? MediaQuery.paddingOf(context).bottom
        : MediaQuery.viewPaddingOf(context).bottom;
    final dock = dockBuilder(classic ? bottomInset : 0.0);
    final content = TweenAnimationBuilder<double>(
      tween: Tween(end: visible ? 1 : 0),
      // 底栏随进出页显隐与路由同速，不拖尾巴。
      duration: animate
          ? Motion.of(
              context,
              visible ? Motion.pageEnter : Motion.pageExit,
            )
          : Duration.zero,
      curve: Motion.standard,
      child: dock,
      builder: (context, shown, child) => AnimatedBuilder(
        animation: hidden,
        child: child,
        builder: (context, child) {
          final active = visible && hidden.value < 1;
          final scrolled = shown * hidden.value;
          final dockHidden = (1 - shown) + scrolled;
          final shift = extent * (reserveDock ? dockHidden : scrolled);
          return Transform.translate(
            offset: Offset(0, shift),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                playback,
                Align(
                  alignment: Alignment.topCenter,
                  heightFactor: reserveDock ? 1 : shown,
                  child: Transform.translate(
                    offset: Offset(0, bottomInset * dockHidden),
                    child: TickerMode(
                      enabled: active && shown == 1,
                      child: ExcludeFocus(
                        excluding: !active,
                        child: IgnorePointer(ignoring: !active, child: child),
                      ),
                    ),
                  ),
                ),
                if (classic && !reserveDock && bottomInset > 0)
                  SizedBox(height: bottomInset * (1 - shown)),
              ],
            ),
          );
        },
      ),
    );
    return ClipRect(
      child: classic
          ? content
          : SafeArea(
              top: false,
              left: false,
              right: false,
              maintainBottomViewPadding: !keyboardOpen,
              child: content,
            ),
    );
  }
}

class _SlidingContent extends StatefulWidget {
  const _SlidingContent({
    super.key,
    required this.expanded,
    required this.progress,
    required this.child,
  });

  final bool expanded;
  final double progress;
  final Widget child;

  @override
  State<_SlidingContent> createState() => _SlidingContentState();
}

class _SlidingContentState extends State<_SlidingContent> {
  final _viewport = GlobalKey();
  ui.Image? _previous;
  double _width = 0;
  double _start = 0;

  double get _remaining =>
      widget.expanded ? 1 - widget.progress : widget.progress;

  @override
  void didUpdateWidget(_SlidingContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_remaining == 0) {
      _previous?.dispose();
      _previous = null;
    } else if (oldWidget.expanded != widget.expanded) {
      final surface = _viewport.currentContext?.findRenderObject();
      if (surface is RenderRepaintBoundary &&
          surface.attached &&
          surface.hasSize &&
          !surface.size.isEmpty &&
          !surface.debugNeedsPaint) {
        try {
          final frame = surface.toImageSync(
            pixelRatio: View.of(context).devicePixelRatio,
          );
          _previous?.dispose();
          _previous = frame;
          _width = surface.size.width;
          _start = _remaining;
        } catch (_) {
          _previous?.dispose();
          _previous = null;
        }
      }
    }
  }

  @override
  void dispose() {
    _previous?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    key: _viewport,
    child: ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_previous case final image?)
            IgnorePointer(
              child: Opacity(
                opacity: const Interval(
                  .15,
                  .85,
                ).transform((_remaining / _start).clamp(0.0, 1.0)),
                child: ColoredBox(
                  color: Theme.of(context).scaffoldBackgroundColor,
                  child: OverflowBox(
                    alignment: Alignment.centerLeft,
                    minWidth: _width,
                    maxWidth: _width,
                    child: RawImage(
                      key: const ValueKey('rail-previous-frame'),
                      image: image,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.low,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

class _FreezeOffstage extends StatefulWidget {
  const _FreezeOffstage({required this.frozen, required this.child});
  final bool frozen;
  final Widget child;

  @override
  State<_FreezeOffstage> createState() => _FreezeOffstageState();
}

class _FreezeOffstageState extends State<_FreezeOffstage> {
  MediaQueryData? _mediaQuery;

  @override
  Widget build(BuildContext context) {
    final live = !widget.frozen || _mediaQuery == null;
    if (live) {
      _mediaQuery = MediaQuery.of(context);
    }
    return MediaQuery(
      data: _mediaQuery!,
      child: _FreezeLayoutOffstage(frozen: widget.frozen, child: widget.child),
    );
  }
}

class _FreezeLayoutOffstage extends SingleChildRenderObjectWidget {
  const _FreezeLayoutOffstage({required this.frozen, required super.child});
  final bool frozen;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderFreezeLayoutOffstage(frozen);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderFreezeLayoutOffstage renderObject,
  ) {
    renderObject.frozen = frozen;
  }
}

class _RenderFreezeLayoutOffstage extends RenderProxyBox {
  _RenderFreezeLayoutOffstage(this._frozen);
  bool _frozen;
  bool _hasLaidOutChild = false;

  set frozen(bool value) {
    if (_frozen == value) return;
    _frozen = value;
    if (!_frozen) markNeedsLayout();
  }

  @override
  void adoptChild(RenderObject child) {
    _hasLaidOutChild = false;
    super.adoptChild(child);
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final bounded = constraints.hasBoundedWidth && constraints.hasBoundedHeight;
    if (_frozen && _hasLaidOutChild && bounded) {
      size = constraints.biggest;
      return;
    }
    if (bounded) {
      size = constraints.biggest;
      child.layout(BoxConstraints.tight(size), parentUsesSize: false);
    } else {
      child.layout(constraints, parentUsesSize: true);
      size = child.size;
    }
    _hasLaidOutChild = true;
  }
}

// Adapted from LimbusCalc's lib/shell/navigation.dart (GPL-3.0).
class _SideBar extends StatelessWidget {
  const _SideBar({
    required this.tabs,
    required this.badged,
    required this.selected,
    required this.onSelect,
    required this.expanded,
    required this.progress,
    this.onToggle,
    this.onBookshelf,
  });

  final double progress;

  final List<AppTab> tabs;
  final Widget Function(AppTab tab, Widget icon) badged;
  final AppTab selected;
  final ValueChanged<AppTab> onSelect;
  final bool expanded;

  final VoidCallback? onToggle;

  /// 桌面（Mac/Win/Linux）侧栏书架入口，与点播同一列
  /// 排在标签下方；平板/窗口侧栏不传、不显示。
  final VoidCallback? onBookshelf;

  @override
  Widget build(BuildContext context) {
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: ColoredBox(
        key: const ValueKey('side-bar'),
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(
          right: false,
          child: FocusTraversalGroup(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (onToggle != null)
                  _RailHeader(expanded: expanded, onToggle: onToggle!)
                else if (macOSPlatform)
                  // macOS 无标题栏（fullSizeContentView）：红绿灯
                  // 叠在侧栏左上角，顶部留 36 安全区免得压住首个
                  // 标签；这条空白同时作窗口拖动区（透明标题栏
                  // 本身不再提供拖动，红绿灯是原生按钮不走这里）。
                  GestureDetector(
                    key: const ValueKey('mac-titlebar-drag'),
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) =>
                        unawaited(windowManager.startDragging()),
                    onDoubleTap: () => unawaited(() async {
                      if (await windowManager.isMaximized()) {
                        await windowManager.unmaximize();
                      } else {
                        await windowManager.maximize();
                      }
                    }()),
                    child: const SizedBox(height: 36),
                  )
                else
                  const SizedBox(height: 12),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Stack(
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final d in tabs)
                              _RailItem(
                                destination: d,
                                progress: progress,
                                badged: badged,
                                selected: d == selected,
                                onTap: () => onSelect(d),
                              ),
                            if (onBookshelf != null)
                              _BookshelfRailItem(
                                progress: progress,
                                onTap: onBookshelf!,
                              ),
                          ],
                        ),
                        _RailIndicator(
                          index: tabs.indexOf(selected),
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RailHeader extends StatelessWidget {
  const _RailHeader({required this.expanded, required this.onToggle});

  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: _RailMetrics.compactWidth,
          child: Center(
            child: FocusRing(
              radius: AppRadius.control,
              child: IconButton(
                key: const ValueKey('nav-rail-toggle'),
                tooltip: expanded ? tr('收起侧栏') : tr('展开侧栏'),
                onPressed: onToggle,
                icon: const Icon(Icons.menu),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

abstract final class _RailMetrics {
  // macOS 左侧栏适当缩窄（232→184，图标列 80→64）更美观，
  // 平板/桌面窗口保持原宽。
  static double get compactWidth => macLayoutPlatform ? 64 : 80;
  static double get labelWidth => (macLayoutPlatform ? 184 : 232) - compactWidth;
  static double get iconWidth => compactWidth - 2 * horizontalPadding;
  static double get itemHeight => macLayoutPlatform ? 48 : 52;
  static const double itemGap = 3;
  static const double horizontalPadding = 12;
  static const double indicatorHeight = 20;
  static const double indicatorWidth = 3;

  // itemHeight 是 getter（macOS/平板不同），extent 不能是 const。
  static double get extent => itemHeight + itemGap * 2;

  static (double, double) indicatorSpan(int index) {
    final center = index * extent + itemGap + itemHeight / 2;
    return (center - indicatorHeight / 2, center + indicatorHeight / 2);
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.destination,
    required this.progress,
    required this.badged,
    required this.selected,
    required this.onTap,
  });

  final AppTab destination;
  final double progress;
  final Widget Function(AppTab tab, Widget icon) badged;
  final bool selected;
  final VoidCallback onTap;

  static const _fade = Duration(milliseconds: 220);

  @override
  Widget build(BuildContext context) {
    final palette = Theme.of(context).colorScheme;
    final color = selected ? palette.primary : palette.onSurfaceVariant;
    final shape = smoothShape(AppRadius.item);
    final selectedColor = palette.accentOn(palette.surface);
    final duration = Motion.of(context, _fade);
    final labelOpacity = const Interval(
      .18,
      .90,
      curve: Curves.easeOut,
    ).transform(progress);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: _RailMetrics.horizontalPadding,
        vertical: _RailMetrics.itemGap,
      ),
      child: Semantics(
        button: true,
        selected: selected,
        label: destination.label,
        onTap: onTap,
        excludeSemantics: true,
        child: FocusRing(
          radius: AppRadius.item,
          child: AnimatedContainer(
            duration: duration,
            curve: Curves.easeOut,
            height: _RailMetrics.itemHeight,
            decoration: ShapeDecoration(
              color: selected ? selectedColor : selectedColor.withAlpha(0),
              shape: shape,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: ValueKey('nav-${destination.name}'),
                onTap: onTap,
                customBorder: shape,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: _RailMetrics.iconWidth,
                      child: TooltipVisibility(
                        visible: progress == 0,
                        child: Tooltip(
                          message: destination.label,
                          excludeFromSemantics: true,
                          child: Center(
                            child: TweenAnimationBuilder<Color?>(
                              tween: ColorTween(end: color),
                              duration: duration,
                              builder: (context, c, _) => badged(
                                destination,
                                Icon(
                                  selected
                                      ? destination.selectedIcon
                                      : destination.icon,
                                  color: c,
                                  size: 24,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: _RailMetrics.iconWidth,
                      top: 0,
                      bottom: 0,
                      width: _RailMetrics.labelWidth - 12,
                      child: Offstage(
                        offstage: labelOpacity == 0,
                        child: Opacity(
                          opacity: labelOpacity,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: AnimatedDefaultTextStyle(
                              duration: duration,
                              style: Theme.of(context).textTheme.labelLarge!
                                  .copyWith(
                                    color: selected
                                        ? palette.primary
                                        : palette.onSurface,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                  ),
                              child: Text(
                                destination.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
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
          ),
        ),
      ),
    );
  }
}

/// 桌面侧栏书架项：与标签项同尺寸/同展开动画，点开书架页
/// （非标签，不参与选中指示条）。
class _BookshelfRailItem extends StatelessWidget {
  const _BookshelfRailItem({
    super.key,
    required this.progress,
    required this.onTap,
  });

  final double progress;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = Theme.of(context).colorScheme;
    final shape = smoothShape(AppRadius.item);
    final labelOpacity = const Interval(
      .18,
      .90,
      curve: Curves.easeOut,
    ).transform(progress);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: _RailMetrics.horizontalPadding,
        vertical: _RailMetrics.itemGap,
      ),
      child: Semantics(
        button: true,
        label: tr('书架'),
        onTap: onTap,
        excludeSemantics: true,
        child: FocusRing(
          radius: AppRadius.item,
          child: SizedBox(
            height: _RailMetrics.itemHeight,
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: const ValueKey('nav-bookshelf'),
                overlayColor: AppTheme.overlay(palette.onSurfaceVariant),
                onTap: onTap,
                customBorder: shape,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: _RailMetrics.iconWidth,
                      child: TooltipVisibility(
                        visible: progress == 0,
                        child: Tooltip(
                          message: tr('书架'),
                          excludeFromSemantics: true,
                          child: Center(
                            child: Icon(
                              Icons.menu_book_outlined,
                              color: palette.onSurfaceVariant,
                              size: 24,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: _RailMetrics.iconWidth,
                      top: 0,
                      bottom: 0,
                      width: _RailMetrics.labelWidth - 12,
                      child: Offstage(
                        offstage: labelOpacity == 0,
                        child: Opacity(
                          opacity: labelOpacity,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              tr('书架'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.labelLarge
                                  ?.copyWith(
                                    color: palette.onSurface,
                                    fontWeight: FontWeight.w500,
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
          ),
        ),
      ),
    );
  }
}

class _RailIndicator extends StatefulWidget {
  const _RailIndicator({required this.index, required this.color});

  final int index;
  final Color color;

  @override
  State<_RailIndicator> createState() => _RailIndicatorState();
}

class _RailIndicatorState extends State<_RailIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PageMotion.railIndicatorDuration,
    value: 1,
  );

  late (double, double) _from = _RailMetrics.indicatorSpan(widget.index);
  late (double, double) _to = _from;

  static const _lead = Interval(0, 0.62);
  static const _trail = Interval(0.32, 1);

  (double, double) get _span {
    final t = _controller.value;
    double lerp(double a, double b, Interval interval) =>
        a +
        (b - a) *
            PageMotion.railIndicatorCurve.transform(interval.transform(t));
    final down = _to.$1 > _from.$1;
    return (
      lerp(_from.$1, _to.$1, down ? _trail : _lead),
      lerp(_from.$2, _to.$2, down ? _lead : _trail),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (PageAnimationScope.of(context) == PageAnimation.none) {
      _controller.value = 1;
    }
  }

  @override
  void didUpdateWidget(_RailIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) return;
    final target = _RailMetrics.indicatorSpan(widget.index);
    if (PageAnimationScope.of(context) == PageAnimation.none) {
      _from = _to = target;
      _controller.value = 1;
      return;
    }
    _from = _span;
    _to = target;
    _controller.forward(from: 0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final (top, bottom) = _span;
        return Positioned(
          left: _RailMetrics.horizontalPadding,
          top: top,
          width: _RailMetrics.indicatorWidth,
          height: bottom - top,
          child: IgnorePointer(
            child: DecoratedBox(
              key: const ValueKey('nav-rail-indicator'),
              decoration: ShapeDecoration(
                color: widget.color,
                shape: smoothShape(2),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _DownloadBadge extends StatelessWidget {
  const _DownloadBadge({required this.downloads, required this.child});
  final DownloadOverview downloads;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: downloads,
    builder: (context, child) {
      final count = downloads.active;
      return Badge(
        isLabelVisible: count > 0,
        label: ToggleIconSwitcher(
          child: Text(
            count > 99 ? '99+' : '$count',
            key: ValueKey(count > 99 ? 100 : count),
          ),
        ),
        child: child,
      );
    },
    child: child,
  );
}
