import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../discover_feed.dart';
import '../../download_converter.dart';
import '../../download_overview.dart';
import '../../follow_updater.dart';
import '../../live_sources.dart';
import '../../local_store.dart';
import '../../merge_queue.dart';
import '../explore/explore_page.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';
import '../mine/mine_page.dart';
import '../discover/music_page.dart';
import '../search/global_search_page.dart';
import '../settings/settings_page.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import '../widgets/notice_bar.dart';
import '../widgets/search_field.dart';
import 'app_shell.dart' show openPage;

/// 电视唯一一级界面（2.1/2.2）：顶行无整条背景，左「映果」
/// 与右日期时间各自胶囊气泡（搜索/刷新/主题亦各自气泡），
/// 焦点框统一随主题色；分类行胶囊气泡、点按进二级分类视频界面（焦点
/// 横移不换内容），左列胶囊按钮（点播/收藏/历史记录/我的/音乐，
/// 按可用高宽均分填满左列、字号图标随按钮高自适应，全部推二级页），中间
/// 直播左右收窄，右列与底部海报固定「今日剧集」不随分类变、
/// 只显横版 16:9 封面不显剧名；底排封面整宽铺在左列按钮与
/// 右列封面下方，不与任何按钮重合。主题按钮直达外观界面、无
/// 左侧设置栏。整页（及 IPTV 页电视形态）统一胶囊气泡：大圆角
/// + 毛玻璃面 + 细边框。
/// 手机/平板不走这里，仍是原胶囊底栏标签页。
///
/// 直播按钮封面：有直播源时每分钟从首个直播源的第一个频道
/// 抽一帧画面（FFmpegKit），失败保留电视图/上一帧；无源只显
/// 电视图。点按走 [onOpenLive]（openLivePlayer 续播/引导添加）。
/// 右列/底排海报固定分区：永远「今日剧集」，不随分类焦点/
/// 点按变化；该分区拉取失败时回退首个分区，避免整片空白。
DiscoverSection? televisionTodaySection(List<DiscoverSection> sections) {
  for (final section in sections) {
    if (section.title == '今日剧集') return section;
  }
  return sections.firstOrNull;
}

/// 电视主页横向布局指标（[width] 为内容区宽）：直播左右收窄
/// （约占 63%–73%，旧版约 77%），让出的宽度给左列胶囊按钮与
/// 右列横版封面（右列略宽，横版封面更舒展）；搜索框定宽缩小
/// （旧版 Expanded 占满顶行）。
({double leftWidth, double liveWidth, double rightWidth, double searchWidth})
televisionHomeLayout(double width) {
  // 窄宽（手机上手动选电视模式等）时左右列下限等比收缩，
  // 保证 liveWidth 不为负（负宽 SizedBox 必布局错误）；
  // 正常电视宽度（≥332）与原指标完全一致。
  final squeeze = ((width - 36) / 296).clamp(0.0, 1.0);
  final leftWidth = (width * 0.14).clamp(132.0 * squeeze, 264.0);
  final rightWidth = (width * 0.15).clamp(164.0 * squeeze, 240.0);
  return (
    leftWidth: leftWidth,
    liveWidth: (width - leftWidth - rightWidth - 36).clamp(
      0.0,
      double.infinity,
    ),
    rightWidth: rightWidth,
    searchWidth: (width * 0.34).clamp(300.0, 520.0).clamp(0.0, width / 2),
  );
}

/// 分类胶囊/搜索框高与字号（左列按钮最小高/字号亦以此为
/// 下限，实际随左列可用高均分放大）。
const _tvChipHeight = 46.0;
const _tvChipFontSize = 16.0;

/// 底排竖版封面卡定宽（3:4）；无白底内边距，高 = 宽*4/3。
const _tvBottomCoverWidth = 138.0;
const _tvBottomCoverHeight = 184.0;

/// 胶囊气泡面：毛玻璃半透明底（背景图开启时透出）+ 细边框，
/// 无投影。电视主页顶行/分类/左列按钮统一用它；海报无此底。
BoxDecoration _bubbleDecoration(
  BuildContext context, {
  required double radius,
  Color? color,
}) {
  final colors = Theme.of(context).colorScheme;
  return BoxDecoration(
    color: glassSurface(
      context,
      color ?? colors.surfaceContainer.withValues(alpha: 0.72),
      alpha: 0.62,
    ),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(
      color: colors.outlineVariant.withValues(alpha: 0.55),
    ),
    // 无投影：按钮/封面边缘外直接是背景图，不留多余背景层。
  );
}

class TelevisionHomePage extends StatefulWidget {
  const TelevisionHomePage({
    super.key,
    required this.store,
    required this.downloads,
    required this.converter,
    required this.merges,
    required this.followUpdater,
    required this.onOpenLive,
  });

  final LocalStore store;

  /// Shell 持有的服务，下传给二级页（我的/收藏），不在主页重建。
  final DownloadOverview downloads;
  final DownloadConverter converter;
  final MergeQueue merges;
  final FollowUpdater? followUpdater;

  /// 进直播播放器（Shell 的 _openLive，含无源引导与防重复点按）。
  final VoidCallback onOpenLive;

  @override
  State<TelevisionHomePage> createState() => _TelevisionHomePageState();
}

class _TelevisionHomePageState extends State<TelevisionHomePage> {
  DiscoverFeed? _feed;
  var _loading = true;
  var _loadFailed = false;
  var _sectionIndex = 0;
  final _search = TextEditingController();

  var _hasLiveSource = false;
  var _liveChannelName = '';
  var _liveSourceName = '';
  var _liveExtracting = false;

  bool get _canBrowse => widget.store.canBrowse;

  /// 右列/底排海报固定「今日剧集」，与分类行当前高亮无关。
  DiscoverSection? get _todaySection =>
      televisionTodaySection(_feed?.sections ?? const <DiscoverSection>[]);

  @override
  void initState() {
    super.initState();
    _loadFeed();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshLiveFrame());
    });
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _loadFeed({bool force = false}) async {
    final sections = _feed?.sections ?? const <DiscoverSection>[];
    final keepTitle = sections.isEmpty
        ? null
        : sections[_sectionIndex.clamp(0, sections.length - 1)].title;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      // 电视专属：基础 8 分类 + 增补 5 分类（手机发现页不变）。
      final feed = await loadTelevisionDiscoverFeed(force: force);
      if (!mounted) return;
      setState(() {
        _feed = feed;
        _loading = false;
        final kept = keepTitle == null
            ? -1
            : feed.sections.indexWhere((s) => s.title == keepTitle);
        _sectionIndex = kept >= 0
            ? kept
            : feed.sections.isEmpty
            ? 0
            : _sectionIndex.clamp(0, feed.sections.length - 1);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = _feed == null;
      });
    }
  }

  void _refreshAll() {
    unawaited(_loadFeed(force: true));
    unawaited(_refreshLiveFrame());
  }

  void _noticeNoBrowse() {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(noticeBar(tr('当前用户没有浏览权限')));
  }

  void _openGlobalSearch(String query) {
    if (!_canBrowse) return _noticeNoBrowse();
    openPage<void>(
      context,
      (_) => GlobalSearchPage(
        store: widget.store,
        initialQuery: query.trim(),
        showBack: true,
      ),
    );
  }

  void _push(Widget page) => openPage<void>(context, (_) => page);

  void _openExplore() {
    if (!_canBrowse) return _noticeNoBrowse();
    _push(ExplorePage(store: widget.store));
  }

  /// 音乐入口（左列与顶行搜索框右侧各一）：推音乐页二级页，
  /// 与点播同需浏览权限。
  void _openMusic() {
    if (!_canBrowse) return _noticeNoBrowse();
    _push(MusicPage(store: widget.store, showBack: true));
  }

  void _openFollow() {
    widget.followUpdater?.trigger();
    _push(
      FollowPage(
        store: widget.store,
        updater: widget.followUpdater,
        autofocusEntry: true,
      ),
    );
  }

  void _openMine() => _push(
    MinePage(
      store: widget.store,
      downloads: widget.downloads,
      converter: widget.converter,
      merges: widget.merges,
      autofocusEntry: true,
    ),
  );

  void _openLive() {
    if (!_canBrowse) return _noticeNoBrowse();
    widget.onOpenLive();
  }

  /// 分类点按进二级分类视频界面；主页右列/底排仍固定今日剧集。
  void _openCategory(int index) {
    final sections = _feed?.sections ?? const <DiscoverSection>[];
    if (index < 0 || index >= sections.length) return;
    if (!_canBrowse) return _noticeNoBrowse();
    setState(() => _sectionIndex = index);
    _push(
      _TelevisionCategoryPage(
        sections: sections,
        initialIndex: index,
        onOpenItem: (item) => _openGlobalSearch(item.title),
      ),
    );
  }

  /// 每分钟抽首个直播源第一个频道的画面作封面。无浏览权限、
  /// 主页被二级页盖住、上一轮未抽完时跳过（省流量）；任何
  /// 失败都保留现有画面（电视图或上一帧），不清空、不报错。
  Future<void> _refreshLiveFrame() async {
    if (!mounted || _liveExtracting || !_canBrowse) return;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _liveExtracting = true;
    try {
      final liveStore = LiveSourceStore(
        widget.store.files.root,
        widget.store.profile.id,
      );
      final sources = await liveStore.load();
      if (!mounted) return;
      if (sources.isEmpty) {
        setState(() {
          _hasLiveSource = false;
          _liveChannelName = '';
          _liveSourceName = '';
        });
        return;
      }
      final source = sources.first;
      final text = await liveStore.readText(source.id);
      if (!mounted || text == null) return;
      // 大列表解析放后台 isolate，避免主页卡顿（与 openLivePlayer 同）。
      final playlist = await compute(parseLivePlaylistEntry, (
        text,
        source.url,
      ));
      if (!mounted) return;
      LiveChannel? channel;
      for (final candidate in playlist.channels) {
        if (candidate.urls.isNotEmpty) {
          channel = candidate;
          break;
        }
      }
      if (channel == null) return;
      setState(() {
        _hasLiveSource = true;
        _liveSourceName = source.name;
        _liveChannelName = channel!.name;
      });
    } catch (_) {
      // 抽帧失败保留电视图/上一帧，下分钟再试。
    } finally {
      _liveExtracting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // 右列/底排固定今日剧集：分类焦点/点按都不换这里的内容。
    final section = _todaySection;
    final items = section?.items ?? const <DiscoverItem>[];
    final rightItems = items.take(4).toList();
    final bottomItems = items.skip(4).toList();
    return Scaffold(
      body: SafeArea(
        child: Padding(
          // 顶行上移（24→12）、整页向两边延展（58→36）；
          // 焦点环放大 1.05 仍在边距内，不贴屏边。
          padding: const EdgeInsets.fromLTRB(36, 12, 36, 20),
          child: LayoutBuilder(
            builder: (context, box) {
              final layout = televisionHomeLayout(box.maxWidth);
              return Column(
                spacing: 14,
                children: [
                  _topRow(layout.searchWidth, box.maxWidth),
                  _categoryRow(),
                  Expanded(
                    child: Column(
                      spacing: 14,
                      children: [
                        Expanded(
                          child: Row(
                            spacing: 18,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // 左列五按钮均分填满上区高、宽拉
                              // 满左列；底排封面整宽铺在其下方，
                              // 遥控下移直达底排、上移回按钮列，
                              // 右移进直播。
                              SizedBox(
                                width: layout.leftWidth,
                                child: _leftColumn(),
                              ),
                              // 中间直播左右收窄：宽度由布局
                              // 指标定死，不再 Expanded 占满；
                              // 左移回按钮列、右移进右列封面。
                              SizedBox(
                                width: layout.liveWidth,
                                child: _liveButton(),
                              ),
                              // 右列横版封面纵排（今日剧集前 4）；
                              // 左移回直播，下移到底排封面。
                              SizedBox(
                                width: layout.rightWidth,
                                child: _rightPosters(
                                  rightItems,
                                  layout.rightWidth,
                                ),
                              ),
                            ],
                          ),
                        ),
                        // 矮屏（手机横屏手动电视模式等）固定高
                        // 64+60+208+间距会把上区压得过矮：
                        // 可用高不足时藏底排，上区保底。
                        if (bottomItems.isNotEmpty && box.maxHeight >= 560)
                          SizedBox(
                            // 上下各留 12 焦点环位，封面本身仍
                            // _tvBottomCoverHeight 高、居中。
                            height: _tvBottomCoverHeight + 24,
                            // 向右延展出页面右内边距（36）到
                            // 屏幕右边缘：底排白光蒙版贴屏边，
                            // 封面亦可滑到屏边下。
                            child: OverflowBox(
                              alignment: Alignment.centerLeft,
                              minWidth: 0,
                              maxWidth: box.maxWidth + 36,
                              child: SizedBox(
                                width: box.maxWidth + 36,
                                child: _bottomPosters(bottomItems),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  /// 顶行无整条背景：左「映果」、右日期时间各自胶囊气泡，
  /// 搜索/刷新/主题亦各自气泡，气泡外直接是背景图。
  Widget _topRow(double searchWidth, double width) {
    final colors = Theme.of(context).colorScheme;
    // 窄宽（手机手动电视模式竖屏等）顶行固定件（映果气泡+
    // 三按钮+时钟气泡+间距）加搜索框必溢出：窄于 760 藏
    // 时钟，搜索框再按剩余宽收窄，正常电视宽不变。
    final showClock = width >= 760;
    // 映果气泡约 118 + 三按钮 120 + 时钟气泡约 160 + 间距 98。
    final fixedWidth = showClock ? 506.0 : 330.0;
    final effectiveSearchWidth = searchWidth.clamp(
      0.0,
      (width - fixedWidth).clamp(0.0, double.infinity),
    );
    return SizedBox(
      height: 64,
      child: Row(
        spacing: 14,
        children: [
          Container(
            height: 56,
            padding: const EdgeInsets.symmetric(horizontal: 22),
            alignment: Alignment.center,
            decoration: _bubbleDecoration(context, radius: 999),
            child: const _YingguoWordmark(),
          ),
          const Spacer(),
          SizedBox(
            width: effectiveSearchWidth,
            // 与分类/左列一致的胶囊气泡：全圆角毛玻璃底 + 细
            // 边框 + 焦点环放大。SearchField 自身填充色取主题
            // surfaceContainer，此处局部置透明让气泡底透出
            // （字母键盘弹窗用 surfaceContainerHigh，不受影响）；
            // 聚焦时其 primary 全圆角描边与外层焦点环叠加。
            child: FocusRing(
              radius: 999,
              scale: 1.03,
              child: Container(
                height: _tvChipHeight,
                decoration: _bubbleDecoration(
                  context,
                  radius: 999,
                  color: colors.surfaceContainerHighest.withValues(
                    alpha: 0.72,
                  ),
                ),
                child: Theme(
                  data: Theme.of(context).copyWith(
                    colorScheme: colors.copyWith(
                      surfaceContainer: Colors.transparent,
                      // 聚焦描边与焦点环统一随主题色 primary。
                    ),
                  ),
                  child: SearchField(
                    hint: tr('在所有站源中搜索'),
                    controller: _search,
                    height: _tvChipHeight,
                    capsule: true,
                    onSubmitted: _openGlobalSearch,
                    letterKeyboard: widget.store.televisionKeyboard,
                  ),
                ),
              ),
            ),
          ),
          const Spacer(),
          // 音乐入口在搜索框右侧、刷新/主题旁（lei 红笔位置）。
          BarButton(
            icon: Icons.music_note,
            tooltip: tr('音乐'),
            onPressed: _openMusic,
          ),
          BarButton(
            icon: Icons.refresh_rounded,
            tooltip: tr('刷新'),
            // 加载中保持可用（空操作）：disabled 会让遥控焦点
            // 被 unfocus 且加载完不恢复。
            onPressed: _loading ? () {} : _refreshAll,
          ),
          BarButton(
            icon: Icons.palette_outlined,
            tooltip: tr('主题'),
            // 直达外观界面，无左侧设置栏。
            onPressed: () => openAppearanceSettings(context, widget.store),
          ),
          if (showClock) const _TelevisionClock(),
        ],
      ),
    );
  }

  Widget _categoryRow() {
    final sections = _feed?.sections ?? const <DiscoverSection>[];
    if (sections.isEmpty) {
      return SizedBox(
        height: 44,
        child: Row(
          spacing: 12,
          children: [
            if (_loading) ...[
              const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              Text(tr('正在加载')),
            ] else ...[
              Text(
                _loadFailed ? tr('发现内容加载失败') : tr('暂无发现分类'),
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              FocusRing(
                radius: 20,
                child: TextButton.icon(
                  onPressed: () => _loadFeed(force: true),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: Text(tr('重试')),
                ),
              ),
            ],
          ],
        ),
      );
    }
    return SizedBox(
      // 芯片 46 高，上下各留 7 焦点环位，放大+焦点环不被裁。
      height: 60,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        // 末芯片右留环位；首芯片左有页面内边距。
        padding: const EdgeInsets.only(right: 12),
        child: Row(
          spacing: 10,
          children: [
            for (final (index, section) in sections.indexed)
              _TelevisionCategoryChip(
                title: section.title,
                selected: index == _sectionIndex,
                // 点按（确认键）进二级分类界面；焦点横移只
                // 移焦点环，不换右列/底排固定今日剧集。
                onTap: () => _openCategory(index),
              ),
          ],
        ),
      ),
    );
  }

  /// 右列：固定「今日剧集」横版封面纵滑，只显封面不显剧名
  /// （无顶部小标签；内容仍固定今日剧集、不随分类变）。
  Widget _rightPosters(List<DiscoverItem> items, double width) {
    if (items.isEmpty) return _posterPlaceholder();
    // 竖版封面纵排；超出下沿的封面用白光渐变蒙版柔和收尾，
    // 不生硬切断。封面宽收至 168 内且左右各留 12 焦点环位
    // （纵滑视口会裁环），右列居中，封面外直接是背景图。
    final coverWidth = (width - 24).clamp(0.0, 168.0);
    return Stack(
      children: [
        SingleChildScrollView(
          key: const ValueKey('tv-home-right-today'),
          clipBehavior: Clip.none,
          // 首封面上留环位，左右环位与 coverWidth 预留一致。
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          child: Column(
            spacing: 14,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (final item in items)
                _TelevisionPosterCard(
                  item: item,
                  width: coverWidth,
                  coverOnly: true,
                  onTap: () => _openGlobalSearch(item.title),
                ),
            ],
          ),
        ),
        // 白光蒙版与封面同宽同居中贴合，不超出封面左右边缘。
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: 72,
          child: IgnorePointer(
            child: Center(
              child: SizedBox(
                width: coverWidth,
                height: 72,
                child: const _WhiteGlowFade(vertical: true),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 底排：固定「今日剧集」横版封面横滑，只显封面不显剧名；
  /// 整宽铺在左列按钮/直播/右列封面下方，与任何按钮不重合；
  /// 上移按横坐标回左列按钮、直播或右列封面。
  Widget _bottomPosters(List<DiscoverItem> items) {
    // 竖版封面横排；超出右沿用白光渐变蒙版柔和收尾。蒙版
    // 高与封面贴合、贴在本区右端（即屏幕右边缘，见 build
    // 的 OverflowBox 延展），封面外直接是背景图。
    return Stack(
      children: [
        SingleChildScrollView(
          key: const ValueKey('tv-home-bottom-today'),
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          // 上下焦点环位；右端封面可滑入蒙版下至屏边。
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            spacing: 14,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final item in items)
                _TelevisionPosterCard(
                  item: item,
                  width: _tvBottomCoverWidth,
                  coverOnly: true,
                  onTap: () => _openGlobalSearch(item.title),
                ),
            ],
          ),
        ),
        const Positioned(
          // 与封面同高（上下各让 12 环位），右贴屏幕边缘。
          top: 12,
          bottom: 12,
          right: 0,
          width: 96,
          child: IgnorePointer(child: _WhiteGlowFade(vertical: false)),
        ),
      ],
    );
  }

  Widget _posterPlaceholder() {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Icon(
        Icons.movie_creation_outlined,
        size: 40,
        color: colors.onSurfaceVariant.withValues(alpha: 0.5),
      ),
    );
  }

  Widget _liveButton() {
    final colors = Theme.of(context).colorScheme;
    final subtitle = !_canBrowse
        ? tr('当前用户没有浏览权限')
        : _hasLiveSource
        ? [
            if (_liveChannelName.isNotEmpty) _liveChannelName,
            if (_liveSourceName.isNotEmpty) _liveSourceName,
            tr('点击观看直播'),
          ].join(' · ')
        : tr('点击添加直播源');
    return Semantics(
      button: true,
      label: tr('直播'),
      child: FocusRing(
        radius: 32,
        scale: 1.02,
        child: Material(
          color: colors.surfaceContainerHighest,
          // 无边框：封面边缘外直接是背景图。
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(32),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('tv-home-live'),
            // 主页唯一 autofocus：开机焦点落中间直播按钮。
            autofocus: true,
            onTap: _openLive,
            child: Stack(
              fit: StackFit.expand,
              children: [
                // 封面固定蓝紫渐变 TV 直播频道样式，不随抽帧变。
                _televisionGraphic(colors),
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
                  bottom: 16,
                  child: Text(
                    subtitle,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xE6FFFFFF),
                      fontSize: 14,
                      shadows: [
                        Shadow(color: Color(0x66000000), blurRadius: 8),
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

  /// 直播按钮固定封面：蓝紫渐变光晕底 + 白色圆角 TV 牌 +
  /// 「直播频道」，如图样式，不随直播源/抽帧变化。
  Widget _televisionGraphic(ColorScheme colors) => DecoratedBox(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF2B6CB0), Color(0xFF5B5BD6), Color(0xFF9B4DCA)],
        stops: [0, 0.55, 1],
      ),
    ),
    child: Stack(
      fit: StackFit.expand,
      children: [
        // 柔和光晕团，避免纯渐变生硬。
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(-0.6, -0.7),
              radius: 1.1,
              colors: [Color(0x66BFE3FF), Color(0x00000000)],
            ),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0.75, 0.8),
              radius: 1.0,
              colors: [Color(0x55FF9DE2), Color(0x00000000)],
            ),
          ),
        ),
        Center(
          // 矮屏上区不足图形高时等比缩小，不溢出。
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 104,
                height: 88,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: const Color(0xFFF4FBFF),
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x55000000),
                      blurRadius: 24,
                      offset: Offset(0, 10),
                    ),
                  ],
                ),
                child: const Text(
                  'TV',
                  style: TextStyle(
                    fontSize: 44,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1,
                    color: Color(0xFF1B9BD8),
                    height: 1,
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                tr('直播频道'),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 4,
                  shadows: [Shadow(color: Color(0x66000000), blurRadius: 10)],
                ),
              ),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _leftColumn() {
    final entries = <(IconData, String, VoidCallback, bool)>[
      (Icons.explore_outlined, tr('点播'), _openExplore, _canBrowse),
      (Icons.bookmark_border_rounded, tr('收藏'), _openFollow, true),
      (
        Icons.history_rounded,
        tr('历史记录'),
        () => _push(HistoryPage(store: widget.store)),
        true,
      ),
      (Icons.person_outline_rounded, tr('我的'), _openMine, true),
      (
        Icons.music_note,
        tr('音乐'),
        () => _openMusic(),
        _canBrowse,
      ),
    ];
    // 按分辨率自适应填满左列：宽随 leftWidth 拉满，高由五
    // 按钮均分上区可用高（与直播同高），字号/图标随按钮高
    // 放大。非滚动列焦点环不被视口裁切，左右环落在页面
    // 内边距/列间距内显示完全。矮屏可用高不足五按钮最小
    // 高时纵滑兜底（四周留环位），不溢出报错。
    return LayoutBuilder(
      builder: (context, box) {
        const spacing = 10.0;
        final minTotal =
            _tvChipHeight * entries.length + spacing * (entries.length - 1);
        if (!box.maxHeight.isFinite || box.maxHeight < minTotal) {
          return SingleChildScrollView(
            clipBehavior: Clip.none,
            padding: const EdgeInsets.all(12),
            child: Column(
              spacing: spacing,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (icon, label, onTap, enabled) in entries)
                  _leftEntry(icon, label, onTap, enabled, _tvChipHeight),
              ],
            ),
          );
        }
        final buttonHeight =
            (box.maxHeight - spacing * (entries.length - 1)) / entries.length;
        return Column(
          spacing: spacing,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (icon, label, onTap, enabled) in entries)
              Expanded(
                child: _leftEntry(icon, label, onTap, enabled, buttonHeight),
              ),
          ],
        );
      },
    );
  }

  /// 左列胶囊按钮：胶囊气泡样式，高由左列均分传入，字号/
  /// 图标随高自适应（最小与分类芯片一致）；无图标圆圈、无
  /// 箭头，气泡外直接是背景图。横向内边距 18，窄宽时
  /// 「历史记录」+图标不被省略号截断。
  Widget _leftEntry(
    IconData icon,
    String label,
    VoidCallback onTap,
    bool enabled,
    double height,
  ) {
    final colors = Theme.of(context).colorScheme;
    final fontSize = (height * 0.34).clamp(_tvChipFontSize, 28.0);
    final iconSize = (height * 0.42).clamp(20.0, 34.0);
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: FocusRing(
        radius: 999,
        scale: 1.05,
        child: Container(
          decoration: _bubbleDecoration(context, radius: 999),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: ValueKey('tv-home-entry-$label'),
              onTap: onTap,
              child: Container(
                height: height,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                alignment: Alignment.center,
                child: Row(
                  spacing: 10,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, size: iconSize, color: colors.onSurfaceVariant),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: fontSize,
                          fontWeight: FontWeight.w700,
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


/// 左上角「映果」艺术字：纯排版自绘——主题色渐变填充 + 宽字距
/// + 细描边 + 柔和投影，下方一道渐变弧线收尾。不用任何第三方
/// 字体/商标素材，字形仍是系统字体、保持可读；英文界面
/// （Yingguo）自动缩小字号收字距，不挤顶行。
class _YingguoWordmark extends StatelessWidget {
  const _YingguoWordmark();

  @override
  Widget build(BuildContext context) {
    final text = tr('映果');
    final compact = text.length > 2;
    final style = TextStyle(
      fontSize: compact ? 23 : 30,
      fontWeight: FontWeight.w900,
      letterSpacing: compact ? 1.5 : 7,
      height: 1.1,
    );
    // 黑色艺术字：纯黑渐变（深黑到炭黑），不用主题色。
    const gradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFF000000), Color(0xFF2B2B2B)],
    );
    return Semantics(
      label: text,
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                // 描边层：同字形描一圈半透明轮廓，托住渐变字。
                Text(
                  text,
                  style: style.copyWith(
                    foreground: Paint()
                      ..style = PaintingStyle.stroke
                      ..strokeWidth = 1.1
                      ..color = const Color(0xFF000000).withValues(alpha: 0.18),
                  ),
                ),
                ShaderMask(
                  shaderCallback: (bounds) => gradient.createShader(bounds),
                  blendMode: BlendMode.srcIn,
                  child: Text(
                    text,
                    style: style.copyWith(
                      color: Colors.white,
                      shadows: const [
                        Shadow(
                          color: Color(0x33000000),
                          blurRadius: 8,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            // 收尾弧线：与字同渐变的自绘细弧，宽随字宽。
            CustomPaint(
              size: Size(compact ? 96 : 74, 5),
              painter: _WordmarkArcPainter(gradient),
            ),
          ],
        ),
      ),
    );
  }
}

/// 艺术字下方渐变弧线（自绘，无素材）。
class _WordmarkArcPainter extends CustomPainter {
  const _WordmarkArcPainter(this.gradient);

  final LinearGradient gradient;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final path = Path()
      ..moveTo(1, size.height - 1.5)
      ..quadraticBezierTo(
        size.width / 2,
        -size.height * 0.6,
        size.width - 1,
        size.height - 1.5,
      );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round
        ..shader = gradient.createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_WordmarkArcPainter oldDelegate) =>
      oldDelegate.gradient != gradient;
}

/// 分类胶囊气泡芯片：主页与二级分类页共用。点按才动作，
/// 焦点横移不切换内容（右列/底排固定今日剧集）。
class _TelevisionCategoryChip extends StatelessWidget {
  const _TelevisionCategoryChip({
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: 999,
      scale: 1.05,
      child: Container(
        decoration: _bubbleDecoration(
          context,
          radius: 999,
          color: selected ? colors.primaryContainer : null,
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('tv-home-category-$title'),
            onTap: onTap,
            child: Container(
              height: _tvChipHeight,
              padding: const EdgeInsets.symmetric(horizontal: 22),
              alignment: Alignment.center,
              child: Text(
                tr(title),
                style: TextStyle(
                  fontSize: _tvChipFontSize,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? colors.onPrimaryContainer
                      : colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 白光蒙版（封面收尾，与选择框无关）：封面超出屏幕/重叠处以白色光晕渐变柔和收尾，
/// 不生硬切断。[vertical] 时自下而上淡出，否则自右向左。
///
/// 主渐变之外两侧再羽化（ShaderMask dstIn 横向/纵向淡入淡出）：
/// 只做一维渐变的矩形蒙版两侧 alpha 突变是两条直边，压在
/// 焦点封面上更明显；两侧同为白光羽化后无直边，焦点框
/// 两侧也不被整片白雾盖住。
class _WhiteGlowFade extends StatelessWidget {
  const _WhiteGlowFade({required this.vertical});

  final bool vertical;

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) => LinearGradient(
        begin: vertical ? Alignment.centerLeft : Alignment.topCenter,
        end: vertical ? Alignment.centerRight : Alignment.bottomCenter,
        colors: const [
          Color(0x00FFFFFF),
          Color(0xFFFFFFFF),
          Color(0xFFFFFFFF),
          Color(0x00FFFFFF),
        ],
        stops: const [0, 0.18, 0.82, 1],
      ).createShader(bounds),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: vertical ? Alignment.topCenter : Alignment.centerLeft,
            end: vertical ? Alignment.bottomCenter : Alignment.centerRight,
            colors: const [
              Color(0x00FFFFFF),
              Color(0x40FFFFFF),
              Color(0xB3FFFFFF),
            ],
            stops: const [0, 0.55, 1],
          ),
        ),
      ),
    );
  }
}

/// 海报卡：封面后无白色背景、封面外无黑边框（焦点环随主题色
/// + 放大）。[coverOnly] 时（主页右列/底排）只显竖版 3:4
/// 封面；分类页封面下片名/年份居中。
class _TelevisionPosterCard extends StatelessWidget {
  const _TelevisionPosterCard({
    required this.item,
    required this.onTap,
    this.width,
    this.autofocus = false,
    this.coverOnly = false,
  });

  final DiscoverItem item;
  final VoidCallback onTap;

  /// 定宽（主页右列/底排）；null 时撑满网格格宽（二级页）。
  final double? width;
  final bool autofocus;
  final bool coverOnly;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, box) {
        final cardWidth = width ?? box.maxWidth;
        final cover = ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: AspectRatio(
            aspectRatio: 3 / 4,
            child: Stack(
              fit: StackFit.expand,
              children: [
                _TelevisionCover(item: item),
                if (!coverOnly && item.rating > 0)
                  Positioned(
                    left: 6,
                    bottom: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xCC000000),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        item.ratingLabel,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
        return SizedBox(
          width: cardWidth,
          child: Semantics(
            button: true,
            label: item.title,
            child: FocusRing(
              radius: 18,
              scale: 1.05,
              // 焦点环随主题色（FocusOutline 电视统一 primary）。
              child: Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(18),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: ValueKey('tv-home-poster-${item.id}'),
                  autofocus: autofocus,
                  onTap: onTap,
                  child: coverOnly
                      ? cover
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            cover,
                            const SizedBox(height: 6),
                            Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              [
                                if (item.year.isNotEmpty) item.year,
                                if (item.rating > 0) item.ratingLabel,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _TelevisionCover extends StatelessWidget {
  const _TelevisionCover({
    required this.item,
    this.alignment = Alignment.center,
  });

  final DiscoverItem item;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.movie_creation_outlined,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
    if (item.cover.isEmpty) return placeholder;
    // 与发现页同口径：封面图床可裸直连，带浏览器 UA + Referer。
    return Image.network(
      item.cover,
      fit: BoxFit.cover,
      alignment: alignment,
      gaplessPlayback: true,
      cacheWidth: 360,
      headers: {
        'User-Agent':
            'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
            'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
            'Mobile/15E148 Safari/604.1',
        if (item.referer.isNotEmpty) 'Referer': item.referer,
        'Accept': 'image/webp,image/jpeg,image/png,image/gif,*/*;q=0.5',
      },
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          frame == null && !wasSynchronouslyLoaded ? placeholder : child,
      errorBuilder: (_, _, _) => placeholder,
    );
  }
}

/// 二级分类视频界面：顶行无整条背景、无返回按钮（遥控返回
/// 仍走系统返回），分类名+条数与日期时间各自胶囊气泡；分类
/// 芯片行（点按在页内切换分类）、海报网格（四周留焦点环位，
/// 首张封面焦点框显示完全）。点海报走全局搜索找播放源。
class _TelevisionCategoryPage extends StatefulWidget {
  const _TelevisionCategoryPage({
    required this.sections,
    required this.initialIndex,
    required this.onOpenItem,
  });

  final List<DiscoverSection> sections;
  final int initialIndex;
  final ValueChanged<DiscoverItem> onOpenItem;

  @override
  State<_TelevisionCategoryPage> createState() =>
      _TelevisionCategoryPageState();
}

class _TelevisionCategoryPageState extends State<_TelevisionCategoryPage> {
  late var _index = widget.initialIndex.clamp(0, widget.sections.length - 1);
  var _entered = false;

  DiscoverSection get _section => widget.sections[_index];

  @override
  void initState() {
    super.initState();
    // 首帧后关掉首张海报 autofocus：页内切分类时焦点留在芯片，
    // 不被新网格首项抢走。
    WidgetsBinding.instance.addPostFrameCallback((_) => _entered = true);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final section = _section;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(36, 12, 36, 20),
          child: Column(
            spacing: 14,
            children: [
              SizedBox(
                height: 64,
                child: Row(
                  spacing: 14,
                  children: [
                    Container(
                      height: 56,
                      padding: const EdgeInsets.symmetric(horizontal: 22),
                      alignment: Alignment.center,
                      decoration: _bubbleDecoration(context, radius: 999),
                      child: Row(
                        spacing: 10,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            tr(section.title),
                            style: TextStyle(
                              fontSize: 26,
                              fontWeight: FontWeight.w800,
                              color: colors.onSurface,
                              height: 1.1,
                            ),
                          ),
                          Text(
                            '${section.items.length}',
                            style: TextStyle(
                              fontSize: 15,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    const _TelevisionClock(),
                  ],
                ),
              ),
              SizedBox(
                height: 60,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  clipBehavior: Clip.none,
                  padding: const EdgeInsets.only(right: 12),
                  child: Row(
                    spacing: 10,
                    children: [
                      for (final (index, item) in widget.sections.indexed)
                        _TelevisionCategoryChip(
                          title: item.title,
                          selected: index == _index,
                          onTap: () => setState(() => _index = index),
                        ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: GridView.builder(
                  key: ValueKey('tv-category-grid-${section.title}'),
                  clipBehavior: Clip.none,
                  // 四周留 12 焦点环位：首行首列封面放大+焦点环
                  // 不被网格视口裁切，显示完全。
                  padding: const EdgeInsets.all(12),
                  gridDelegate:
                      const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 196,
                        mainAxisSpacing: 18,
                        crossAxisSpacing: 18,
                        childAspectRatio: 0.58,
                      ),
                  itemCount: section.items.length,
                  itemBuilder: (context, index) {
                    final item = section.items[index];
                    return _TelevisionPosterCard(
                      item: item,
                      autofocus: index == 0 && !_entered,
                      onTap: () => widget.onOpenItem(item),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 顶行右侧日期时间胶囊气泡：系统时区（DateTime.now 本地
/// 时间）、每秒刷新。独立小部件自带定时器，避免每秒重建
/// 整个主页海报。主页与二级分类页共用。
class _TelevisionClock extends StatefulWidget {
  const _TelevisionClock();

  @override
  State<_TelevisionClock> createState() => _TelevisionClockState();
}

class _TelevisionClockState extends State<_TelevisionClock> {
  Timer? _timer;
  var _now = DateTime.now();

  void _syncTimer(bool current) {
    if (!current) {
      // 被详情/播放页盖住时停表：主页常驻栈底，整场播放期间
      // 不再每秒醒来重建时钟。isCurrent 变化会触发 build，
      // 回到主页时在这里重启并立即刷新时间。
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (_timer != null) return;
    _now = DateTime.now();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _syncTimer(ModalRoute.isCurrentOf(context) ?? true);
    final colors = Theme.of(context).colorScheme;
    final (date, time) = formatTelevisionClock(_now);
    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      alignment: Alignment.center,
      decoration: _bubbleDecoration(context, radius: 999),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            time,
            style: const TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              height: 1.1,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
          Text(
            date,
            style: TextStyle(
              fontSize: 12,
              color: colors.onSurfaceVariant,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

/// (日期行, 时间行)：日期含星期与系统时区名，时间到秒。
(String, String) formatTelevisionClock(DateTime now) {
  String two(int value) => value.toString().padLeft(2, '0');
  const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  final zone = now.timeZoneName.trim();
  final date = [
    '${now.year}-${two(now.month)}-${two(now.day)}',
    tr(weekdays[now.weekday - 1]),
    if (zone.isNotEmpty) zone,
  ].join(' ');
  final time = '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
  return (date, time);
}
