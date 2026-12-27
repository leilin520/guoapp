import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../widgets/bar_button.dart';
import '../widgets/status_view.dart';
import 'comic_page_image.dart';

enum ComicReadMode { scroll, page }

/// 漫画/图集阅读器：漫画默认竖向滚动长图，图集默认单图翻页；
/// 顶栏可切换模式，翻页模式支持双指/双击缩放。上下章切换，
/// 阅读进度写入历史（章节号 + 页码）。
class ComicReaderPage extends StatefulWidget {
  const ComicReaderPage({
    super.key,
    required this.store,
    required this.drama,
    required this.episodes,
    required this.initialIndex,
    this.initialPage = 0,
  });
  final LocalStore store;
  final Drama drama;
  final List<Episode> episodes;
  final int initialIndex;
  final int initialPage;

  @override
  State<ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<ComicReaderPage> {
  late var _index = widget.episodes.isEmpty
      ? 0
      : widget.initialIndex.clamp(0, widget.episodes.length - 1);
  // 图集默认单图；有续读页码时也用单图定位（竖滚无法精确跳页）。
  late ComicReadMode _mode =
      SourceSite.byId(widget.drama.source).image || widget.initialPage > 0
      ? ComicReadMode.page
      : ComicReadMode.scroll;
  final _pagesCache = <int, Future<List<ComicPage>>>{};
  List<ComicPage> _pages = const [];
  var _page = 0;
  var _barsVisible = true;
  PageController? _pageController;
  final _scrollController = ScrollController();
  Timer? _saveTimer;

  Episode get _episode => widget.episodes[_index];
  bool get _hasPrevious => _index > 0;
  bool get _hasNext => _index + 1 < widget.episodes.length;

  String get _chapterLabel => _episode.named
      ? _episode.title.trim()
      : tr('第{0}话', [_episode.number]);

  @override
  void initState() {
    super.initState();
    _page = widget.initialPage;
  }

  @override
  void dispose() {
    // 退出前把最后一页进度落盘，不等防抖 timer；惯性滚动中
    // 退出时 ScrollEnd 还没来，先按当前偏移同步页码。
    _syncScrollPage();
    _saveProgress(immediate: true);
    _saveTimer?.cancel();
    _pageController?.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<List<ComicPage>> _loadPages(int index) {
    return _pagesCache.putIfAbsent(index, () async {
      final repository = AppScope.of(context).repository;
      try {
        return await repository.comicPages(
          widget.drama,
          widget.episodes[index],
        );
      } catch (_) {
        _pagesCache.remove(index);
        rethrow;
      }
    });
  }

  void _onPagesLoaded(List<ComicPage> pages) {
    if (identical(_pages, pages)) return;
    _pages = pages;
    if (_page >= pages.length) _page = pages.length - 1;
    if (_page < 0) _page = 0;
    _saveProgress();
    // 预取下一章页列表（只取列表，不预下载图片）。
    if (_hasNext) unawaited(_loadPages(_index + 1).catchError((_) => pages));
  }

  void _saveProgress({bool immediate = false}) {
    if (_pages.isEmpty) return;
    // 快照后再防抖：timer 触发时现读 _episode/_page 会在
    // 切章后把旧进度写到新章（position 0 / duration 0）。
    final episode = _episode.number;
    final page = _page;
    final total = _pages.length;
    _saveTimer?.cancel();
    void write() {
      unawaited(
        widget.store
            .saveWatch(
              WatchEntry(
                drama: widget.drama,
                episode: episode,
                position: page.toDouble(),
                // duration 存总页数+1：翻到最后一页不算读完
                // （finished 是 position>=duration-1 的视频语义），
                // 末页可续读，读完靠切下一话推进。
                duration: (total + 1).toDouble(),
                updatedAt: DateTime.now(),
              ),
              quiet: true,
            )
            .catchError((Object _) {}),
      );
    }

    if (immediate) {
      write();
    } else {
      _saveTimer = Timer(const Duration(milliseconds: 600), write);
    }
  }

  // 旧 PageView 还没 rebuild 时 dispose 其 controller 可能
  // assert，延到帧后释放。
  void _disposePageController() {
    final controller = _pageController;
    _pageController = null;
    if (controller != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    }
  }

  void _openChapter(int index) {
    if (index < 0 || index >= widget.episodes.length || index == _index) {
      return;
    }
    _syncScrollPage();
    _saveProgress(immediate: true);
    setState(() {
      _index = index;
      _pages = const [];
      _page = 0;
    });
    _disposePageController();
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  void _setMode(ComicReadMode mode) {
    if (mode == _mode) return;
    _syncScrollPage();
    setState(() => _mode = mode);
    _disposePageController();
    if (mode == ComicReadMode.scroll && _pages.length > 1 && _page > 0) {
      // 切回竖滚按当前页比例定位，不回章首（页高不一，近似）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        final position = _scrollController.position;
        if (position.maxScrollExtent > 0) {
          _scrollController.jumpTo(
            position.maxScrollExtent * _page / (_pages.length - 1),
          );
        }
      });
    }
  }

  /// 竖滚按滚动比例估算当前页（页高不一，近似）。
  int? _scrollPageEstimate() {
    if (_mode != ComicReadMode.scroll ||
        _pages.length < 2 ||
        !_scrollController.hasClients) {
      return null;
    }
    final position = _scrollController.position;
    if (position.maxScrollExtent <= 0) return null;
    return (position.pixels / position.maxScrollExtent * (_pages.length - 1))
        .round()
        .clamp(0, _pages.length - 1);
  }

  /// 不 setState 地同步竖滚页码：dispose/切章/切模式前用，
  /// 惯性滚动中 ScrollEnd 未到也不丢最后一页进度。
  void _syncScrollPage() {
    final page = _scrollPageEstimate();
    if (page != null) _page = page;
  }

  /// 竖滚滚动结束追踪页码并保存进度（不追踪则竖滚读完整话
  /// 退出续读仍回章首）。
  void _trackScrollPage(List<ComicPage> pages) {
    if (!identical(pages, _pages)) return;
    final page = _scrollPageEstimate();
    if (page == null) return;
    if (page != _page) setState(() => _page = page);
    _saveProgress();
  }

  void _turnPage(int delta) {
    if (_pages.isEmpty) return;
    if (_mode == ComicReadMode.scroll && _scrollController.hasClients) {
      // 竖滚按键滚一屏（到顶/底再切话），页码由滚动追踪更新。
      final position = _scrollController.position;
      if (delta > 0 && position.pixels >= position.maxScrollExtent - 1) {
        if (_hasNext) _openChapter(_index + 1);
        return;
      }
      if (delta < 0 && position.pixels <= 1) {
        if (_hasPrevious) _openChapter(_index - 1);
        return;
      }
      unawaited(
        _scrollController.animateTo(
          (position.pixels + delta * position.viewportDimension * 0.9).clamp(
            0.0,
            position.maxScrollExtent,
          ),
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        ),
      );
      return;
    }
    final next = _page + delta;
    if (next < 0) {
      if (_hasPrevious) _openChapter(_index - 1);
      return;
    }
    if (next >= _pages.length) {
      if (_hasNext) _openChapter(_index + 1);
      return;
    }
    if (_mode == ComicReadMode.page) {
      _pageController?.animateToPage(
        next,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } else {
      setState(() => _page = next);
      _saveProgress();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        autofocus: true,
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent) return KeyEventResult.ignored;
          return switch (event.logicalKey) {
            LogicalKeyboardKey.arrowRight ||
            LogicalKeyboardKey.pageDown ||
            LogicalKeyboardKey.space => () {
              _turnPage(1);
              return KeyEventResult.handled;
            }(),
            LogicalKeyboardKey.arrowLeft ||
            LogicalKeyboardKey.pageUp => () {
              _turnPage(-1);
              return KeyEventResult.handled;
            }(),
            LogicalKeyboardKey.escape => () {
              Navigator.of(context).maybePop();
              return KeyEventResult.handled;
            }(),
            _ => KeyEventResult.ignored,
          };
        },
        child: Stack(
          children: [
            Positioned.fill(child: _body()),
            if (_barsVisible) _topBar(),
            if (_barsVisible) _bottomBar(),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    return FutureBuilder<List<ComicPage>>(
      key: ValueKey('chapter-$_index'),
      future: _loadPages(_index),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return ColoredBox(
            color: Theme.of(context).colorScheme.surface,
            child: StatusView(
              title: tr('这一话加载失败'),
              message: '${snapshot.error}',
              icon: Icons.menu_book_outlined,
              action: tr('重试'),
              onAction: () => setState(() => _pagesCache.remove(_index)),
            ),
          );
        }
        final pages = snapshot.data;
        if (pages == null) {
          return const Center(
            child: CircularProgressIndicator(color: Colors.white),
          );
        }
        if (pages.isEmpty) {
          return ColoredBox(
            color: Theme.of(context).colorScheme.surface,
            child: StatusView(
              title: tr('这一话没有图片'),
              icon: Icons.menu_book_outlined,
            ),
          );
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _onPagesLoaded(pages);
        });
        return _mode == ComicReadMode.scroll
            ? _scrollBody(pages)
            : _pageBody(pages);
      },
    );
  }

  Widget _scrollBody(List<ComicPage> pages) {
    return GestureDetector(
      onTap: () => setState(() => _barsVisible = !_barsVisible),
      child: NotificationListener<ScrollEndNotification>(
        onNotification: (_) {
          _trackScrollPage(pages);
          return false;
        },
        child: ListView.builder(
        controller: _scrollController,
        padding: EdgeInsets.only(
          top: MediaQuery.paddingOf(context).top + 56,
          bottom: 24,
        ),
        itemCount: pages.length + 1,
        itemBuilder: (context, index) {
          if (index == pages.length) return _chapterFooter();
          return ComicPageImage(
            key: ValueKey('scroll-$_index-$index'),
            page: pages[index],
          );
          },
        ),
      ),
    );
  }

  Widget _chapterFooter() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      child: Column(
        children: [
          Text(
            tr('本话完'),
            style: const TextStyle(color: Colors.white70, fontSize: 14),
          ),
          const SizedBox(height: 14),
          if (_hasNext)
            FilledButton.icon(
              onPressed: () => _openChapter(_index + 1),
              icon: const Icon(Icons.arrow_forward_rounded),
              label: Text(tr('下一话')),
            )
          else
            Text(
              tr('已经是最后一话'),
              style: const TextStyle(color: Colors.white54, fontSize: 13),
            ),
        ],
      ),
    );
  }

  Widget _pageBody(List<ComicPage> pages) {
    _pageController ??= PageController(
      initialPage: _page.clamp(0, pages.length - 1),
    );
    return PageView.builder(
      controller: _pageController,
      itemCount: pages.length,
      onPageChanged: (index) {
        setState(() => _page = index);
        _saveProgress();
      },
      itemBuilder: (context, index) => _ZoomablePage(
        key: ValueKey('page-$_index-$index'),
        page: pages[index],
        onTap: () => setState(() => _barsVisible = !_barsVisible),
      ),
    );
  }

  Widget _topBar() {
    final top = MediaQuery.paddingOf(context).top;
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xCC000000), Color(0x00000000)],
          ),
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(8, top + 4, 8, 18),
          child: Row(
            children: [
              BarButton(
                icon: Icons.arrow_back_rounded,
                tooltip: tr('返回'),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.drama.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      _chapterLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              BarButton(
                icon: _mode == ComicReadMode.scroll
                    ? Icons.view_carousel_outlined
                    : Icons.view_day_outlined,
                tooltip: _mode == ComicReadMode.scroll
                    ? tr('单图翻页')
                    : tr('竖向滚动'),
                onPressed: () => _setMode(
                  _mode == ComicReadMode.scroll
                      ? ComicReadMode.page
                      : ComicReadMode.scroll,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bottomBar() {
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Color(0xCC000000), Color(0x00000000)],
          ),
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, 18, 12, bottom + 8),
          child: Row(
            children: [
              TextButton.icon(
                onPressed: _hasPrevious
                    ? () => _openChapter(_index - 1)
                    : null,
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
                label: Text(tr('上一话')),
                style: TextButton.styleFrom(foregroundColor: Colors.white),
              ),
              Expanded(
                child: Text(
                  _pages.isEmpty ? '' : '${_page + 1} / ${_pages.length}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ),
              TextButton.icon(
                onPressed: _hasNext ? () => _openChapter(_index + 1) : null,
                icon: const Icon(Icons.arrow_forward_rounded, size: 18),
                label: Text(tr('下一话')),
                style: TextButton.styleFrom(foregroundColor: Colors.white),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 单图翻页的一页：双指缩放 + 双击放大/还原，单击显隐工具栏。
class _ZoomablePage extends StatefulWidget {
  const _ZoomablePage({super.key, required this.page, required this.onTap});
  final ComicPage page;
  final VoidCallback onTap;

  @override
  State<_ZoomablePage> createState() => _ZoomablePageState();
}

class _ZoomablePageState extends State<_ZoomablePage> {
  final _transform = TransformationController();
  TapDownDetails? _doubleTapDetails;
  var _zoomed = false;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_onTransform);
  }

  void _onTransform() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.05;
    if (zoomed != _zoomed && mounted) setState(() => _zoomed = zoomed);
  }

  @override
  void dispose() {
    _transform.removeListener(_onTransform);
    _transform.dispose();
    super.dispose();
  }

  void _toggleZoom() {
    final scale = _transform.value.getMaxScaleOnAxis();
    if (scale > 1.05) {
      _transform.value = Matrix4.identity();
      return;
    }
    final position = _doubleTapDetails?.localPosition ?? Offset.zero;
    const target = 2.5;
    // ignore: deprecated_member_use
    _transform.value = Matrix4.identity()
      // ignore: deprecated_member_use
      ..translate(-position.dx * (target - 1), -position.dy * (target - 1))
      // ignore: deprecated_member_use
      ..scale(target, target);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onDoubleTapDown: (details) => _doubleTapDetails = details,
      onDoubleTap: _toggleZoom,
      child: InteractiveViewer(
        transformationController: _transform,
        // 未放大时不抢横滑，PageView 正常翻页。
        panEnabled: _zoomed,
        minScale: 1,
        maxScale: 5,
        child: Center(
          child: ComicPageImage(page: widget.page, fit: BoxFit.contain),
        ),
      ),
    );
  }
}
