import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show ImageFilter, TileMode, lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../drama_details.dart';
import '../../local_profiles.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_session.dart';
import '../app_scope.dart';
import '../downloads/download_picker_page.dart';
import '../player/docked_playback_bar.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../reader/comic_detail_page.dart';
import '../shell/app_shell.dart';
import '../shell/navigation_dock.dart';
import '../widgets/choice_panel.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/cover_image.dart';
import '../widgets/focus_ring.dart';
import '../widgets/follow_button.dart';
import '../widgets/play_line_row.dart';
import '../theme/motion.dart';
import '../theme/app_theme.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/status_view.dart';
import '../widgets/translated_text.dart';
import 'season_strip.dart';
import 'television_detail.dart';

class _Metrics {
  const _Metrics({
    required this.cover,
    required this.coverRadius,
    required this.title,
    required this.meta,
    required this.tag,
    required this.note,
    required this.body,
    required this.bodyHeight,
    required this.button,
    required this.buttonText,
    required this.buttonIcon,
    required this.section,
    required this.summary,
    required this.chip,
    required this.chipText,
    required this.chipPadding,
    required this.cell,
    required this.cellText,
    required this.cellGap,
    this.columns = 0,
    this.cellWidth = 0,
    this.follow = 40,
    this.desktop = false,
    this.whiteButtons = false,
  });
  final Size cover;
  final double coverRadius;
  final double title;
  final double meta;
  final double tag;
  final double note;
  final double body;
  final double bodyHeight;
  final double button;
  final double buttonText;
  final double buttonIcon;
  final double section;
  final double summary;
  final double chip;
  final double chipText;
  final double chipPadding;
  final double cell;
  final double cellText;
  final double cellGap;
  final int columns;
  final double cellWidth;
  final double follow;
  final bool desktop;

  /// 详情按钮纯白底深色字（lei 2027-01-02：电视/平板/
  /// Windows/Linux/mac；手机模式不动）。
  final bool whiteButtons;

  /// 桌面详情随窗口放大（lei 2026-12-31）：全屏不再空旷。
  _Metrics scaled(double s) => s == 1
      ? this
      : _Metrics(
          cover: Size(cover.width * s, cover.height * s),
          coverRadius: coverRadius * s,
          title: title * s,
          meta: meta * s,
          tag: tag * s,
          note: note * s,
          body: body * s,
          bodyHeight: bodyHeight,
          button: button * s,
          buttonText: buttonText * s,
          buttonIcon: buttonIcon * s,
          section: section * s,
          summary: summary * s,
          chip: chip * s,
          chipText: chipText * s,
          chipPadding: chipPadding * s,
          cell: cell * s,
          cellText: cellText * s,
          cellGap: cellGap * s,
          columns: columns,
          cellWidth: cellWidth * s,
          follow: follow * s,
          desktop: desktop,
          whiteButtons: whiteButtons,
        );

  int columnsFor(double width) => columns > 0
      ? columns
      : math.max(4, ((width + cellGap) / (cellWidth + cellGap)).floor());
}

const _phone = _Metrics(
  cover: Size(120, 180),
  coverRadius: 12,
  title: 20,
  meta: 13,
  tag: 12,
  note: 12,
  body: 14,
  bodyHeight: 1.6,
  button: 52,
  buttonText: 16,
  buttonIcon: 24,
  section: 17,
  summary: 13,
  chip: 32,
  chipText: 13,
  chipPadding: 14,
  cell: 54,
  cellText: 16,
  cellGap: 10,
  columns: 5,
  follow: 48,
);

const _desktop = _Metrics(
  cover: Size(160, 240),
  coverRadius: 14,
  title: 28,
  meta: 14,
  tag: 12,
  note: 13,
  body: 14,
  bodyHeight: 1.7,
  button: 48,
  buttonText: 15,
  buttonIcon: 22,
  section: 18,
  summary: 13,
  chip: 32,
  chipText: 13,
  chipPadding: 14,
  cell: 52,
  cellText: 16,
  cellGap: 10,
  cellWidth: 86,
  follow: 48,
  desktop: true,
  whiteButtons: true,
);

const _pad = _Metrics(
  cover: Size(150, 225),
  coverRadius: 14,
  title: 24,
  meta: 14,
  tag: 13,
  note: 13,
  body: 15,
  bodyHeight: 1.6,
  button: 56,
  buttonText: 16,
  buttonIcon: 24,
  section: 18,
  summary: 13,
  chip: 40,
  chipText: 14,
  chipPadding: 16,
  cell: 56,
  cellText: 17,
  cellGap: 12,
  cellWidth: 76,
  follow: 44,
  whiteButtons: true,
);

Future<void> openDramaDetail(
  BuildContext context,
  LocalStore store,
  Drama drama, {
  bool autoplay = false,
}) {
  // 漫画/图集源、以及混合源里的图文/写真/阅读/漫画分类
  // 进阅读详情，不走视频详情/播放器（lei 2027-01-02）；
  // 电台走视频详情的音频播放。按条目判类型：源带 comic
  // 标记但条目分类是影视/电台（或 contentKind 已判音频）
  // 时仍走视频详情，整源标记不能盖过条目分类。
  const videoCategories = [
    '影视',
    '点播',
    '點播',
    '电影',
    '电视',
    '電視',
    '短剧',
    '综艺',
    '綜藝',
    '漫剧',
    '动漫',
    '動漫',
    '电台',
    '電台',
    '音频',
    '音頻',
  ];
  final reader =
      drama.isReaderContent ||
      (SourceSite.byId(drama.source).comic &&
          !drama.isAudio &&
          !videoCategories.any(drama.category.contains));
  Widget page(BuildContext context) => reader
      ? ComicDetailPage(store: store, drama: drama, autoplay: autoplay)
      : DetailPage(store: store, drama: drama, autoplay: autoplay);

  // macOS 左侧竖栏常驻，详情开在右侧内容区，不走根导航盖住侧栏。
  if (AppScope.formFactorOf(context) == FormFactor.window &&
      !store.desktopSidebar &&
      !macLayoutPlatform) {
    return Navigator.of(
      context,
      rootNavigator: true,
    ).push<void>(MaterialPageRoute(builder: page));
  }
  return openPage<void>(context, page);
}

class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.store,
    required this.drama,
    this.autoplay = false,
  });
  final LocalStore store;
  final Drama drama;
  final bool autoplay;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  DramaDetails? _details;
  PlaybackHandle? _handle;
  bool _watching = false;
  var _currentEpisode = GlobalKey();
  String _keyedDrama = '';
  bool _expanded = false;
  final _played = <Object>{};
  final _groupKeys = <GlobalKey>[];
  PageController? _groupPager;
  String? _groupPagerDrama;
  int? _groupTarget;
  bool _groupDragging = false;
  final _groupScroll = ScrollController();
  final _televisionDetail = GlobalKey<TelevisionDetailState>();
  bool _entered = false;
  bool _preopenScheduled = false;
  Object? _exceedsKey;
  bool _exceedsCached = false;
  PlaybackHandle? _watched;
  int _seenLineVersion = 0;
  late final bool _direct =
      !AppScope.of(context).television &&
      widget.store.playbackPreferences.directPlay;
  late bool _autoplayPending = widget.autoplay || _direct;
  late bool _curtain = widget.autoplay || _direct;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _details ??= DramaDetails(
      AppScope.of(context).repository,
      widget.store,
      widget.drama,
    )..addListener(_detailsChanged);
  }

  @override
  void dispose() {
    _handle?.dispose();
    _details?.dispose();
    _groupPager?.dispose();
    _groupScroll.dispose();
    super.dispose();
  }

  bool get _canDownload =>
      AppScope.of(context).repository.supportsDownloads &&
      widget.store.canDownload;

  bool get _ready => !_details!.loading && _details!.episodes.isNotEmpty;

  Future<void> _refresh() async {
    final details = _details!;
    await details.load();
    // 手动刷新才允许封面重新获取（成功锁存的例外，lei 2026-12-31）。
    if (mounted) {
      AppScope.of(context).repository.catalogUpdates.forceCover(
        details.drama,
      );
    }
    if (!mounted || details.error == null || details.episodes.isEmpty) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(details.error!)));
  }

  double _startAt(int index, {required bool resume}) {
    final watch = _details!.watch;
    return resume &&
            watch?.episode == _details!.episodes[index].number &&
            !watch!.finished
        ? watch.position
        : 0.0;
  }

  DramaDetail get _detail {
    final details = _details!;
    return DramaDetail(
      details.drama,
      details.episodes,
      warning: details.warning,
      seasons: details.seasons,
      lines: details.lines,
      lineIndex: details.lineIndex,
      lineProbes: details.lineProbes,
    );
  }

  PlaybackHandle _open(
    int index, {
    required double position,
    bool autoplay = true,
  }) => PlaybackHandle(
    repository: AppScope.of(context).repository,
    store: widget.store,
    detail: _detail,
    index: index,
    position: position,
    autoplay: autoplay,
    preopen: widget.store.playbackPreferences.preopens(
      television: AppScope.of(context).television,
    ),
    television: AppScope.of(context).television,
  );

  void _detailsChanged() {
    final details = _details!;
    // 探活自动改选/手动选了别的播放源：按旧源预开的会话作废重开。
    if (details.lineVersion != _seenLineVersion) {
      _seenLineVersion = details.lineVersion;
      if (_handle != null && !_watching) {
        _handle!.dispose();
        _handle = null;
      }
    }
    final seasons = details.seasons;
    _handle?.session.syncSeasons(seasons);
    _watched?.session.syncSeasons(seasons);
    _preopen();
    unawaited(_autoplay());
  }

  Future<void> _autoplay() async {
    final details = _details!;
    if (!_autoplayPending || !mounted || details.loading) return;
    _autoplayPending = false;
    if (_ready && details.allowed) {
      if (_direct) await _awaitVideoSize();
      if (!mounted) return;
      final watched = await _play(details.resumeIndex, resume: true);
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (_direct && watched) {
        Navigator.pop(context);
        return;
      }
    }
    if (_curtain) {
      setState(() => _curtain = false);
    } else if (AppScope.of(context).television &&
        details.currentIndex == null) {
      _televisionDetail.currentState?.focusPlay();
    }
  }

  Future<void> _awaitVideoSize({
    PlaybackSession? sessionOverride,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final session = sessionOverride ?? _handle?.session;
    if (session == null) return;
    final known = Completer<void>();
    void check() {
      if ((session.aspectKnown || session.audio || session.error != null) &&
          !known.isCompleted) {
        known.complete();
      }
    }

    session.addListener(check);
    check();
    try {
      await known.future.timeout(timeout, onTimeout: () {});
    } finally {
      session.removeListener(check);
    }
  }

  void _liftCurtainAfter(Animation<double> entering) {
    void lift(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      entering.removeStatusListener(lift);
      if (!mounted || !_curtain) return;
      _entered = true;
      setState(() => _curtain = false);
    }

    entering.addStatusListener(lift);
    lift(entering.status);
  }

  void _preopen() {
    final details = _details!;
    if (_handle != null ||
        _watching ||
        !mounted ||
        !_ready ||
        !details.allowed ||
        (AppScope.of(context).backgroundPlayback?.matchesDrama(
              details.drama.id,
              episodeCount: details.episodes.length,
            ) ??
            false)) {
      return;
    }
    final routeAnimation = ModalRoute.of(context)?.animation;
    if (!_autoplayPending &&
        routeAnimation != null &&
        !routeAnimation.isCompleted) {
      if (_preopenScheduled) return;
      _preopenScheduled = true;
      void onStatus(AnimationStatus status) {
        if (status != AnimationStatus.completed) return;
        routeAnimation.removeStatusListener(onStatus);
        _preopenScheduled = false;
        if (mounted) _preopen();
      }

      routeAnimation.addStatusListener(onStatus);
      return;
    }
    final index = details.resumeIndex;
    _handle = _open(
      index,
      position: _startAt(index, resume: true),
      autoplay: false,
    );
  }

  Future<bool> _play(int index, {bool resume = false}) async {
    final details = _details!;
    final episode = details.episodes[index];
    if (episode.vip &&
        SourceSite.byId(details.drama.source).vipPrompt &&
        await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text(tr('这是一集 VIP 内容')),
                content: Text(tr('站源可能只提供试看或限制播放。')),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: Text(tr('取消')),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(tr('尝试播放')),
                  ),
                ],
              ),
            ) !=
            true) {
      return false;
    }
    if (!mounted || !details.allowed) return false;
    final position = _startAt(index, resume: resume);
    final background = AppScope.of(context).backgroundPlayback;
    final docked = background?.takeMatching(
      details.drama.id,
      episodeCount: details.episodes.length,
      index: index,
      episodeNumber: episode.number,
    );
    final PlaybackHandle handle;
    if (docked != null) {
      _handle?.dispose();
      _handle = null;
      handle = docked;
      handle.session.syncSeasons(details.seasons);
      if (index != handle.session.index || !resume) {
        handle.session.start(index, position: position);
      } else if (handle.session.paused) {
        handle.session.setPlaying(true);
      }
    } else {
      background?.stop();
      handle = _handle ?? _open(index, position: position);
      _handle = null;
      handle.session.syncSeasons(details.seasons);
      handle.session.start(index, position: position);
    }
    // 等宽高比（短超时）再进播放器：否则竖版页先上、尺寸
    // 到达整页换横版+旋转，开始播放闪一下。预开会话通常
    // 已知尺寸，不等。
    if (!AppScope.of(context).television) {
      await _awaitVideoSize(
        sessionOverride: handle.session,
        timeout: const Duration(milliseconds: 900),
      );
      if (!mounted) return false;
    }
    _watching = true;
    _watched = handle;
    final route = MaterialPageRoute<void>(
      builder: (_) => PlaybackPage(store: widget.store, handle: handle),
    );
    final closed = Navigator.of(context, rootNavigator: true).push(route);
    if (_curtain && !_direct) _liftCurtainAfter(route.animation!);
    await closed;
    _watching = false;
    _watched = null;
    if (!mounted || _curtain || ModalRoute.of(context)?.isCurrent != true) {
      return true;
    }
    // 播放页里换过源（手动/自动）：详情页选中源跟着同步回来。
    final session = handle.session;
    if (session.lines.length > 1 &&
        session.detail.drama.id == details.drama.id) {
      final line = session.lines[session.lineIndex];
      final index = details.lines.indexOf(line);
      if (index >= 0) details.selectLine(index, user: false);
    }
    final played = handle.session.detail.drama.id;
    if (played != details.drama.id) {
      final season = details.seasons
          .where((season) => season.drama.id == played)
          .firstOrNull;
      if (season != null) await details.selectSeason(season);
      if (!mounted) return true;
    }
    if (AppScope.of(context).television) _focusWatched(details);
    return true;
  }

  void _focusWatched(DramaDetails details) {
    final index = details.currentIndex;
    if (index == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _televisionDetail.currentState?.focusEpisode(index);
    });
  }

  void _download() => openPage<void>(
    context,
    (_) => DownloadPickerPage(store: widget.store, detail: _detail),
  );

  void _manageOtherFollows(Drama drama) => showDialog<void>(
    context: context,
    builder: (_) => _OtherFollowsDialog(store: widget.store, drama: drama),
  );

  void _locate(int index) {
    final group = index ~/ episodeGroupSize;
    _details!.selectGroup(group);
    final pager = _groupPager;
    if (pager != null && pager.hasClients) {
      _groupTarget = null;
      pager.jumpToPage(group);
    }
    _revealGroupChip(group);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _currentEpisode.currentContext;
      if (target == null || !target.mounted) return;
      final box = target.findRenderObject();
      final position = Scrollable.maybeOf(
        target,
        axis: Axis.vertical,
      )?.position;
      if (box == null || position == null) return;
      unawaited(
        position.ensureVisible(
          box,
          alignment: 0.3,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _details!,
    builder: (context, _) {
      final details = _details!;
      _renewKeys(details.drama.id);
      if (!details.allowed) {
        return Scaffold(
          appBar: AppBar(),
          body: StatusView(
            title: tr('当前用户无权访问'),
            message: tr('请返回剧库后重新选择。'),
            icon: Icons.lock_outline_rounded,
          ),
        );
      }
      if (_curtain) return _transition(widget.drama);
      final form = AppScope.formFactorOf(context);
      if (form == FormFactor.television) return _televisionPage(details);
      // Mac/Windows/Linux 桌面详情（lei 参考图布局）：大封面靠右、
      // 左边与下边渐隐融入背景，剧名/按钮/信息在封面左边，
      // 简介在封面下边，选集整宽排在界面下边。手机/平板/
      // CarPlay/电视不走这里（平板横向仍借电视布局）。
      if (macLayoutPlatform && form == FormFactor.pad) {
        return _macDesktopPage(details);
      }
      // 平板横向用电视模式详情布局，竖向用当前平板布局。
      final size = MediaQuery.sizeOf(context);
      if (form == FormFactor.pad &&
          !macLayoutPlatform &&
          size.width > size.height) {
        return _televisionPage(details);
      }
      if (form == FormFactor.phone || !AppScope.roomyOf(context)) {
        return _phonePage(details);
      }
      return form == FormFactor.window
          ? _desktopPage(details)
          : _padPage(details);
    },
  );

  PreferredSizeWidget _appBar(DramaDetails details, double height) {
    final colors = Theme.of(context).colorScheme;
    return AppBar(
      toolbarHeight: height,
      foregroundColor: WidgetStateColor.resolveWith(
        (states) => states.contains(WidgetState.scrolledUnder)
            ? colors.onSurface
            : Colors.white,
      ),
      iconTheme: const IconThemeData(
        shadows: [Shadow(color: Color(0x73000000), blurRadius: 8)],
      ),
      backgroundColor: WidgetStateColor.resolveWith(
        (states) => states.contains(WidgetState.scrolledUnder)
            ? colors.surfaceContainer.withValues(alpha: 0.75)
            : Colors.transparent,
      ),
      actions: [
        IconButton(
          tooltip: tr('更新剧集信息'),
          onPressed: details.loading ? null : _refresh,
          icon: const Icon(Icons.refresh_rounded),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  /// 详情页全屏封面背景：模糊封面铺满整个屏幕打底，清晰海报按
  /// 2:3 原比例完整呈现（不裁切，竖屏铺满宽度、横屏铺满高度，
  /// 海报上的标题不会被裁掉）；[blurFrom]（简介上方）以下换成
  /// 全屏铺满的模糊封面（BoxFit.cover 延伸到页面底部，不再在
  /// 海报下沿断掉留白）并叠一层表面色渐变。清晰→模糊不用硬裁剪，
  /// 在 [blurFrom] 上下约 144 高的带内用 alpha 渐变交叉淡化，
  /// 封面底部自然融进模糊层/简介卡，不留分界线。
  /// 背景固定不动，内容在其上滚动；简介/按钮/选集另有毛玻璃气泡。
  Widget _detailBackground(Drama drama, double blurFrom) {
    final surface = Theme.of(context).colorScheme.surface;
    return Positioned.fill(
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (context, box) {
            final posterWidth = math.min(box.maxWidth, box.maxHeight * 2 / 3);
            // 首帧防闪：列表已解码的低清封面（默认 decodeWidth，
            // 命中图片缓存同步出图）垫底，高清层透明占位淡入，
            // 不再先闪浅灰占位块。模糊层同理。
            Widget poster() => SizedBox(
              width: posterWidth,
              height: posterWidth * 1.5,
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
                    decodeWidth: (posterWidth *
                            MediaQuery.devicePixelRatioOf(context))
                        .round()
                        .clamp(380, 1600),
                    placeholderColor: Colors.transparent,
                    placeholderIcon: false,
                  ),
                ],
              ),
            );
            return Stack(
              fit: StackFit.expand,
              children: [
                CoverBackdrop(
                  drama: drama,
                  sigma: 36,
                  opacity: 1,
                  overlay: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      surface.withValues(alpha: 0.08),
                      surface.withValues(alpha: 0.22),
                    ],
                  ),
                ),
                Align(alignment: Alignment.topCenter, child: poster()),
                // 模糊层 alpha 渐变淡入：带内与下方清晰海报交叉
                // 淡化（dstIn 只取渐变 alpha），无硬分界线。渐变
                // 位置按 blurFrom 换算成整高比例，带外自动钳制为
                // 全透明/全不透明。
                ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) {
                    final height = rect.height <= 0 ? 1.0 : rect.height;
                    double at(double y) => (y / height).clamp(0.0, 1.0);
                    final start = at(blurFrom - 96);
                    final end = at(blurFrom + 48);
                    double mix(double t) => start + (end - start) * t;
                    return LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [
                        start,
                        mix(0.25),
                        mix(0.5),
                        mix(0.75),
                        end,
                      ],
                      colors: const [
                        Color(0x00000000),
                        Color(0x29000000),
                        Color(0x80000000),
                        Color(0xD6000000),
                        Color(0xFF000000),
                      ],
                    ).createShader(rect);
                  },
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // 模糊封面全屏铺满：高屏上海报（宽×1.5）够不到
                      // 底部，这里按屏幕尺寸 cover 填充延伸到底，
                      // 选集气泡以下不再是空白/纯色。
                      Positioned.fill(
                        child: ImageFiltered(
                          imageFilter: ui.ImageFilter.blur(
                            sigmaX: 22,
                            sigmaY: 22,
                            tileMode: ui.TileMode.clamp,
                          ),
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
                            ],
                          ),
                        ),
                      ),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              surface.withValues(alpha: 0.06),
                              surface.withValues(alpha: 0.30),
                            ],
                          ),
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// 胶囊气泡毛玻璃容器：BackdropFilter 模糊身后封面 + 半透明
  /// 表面色 + 细边框。简介、按钮、选集都装在这种气泡里。
  Widget _frostedBubble({
    Key? key,
    required Widget child,
    EdgeInsetsGeometry margin = EdgeInsets.zero,
    EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(18, 16, 18, 16),
    double radius = 28,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final contrast = MediaQuery.highContrastOf(context);
    final shape = BorderRadius.circular(radius);
    return Padding(
      key: key,
      padding: margin,
      child: ClipRRect(
        borderRadius: shape,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(
            sigmaX: 18,
            sigmaY: 18,
            tileMode: ui.TileMode.clamp,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surface.withValues(
                alpha: contrast ? 0.94 : (dark ? 0.48 : 0.58),
              ),
              border: Border.all(
                color: Colors.white.withValues(alpha: dark ? 0.16 : 0.4),
              ),
              borderRadius: shape,
            ),
            child: Padding(padding: padding, child: child),
          ),
        ),
      ),
    );
  }

  Widget _enter(int index, Widget child) => EnterOnce(
    id: 'section-$index',
    played: _played,
    index: index,
    child: child,
  );

  /// 手机详情页：封面铺满全屏作背景，简介上方（标题/信息区）
  /// 封面完全清晰；简介+按钮、选集各装一个毛玻璃胶囊气泡，
  /// 气泡以下背景封面模糊。播放/收藏/下载/选集功能不变。
  Widget _phonePage(DramaDetails details) {
    const m = _phone;
    // 小平板竖屏（宽 <840）/窄窗口也落本页：布局照旧，
    // 但详情按钮仍按平板/桌面纯白（lei 2027-01-02），
    // 只有手机模式不动。
    final whiteButtons =
        AppScope.formFactorOf(context) != FormFactor.phone;
    final padding = MediaQuery.paddingOf(context);
    final left = padding.left;
    final right = padding.right;
    final drama = details.drama;
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height;
    // 清晰封面露出的高度：标题压在其下沿，简介气泡紧随其后。
    final clearTop = size.height * (landscape ? 0.34 : 0.42);
    return Scaffold(
      // 小平板竖屏落到本页也要有胶囊底栏（横竖一致）。
      extendBody: _padDock,
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, kToolbarHeight),
      body: Stack(
        fit: StackFit.expand,
        children: [
          _detailBackground(drama, clearTop + 132),
          PullRefresh(
            edgeOffset: padding.top + kToolbarHeight,
            onRefresh: _refresh,
            child: CustomScrollView(
              dragStartBehavior: AppScope.dragStartOf(context),
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(height: clearTop),
                      Padding(
                        padding: EdgeInsets.fromLTRB(20 + left, 0, 20 + right, 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _enter(
                              0,
                              _headline(details, m, spacing: 6, onCover: true),
                            ),
                            if (_stats(drama, m, onCover: true) case final stats?)
                              Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child: _enter(1, stats),
                              ),
                            if (_tags(drama, m) case final tags?)
                              Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child: _enter(2, tags),
                              ),
                          ],
                        ),
                      ),
                      _frostedBubble(
                        margin: EdgeInsets.fromLTRB(12 + left, 14, 12 + right, 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (drama.description.isNotEmpty)
                              _enter(3, _description(drama, m)),
                            if (details.warning.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: _warning(details.warning, m),
                              ),
                            Padding(
                              padding: EdgeInsets.only(
                                top: drama.description.isNotEmpty ? 16 : 0,
                              ),
                              child: Row(
                                spacing: 10,
                                children: [
                                  Expanded(
                                    child: _playButton(
                                      details,
                                      m,
                                      whiteButtons: whiteButtons,
                                    ),
                                  ),
                                  ..._followActions(
                                    drama,
                                    m,
                                    whiteButtons: whiteButtons,
                                  ),
                                  if (_canDownload)
                                    FocusRing(
                                      radius: m.button / 2,
                                      child: IconButton.filledTonal(
                                        tooltip: tr('下载选集'),
                                        onPressed: _ready ? _download : null,
                                        style: IconButton.styleFrom(
                                          minimumSize: Size.square(m.button),
                                          shape: const CircleBorder(),
                                          backgroundColor: whiteButtons
                                              ? Colors.white
                                              : null,
                                          foregroundColor: whiteButtons
                                              ? const Color(0xFF121216)
                                              : null,
                                        ),
                                        icon: const Icon(Icons.download_rounded),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                SliverToBoxAdapter(
                  child: _frostedBubble(
                    margin: EdgeInsets.fromLTRB(
                      12 + left,
                      12,
                      12 + right,
                      24 + padding.bottom + _padDockExtent,
                    ),
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (details.seasons.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: _seasonRow(details, m),
                          ),
                        if (details.episodes.isEmpty)
                          SizedBox(height: 260, child: _episodeStatus(details))
                        else ...[
                          if (details.lines.length > 1)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: _lineRow(details, m),
                            ),
                          _episodeHeader(details, m),
                          if (details.groupCount > 1)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: SizedBox(
                                height: m.chip + 2,
                                child: ListView.separated(
                                  scrollDirection: Axis.horizontal,
                                  itemCount: details.groupCount,
                                  separatorBuilder: (_, _) =>
                                      const SizedBox(width: 8),
                                  itemBuilder: (context, group) =>
                                      _groupChip(details, m, group),
                                ),
                              ),
                            ),
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: _swipeGroups(details, m),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar:
          _padDockBar() ?? DockedPlaybackBar(store: widget.store),
    );
  }

  List<Widget> _followActions(
    Drama drama,
    _Metrics m, {
    bool iconOnly = false,
    bool? whiteButtons,
  }) => [
    // 收藏按钮全圆角胶囊（radius 不传即 height/2）；桌面
    // 详情只留图标（lei 2026-12-30）。
    FollowPill(
      store: widget.store,
      drama: drama,
      height: m.follow,
      iconOnly: iconOnly,
      white: whiteButtons ?? m.whiteButtons,
    ),
    if (widget.store.canManageOtherFollows)
      FocusRing(
        radius: m.follow / 2,
        child: IconButton.filledTonal(
          tooltip: tr('为其他用户收藏'),
          onPressed: () => _manageOtherFollows(drama),
          style: IconButton.styleFrom(
            minimumSize: Size.square(m.follow),
            fixedSize: Size.square(m.follow),
            shape: const CircleBorder(),
            backgroundColor: (whiteButtons ?? m.whiteButtons)
                ? Colors.white
                : null,
            foregroundColor: (whiteButtons ?? m.whiteButtons)
                ? const Color(0xFF121216)
                : null,
          ),
          icon: Icon(Icons.group_add_outlined, size: m.follow * 0.48),
        ),
      ),
  ];

  Widget _desktopPage(DramaDetails details) {
    const m = _desktop;
    final drama = details.drama;
    final theme = Theme.of(context);
    final size = MediaQuery.sizeOf(context);
    final clearTop = (size.height * 0.18).clamp(96.0, 180.0);
    final synopsis = drama.description.isEmpty
        ? null
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10,
            children: [
              Text(tr('简介'), style: theme.textTheme.titleMedium),
              _description(drama, m),
            ],
          );
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, 56),
      body: Stack(
        fit: StackFit.expand,
        children: [
          _detailBackground(drama, clearTop + 170),
          LayoutBuilder(
            builder: (context, box) {
              final gutter = (box.maxWidth * .032).clamp(24.0, 64.0);
              final separate = box.maxWidth >= 1180 && synopsis != null;
              final info = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 12,
                children: [
                  _headline(details, m, spacing: 6, onCover: true),
                  ?_stats(drama, m, onCover: true),
                  ?_tags(drama, m),
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: FilledButtonTheme(
                      data: FilledButtonThemeData(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: const Color(0xFF121216),
                          shape: const StadiumBorder(),
                        ),
                      ),
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SizedBox(width: 206, child: _playButton(details, m)),
                          ..._followActions(drama, m),
                          if (_canDownload) _downloadButton(m),
                        ],
                      ),
                    ),
                  ),
                ],
              );
              return SafeArea(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(gutter, clearTop, gutter, 40),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 24,
                    children: [
                      Row(
                        spacing: 24,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: _enter(0, info)),
                          if (separate)
                            SizedBox(
                              width: box.maxWidth * .28,
                              child: _frostedBubble(
                                padding: const EdgeInsets.all(22),
                                radius: 24,
                                child: synopsis!,
                              ),
                            ),
                        ],
                      ),
                      if (!separate && synopsis != null)
                        _frostedBubble(
                          padding: const EdgeInsets.all(22),
                          radius: 24,
                          child: synopsis,
                        ),
                      if (details.warning.isNotEmpty)
                        _warning(details.warning, m),
                      _frostedBubble(
                        key: const ValueKey('desktop-episodes'),
                        padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
                        radius: 24,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 14,
                          children: [
                            if (details.seasons.isNotEmpty)
                              _seasonRow(details, m),
                            if (details.episodes.isNotEmpty) ...[
                              if (details.lines.length > 1)
                                _lineRow(details, m),
                              _episodeHeader(details, m),
                              if (details.groupCount > 1)
                                _wideGroupBar(details, m),
                              _grid(details, m),
                            ] else if (details.loading)
                              _loadingEpisodes(details.drama.episodes, m)
                            else
                              _episodeError(details, false),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  /// Mac/Windows/Linux 桌面详情（lei 参考图）：封面大图放大
  /// 并抵拢右边/上边边缘，左边和下边虚化渐变融入模糊封面
  /// 背景；剧名放大、与按钮整体下移放封面左边，立即播放
  /// 放大独占一行，收藏/下载原大小排下一行，简介在按钮
  /// 下方；选集左右不变、上下移到原简介位置全宽排布。
  /// 返回键左上保留且不被封面挡：Mac 下移 36 让红绿灯
  /// （既有规则），Win/Linux 不套、贴顶 14。窄窗口改为
  /// 上下堆叠并整页滚动，不溢出。选集/线路/下载选集/收藏/
  /// 简介/刷新入口与其它形态共用同一套组件，不丢功能。
  Widget _macDesktopPage(DramaDetails details) {
    final drama = details.drama;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final top = macOSPlatform ? 36.0 : 14.0;
    Widget? synopsis(_Metrics m, double s) => drama.description.isEmpty
        ? null
        : _frostedBubble(
            padding: EdgeInsets.fromLTRB(22 * s, 20 * s, 22 * s, 20 * s),
            radius: 20 * s,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                Text(
                  tr('简介'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontSize: 16 * s,
                  ),
                ),
                _description(drama, m, lines: 5),
              ],
            ),
          );
    // lei 2026-12-30：剧名放大；立即播放放大独占一行，
    // 收藏/下载保持原大小排在播放按钮下一行；简介移到
    // 按钮下方（不再压在封面下边）。
    // lei 2026-12-31：剧名只有四五个字（<=5 字）时，剧名
    // 与播放按钮以简介（宽 480*s）中心线为界左右居中；
    // 收藏/下载绑定播放按钮、在其左下角随之右移，简介左排。
    // 超过五字按原左排版。
    final shortTitle =
        drama.title.trim().isNotEmpty &&
        drama.title.trim().runes.length <= 5;
    Widget centered(Widget child, double s) => ConstrainedBox(
      constraints: BoxConstraints(maxWidth: 480 * s),
      child: Align(alignment: Alignment.center, child: child),
    );
    Widget info(_Metrics m, double s) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 14 * s,
      children: [
        if (shortTitle)
          centered(
            _enter(
              0,
              _headline(
                details,
                m,
                spacing: 8 * s,
                titleSize: 46 * s,
                centered: true,
              ),
            ),
            s,
          )
        else
          _enter(0, _headline(details, m, spacing: 8 * s, titleSize: 46 * s)),
        if (_stats(drama, m) case final stats?)
          shortTitle ? centered(_enter(1, stats), s) : _enter(1, stats),
        if (_tags(drama, m, centered: shortTitle) case final tags?)
          shortTitle ? centered(_enter(2, tags), s) : _enter(2, tags),
        if (details.warning.isNotEmpty) _warning(details.warning, m),
        // 收藏/下载与播放按钮绑定（lei 2026-12-31 澄清）：
        // 始终在播放按钮左下角，播放按钮移动它们跟着移动。
        // 短剧名时整组以简介中心线居中，两按钮随播放按钮
        // 右移到其左下角，不再留在左列边缘。
        Padding(
          padding: EdgeInsets.only(top: 10 * s),
          child: () {
            final group = ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 400 * s),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 14 * s,
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: _playButton(
                      details,
                      m,
                      buttonHeight: 64 * s,
                      buttonTextSize: 19 * s,
                      buttonIconSize: 28 * s,
                    ),
                  ),
                  Wrap(
                    spacing: 10 * s,
                    runSpacing: 10 * s,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ..._followActions(drama, m, iconOnly: true),
                      if (_canDownload) _downloadButton(m, iconOnly: true),
                    ],
                  ),
                ],
              ),
            );
            return shortTitle ? centered(group, s) : group;
          }(),
        ),
        if (synopsis(m, s) case final synopsis?)
          Padding(
            padding: EdgeInsets.only(top: 6 * s),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 480 * s),
              // 短剧名居中以简介中心线为准：简介定宽 480*s，
              // 不随短简介缩窄，中心线与剧名/播放按钮对齐。
              child: SizedBox(
                width: shortTitle ? 480 * s : null,
                child: synopsis,
              ),
            ),
          ),
      ],
    );
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            // 背景保留封面毛玻璃（lei 2026-12-30）：模糊封面
            // 铺满，遮罩只保左列文字可读，不压成纯色。
            child: CoverBackdrop(
              drama: drama,
              sigma: 36,
              opacity: 1, // 不透明：半透明时自定义背景花纹透过遮罩缝显形（lei 2026-12-30）
              overlay: smoothOverlayGradient(
                color: colors.surface,
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                fromAlpha: 0.62,
                toAlpha: 0.10,
              ),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0.42, 1],
                    colors: [
                      colors.surface.withValues(alpha: 0),
                      colors.surface.withValues(alpha: 0.45),
                    ],
                  ),
                ),
              ),
            ),
          ),
          LayoutBuilder(
            builder: (context, box) {
              // 全屏自适应放大（lei 2026-12-31）：1200x800 为
              // 小窗基准 s=1 不变，窗口越大内容等比放大至 1.5。
              final s = math
                  .min(box.maxWidth / 1200, box.maxHeight / 800)
                  .clamp(1.0, 1.5);
              final m = _desktop.scaled(s);
              final gutter = (box.maxWidth * .035).clamp(20.0, 48.0 * s);
              final narrow = box.maxWidth < 620;
              // lei 2026-12-30：封面放大并抵拢右边/上边边缘
              // （无 gutter 内缩）；剧名与按钮整体下移；选集
              // 左右位置不变、上下移到原简介所在位置（封面
              // 下边一带），简介已移到按钮下方左列。
              final coverWidth = narrow
                  ? math.min(340.0, box.maxWidth * .72)
                  : (box.maxWidth * .40).clamp(300.0, 480.0 * s);
              final coverHeight = coverWidth * 1.5;
              final infoTop = narrow
                  ? coverHeight + 20
                  : (coverHeight * .34).clamp(130.0, 200.0 * s);
              return SingleChildScrollView(
                padding: EdgeInsets.only(bottom: 40 * s),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 24,
                  children: [
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          top: 0,
                          right: 0,
                          child: _fadedCover(drama, coverWidth),
                        ),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: narrow
                                ? coverHeight
                                : coverHeight * .92,
                          ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              gutter,
                              infoTop,
                              gutter,
                              0,
                            ),
                            child: narrow
                                ? info(m, s)
                                : Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(child: info(m, s)),
                                      // 给封面留位，允许左列伸进
                                      // 封面左边渐隐区一点。
                                      SizedBox(width: coverWidth * .88),
                                    ],
                                  ),
                          ),
                        ),
                      ],
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: gutter),
                      child: _episodesBubble(details, m, s),
                    ),
                  ],
                ),
              );
            },
          ),
          Positioned(
            top: top,
            left: 14,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                IconButton.filledTonal(
                  key: const ValueKey('desktop-detail-back'),
                  tooltip: tr('返回'),
                  onPressed: () => Navigator.maybePop(context),
                  style: IconButton.styleFrom(
                    backgroundColor: colors.surfaceContainerHighest
                        .withValues(alpha: .72),
                    foregroundColor: colors.onSurface,
                  ),
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
                IconButton.filledTonal(
                  tooltip: tr('更新剧集信息'),
                  onPressed: details.loading ? null : _refresh,
                  style: IconButton.styleFrom(
                    backgroundColor: colors.surfaceContainerHighest
                        .withValues(alpha: .72),
                    foregroundColor: colors.onSurface,
                  ),
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 桌面详情右封面：清晰大图，左边与下边 alpha 渐隐融入
  /// 背景（两层 dstIn 渐变相乘，无硬边框/圆角）。低清层
  /// 垫底同步出图、高清层淡入，首帧不闪占位块。
  Widget _fadedCover(Drama drama, double width) => FadedEdgeCover(
    drama: drama,
    width: width,
    height: width * 1.5,
    decodeWidth: (width * MediaQuery.devicePixelRatioOf(context))
        .round()
        .clamp(380, 1200),
    placeholderColor: Theme.of(context).colorScheme.surface,
  );

  /// 选集毛玻璃气泡（桌面详情全宽排在下边）：季/线路/
  /// 选集头/分段/网格与窗口详情同一套，加载/错误状态齐全。
  Widget _episodesBubble(DramaDetails details, _Metrics m, [double s = 1]) =>
      _frostedBubble(
        key: const ValueKey('desktop-episodes'),
        padding: EdgeInsets.fromLTRB(24 * s, 16 * s, 24 * s, 24 * s),
        radius: 24 * s,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * s,
          children: [
            if (details.seasons.isNotEmpty) _seasonRow(details, m),
            if (details.episodes.isNotEmpty) ...[
              if (details.lines.length > 1) _lineRow(details, m),
              _episodeHeader(details, m),
              if (details.groupCount > 1) _wideGroupBar(details, m),
              _grid(details, m),
            ] else if (details.loading)
              _loadingEpisodes(details.drama.episodes, m)
            else
              _episodeError(details, false),
          ],
        ),
      );

  Widget _loadingEpisodes(int count, [_Metrics m = _desktop]) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16,
      children: [
        Row(
          spacing: 10,
          children: [
            Text(tr('选集'), style: theme.textTheme.titleLarge),
            const SizedBox.square(
              dimension: 15,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            Text(tr('正在加载'), style: theme.textTheme.bodyMedium),
          ],
        ),
        ExcludeSemantics(
          child: LayoutBuilder(
            builder: (context, box) {
              final columns = m.columnsFor(box.maxWidth);
              final total = count > 0
                  ? math.min(count, episodeGroupSize)
                  : columns;
              final gap = m.cellGap;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (var i = 0; i < total; i++)
                    Container(
                      width: (box.maxWidth + gap) / columns - gap,
                      height: m.cell,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _padPage(DramaDetails details) {
    const m = _pad;
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top + 64;
    final left = padding.left;
    final right = padding.right;
    final bottom = padding.bottom;
    const inset = 24.0;
    const gap = 32.0;
    const side = 380.0;
    final drama = details.drama;
    final size = MediaQuery.sizeOf(context);
    final split = size.width - left - right - inset * 2 >= side + gap + 480;
    // 清晰封面露出高度：分屏时左栏较窄只露一截，单列时露四分之一屏。
    final clearTop = split ? 120.0 : size.height * 0.26;
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _enter(0, _followingHeadline(details, m)),
        if (_stats(drama, m, onCover: true) case final stats?)
          Padding(padding: EdgeInsets.only(top: 16), child: _enter(1, stats)),
        if (_tags(drama, m) case final tags?)
          Padding(
            padding: EdgeInsets.only(top: 10),
            child: _enter(2, tags),
          ),
        Padding(
          padding: EdgeInsets.only(top: 20),
          child: _frostedBubble(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (drama.description.isNotEmpty)
                  _enter(3, _description(drama, m)),
                if (details.warning.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: _warning(details.warning, m),
                  ),
                Padding(
                  padding: EdgeInsets.only(
                    top: drama.description.isNotEmpty ? 20 : 0,
                  ),
                  child: Row(
                    spacing: 12,
                    children: [
                      Expanded(child: _playButton(details, m)),
                      if (_canDownload) _downloadButton(m),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    final episodeList = details.episodes.isEmpty
        ? SizedBox(
            key: const ValueKey('status'),
            height: 320,
            child: _episodeStatus(details),
          )
        : Column(
            key: const ValueKey('episodes'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (details.lines.length > 1)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _lineRow(details, m),
                ),
              SizedBox(height: 48, child: _episodeHeader(details, m)),
              if (details.groupCount > 1)
                Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: _wideGroupBar(details, m),
                ),
              Padding(
                padding: EdgeInsets.only(top: 14),
                child: _swipeGroups(details, m),
              ),
            ],
          );
    final episodes = _frostedBubble(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
      radius: 24,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (details.seasons.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: _seasonRow(details, m),
            ),
          FadeSwitcher(alignment: Alignment.topCenter, child: episodeList),
        ],
      ),
    );
    final body = Builder(
      builder: (context) {
        if (!_DetailSplitScope.of(context)) {
          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              inset + left,
              clearTop,
              inset + right,
              40 + bottom + _padDockExtent,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: gap,
              children: [info, episodes],
            ),
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: side + inset + left,
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  inset + left,
                  top + clearTop,
                  0,
                  40 + bottom + _padDockExtent,
                ),
                child: info,
              ),
            ),
            SizedBox(width: gap),
            Expanded(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(0, top + 4, inset + right, 40 + bottom + _padDockExtent),
                child: episodes,
              ),
            ),
          ],
        );
      },
    );
    return Scaffold(
      extendBody: true,
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, 64),
      bottomNavigationBar: _padDockBar(),
      body: _DetailSplitScope(
        split: split,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _detailBackground(drama, clearTop + (split ? 262 : 198)),
            body,
          ],
        ),
      ),
    );
  }

  /// 平板（移动端）详情走根导航全屏打开，Shell 底栏被盖住；
  /// lei 要求详情页下面也要有胶囊底栏可点切换。详情页自带
  /// 一份同款底栏（点播/直播/发现/收藏/我的），点标签切
  /// Shell 标签并弹回根路由。电视/桌面侧栏形态不加。
  bool get _padDock =>
      mobilePlatform &&
      AppScope.formFactorOf(context) == FormFactor.pad;

  double get _padDockExtent {
    if (!_padDock) return 0;
    // 底栏里还叠了后台播放条（60 + 2 进度线），留白要算上，
    // 否则最后一行选集被播放条+胶囊盖住。
    final session = AppScope.of(context).backgroundPlayback?.session;
    final playbackBar = session != null && session.usable ? 62.0 : 0.0;
    return NavigationDock.extentOf(context) + playbackBar;
  }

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
    // 与 Shell 底栏同位置：SafeArea 托起胶囊，毛玻璃透出
    // 身后全屏封面背景（Scaffold extendBody）。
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
                  key: ValueKey('detail-nav-${tab.name}'),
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

  Widget _televisionPage(DramaDetails details) {
    if (_ready && !_entered && AppScope.of(context).television) {
      _entered = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _televisionDetail.currentState?.focusPlay();
      });
    }
    // 平板横向借电视布局但按触摸用：可滑动返回、内容可
    // 滚动、补下载/刷新入口、底部胶囊底栏；真电视不变。
    final touch = AppScope.formFactorOf(context) == FormFactor.pad;
    return Scaffold(
      extendBody: true,
      bottomNavigationBar: _padDockBar(),
      body: Stack(
        fit: StackFit.expand,
        children: [
          TelevisionDetail(
        key: _televisionDetail,
        details: details,
        store: widget.store,
        touchMode: touch,
        // 平板/Mac 返回键占左上角（高 40，Mac 顶 36、
        // 平板顶 safeTop+14），内容下移须让到按钮底边
        // 之下再留 8：内容顶 = 36 + topInset。固定下移
        // 22 时平板/Mac 按钮会压住封面左上圆角。
        // 真电视无返回键不移。
        topInset: !touch
            ? 0.0
            : macOSPlatform
            ? 48.0
            : MediaQuery.paddingOf(context).top + 26,
        bottomInset: _padDockExtent,
        onDownload: touch && _canDownload && _ready ? _download : null,
        onRefresh: !details.loading ? _refresh : null, // 电视详情也加刷新按钮
        status: _episodeStatus(details, autofocus: true),
        onResume: _ready
            ? () => _play(details.resumeIndex, resume: true)
            : null,
        onEpisode: _play,
        onSeason: (season) => unawaited(_selectSeason(season)),
            onOtherFollows: widget.store.canManageOtherFollows
                ? () => _manageOtherFollows(details.drama)
                : null,
          ),
          // 平板横版（含 CarPlay 平板横版）借电视布局没有
          // AppBar，左上角补返回键；Mac 下移让开红绿灯。
          // 真电视靠遥控返回，不加。
          if (touch)
            Positioned(
              top: macOSPlatform
                  ? 36
                  : MediaQuery.paddingOf(context).top + 14,
              left: 14,
              child: IconButton.filledTonal(
                key: const ValueKey('pad-detail-back'),
                tooltip: tr('返回'),
                onPressed: () => Navigator.maybePop(context),
                style: IconButton.styleFrom(
                  backgroundColor: Colors.white.withValues(alpha: .16),
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
            ),
        ],
      ),
    );
  }

  Widget _transition(Drama drama) {
    final theme = Theme.of(context);
    final surface = theme.colorScheme.surface;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(backgroundColor: Colors.transparent),
      body: Stack(
        fit: StackFit.expand,
        children: [
          CoverBackdrop(
            drama: drama,
            sigma: 36,
            opacity: theme.brightness == Brightness.dark ? 0.55 : 0.45,
            overlay: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [surface.withValues(alpha: .2), surface],
            ),
          ),
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _cover(drama, _phone),
                  const SizedBox(height: 20),
                  Text(
                    drama.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 20),
                  const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _cover(Drama drama, _Metrics m) => DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(m.coverRadius),
      boxShadow: const [
        BoxShadow(
          color: Color(0x4D000000),
          blurRadius: 26,
          offset: Offset(0, 10),
        ),
      ],
    ),
    child: SizedBox.fromSize(
      size: m.cover,
      child: DramaCover(
        drama: drama,
        radius: m.coverRadius,
        details: m != _phone || drama.vip || drama.badge.isNotEmpty,
        // 首帧防闪：同色占位无图标，低清（默认 decodeWidth
        // 命中列表缓存）同步出图。
        placeholderColor: Theme.of(context).colorScheme.surface,
        placeholderIcon: false,
      ),
    ),
  );

  Widget _headline(
    DramaDetails details,
    _Metrics m, {
    double spacing = 8,
    List<Widget> trailing = const [],
    bool onCover = false,
    double? titleSize,
    bool centered = false,
  }) {
    final drama = details.drama;
    // 标题压在清晰封面上时用白字+阴影保证可读；标题不截断，
    // 竖屏横屏都完整显示（长标题靠页面滚动）。
    const coverShadow = [Shadow(color: Color(0x99000000), blurRadius: 12)];
    TextStyle sub(double size) => TextStyle(
      fontSize: size,
      height: 1.5,
      color: onCover
          ? Colors.white.withValues(alpha: 0.78)
          : Theme.of(context).colorScheme.onSurfaceVariant,
      shadows: onCover ? coverShadow : null,
    );
    final hasStatus =
        drama.releaseStatus.isNotEmpty && drama.releaseStatus != 'unknown';
    final meta = [
      SourceSite.byId(drama.source).name,
      if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
      if (m.desktop && drama.category.isNotEmpty) drama.category,
      if (m != _phone && hasStatus) drama.releaseLabel,
    ];
    final align = centered
        ? CrossAxisAlignment.center
        : CrossAxisAlignment.start;
    final textAlign = centered ? TextAlign.center : null;
    return Column(
      crossAxisAlignment: align,
      spacing: spacing,
      children: [
        Column(
          crossAxisAlignment: align,
          children: [
            Text(
              drama.title,
              textAlign: textAlign,
              style: TextStyle(
                fontSize: titleSize ?? m.title,
                color: onCover ? Colors.white : null,
                shadows: onCover ? coverShadow : null,
                fontWeight: FontWeight.w800,
                height: 1.3,
              ),
            ),
            TranslatedText(
              drama.title,
              builder: (translation) => Padding(
                padding: EdgeInsets.only(top: spacing),
                child: Text(
                  translation,
                  textAlign: textAlign,
                  style: sub(m.meta),
                ),
              ),
            ),
          ],
        ),
        if (m != _pad) ...[
          if (m == _phone)
            Text(meta.join(' · '), textAlign: textAlign, style: sub(m.meta)),
          if (m.desktop ||
              hasStatus ||
              drama.score.isNotEmpty ||
              drama.category.isNotEmpty)
            Wrap(
              spacing: m == _phone ? 10 : 14,
              runSpacing: 6,
              alignment: centered
                  ? WrapAlignment.center
                  : WrapAlignment.start,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (drama.score.isNotEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4,
                    children: [
                      const Icon(
                        Icons.star_rounded,
                        size: 20,
                        color: Color(0xFFF5AF2B),
                      ),
                      Text(
                        drama.score,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                if (m.desktop)
                  Text(
                    meta.join(' · '),
                    textAlign: textAlign,
                    style: sub(m.meta),
                  )
                else ...[
                  if (drama.category.isNotEmpty)
                    Text(
                      drama.category,
                      textAlign: textAlign,
                      style: sub(m.meta),
                    ),
                  if (hasStatus)
                    Text(
                      drama.releaseLabel,
                      textAlign: textAlign,
                      style: sub(m.meta),
                    ),
                ],
              ],
            ),
        ] else ...[
          Text(meta.join(' · '), textAlign: textAlign, style: sub(m.meta)),
          if (drama.score.isNotEmpty)
            Text(
              tr('评分 {0}', [drama.score]),
              textAlign: textAlign,
              style: sub(m.meta),
            ),
          if (drama.category.isNotEmpty)
            Text(drama.category, textAlign: textAlign, style: sub(m.meta)),
        ],
        if (drama.source == 'huangdou')
          Text(
            drama.vipStatus == null
                ? tr('VIP 状态待补齐')
                : drama.vip
                ? tr('VIP 内容')
                : tr('免费内容'),
            textAlign: textAlign,
            style: sub(m.tag),
          ),
        ...trailing,
      ],
    );
  }

  Widget _followingHeadline(DramaDetails details, _Metrics m) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _headline(details, m, spacing: m == _phone ? 6 : 8, onCover: true),
          Padding(
            padding: EdgeInsets.only(top: m == _phone ? 8 : 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [..._followActions(details.drama, m)],
            ),
          ),
        ],
      );

  Widget? _stats(Drama drama, _Metrics m, {bool onCover = false}) {
    final stats = [
      if (drama.onlineDate.isNotEmpty) tr('{0} 上线', [drama.onlineDate]),
      if (drama.views.isNotEmpty && drama.views != '0')
        tr('播放 {0}', [drama.views]),
    ];
    if (stats.isEmpty) return null;
    return Text(
      stats.join(' · '),
      style: TextStyle(
        fontSize: m.note,
        color: onCover
            ? Colors.white.withValues(alpha: 0.78)
            : Theme.of(context).colorScheme.onSurfaceVariant,
        shadows: onCover
            ? const [Shadow(color: Color(0x99000000), blurRadius: 10)]
            : null,
      ),
    );
  }

  Widget? _tags(Drama drama, _Metrics m, {bool centered = false}) {
    if (drama.tags.isEmpty) return null;
    final colors = Theme.of(context).colorScheme;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      alignment: centered ? WrapAlignment.center : WrapAlignment.start,
      children: [
        for (final tag in drama.tags.take(12))
          DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: 0.88),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
              child: TranslatedText(
                tag,
                builder: (translation) => Text(
                  '$tag · $translation',
                  style: TextStyle(fontSize: m.tag),
                ),
                placeholder: Text(tag, style: TextStyle(fontSize: m.tag)),
              ),
            ),
          ),
      ],
    );
  }

  Widget _description(Drama drama, _Metrics m, {int lines = 3}) {
    final colors = Theme.of(context).colorScheme;
    final style = TextStyle(
      fontSize: m.body,
      height: m.bodyHeight,
      color: colors.onSurfaceVariant,
    );
    final translationStyle = style.copyWith(fontStyle: FontStyle.italic);
    return LayoutBuilder(
      builder: (context, constraints) {
        Widget build(String? translation) {
          final overflows =
              _exceeds(drama.description, style, lines, constraints.maxWidth) ||
              (translation != null &&
                  _exceeds(
                    translation,
                    translationStyle,
                    lines,
                    constraints.maxWidth,
                  ));
          final label = Text(_expanded ? tr('收起简介') : tr('展开简介'));
          void toggle() => setState(() => _expanded = !_expanded);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AnimatedSize(
                duration: Motion.of(context, Motion.long),
                curve: Motion.standard,
                alignment: Alignment.topCenter,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      drama.description,
                      maxLines: _expanded ? null : lines,
                      overflow: _expanded ? null : TextOverflow.ellipsis,
                      style: style,
                    ),
                    if (translation != null)
                      Text(
                        translation,
                        maxLines: _expanded ? null : lines,
                        overflow: _expanded ? null : TextOverflow.ellipsis,
                        style: translationStyle,
                      ),
                  ],
                ),
              ),
              if (overflows)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: toggle,
                    style: TextButton.styleFrom(
                      shape: const StadiumBorder(),
                      minimumSize: const Size(0, 36),
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                    ),
                    child: FadeSwitcher(
                      duration: Motion.short,
                      child: KeyedSubtree(
                        key: ValueKey(_expanded),
                        child: label,
                      ),
                    ),
                  ),
                ),
            ],
          );
        }

        return TranslatedText(
          drama.description,
          builder: build,
          placeholder: build(null),
        );
      },
    );
  }

  bool _exceeds(String text, TextStyle style, int maxLines, double width) {
    final scaler = MediaQuery.textScalerOf(context);
    final key = (text, style, maxLines, width, scaler);
    if (key == _exceedsKey) return _exceedsCached;
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      textDirection: Directionality.of(context),
      textScaler: scaler,
    )..layout(maxWidth: width);
    final exceeds = painter.didExceedMaxLines;
    painter.dispose();
    _exceedsKey = key;
    return _exceedsCached = exceeds;
  }

  Widget _warning(String text, _Metrics m) {
    final color = Theme.of(context).colorScheme.error;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(
            Icons.error_outline_rounded,
            size: m.note + 3,
            color: color,
          ),
        ),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: m.note, height: 1.5, color: color),
          ),
        ),
      ],
    );
  }

  Widget _playButton(
    DramaDetails details,
    _Metrics m, {
    double? buttonHeight,
    double? buttonTextSize,
    double? buttonIconSize,
    bool? whiteButtons,
  }) {
    final label = details.watch != null && details.episodes.isNotEmpty
        ? tr('继续播放 · 第 {0} 集', [details.episodes[details.resumeIndex].number])
        : tr('立即播放');
    return FocusRing(
      radius: (buttonHeight ?? m.button) / 2,
      child: FilledButton.icon(
        key: const ValueKey('detail-play'),
        onPressed: _ready
            ? () => _play(details.resumeIndex, resume: true)
            : null,
        style: FilledButton.styleFrom(
          minimumSize: Size(0, buttonHeight ?? m.button),
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 20),
          backgroundColor: (whiteButtons ?? m.whiteButtons)
              ? Colors.white
              : null,
          foregroundColor: (whiteButtons ?? m.whiteButtons)
              ? const Color(0xFF121216)
              : null,
          iconSize: buttonIconSize ?? m.buttonIcon,
          textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
            fontSize: buttonTextSize ?? m.buttonText,
            fontWeight: FontWeight.w700,
          ),
        ),
        icon: const Icon(Icons.play_arrow_rounded),
        label: FadeSwitcher(
          child: Text(
            label,
            key: ValueKey(label),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }

  Widget _downloadButton(_Metrics m, {bool iconOnly = false}) => FocusRing(
    radius: m.button / 2,
    // 桌面详情只留图标（lei 2026-12-30），tooltip/语义保留。
    child: iconOnly
        ? Tooltip(
            message: tr('下载选集'),
            child: Semantics(
              label: tr('下载选集'),
              button: true,
              excludeSemantics: true,
              child: FilledButton.tonal(
                onPressed: _ready ? _download : null,
                style: FilledButton.styleFrom(
                  minimumSize: Size(m.button * 1.35, m.button),
                  shape: const StadiumBorder(),
                  padding: EdgeInsets.zero,
                  backgroundColor: m.whiteButtons ? Colors.white : null,
                  foregroundColor: m.whiteButtons
                      ? const Color(0xFF121216)
                      : null,
                  iconSize: m.buttonIcon - 2,
                ),
                child: const Icon(Icons.download_rounded),
              ),
            ),
          )
        : FilledButton.tonalIcon(
            onPressed: _ready ? _download : null,
            style: FilledButton.styleFrom(
              minimumSize: Size(0, m.button),
              shape: const StadiumBorder(),
              padding: const EdgeInsets.symmetric(horizontal: 18),
              backgroundColor: m.whiteButtons ? Colors.white : null,
              foregroundColor: m.whiteButtons
                  ? const Color(0xFF121216)
                  : null,
              iconSize: m.buttonIcon - 2,
              textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                fontSize: m.buttonText - 1,
                fontWeight: FontWeight.w600,
              ),
            ),
            icon: const Icon(Icons.download_rounded),
            label: Text(tr('下载选集')),
          ),
  );

  Widget _episodeStatus(DramaDetails details, {bool autofocus = false}) =>
      FadeSwitcher(
        child: details.loading
            ? StatusView.loading(key: ValueKey('loading'))
            : _episodeError(details, autofocus),
      );

  Widget _episodeError(DramaDetails details, bool autofocus) {
    final unavailable = details.errorCode == 'source_unavailable';
    return StatusView(
      key: const ValueKey('error'),
      title: unavailable
          ? tr('剧集已下架或不存在')
          : details.error != null
          ? tr('剧集信息暂时不可用')
          : tr('暂时没有可播放的集数'),
      message: unavailable
          ? tr('该剧集可能已被下架或删除。')
          : details.error ?? tr('可以更新剧集信息后重试。'),
      icon: Icons.error_outline_rounded,
      action: unavailable ? null : tr('重试'),
      onAction: unavailable ? null : details.load,
      autofocus: autofocus,
    );
  }

  Widget _episodeTitle(DramaDetails details, _Metrics m) {
    final current = details.currentIndex;
    final summary = [
      tr('{0} 集', [details.episodes.length]),
      if (current != null) tr('当前第 {0} 集', [details.episodes[current].number]),
    ].join(' · ');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          tr('选集'),
          style: TextStyle(fontSize: m.section, fontWeight: FontWeight.w700),
        ),
        const SizedBox(width: 8),
        Text(
          summary,
          style: TextStyle(
            fontSize: m.summary,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _lineRow(DramaDetails details, _Metrics m) => PlayLineRow(
    lines: details.lines,
    selected: details.lineIndex,
    probeOf: details.probeOf,
    titleSize: m.section - 2,
    onSelected: details.selectLine,
  );

  Widget _episodeHeader(DramaDetails details, _Metrics m) => Row(
    children: [
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: _episodeTitle(details, m),
        ),
      ),
      if (details.currentIndex case final current?)
        TextButton(
          onPressed: () => _locate(current),
          style: TextButton.styleFrom(
            shape: const StadiumBorder(),
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.8),
          ),
          child: Text(tr('定位当前')),
        ),
    ],
  );

  Widget _seasonRow(DramaDetails details, _Metrics m) => SeasonStrip(
    seasons: details.seasons,
    current: details.drama.id,
    store: widget.store,
    metaSize: m.meta,
    tagSize: m.tag,
    sectionSize: m.section,
    currentStatus: tr('正在浏览'),
    collapsed: AppScope.formFactorOf(context) == FormFactor.window,
    onSelected: (season) => unawaited(_selectSeason(season)),
  );

  Future<void> _selectSeason(DramaSeason season) async {
    final details = _details!;
    if (season.drama.id == details.drama.id) return;
    _handle?.dispose();
    _handle = null;
    await details.selectSeason(season);
  }

  Widget _wideGroupBar(DramaDetails details, _Metrics m) {
    if (details.groupCount <= 8) {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (var group = 0; group < details.groupCount; group++)
            _groupChip(details, m, group),
        ],
      );
    }
    return Row(
      spacing: 8,
      children: [
        Expanded(
          child: SizedBox(
            height: m.chip + 2,
            child: ListView.separated(
              controller: _groupScroll,
              scrollDirection: Axis.horizontal,
              itemCount: details.groupCount,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, group) => _groupChip(details, m, group),
            ),
          ),
        ),
        Builder(
          builder: (anchor) => FocusRing(
            radius: m.chip / 2,
            child: OutlinedButton.icon(
              onPressed: () => unawaited(_openGroupPicker(anchor, details)),
              style: OutlinedButton.styleFrom(
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                minimumSize: Size(0, m.chip),
                foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
                side: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
                textStyle: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(fontSize: m.chipText),
              ),
              icon: const Icon(Icons.apps_rounded, size: 16),
              label: Text(tr('全部')),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _openGroupPicker(
    BuildContext anchor,
    DramaDetails details,
  ) async {
    final picked = await showChoicePanel<int>(
      context: anchor,
      title: tr('选集分段'),
      selected: details.group,
      grid: ChoiceGrid.categories,
      options: [
        for (var group = 0; group < details.groupCount; group++)
          ChoiceOption(group, details.groupLabel(group)),
      ],
    );
    if (!mounted || picked == null) return;
    _swipeTo(details, picked);
  }

  Widget _groupChip(DramaDetails details, _Metrics m, int group) => _GroupChip(
    key: _groupKey(group),
    label: details.groupLabel(group),
    selected: group == details.group,
    metrics: m,
    onPressed: () => details.selectGroup(group),
  );

  PageController _groupPagerFor(DramaDetails details) {
    final drama = details.drama.id;
    final pager = _groupPager;
    if (pager != null && drama == _groupPagerDrama) return pager;
    if (pager != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => pager.dispose());
    }
    _groupPagerDrama = drama;
    _groupTarget = null;
    _groupDragging = false;
    return _groupPager = PageController(initialPage: details.group);
  }

  Widget _swipeGroups(DramaDetails details, _Metrics m, {double gutter = 0}) {
    final pager = _groupPagerFor(details);
    final group = details.group;
    WidgetsBinding.instance.addPostFrameCallback((_) => _followGroup(group));
    final extent = _cellExtent(details, m);
    final body = Builder(
      builder: (context) {
        final columns = _EpisodeColumnsScope.of(context);
        double heightOf(int group) {
          final rows = (details.episodesIn(group).length / columns).ceil();
          return rows * extent + math.max(0, rows - 1) * m.cellGap;
        }

        return NotificationListener<ScrollNotification>(
          onNotification: (notification) =>
              _groupScrolled(notification, details),
          child: AnimatedBuilder(
            animation: pager,
            builder: (context, child) {
              final page =
                  pager.hasClients &&
                      pager.positions.length == 1 &&
                      pager.position.hasContentDimensions
                  ? pager.page ?? group.toDouble()
                  : group.toDouble();
              final last = details.groupCount - 1;
              final low = page.floor().clamp(0, last);
              final high = (low + 1).clamp(0, last);
              return SizedBox(
                height: ui.lerpDouble(heightOf(low), heightOf(high), page - low),
                child: child,
              );
            },
            child: PageView.builder(
              key: ValueKey(details.drama.id),
              controller: pager,
              itemCount: details.groupCount,
              itemBuilder: (context, group) => OverflowBox(
                alignment: Alignment.topCenter,
                maxHeight: double.infinity,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: gutter),
                  child: _groupRows(details, m, group, columns, extent),
                ),
              ),
            ),
          ),
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) => _EpisodeColumnsScope(
        columns: _columnsFor(details, m, constraints.maxWidth - gutter * 2),
        child: body,
      ),
    );
  }

  bool _groupScrolled(ScrollNotification notification, DramaDetails details) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _groupDragging = true;
      _groupTarget = null;
    } else if (notification is ScrollEndNotification && _groupDragging) {
      _groupDragging = false;
      final page = _groupPager?.page?.round();
      if (page != null && page != details.group) _swipeTo(details, page);
    }
    return false;
  }

  void _followGroup(int group) {
    final pager = _groupPager;
    if (!mounted || pager == null || !pager.hasClients || _groupDragging) {
      return;
    }
    final page = pager.page;
    if (page == null || _groupTarget == group) return;
    if ((page - group).abs() < .01) return;
    final from = page.round();
    if ((group - from).abs() > 1) {
      pager.jumpToPage(group > from ? group - 1 : group + 1);
    }
    _groupTarget = group;
    unawaited(
      pager
          .animateToPage(
            group,
            duration: Motion.of(context, Motion.long),
            curve: Motion.standard,
          )
          .whenComplete(() {
            if (_groupTarget == group) _groupTarget = null;
          }),
    );
  }

  void _renewKeys(String drama) {
    if (drama == _keyedDrama) return;
    _keyedDrama = drama;
    _currentEpisode = GlobalKey();
    _groupKeys.clear();
  }

  GlobalKey _groupKey(int group) {
    while (_groupKeys.length <= group) {
      _groupKeys.add(GlobalKey());
    }
    return _groupKeys[group];
  }

  void _swipeTo(DramaDetails details, int group) {
    details.selectGroup(group);
    _revealGroupChip(group);
  }

  void _revealGroupChip(int group) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chip = _groupKey(group).currentContext;
      if (chip == null || !chip.mounted) return;
      final position = Scrollable.maybeOf(
        chip,
        axis: Axis.horizontal,
      )?.position;
      final box = chip.findRenderObject();
      if (position == null || box == null) return;
      unawaited(
        position.ensureVisible(
          box,
          alignment: .5,
          duration: Motion.of(chip, Motion.medium),
          curve: Motion.standard,
        ),
      );
    });
  }

  int _columnsFor(DramaDetails details, _Metrics m, double width) {
    if (!episodesNamed(details.episodes)) return m.columnsFor(width);
    return math.max(1, ((width + m.cellGap) / (280 * (m.cellWidth == 0 ? 1 : m.cellWidth / 86) + m.cellGap)).floor());
  }

  double _cellExtent(DramaDetails details, _Metrics m) {
    final named = episodesNamed(details.episodes);
    final base = named && m.columns == 0 ? 44.0 * (m.cell / 52) : m.cell;
    final text = named && m.columns == 0 ? 14.0 * (m.cellText / 16) : m.cellText;
    return math.max(base, MediaQuery.textScalerOf(context).scale(text) + 24);
  }

  Widget _grid(DramaDetails details, _Metrics m) {
    final extent = _cellExtent(details, m);
    final body = Builder(
      builder: (context) {
        final fade = Motion.of(context, Motion.medium);
        return TweenAnimationBuilder<double>(
          tween: Tween(begin: fade == Duration.zero ? 1 : 0, end: 1),
          duration: fade,
          curve: Motion.standard,
          builder: (context, value, child) =>
              Opacity(opacity: value, child: child),
          child: _groupRows(
            details,
            m,
            details.group,
            _EpisodeColumnsScope.of(context),
            extent,
          ),
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) => _EpisodeColumnsScope(
        columns: _columnsFor(details, m, constraints.maxWidth),
        child: body,
      ),
    );
  }

  Widget _groupRows(
    DramaDetails details,
    _Metrics m,
    int group,
    int columns,
    double extent,
  ) {
    final current = details.currentIndex;
    final start = group * episodeGroupSize;
    final episodes = details.episodesIn(group);
    final named = episodesNamed(details.episodes);
    Widget cell(int offset) {
      final index = start + offset;
      final episode = episodes[offset];
      return _EpisodeCell(
        key: index == current
            ? _currentEpisode
            : ValueKey('episode-${episode.number}'),
        episode: episode,
        named: named,
        metrics: m,
        current: index == current,
        watched: current != null && index < current,
        onPressed: () => _play(index),
      );
    }

    return Column(
      spacing: m.cellGap,
      children: [
        for (var row = 0; row < episodes.length; row += columns)
          SizedBox(
            height: extent,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: m.cellGap,
              children: [
                for (var offset = row; offset < row + columns; offset++)
                  Expanded(
                    child: offset < episodes.length
                        ? cell(offset)
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _GroupChip extends StatelessWidget {
  const _GroupChip({
    super.key,
    required this.label,
    required this.selected,
    required this.metrics,
    required this.onPressed,
  });
  final String label;
  final bool selected;
  final _Metrics metrics;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final m = metrics;
    // 选集分段按钮全圆角胶囊。
    const shape = StadiumBorder();
    final padding = EdgeInsets.symmetric(horizontal: m.chipPadding);
    final size = Size(0, m.chip);
    return FocusRing(
      radius: m.chip / 2,
      child: selected
          ? FilledButton.tonal(
              onPressed: onPressed,
              style: FilledButton.styleFrom(
                shape: shape,
                padding: padding,
                minimumSize: size,
                textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                  fontSize: m.chipText,
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: Text(label),
            )
          : OutlinedButton(
              onPressed: onPressed,
              style: OutlinedButton.styleFrom(
                shape: shape,
                padding: padding,
                minimumSize: size,
                foregroundColor: colors.onSurfaceVariant,
                side: BorderSide(color: colors.outlineVariant),
                textStyle: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(fontSize: m.chipText),
              ),
              child: Text(label),
            ),
    );
  }
}

class _EpisodeCell extends StatelessWidget {
  const _EpisodeCell({
    super.key,
    required this.episode,
    required this.named,
    required this.metrics,
    required this.current,
    required this.watched,
    required this.onPressed,
  });
  final Episode episode;
  final bool named;
  final _Metrics metrics;
  final bool current;
  final bool watched;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    // 选集格子全圆角胶囊气泡。
    final radius = BorderRadius.circular(999);
    final style = TextStyle(
      fontSize: named && metrics.columns == 0 ? 14 * (metrics.cellText / 16) : metrics.cellText,
      fontWeight: current
          ? FontWeight.w800
          : watched
          ? FontWeight.w400
          : FontWeight.w600,
      color: current
          ? colors.onPrimaryContainer
          : watched
          ? colors.onSurfaceVariant
          : colors.onSurface,
    );
    return FocusRing(
      radius: 999,
      child: Semantics(
        button: true,
        label: [
          named ? episode.label : tr('第 {0} 集', [episode.number]),
          if (episode.vip) 'VIP',
        ].join(tr('，')),
        excludeSemantics: true,
        child: Material(
          color: current
              ? colors.primaryContainer
              : (metrics.desktop
                        ? colors.surfaceContainerHighest
                        : colors.surfaceContainer)
                    .withValues(alpha: 0.8),
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            overlayColor: AppTheme.overlay(style.color!),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (named)
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      14,
                      0,
                      episode.vip ? 36 : 14,
                      0,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        episode.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                  )
                else
                  Center(child: Text('${episode.number}', style: style)),
                if (episode.vip)
                  Positioned(
                    right: 5,
                    top: 4,
                    child: Text(
                      'VIP',
                      style: TextStyle(
                        fontSize: metrics.cellText - 7,
                        fontWeight: FontWeight.w800,
                        color: dark ? vipGold : const Color(0xFFB08200),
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

class _OtherFollowsDialog extends StatefulWidget {
  const _OtherFollowsDialog({required this.store, required this.drama});
  final LocalStore store;
  final Drama drama;

  @override
  State<_OtherFollowsDialog> createState() => _OtherFollowsDialogState();
}

class _OtherFollowsDialogState extends State<_OtherFollowsDialog> {
  Set<String>? _followed;
  final _busy = <String>{};
  String? _error;

  List<LocalProfile> get _others => [
    for (final profile in widget.store.profiles)
      if (!profile.admin) profile,
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final followed = await widget.store.profilesFollowing(widget.drama.id);
      if (mounted) setState(() => _followed = followed);
    } catch (failure) {
      if (mounted) {
        setState(() {
          _followed = {};
          _error = failure is StateError ? failure.message : '$failure';
        });
      }
    }
  }

  Future<void> _toggle(LocalProfile profile, bool next) async {
    if (_busy.contains(profile.id)) return;
    setState(() {
      _busy.add(profile.id);
      _error = null;
      if (next) {
        _followed!.add(profile.id);
      } else {
        _followed!.remove(profile.id);
      }
    });
    try {
      await widget.store.setFavoriteForProfile(
        profile.id,
        widget.drama,
        following: next,
      );
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        if (next) {
          _followed!.remove(profile.id);
        } else {
          _followed!.add(profile.id);
        }
        _error = failure is StateError ? failure.message : '$failure';
      });
    } finally {
      if (mounted) setState(() => _busy.remove(profile.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final followed = _followed;
    final others = _others;
    final firstEnabled = others.indexWhere(
      (profile) =>
          (followed?.contains(profile.id) ?? false) ||
          profile.allows(widget.drama.source),
    );
    return AlertDialog(
      title: Text(tr('为其他用户收藏')),
      content: SizedBox(
        width: 420,
        child: followed == null
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  heightFactor: 1,
                  child: SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 360),
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final (index, profile) in others.indexed)
                          Builder(
                            builder: (context) {
                              final checked = followed.contains(profile.id);
                              final allowed = profile.allows(
                                widget.drama.source,
                              );
                              final enabled =
                                  (checked || allowed) &&
                                  !_busy.contains(profile.id);
                              final subtitle = !allowed
                                  ? tr('未开放此站源')
                                  : !profile.browse
                                  ? tr('仅看收藏')
                                  : null;
                              return TileFocus(
                                builder: (focusNode) => ListTile(
                                  focusNode: focusNode,
                                  autofocus: index == firstEnabled,
                                  enabled: enabled,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  title: Text(
                                    profile.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: subtitle == null
                                      ? null
                                      : Text(subtitle),
                                  trailing: ExcludeFocus(
                                    child: Checkbox(
                                      value: checked,
                                      onChanged: enabled
                                          ? (value) =>
                                                _toggle(profile, value ?? false)
                                          : null,
                                    ),
                                  ),
                                  onTap: enabled
                                      ? () => _toggle(profile, !checked)
                                      : null,
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                  if (_error case final error?)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        error,
                        style: TextStyle(fontSize: 13, color: colors.error),
                      ),
                    ),
                ],
              ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: followed != null && firstEnabled < 0,
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('完成')),
          ),
        ),
      ],
    );
  }
}

class _DetailSplitScope extends InheritedWidget {
  const _DetailSplitScope({required this.split, required super.child});
  final bool split;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DetailSplitScope>()!.split;

  @override
  bool updateShouldNotify(_DetailSplitScope oldWidget) =>
      split != oldWidget.split;
}

class _EpisodeColumnsScope extends InheritedWidget {
  const _EpisodeColumnsScope({required this.columns, required super.child});
  final int columns;

  static int of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_EpisodeColumnsScope>()!
      .columns;

  @override
  bool updateShouldNotify(_EpisodeColumnsScope oldWidget) =>
      columns != oldWidget.columns;
}
