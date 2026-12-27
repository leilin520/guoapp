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
import '../app_scope.dart';
import '../explore/explore_page.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';
import '../mine/mine_page.dart';
import '../reader/bookshelf_page.dart';
import '../search/global_search_page.dart';
import '../settings/settings_page.dart';
import '../settings/settings_sections.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/notice_bar.dart';
import '../widgets/search_field.dart';
import 'app_shell.dart' show openPage;

/// 电视唯一一级界面：顶行（映果/横版搜索框/刷新/主题/日期时间）、
/// 发现分类行、左列与底部当前分类海报、中间大直播按钮、右列
/// 图标入口（点播/收藏/历史记录/我的/书架，全部推二级页）。
/// 手机/平板不走这里，仍是原胶囊底栏标签页。
///
/// 直播按钮封面：有直播源时每分钟从首个直播源的第一个频道
/// 抽一帧画面（FFmpegKit），失败保留电视图/上一帧；无源只显
/// 电视图。点按走 [onOpenLive]（openLivePlayer 续播/引导添加）。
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

  DiscoverSection? get _section {
    final sections = _feed?.sections ?? const <DiscoverSection>[];
    if (sections.isEmpty) return null;
    return sections[_sectionIndex.clamp(0, sections.length - 1)];
  }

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
    final keepTitle = _section?.title;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final feed = await loadDiscoverFeed(force: force);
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
    final section = _section;
    final items = section?.items ?? const <DiscoverItem>[];
    final leftItems = items.take(4).toList();
    final bottomItems = items.skip(4).toList();
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            televisionInset,
            24,
            televisionInset,
            24,
          ),
          child: Column(
            spacing: 14,
            children: [
              _topRow(),
              _categoryRow(),
              Expanded(
                child: Row(
                  spacing: 16,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Column(
                        spacing: 14,
                        children: [
                          Expanded(
                            child: Row(
                              spacing: 16,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SizedBox(
                                  width: 128,
                                  child: _leftPosters(section, leftItems),
                                ),
                                Expanded(child: _liveButton()),
                              ],
                            ),
                          ),
                          if (bottomItems.isNotEmpty)
                            SizedBox(
                              height: 176,
                              child: _bottomPosters(section, bottomItems),
                            ),
                        ],
                      ),
                    ),
                    SizedBox(width: 104, child: _rightColumn()),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _topRow() {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      height: 52,
      child: Row(
        spacing: 14,
        children: [
          Text(
            tr('映果'),
            style: TextStyle(
              fontSize: 30,
              fontWeight: FontWeight.w800,
              color: colors.onSurface,
              height: 1.1,
            ),
          ),
          Expanded(
            child: SearchField(
              hint: tr('在所有站源中搜索'),
              controller: _search,
              height: 48,
              onSubmitted: _openGlobalSearch,
              letterKeyboard: widget.store.televisionKeyboard,
            ),
          ),
          BarButton(
            icon: Icons.refresh_rounded,
            tooltip: tr('刷新'),
            onPressed: _loading ? null : _refreshAll,
          ),
          BarButton(
            icon: Icons.palette_outlined,
            tooltip: tr('主题'),
            onPressed: () => openSettings(
              context,
              widget.store,
              initialGroup: SettingsGroup.appearance,
            ),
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
      height: 44,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        child: Row(
          spacing: 10,
          children: [
            for (final (index, section) in sections.indexed)
              _categoryChip(index, section.title),
          ],
        ),
      ),
    );
  }

  Widget _categoryChip(int index, String title) {
    final colors = Theme.of(context).colorScheme;
    final selected = index == _sectionIndex;
    void select() {
      if (_sectionIndex != index) setState(() => _sectionIndex = index);
    }

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      // 焦点横移即切换分类（电视惯例），确认键点选同样切换。
      onFocusChange: (focused) {
        if (focused) select();
      },
      child: FocusRing(
        radius: 22,
        scale: 1.05,
        child: Material(
          color: selected
              ? colors.primaryContainer
              : colors.surfaceContainer.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(22),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('tv-home-category-$title'),
            onTap: select,
            child: Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              alignment: Alignment.center,
              child: Text(
                tr(title),
                style: TextStyle(
                  fontSize: 16,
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

  Widget _leftPosters(DiscoverSection? section, List<DiscoverItem> items) {
    if (items.isEmpty) return _posterPlaceholder();
    return SingleChildScrollView(
      key: ValueKey('tv-home-left-${section?.title}'),
      clipBehavior: Clip.none,
      child: Column(
        spacing: 14,
        children: [
          for (final item in items) _posterCard(item, width: 128),
        ],
      ),
    );
  }

  Widget _bottomPosters(DiscoverSection? section, List<DiscoverItem> items) {
    return SingleChildScrollView(
      key: ValueKey('tv-home-bottom-${section?.title}'),
      scrollDirection: Axis.horizontal,
      clipBehavior: Clip.none,
      child: Row(
        spacing: 14,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final item in items) _posterCard(item, width: 102),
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

  Widget _posterCard(DiscoverItem item, {required double width}) {
    final colors = Theme.of(context).colorScheme;
    final coverHeight = width * 4 / 3;
    return SizedBox(
      width: width,
      child: FocusRing(
        radius: 14,
        scale: 1.05,
        child: InkWell(
          key: ValueKey('tv-home-poster-${item.id}'),
          borderRadius: BorderRadius.circular(14),
          onTap: () => _openGlobalSearch(item.title),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: SizedBox(
                  width: width,
                  height: coverHeight,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _cover(item),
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
                              borderRadius: BorderRadius.circular(6),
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
    );
  }

  Widget _cover(DiscoverItem item) {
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
        radius: 24,
        scale: 1.02,
        child: Material(
          color: colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(24),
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

  Widget _rightColumn() {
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
    return Column(
      spacing: 12,
      children: [
        for (final (icon, label, onTap, enabled) in entries)
          Expanded(child: _rightEntry(icon, label, onTap, enabled)),
      ],
    );
  }

  Widget _rightEntry(
    IconData icon,
    String label,
    VoidCallback onTap,
    bool enabled,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: FocusRing(
        radius: 18,
        scale: 1.05,
        child: Material(
          color: colors.surfaceContainer.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('tv-home-entry-$label'),
            onTap: onTap,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 6,
              children: [
                Icon(icon, size: 30, color: colors.onSurface),
                Text(
                  label,
                  maxLines: 1,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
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
