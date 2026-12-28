import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new_min_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min_gpl/return_code.dart';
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
import '../reader/bookshelf_page.dart';
import '../search/global_search_page.dart';
import '../settings/settings_page.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import '../widgets/notice_bar.dart';
import '../widgets/search_field.dart';
import 'app_shell.dart' show openPage;

/// 电视唯一一级界面（2.1/2.2）：顶行上移、向两边延展成一整条
/// 胶囊气泡（自绘渐变艺术字「映果」/胶囊气泡搜索框/刷新/主题/
/// 日期时间），分类行胶囊气泡、点按进二级分类视频界面（焦点
/// 横移不换内容），左列胶囊按钮（点播/收藏/历史记录/我的/书架，
/// 与分类按钮同高同字号、顶部对齐成簇，全部推二级页），中间
/// 直播左右收窄，右列与底部海报固定「今日剧集」不随分类变、
/// 只显横版 16:9 封面不显剧名；底排封面整宽铺在左列按钮与
/// 右列封面下方，不与任何按钮重合。主题按钮直达外观界面、无
/// 左侧设置栏。整页（及 iptv 页电视形态）统一胶囊气泡：大圆角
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
  final leftWidth = (width * 0.14).clamp(132.0 * squeeze, 220.0);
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

/// 分类胶囊与左列按钮共用尺寸：同高、同字号、同胶囊样式
/// （搜索框亦同高，顶行与分类行节奏一致）。
const _tvChipHeight = 46.0;
const _tvChipFontSize = 16.0;

/// 底排横版封面卡定宽；高 = 内边距 6*2 + (宽-12)*9/16。
const _tvBottomCoverWidth = 232.0;
const _tvBottomCoverHeight = 136.0;

/// 胶囊气泡面：毛玻璃半透明底（背景图开启时透出）+ 细边框
/// + 柔和投影。电视主页顶行/分类/海报/左列按钮统一用它。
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
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.10),
        blurRadius: 18,
        offset: const Offset(0, 6),
      ),
    ],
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

  Timer? _liveTimer;
  Uint8List? _liveFrame;
  var _hasLiveSource = false;
  var _liveChannelName = '';
  var _liveSourceName = '';
  var _liveExtracting = false;
  int? _ffmpegSessionId;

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
    _liveTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => unawaited(_refreshLiveFrame()),
    );
  }

  @override
  void dispose() {
    _liveTimer?.cancel();
    final session = _ffmpegSessionId;
    if (session != null) unawaited(FFmpegKit.cancel(session));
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
          _liveFrame = null;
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
      final frame = await _extractFrame(channel);
      if (!mounted || frame == null) return;
      setState(() => _liveFrame = frame);
    } catch (_) {
      // 抽帧失败保留电视图/上一帧，下分钟再试。
    } finally {
      _liveExtracting = false;
    }
  }

  /// FFmpeg 抽一帧。只支持 http(s) 直播地址（hls/flv 等容器
  /// 由 ffmpeg 识别）；rtmp/rtsp/udp、DRM/加密、需登录或防盗链
  /// 拦截的源会失败，调用方保留电视图。超时 15 秒取消会话，
  /// 不影响正在进行的下载转码（按会话 id 取消）。
  Future<Uint8List?> _extractFrame(LiveChannel channel) async {
    final url = channel.urls.first;
    final scheme = Uri.tryParse(url)?.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    final headers = <String, String>{
      if (!channel.headers.keys.any(
        (key) => key.toLowerCase() == 'user-agent',
      ))
        'User-Agent':
            'Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) '
            'AppleWebKit/537.36 (KHTML, like Gecko) '
            'SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36',
      ...channel.headers,
    };
    String clean(String value) =>
        value.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
    final headerText = [
      for (final entry in headers.entries)
        if (clean(entry.key).isNotEmpty && clean(entry.value).isNotEmpty)
          '${clean(entry.key)}: ${clean(entry.value)}',
    ].join('\r\n');
    final directory = await Directory.systemTemp.createTemp('yingguo-live-');
    try {
      final output = File('${directory.path}/frame.jpg');
      final finished = Completer<bool>();
      final session = await FFmpegKit.executeWithArgumentsAsync(
        [
          '-hide_banner',
          '-loglevel',
          'error',
          '-nostdin',
          '-y',
          '-protocol_whitelist',
          'file,http,https,tcp,tls,crypto,data,hls',
          '-rw_timeout',
          '8000000',
          if (headerText.isNotEmpty) ...['-headers', '$headerText\r\n'],
          '-i',
          url,
          '-frames:v',
          '1',
          '-an',
          '-vf',
          'scale=640:-2',
          '-q:v',
          '5',
          output.path,
        ],
        (result) async {
          if (finished.isCompleted) return;
          try {
            finished.complete(
              ReturnCode.isSuccess(await result.getReturnCode()),
            );
          } catch (_) {
            if (!finished.isCompleted) finished.complete(false);
          }
        },
        null,
        null,
      );
      _ffmpegSessionId = session.getSessionId();
      final success = await finished.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          unawaited(FFmpegKit.cancel(session.getSessionId()));
          return false;
        },
      );
      _ffmpegSessionId = null;
      if (!success || !await output.exists()) return null;
      final bytes = await output.readAsBytes();
      return bytes.isEmpty ? null : bytes;
    } finally {
      _ffmpegSessionId = null;
      try {
        await directory.delete(recursive: true);
      } catch (_) {}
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
                  _topRow(layout.searchWidth),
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
                              // 左列五按钮与分类同高、顶部对齐
                              // 成簇；簇下方留空，底排封面整宽
                              // 铺在其下方，不与我的/书架重合，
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
                        if (bottomItems.isNotEmpty)
                          SizedBox(
                            height: _tvBottomCoverHeight,
                            child: _bottomPosters(bottomItems),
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

  /// 顶行整条胶囊气泡：映果靠左、缩小定宽的胶囊搜索框居中
  /// 偏左、刷新/主题/时钟靠右，两端留白对称协调。
  Widget _topRow(double searchWidth) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      height: 64,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      decoration: _bubbleDecoration(context, radius: 999),
      child: Row(
        spacing: 14,
        children: [
          const _YingguoWordmark(),
          const Spacer(),
          SizedBox(
            width: searchWidth,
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
          const _TelevisionClock(),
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
      height: 48,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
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
    return SingleChildScrollView(
      key: const ValueKey('tv-home-right-today'),
      clipBehavior: Clip.none,
      child: Column(
        spacing: 14,
        children: [
          for (final item in items)
            _TelevisionPosterCard(
              item: item,
              width: width,
              coverOnly: true,
              onTap: () => _openGlobalSearch(item.title),
            ),
        ],
      ),
    );
  }

  /// 底排：固定「今日剧集」横版封面横滑，只显封面不显剧名；
  /// 整宽铺在左列按钮/直播/右列封面下方，与任何按钮不重合；
  /// 上移按横坐标回左列按钮、直播或右列封面。
  Widget _bottomPosters(List<DiscoverItem> items) {
    return SingleChildScrollView(
      key: const ValueKey('tv-home-bottom-today'),
      scrollDirection: Axis.horizontal,
      clipBehavior: Clip.none,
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
    final frame = _liveFrame;
    final title = !_canBrowse
        ? tr('直播')
        : _hasLiveSource
        ? (_liveChannelName.isEmpty ? tr('直播') : _liveChannelName)
        : tr('还没有直播源');
    final subtitle = !_canBrowse
        ? tr('当前用户没有浏览权限')
        : _hasLiveSource
        ? [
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
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(32),
            side: BorderSide(
              color: colors.outlineVariant.withValues(alpha: 0.55),
            ),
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
                if (frame != null)
                  Image.memory(
                    frame,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => _televisionGraphic(colors),
                  )
                else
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
                  top: 18,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xCC000000),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 6,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            color: Color(0xFFFF5252),
                            shape: BoxShape.circle,
                          ),
                        ),
                        Text(
                          tr('直播'),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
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
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          shadows: [
                            Shadow(color: Color(0x99000000), blurRadius: 10),
                          ],
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xE6FFFFFF),
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 无源/抽帧失败时的电视图：渐变底 + 大电视图标。
  Widget _televisionGraphic(ColorScheme colors) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [colors.primaryContainer, colors.surfaceContainerHighest],
      ),
    ),
    child: Center(
      child: Icon(
        Icons.live_tv_rounded,
        size: 120,
        color: colors.onPrimaryContainer.withValues(alpha: 0.75),
      ),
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
        Icons.menu_book_outlined,
        tr('书架'),
        () => _push(BookshelfPage(store: widget.store)),
        true,
      ),
    ];
    // 与分类按钮同高同字号后不再撑满整列：顶部对齐成簇，
    // 簇下留空给整宽底排封面，焦点下移直达底排。矮屏
    // （簇高 270 超过上区）时纵滑兜底，不溢出报错。
    return SingleChildScrollView(
      clipBehavior: Clip.none,
      child: Column(
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (icon, label, onTap, enabled) in entries)
            _leftEntry(icon, label, onTap, enabled),
        ],
      ),
    );
  }

  /// 左列胶囊按钮：与分类芯片同高（46）、同字号（16）、同
  /// 胶囊气泡样式，仅多一个小图标；无图标圆圈、无箭头。
  /// 横向内边距 18（分类 22）：左列略窄于原右列，窄宽时
  /// 「历史记录」+图标不被省略号截断。
  Widget _leftEntry(
    IconData icon,
    String label,
    VoidCallback onTap,
    bool enabled,
  ) {
    final colors = Theme.of(context).colorScheme;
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
                height: _tvChipHeight,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                child: Row(
                  spacing: 10,
                  children: [
                    Icon(icon, size: 20, color: colors.onSurfaceVariant),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: _tvChipFontSize,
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
    final colors = Theme.of(context).colorScheme;
    final text = tr('映果');
    final compact = text.length > 2;
    final style = TextStyle(
      fontSize: compact ? 23 : 30,
      fontWeight: FontWeight.w900,
      letterSpacing: compact ? 1.5 : 7,
      height: 1.1,
    );
    final gradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [colors.primary, colors.tertiary],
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
                      ..color = colors.onSurface.withValues(alpha: 0.28),
                  ),
                ),
                ShaderMask(
                  shaderCallback: (bounds) => gradient.createShader(bounds),
                  blendMode: BlendMode.srcIn,
                  child: Text(
                    text,
                    style: style.copyWith(
                      color: Colors.white,
                      shadows: [
                        Shadow(
                          color: colors.primary.withValues(alpha: 0.35),
                          blurRadius: 10,
                          offset: const Offset(0, 2),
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

/// 海报气泡卡：整卡胶囊气泡底，封面内嵌大圆角，标题/评分在下。
/// [coverOnly] 时（主页右列/底排）只显横版 16:9 封面：无剧名、
/// 无年份、无评分角标，剧名只作无障碍标签。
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
        if (coverOnly) {
          return SizedBox(
            width: cardWidth,
            child: Semantics(
              button: true,
              label: item.title,
              child: FocusRing(
                radius: 22,
                scale: 1.05,
                child: Container(
                  decoration: _bubbleDecoration(context, radius: 22),
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(22),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: ValueKey('tv-home-poster-${item.id}'),
                      autofocus: autofocus,
                      onTap: onTap,
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: AspectRatio(
                            aspectRatio: 16 / 9,
                            child: _TelevisionCover(
                              item: item,
                              // 竖版海报裁横版：取景偏上，保人脸/
                              // 主视觉，不只剩中段。
                              alignment: const Alignment(0, -0.35),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        }
        final coverWidth = cardWidth - 16;
        return SizedBox(
          width: cardWidth,
          child: FocusRing(
            radius: 26,
            scale: 1.05,
            child: Container(
              decoration: _bubbleDecoration(context, radius: 26),
              child: Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(26),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: ValueKey('tv-home-poster-${item.id}'),
                  autofocus: autofocus,
                  onTap: onTap,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(19),
                          child: SizedBox(
                            width: coverWidth,
                            height: coverWidth * 4 / 3,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                _TelevisionCover(item: item),
                                if (item.rating > 0)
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
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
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
                        ),
                        const SizedBox(height: 6),
                        Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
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

/// 二级分类视频界面：顶行胶囊（返回 + 分类名 + 条数）、分类
/// 芯片行（点按在页内切换分类）、海报气泡网格。点海报走
/// 全局搜索找播放源（与主页/发现页同口径）。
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
              Container(
                height: 64,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: _bubbleDecoration(context, radius: 999),
                child: Row(
                  spacing: 14,
                  children: [
                    BarButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: tr('返回'),
                      onPressed: () => Navigator.maybePop(context),
                    ),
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
                    const Spacer(),
                    const _TelevisionClock(),
                  ],
                ),
              ),
              SizedBox(
                height: 48,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  clipBehavior: Clip.none,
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
                  padding: const EdgeInsets.only(bottom: 8),
                  gridDelegate:
                      const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 196,
                        mainAxisSpacing: 14,
                        crossAxisSpacing: 14,
                        childAspectRatio: 0.63,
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

/// 顶行右侧日期时间：系统时区（DateTime.now 本地时间）、每秒刷新。
/// 独立小部件自带定时器，避免每秒重建整个主页海报。
class _TelevisionClock extends StatefulWidget {
  const _TelevisionClock();

  @override
  State<_TelevisionClock> createState() => _TelevisionClockState();
}

class _TelevisionClockState extends State<_TelevisionClock> {
  Timer? _timer;
  var _now = DateTime.now();

  @override
  void initState() {
    super.initState();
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
    final colors = Theme.of(context).colorScheme;
    final (date, time) = formatTelevisionClock(_now);
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.end,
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
