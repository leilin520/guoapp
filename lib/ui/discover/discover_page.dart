import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../cover_loader.dart';
import '../../discover_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../search/global_search_page.dart';
import '../shell/app_shell.dart' show ShellForeground, openPage;
import '../widgets/bar_button.dart';
import '../widgets/page_header.dart';
import '../widgets/status_view.dart';

/// 发现页（底栏「发现」）：免费榜单刮削（爱奇艺/B站/猫眼，
/// 数据与封面同源，见 discover_feed.dart）的横幅轮播 +
/// 横滑分区（今日剧集/热门电影/剧集/综艺/正在热映等），
/// 评分角标。
/// 背景不要图片（lei 2026-12-30，参考视频）：上方推荐封面
/// 铺满整个屏幕，下方渐隐到按封面色调提取的纯色背景，
/// 剧名放大、简介等信息在下边，分区都排在这个色调背景上；
/// 轮播切换时背景色随当前推荐色调平滑更换。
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
  // 标签页切走（TickerMode 关）或被子页盖住时不轮播：省掉
  // 后台 animateToPage 的构建/栅格，回来也不跳页。build 里
  // 订阅这两个信号，变化时自动重建刷新此标记。
  var _bannerVisible = true;
  // 当前推荐封面提取的背景色调（null=还没提取到，用主题底色）。
  Color? _tone;
  final _tones = <String, Color>{};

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
      // 首图色调先提取再上屏，背景不先闪主题底色再变色。
      if (feed.banner.isNotEmpty && _tone == null) {
        final tone = await _toneOf(feed.banner.first)
            .timeout(const Duration(milliseconds: 900), onTimeout: () => null);
        if (!mounted) return;
        if (tone != null) _tone = tone;
      }
      setState(() {
        _feed = feed;
        _loading = false;
      });
      _armBanner();
      _prefetchTones(feed.banner);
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
      if (!mounted || !_bannerVisible || !_bannerController.hasClients) {
        return;
      }
      final next = (_bannerIndex + 1) % count;
      _bannerController.animateToPage(
        next,
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOutCubic,
      );
    });
  }

  /// 从封面提取背景色调：取图主色后压到深色区间，
  /// 保证白字可读、又保留封面的色相（红海报红底、紫海报紫底）。
  Future<Color?> _toneOf(DiscoverItem item) async {
    final cached = _tones[item.id];
    if (cached != null) return cached;
    if (item.cover.isEmpty) return null;
    try {
      final scheme = await ColorScheme.fromImageProvider(
        provider: ResizeImage(
          NetworkImage(
            item.cover,
            headers: {
              'User-Agent':
                  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
                  'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
                  'Mobile/15E148 Safari/604.1',
              if (item.referer.isNotEmpty) 'Referer': item.referer,
            },
          ),
          width: 72,
          height: 72,
        ),
        brightness: Brightness.dark,
      );
      final hsl = HSLColor.fromColor(scheme.primary);
      final tone = hsl
          .withLightness(hsl.lightness.clamp(0.20, 0.30))
          .withSaturation(hsl.saturation.clamp(0.38, 0.72))
          .toColor();
      _tones[item.id] = tone;
      return tone;
    } catch (_) {
      return null;
    }
  }

  void _prefetchTones(List<DiscoverItem> items) async {
    for (final item in items) {
      if (!mounted) return;
      await _toneOf(item);
    }
  }

  void _applyTone(DiscoverItem item) {
    final cached = _tones[item.id];
    if (cached != null) {
      if (cached != _tone) setState(() => _tone = cached);
      return;
    }
    _toneOf(item).then((tone) {
      if (!mounted || tone == null) return;
      final feed = _feed;
      if (feed == null || feed.banner.isEmpty) return;
      if (feed.banner[_bannerIndex.clamp(0, feed.banner.length - 1)].id ==
          item.id) {
        setState(() => _tone = tone);
      }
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
    _bannerVisible =
        TickerMode.valuesOf(context).enabled &&
        ShellForeground.of(context) &&
        (ModalRoute.isCurrentOf(context) ?? true);
    final form = AppScope.formFactorOf(context);
    final inset = form == FormFactor.phone ? 16.0 : 32.0;
    final base = Theme.of(context);
    final tone = _tone;
    // 背景不要图片：不透明色调底盖住全局背景图；提取到
    // 色调后整页切深色文字（白字排在色调底上）。
    final theme = tone == null
        ? base
        : base.copyWith(
            colorScheme: ColorScheme.fromSeed(
              seedColor: tone,
              brightness: Brightness.dark,
            ),
            textTheme: base.textTheme.apply(
              bodyColor: Colors.white,
              displayColor: Colors.white,
            ),
          );
    return Theme(
      data: theme,
      child: Scaffold(
        body: Stack(
          children: [
            Positioned.fill(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 600),
                curve: Curves.easeOutCubic,
                color: tone ?? base.colorScheme.surface,
              ),
            ),
            _body(inset),
            SafeArea(
              bottom: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PageHeader(
                    height: form == FormFactor.phone ? 52 : null,
                    title: tr('发现'),
                    actions: [
                      BarButton(
                        icon: Icons.refresh_rounded,
                        tooltip: tr('刷新'),
                        onPressed: _loading
                            ? null
                            : () => _load(force: true),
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
                    const LinearProgressIndicator(minHeight: 2),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body(double inset) {
    final feed = _feed;
    if (feed == null) {
      if (_loading) {
        return SafeArea(child: StatusView.loading(title: tr('正在加载')));
      }
      return SafeArea(
        child: StatusView(
          title: tr('发现内容加载失败'),
          message: tr('检查网络后重试'),
          icon: Icons.cloud_off_rounded,
          action: tr('重试'),
          onAction: () => _load(force: true),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 110),
      children: [
        if (feed.banner.isNotEmpty) _banner(feed.banner, inset),
        for (final section in feed.sections) ...[
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 22, inset, 12),
            child: Text(
              tr(section.title),
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w800),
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

  /// 发现页上方大幅推荐（lei 2026-12-30 参考视频）：封面
  /// 铺满整个屏幕，下方渐隐到背景色调相连（只留下方相连，
  /// 上/左/右抵边），剧名放大居中、评分/简介/演员等信息
  /// 放下边，指示点在其下；分区排在同一色调背景上。
  Widget _banner(List<DiscoverItem> items, double inset) {
    final size = MediaQuery.sizeOf(context);
    final form = AppScope.formFactorOf(context);
    final tone = _tone ?? Theme.of(context).colorScheme.surface;
    final current = items[_bannerIndex.clamp(0, items.length - 1)];
    final height = form == FormFactor.phone
        ? (size.height * 0.84).clamp(540.0, 820.0)
        : (size.height * 0.86).clamp(500.0, 780.0);
    return SizedBox(
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _bannerController,
            itemCount: items.length,
            onPageChanged: (i) {
              setState(() => _bannerIndex = i);
              _applyTone(items[i]);
            },
            itemBuilder: (_, i) {
              final item = items[i];
              return InkWell(
                onTap: () => _openSearch(item.title),
                child: _cover(
                  item,
                  decodeWidth: 1080,
                  backdrop: size.width > size.height * 1.1,
                ),
              );
            },
          ),
          // 下方渐隐到背景色：与 AnimatedContainer 同时长
          // 同曲线，轮播换色时渐变与底色同步，不出接缝带。
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 600),
                curve: Curves.easeOutCubic,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0, 0.38, 0.62, 0.82, 1],
                    colors: [
                      Colors.black.withValues(alpha: 0.28),
                      Colors.transparent,
                      tone.withValues(alpha: 0.45),
                      tone.withValues(alpha: 0.88),
                      tone,
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: inset,
            right: inset,
            bottom: 20,
            child: IgnorePointer(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 300),
                child: Column(
                  key: ValueKey(current.title),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      current.title,
                      maxLines: 2,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: form == FormFactor.phone ? 40 : 48,
                        height: 1.15,
                        fontWeight: FontWeight.w800,
                        shadows: const [
                          Shadow(color: Color(0x66000000), blurRadius: 12),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (current.rating > 0) ...[
                          _ratingChip(current),
                          const SizedBox(width: 8),
                        ],
                        Flexible(
                          child: Text(
                            current.subtitle,
                            maxLines: 1,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xE6FFFFFF),
                              fontSize: 14,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (current.actors.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        current.actors.take(4).join(' / '),
                        maxLines: 2,
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xB3FFFFFF),
                          fontSize: 13,
                          height: 1.4,
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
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
                                  ? Colors.white
                                  : Colors.white.withValues(alpha: 0.35),
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _ratingChip(DiscoverItem item) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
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
                      Positioned(left: 6, bottom: 6, child: _ratingChip(item)),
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
                if (item.rating > 0) item.ratingLabel,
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

  Widget _cover(
    DiscoverItem item, {
    required int decodeWidth,
    bool backdrop = false,
  }) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.movie_creation_outlined,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
    final url = backdrop && item.backdrop.isNotEmpty
        ? item.backdrop
        : item.cover;
    if (url.isEmpty) return placeholder;
    return _DiscoverCover(
      // 刷新后同一条目封面不变命中缓存同步出图，不闪占位。
      key: ValueKey('discover-cover-${item.id}-$decodeWidth-$url'),
      item: item,
      url: url,
      decodeWidth: decodeWidth,
      placeholder: placeholder,
    );
  }
}

/// 发现页封面：直连优先，失败回退 Go 核心封面通道。
///
/// 现数据源封面图床（iqiyipic / hdslb / pipi.cn）可裸直连
/// （2026-12-27 VM 实测：无 UA 无 Referer、Dart UA 均 200），
/// Image.network 直连即出图，不再依赖核心通道（原豆瓣图床
/// 防盗链 418、核心通道真机也不出图，整页封面空白）。
/// 直连失败（网络/图床策略变化）再借道内置红果源 id 走
/// 核心通道（带磁盘缓存与按域名 Referer，见
/// hongguo.go CoverReferer）；条目 id 带 discover- 前缀与
/// 红果剧集隔离，不进收藏/历史/详情。核心也失败才占位。
class _DiscoverCover extends StatefulWidget {
  const _DiscoverCover({
    super.key,
    required this.item,
    required this.url,
    required this.decodeWidth,
    required this.placeholder,
  });
  final DiscoverItem item;
  final String url;
  final int decodeWidth;
  final Widget placeholder;

  @override
  State<_DiscoverCover> createState() => _DiscoverCoverState();
}

class _DiscoverCoverState extends State<_DiscoverCover> {
  CoverRequest? _request;
  CoverAsset? _asset;
  var _directFailed = false;
  var _coreFailed = false;

  Drama get _drama => Drama(
    id: 'hongguo:discover-${widget.item.id}',
    source: 'hongguo',
    sourceId: 'discover-${widget.item.id}',
    title: widget.item.title,
    cover: widget.url,
  );

  @override
  void didUpdateWidget(covariant _DiscoverCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id || oldWidget.url != widget.url) {
      _request?.cancel();
      _request = null;
      _asset = null;
      _directFailed = false;
      _coreFailed = false;
    }
  }

  @override
  void dispose() {
    _request?.cancel();
    super.dispose();
  }

  void _loadCore() {
    if (_asset != null || _request != null || _coreFailed) return;
    final repository = AppScope.of(context).repository;
    final drama = _drama;
    final hit = CoverLoader.peek(drama) ?? repository.cachedCover(drama);
    if (hit != null) {
      // 帧后回调里命中缓存也要触发重建，否则占位不刷新。
      if (mounted) {
        setState(() => _asset = hit);
      } else {
        _asset = hit;
      }
      return;
    }
    final request = _request = CoverLoader.request(repository, drama);
    request.asset.then(
      (asset) {
        if (!mounted || !identical(_request, request)) return;
        setState(() => _asset = asset);
      },
      onError: (Object _) {
        if (!mounted || !identical(_request, request)) return;
        CoverLoader.forget(drama);
        setState(() => _coreFailed = true);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = widget.placeholder;
    Widget frame(
      BuildContext context,
      Widget child,
      int? frame,
      bool wasSynchronouslyLoaded,
    ) => frame == null && !wasSynchronouslyLoaded ? placeholder : child;
    if (!_directFailed) {
      return Image.network(
        widget.url,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        cacheWidth: widget.decodeWidth,
        headers: {
          'User-Agent':
              'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
              'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
              'Mobile/15E148 Safari/604.1',
          if (widget.item.referer.isNotEmpty) 'Referer': widget.item.referer,
          'Accept': 'image/webp,image/jpeg,image/png,image/gif,*/*;q=0.5',
        },
        frameBuilder: frame,
        errorBuilder: (_, _, _) {
          // 直连失败切核心通道；errorBuilder 在 build 中调用，
          // 延到帧后 setState。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_directFailed) {
              setState(() => _directFailed = true);
              _loadCore();
            }
          });
          return placeholder;
        },
      );
    }
    if (_coreFailed) return placeholder;
    // 核心通道在 didChangeDependencies 时机外启动：首帧先占位，
    // 帧后发起请求（_loadCore 内部去重）。
    if (_asset == null && _request == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadCore();
      });
    }
    final asset = _asset;
    if (asset == null) return placeholder;
    if (asset.bytes case final bytes?) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        cacheWidth: widget.decodeWidth,
        frameBuilder: frame,
        errorBuilder: (_, _, _) => placeholder,
      );
    }
    return Image.file(
      File(asset.path!),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      cacheWidth: widget.decodeWidth,
      frameBuilder: frame,
      errorBuilder: (_, _, _) => placeholder,
    );
  }
}
