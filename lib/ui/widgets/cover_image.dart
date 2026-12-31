import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../cover_loader.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../cover_blur.dart';
import '../theme/motion.dart';

const vipGold = Color(0xFFF6C86B);
const onVipGold = Color(0xFF40300D);

class VipBadge extends StatelessWidget {
  const VipBadge({super.key});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    decoration: BoxDecoration(
      color: vipGold,
      borderRadius: BorderRadius.circular(6),
    ),
    child: const Text(
      'VIP',
      style: TextStyle(
        color: onVipGold,
        fontSize: 11,
        fontWeight: FontWeight.w800,
        height: 1.2,
      ),
    ),
  );
}

class DramaCover extends StatelessWidget {
  const DramaCover({
    super.key,
    required this.drama,
    this.radius = 12,
    this.details = true,
    this.rank,
    this.showScore = false,
    this.exploreBlur = false,
    this.decodeWidth = CoverImage.defaultDecodeWidth,
    this.placeholderColor,
    this.placeholderIcon = true,
    this.fadeIn = true,
  });
  final Drama drama;
  final double radius;
  final bool details;
  final bool exploreBlur;
  final bool showScore;
  final int? rank;
  final int decodeWidth;

  /// 占位底色/是否显示占位图标。详情页背景用同色无图标占位，
  /// 首帧不闪浅灰块+图标。
  final Color? placeholderColor;
  final bool placeholderIcon;

  /// false 时帧到即出图不淡入（详情毛玻璃背景/垫底低清层：
  /// 淡入会让左侧遮罩在进页瞬间闪一下，lei 2026-12-30）。
  final bool fadeIn;
  static const imagesDisabled = bool.fromEnvironment('DISABLE_REMOTE_IMAGES');

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final placeholder = ColoredBox(
      color: placeholderColor ?? colors.surfaceContainerHighest,
      child: placeholderIcon
          ? Center(
              child: Icon(
                Icons.movie_creation_outlined,
                size: 36,
                color: colors.onSurfaceVariant,
              ),
            )
          : null,
    );
    Widget image = !imagesDisabled && drama.id.isNotEmpty
        ? CoverImage(
            // 稳定身份作 key：签名 URL 轮换（红果刷新）不重建
            // State，不闪占位、不重播淡入。
            key: ValueKey(CoverLoader.identityKey(drama)),
            drama: drama,
            repository: AppScope.of(context).repository,
            placeholder: placeholder,
            decodeWidth: decodeWidth,
            fadeIn: fadeIn,
          )
        : placeholder;
    final blurred =
        CoverBlurScope.of(context)?.blurs(drama, explore: exploreBlur) ?? false;
    if (blurred) {
      image = FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: 96,
          height: 144,
          child: RepaintBoundary(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(
                sigmaX: 8,
                sigmaY: 8,
                tileMode: TileMode.clamp,
              ),
              child: image,
            ),
          ),
        ),
      );
    }
    return ClipRSuperellipse(
      borderRadius: BorderRadius.circular(radius),
      child: Stack(
        fit: StackFit.expand,
        children: [
          image,
          if (details)
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.center,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Color(0xC7000000)],
                  ),
                ),
              ),
            ),
          if (details &&
              (drama.badge.isNotEmpty ||
                  drama.episodes > 0 &&
                      !SourceSite.byId(drama.source).image))
            Positioned(
              left: 9,
              bottom: 9,
              child: Text(
                drama.badge.isNotEmpty
                    ? drama.badge
                    : SourceSite.byId(drama.source).image
                    ? ''
                    : SourceSite.byId(drama.source).comic
                    ? tr('共 {0} 话', [drama.episodes])
                    : tr('共 {0} 集', [drama.episodes]),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          if (details && showScore && drama.score.isNotEmpty)
            Positioned(
              right: 9,
              bottom: 9,
              child: Text(
                drama.score,
                style: const TextStyle(
                  color: Color(0xFFFFC542),
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          if (details && drama.vip)
            Positioned(
              left: rank == null ? 8 : null,
              right: rank == null ? null : 8,
              top: 8,
              child: const VipBadge(),
            ),
          if (rank case final rank?)
            Positioned(left: 0, top: 0, child: RankBadge(rank: rank)),
        ],
      ),
    );
  }
}

class RankBadge extends StatelessWidget {
  const RankBadge({super.key, required this.rank});
  final int rank;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final top = rank <= 3;
    return Container(
      constraints: const BoxConstraints(minWidth: 28),
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: !top
            ? const Color(0x8C000000)
            : theme.brightness == Brightness.dark
            ? theme.colorScheme.inversePrimary
            : theme.colorScheme.primary,
        borderRadius: const BorderRadius.only(bottomRight: Radius.circular(10)),
      ),
      child: Text(
        '$rank',
        style: TextStyle(
          color: Colors.white,
          fontSize: top ? 15 : 13,
          fontWeight: FontWeight.w800,
          height: 1,
        ),
      ),
    );
  }
}

class CoverImage extends StatefulWidget {
  const CoverImage({
    super.key,
    required this.drama,
    required this.repository,
    required this.placeholder,
    this.retryable = true,
    this.decodeWidth = defaultDecodeWidth,
    this.fadeIn = true,
  });
  static const defaultDecodeWidth = 380;
  final Drama drama;
  final AppRepository repository;
  final Widget placeholder;
  final bool retryable;
  final int decodeWidth;
  final bool fadeIn;

  @override
  State<CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<CoverImage>
    with SingleTickerProviderStateMixin {
  CoverRequest? _request;
  Future<CoverAsset>? _asset;
  CoverAsset? _direct;
  // 封面身份变化重载时保留旧图垫底，不回落占位闪一下。
  CoverAsset? _previous;
  AnimationController? _fadeController;
  CurvedAnimation? _fadeOpacity;
  final _opacityProxy = ProxyAnimation(kAlwaysCompleteAnimation);
  Duration _fadeDuration = Motion.medium;
  bool _asyncDecoding = false;
  bool _fadeComplete = false;
  int _revision = 0;
  int _forceRevision = 0;
  // 已成功出图的资产锁存：重载/清解码缓存时垫底，不白闪。
  CoverAsset? _shown;
  bool _failed = false;
  bool _retryOnFailure = false;
  bool _retryQueued = false;
  bool _cacheRecovered = false;
  CoverAsset? _failedAsset;

  /// 同步命中已加载资产（滚动回收/刷新重建）：首帧直接出图，
  /// 解码未就绪也不闪占位图标、不重播淡入。
  bool _instant = false;

  @override
  void initState() {
    super.initState();
    _revision = widget.repository.catalogUpdates.coverRevision(widget.drama);
    _forceRevision = widget.repository.catalogUpdates.coverForceRevision(
      widget.drama,
    );
    widget.repository.catalogUpdates.addDramaListener(
      widget.drama,
      _metadataChanged,
    );
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _fadeDuration = Motion.of(context, Motion.medium);
  }

  @override
  void didUpdateWidget(covariant CoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository ||
        oldWidget.drama.id != widget.drama.id ||
        oldWidget.drama.source != widget.drama.source) {
      oldWidget.repository.catalogUpdates.removeDramaListener(
        oldWidget.drama,
        _metadataChanged,
      );
      widget.repository.catalogUpdates.addDramaListener(
        widget.drama,
        _metadataChanged,
      );
    }
    // 只换了签名参数的封面 URL（稳定身份不变）不重载：
    // 继续显示已出图的封面，刷新不闪。失败态例外：刷新
    // 拿到新签名时要重试，否则失败占位一直挂着。
    if (oldWidget.repository != widget.repository ||
        CoverLoader.identityKey(oldWidget.drama) !=
            CoverLoader.identityKey(widget.drama) ||
        (_failed && oldWidget.drama.cover != widget.drama.cover)) {
      _failed = _retryOnFailure = _cacheRecovered = false;
      _failedAsset = null;
      if (oldWidget.drama.id == widget.drama.id &&
          oldWidget.drama.source == widget.drama.source) {
        _previous = _shown ?? _direct;
      } else {
        // 换了剧：旧图垫底/失败回退都不能串到新剧。
        _previous = null;
        _shown = null;
      }
      _revision = widget.repository.catalogUpdates.coverRevision(widget.drama);
      _load();
    }
  }

  void _resetFade() {
    _opacityProxy.parent = kAlwaysCompleteAnimation;
    _fadeOpacity?.dispose();
    _fadeOpacity = null;
    _fadeController?.dispose();
    _fadeController = null;
    _asyncDecoding = false;
    _fadeComplete = false;
  }

  void _startFade() {
    if (_fadeComplete || _fadeController != null) return;
    if (_fadeDuration == Duration.zero) {
      _fadeComplete = true;
      return;
    }
    final controller = _fadeController = AnimationController(
      vsync: this,
      duration: _fadeDuration,
    );
    final opacity = _fadeOpacity = CurvedAnimation(
      parent: controller,
      curve: Motion.standard,
    );
    _opacityProxy.parent = opacity;
    controller.addStatusListener((status) {
      if (status != AnimationStatus.completed) return;
      _opacityProxy.parent = kAlwaysCompleteAnimation;
      _fadeOpacity?.dispose();
      _fadeOpacity = null;
      _fadeController?.dispose();
      _fadeController = null;
      if (mounted) setState(() => _fadeComplete = true);
    });
    controller.forward();
  }

  @override
  void dispose() {
    _request?.cancel();
    _resetFade();
    widget.repository.catalogUpdates.removeDramaListener(
      widget.drama,
      _metadataChanged,
    );
    super.dispose();
  }

  void _load({bool allowCached = true}) {
    _request?.cancel();
    _request = null;
    _resetFade();
    _instant = false;
    if (allowCached) {
      final peeked = CoverLoader.peek(widget.drama);
      if (peeked != null) {
        _direct = peeked;
        _asset = null;
        _instant = true;
        return;
      }
      final cached = widget.repository.cachedCover(widget.drama);
      if (cached != null) {
        _direct = cached;
        _asset = null;
        _instant = true;
        return;
      }
      _direct = null;
      _asset = CoverLoader.cached(widget.repository, widget.drama);
      if (_asset != null) return;
    } else {
      _direct = null;
    }
    final request = _request = CoverLoader.request(
      widget.repository,
      widget.drama,
    );
    _asset = request.asset;
  }

  void _metadataChanged() {
    final updates = widget.repository.catalogUpdates;
    final force = updates.coverForceRevision(widget.drama);
    if (force != _forceRevision) {
      // 手动下拉刷新：绕过成功锁存强制重取，旧图垫底不白闪。
      _forceRevision = force;
      _previous = _shown ?? _direct;
      _retry(_shown ?? _direct);
      return;
    }
    final revision = updates.coverRevision(widget.drama);
    if (revision == _revision) return;
    _revision = revision;
    _retryOnFailure = true;
    if (_failed) _queueRetry();
  }

  void _queueRetry() {
    if (_retryQueued || !_retryOnFailure) return;
    _retryQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _retryQueued = false;
      if (!mounted || !_retryOnFailure) return;
      _retryOnFailure = false;
      _retry(_failedAsset);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _retry(CoverAsset? asset) async {
    if (asset?.path case final filePath?) {
      await ResizeImage.resizeIfNeeded(
        widget.decodeWidth,
        null,
        FileImage(File(filePath)),
      ).evict();
    } else if (asset?.bytes case final bytes?) {
      await ResizeImage.resizeIfNeeded(
        widget.decodeWidth,
        null,
        MemoryImage(bytes),
      ).evict();
    }
    if (!mounted) return;
    _request?.cancel();
    CoverLoader.forget(widget.drama);
    // 用详情 publish 的最新封面 URL 强制重取；成功后重新
    // 锁存，否则回列表按旧 URL 重下、签名过期即空白。
    // 失败时 build 回退 _previous 已出图封面，不打成占位。
    final drama = widget.drama;
    setState(() {
      _request = null;
      _direct = null;
      _instant = false;
      _resetFade();
      _failed = _retryOnFailure = false;
      _failedAsset = null;
      _asset = widget.repository
          .cover(
            widget.repository.catalogUpdates.current(drama),
            force: true,
          )
          .then((asset) {
            CoverLoader.remember(drama, asset);
            return asset;
          });
    });
  }

  Widget _failure(CoverAsset? asset) {
    if (_direct != null && !_cacheRecovered) {
      _cacheRecovered = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.repository.forgetCover(widget.drama);
        CoverLoader.forget(widget.drama);
        setState(() => _load(allowCached: false));
      });
      return widget.placeholder;
    }
    _failed = true;
    _failedAsset = asset;
    if (_retryOnFailure) _queueRetry();
    if (!widget.retryable) return widget.placeholder;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.placeholder,
        Center(
          child: IconButton(
            tooltip: tr('重试海报'),
            onPressed: () => _retry(asset),
            icon: Icon(
              Icons.refresh_rounded,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _frameBuilder(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (frame == null && _shown != null && _previous != null) {
      return _image(_previous!);
    }
    if (wasSynchronouslyLoaded || _fadeComplete) return child;
    if (!widget.fadeIn) {
      // 不淡入：解码未就绪显占位，帧到即出图。
      return frame == null ? widget.placeholder : child;
    }
    // 高清层（decodeWidth>默认）与列表低清是不同解码缓存键，
    // 异步解码完成硬切会闪：帧到达后淡入盖住低清垫底。
    final hdLayer = widget.decodeWidth > CoverImage.defaultDecodeWidth;
    if (_instant && !hdLayer) return child;
    if (frame == null) {
      _asyncDecoding = true;
      return widget.placeholder;
    }
    if (!_asyncDecoding) return child;
    if (_fadeController == null) {
      _startFade();
      if (_fadeComplete) return child;
    }
    return Stack(fit: StackFit.expand, children: [widget.placeholder, child]);
  }

  @override
  Widget build(BuildContext context) {
    if (_direct case final direct?) return _image(direct);
    return FutureBuilder<CoverAsset>(
      future: _asset,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          final previous = _previous ?? _shown;
          return previous != null ? _image(previous) : widget.placeholder;
        }
        if (snapshot.hasError || !snapshot.hasData) {
          // 强制重取/重试失败但旧封面已出图：继续显示旧图，
          // 不因一次网络失败把好封面打成占位。旧图本身坏了
          // 会走 _image 的 errorBuilder 落到失败态，不循环。
          final previous = _previous ?? _shown;
          if (previous != null) return _image(previous);
          return _failure(null);
        }
        _previous = null;
        return _image(snapshot.data!);
      },
    );
  }

  Widget _image(CoverAsset asset) {
    _shown = asset;
    final opacity = _fadeComplete ? null : _opacityProxy;
    if (asset.bytes case final bytes?) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        cacheWidth: widget.decodeWidth,
        opacity: opacity,
        excludeFromSemantics: true,
        frameBuilder: _frameBuilder,
        errorBuilder: (_, _, _) => _failure(asset),
      );
    }
    final path = asset.path;
    if (path == null || path.isEmpty) return widget.placeholder;
    return Image.file(
      File(path),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      cacheWidth: widget.decodeWidth,
      opacity: opacity,
      excludeFromSemantics: true,
      frameBuilder: _frameBuilder,
      errorBuilder: (_, _, _) => _failure(asset),
    );
  }
}
