import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'drama_feed.dart';
import 'local_store.dart';
import 'models.dart';
import 'ranking_models.dart';
import 'source_catalog.dart';

const recommendTab = CatalogCategory('app:recommend', '推荐');

CatalogCategory rankingTab(RankingBoard board) =>
    CatalogCategory('app:rank:${board.id}', board.name);

class _ExploreSignal extends ChangeNotifier {
  void emit() => notifyListeners();
}

class ExploreFeed extends ChangeNotifier {
  ExploreFeed(this.repository, this.store) {
    store.addListener(_storeChanged);
    repository.catalogUpdates.addListener(_metadataChanged);
    _open();
    _storeSignature = _captureStoreSignature();
  }
  final AppRepository repository;
  final LocalStore store;
  final _structure = _ExploreSignal();
  SourceCatalog? _catalog;
  CatalogCategory _tab = CatalogCategory.all;
  DramaFeed? _feed;
  final _feeds = <String, DramaFeed>{};
  final _rankings = <String, Map<String, int>>{};
  Object? _storeSignature;
  List<CatalogCategory>? _tabsCache;
  int _tabsRevision = -1;
  String? _resumeSource;
  String? _resumeTab;
  int _resumeRevision = -1;
  WatchEntry? _resumeEntry;
  bool _disposed = false;

  Listenable get structure => _structure;
  SourceSite? get source => _catalog?.source;
  DramaFeed? get feed => _feed;
  CatalogCategory get tab => _tab;
  bool get recommending => _tab.id == recommendTab.id;

  Object _captureStoreSignature() {
    final currentSource = store.source;
    final banner = store.exploreBanner;
    WatchEntry? resume;
    if (banner && currentSource.isNotEmpty) {
      for (final entry in store.history) {
        if (entry.drama.source == currentSource) {
          resume = entry;
          break;
        }
      }
    }
    return (
      currentSource,
      banner,
      store.libraryRevision,
      resume?.drama.id,
      resume?.episode,
      resume?.finished,
      resume?.drama.episodes,
      resume?.drama.title,
      resume?.drama.cover,
      SourceSite.values,
    );
  }

  List<CatalogCategory> get tabs {
    final catalog = _catalog;
    if (catalog == null) return const [];
    final cached = _tabsCache;
    if (cached != null && _tabsRevision == catalog.revision) return cached;
    _tabsRevision = catalog.revision;
    // 分类按源本身来，不合成「全部」；源自带的「全部」在
    // categories 里原样出现。榜单仍排在源分类之前。
    return _tabsCache = [
      if (catalog.recommends) recommendTab,
      for (final board in catalog.boards) rankingTab(board),
      ...catalog.categories,
    ];
  }

  int? rankOf(Drama drama) => rankIn(_tab, drama);
  WatchEntry? get resume => resumeIn(_tab);
  Drama? get featured => featuredIn(_tab);
  List<Drama> get items => itemsIn(_tab);

  DramaFeed feedOf(CatalogCategory tab) => _feeds[tab.id] ?? _create(tab);

  int? rankIn(CatalogCategory tab, Drama drama) => _rankings[tab.id]?[drama.id];

  WatchEntry? resumeIn(CatalogCategory tab) {
    if (!store.exploreBanner) return null;
    final source = this.source;
    final catalog = _catalog;
    if (source == null || catalog == null) return null;
    // 继续观看只挂在落地页：有推荐挂推荐，否则挂源的第一个
    // 真实分类（分类未到时是占位「全部」，到达后随之迁移）。
    final home = catalog.recommends
        ? recommendTab.id
        : catalog.categories.first.id;
    if (tab.id != home) return null;
    final revision = store.libraryRevision;
    if (_resumeSource == source.id &&
        _resumeTab == tab.id &&
        _resumeRevision == revision) {
      return _resumeEntry;
    }
    _resumeSource = source.id;
    _resumeTab = tab.id;
    _resumeRevision = revision;
    return _resumeEntry = store.history
        .where((entry) => entry.drama.source == source.id)
        .firstOrNull;
  }

  /// 青少年模式过滤限制级源条目（当前源本身限制级时 store.source
  /// 已自动切走，这里再挡同列表里混入的其他限制级源内容）。
  List<Drama> _visible(List<Drama> items) => store.youthMode
      ? [
          for (final drama in items)
            if (!SourceSite.isAdult(drama.source)) drama,
        ]
      : items;

  Drama? featuredIn(CatalogCategory tab) =>
      store.exploreBanner && tab.id == recommendTab.id && resumeIn(tab) == null
      ? _visible(_feeds[tab.id]?.items ?? const <Drama>[]).firstOrNull
      : null;

  List<Drama> itemsIn(CatalogCategory tab) {
    final items = _visible(_feeds[tab.id]?.items ?? const <Drama>[]);
    return featuredIn(tab) == null ? items : items.skip(1).toList();
  }

  void select(String id) {
    if (id == _tab.id) return;
    final tab = tabs.where((tab) => tab.id == id).firstOrNull;
    if (tab != null) _select(tab);
  }

  Future<void> refresh() async {
    final catalog = _catalog;
    if (catalog == null) return;
    if (!catalog.categoriesLoaded) {
      unawaited(_loadCategories(catalog, force: true));
    }
    await _feed?.reload(force: true);
  }

  void _open() {
    final id = store.source;
    if (id == _catalog?.source.id) return;
    unawaited(repository.cancelCatalog());
    unawaited(repository.cancelCategories());
    unawaited(repository.cancelRecommendations());
    _dropFeeds();
    _tabsCache = null;
    _tabsRevision = -1;
    _resumeSource = null;
    _resumeTab = null;
    _resumeRevision = -1;
    _resumeEntry = null;
    if (id.isEmpty) {
      _catalog = null;
      return;
    }
    final catalog = _catalog = SourceCatalog(repository, SourceSite.byId(id));
    // 无推荐时先落在占位「全部」看首页内容，源分类到达后
    // _adoptCategories 会切到源的第一个真实分类。
    _select(catalog.recommends ? recommendTab : CatalogCategory.all);
    unawaited(_loadCategories(catalog));
  }

  Future<void> _loadCategories(
    SourceCatalog catalog, {
    bool force = false,
  }) async {
    try {
      await catalog.loadCategories(force: force);
    } catch (_) {}
    if (_disposed || catalog != _catalog) return;
    _tabsCache = null;
    _tabsRevision = -1;
    if (catalog.categoriesLoaded) _adoptCategories(catalog);
    _prefetch();
    _notify(structural: true);
  }

  /// 源分类到达后校正当前页：占位「全部」或已消失的分类切到
  /// 源的第一个真实分类；源自带 id 为空的分类保留并换成源给的
  /// 名字；推荐/榜单页不动。
  void _adoptCategories(SourceCatalog catalog) {
    if (recommending) return;
    final categories = catalog.categories;
    final current = categories
        .where((category) => category.id == _tab.id)
        .firstOrNull;
    if (current != null) {
      _tab = current;
      return;
    }
    if (tabs.any((tab) => tab.id == _tab.id)) return;
    _select(categories.first);
  }

  void _select(CatalogCategory tab) {
    if (recommending) unawaited(repository.cancelRecommendations());
    _tab = tab;
    final kept = _feeds[tab.id];
    final feed = _feed = kept ?? _create(tab);
    if (feed.items.isEmpty && !feed.loading) unawaited(feed.reload());
    _prefetch();
    _notify(structural: true);
  }

  DramaFeed _create(CatalogCategory tab) {
    final catalog = _catalog!;
    final board = catalog.boards
        .where((board) => rankingTab(board).id == tab.id)
        .firstOrNull;
    final ranks = _rankings[tab.id] = <String, int>{};
    final feed = _feeds[tab.id] = tab.id == recommendTab.id
        ? DramaFeed(
            cumulative: true,
            load: (page, force) =>
                _saved(catalog.recommendations(more: page > 1, force: force)),
          )
        : board != null
        ? DramaFeed(
            load: (page, force) =>
                _saved(_ranking(catalog, board, ranks, page, force)),
          )
        : DramaFeed(
            cached: () => catalog.cached(tab),
            load: (page, force) => _saved(
              catalog.fetch(tab, page: page, lane: _lane(tab), force: force),
            ),
          );
    unawaited(feed.reload());
    feed.addListener(() => _feedChanged(feed));
    return feed;
  }

  String _lane(CatalogCategory tab) {
    if (tab.id == _tab.id) return '';
    final tabs = this.tabs;
    final index = tabs.indexWhere((item) => item.id == tab.id);
    final current = tabs.indexWhere((item) => item.id == _tab.id);
    return index < current ? 'behind' : 'ahead';
  }

  void _feedChanged(DramaFeed changed) {
    if (identical(changed, _feed)) _prefetch();
    _notify();
  }

  void _prefetch() {
    final feed = _feed;
    if (feed == null ||
        feed.loading ||
        feed.loadingMore ||
        feed.items.isEmpty ||
        feed.error.isNotEmpty) {
      return;
    }
    final tabs = this.tabs;
    final index = tabs.indexWhere((tab) => tab.id == _tab.id);
    if (index < 0) return;
    for (final neighbor in [index + 1]) { // 只预取下一分类，少抢实例锁
      if (neighbor < 0 || neighbor >= tabs.length) continue;
      final tab = tabs[neighbor];
      if (_feeds.containsKey(tab.id)) continue;
      _create(tab);
    }
  }

  Future<CatalogPage> _ranking(
    SourceCatalog catalog,
    RankingBoard board,
    Map<String, int> ranks,
    int page,
    bool force,
  ) async {
    final result = await catalog.ranking(board, page: page, force: force);
    for (final item in result.items) {
      ranks[item.drama.id] = item.rank;
    }
    return CatalogPage(
      [for (final item in result.items) item.drama],
      hasMore: result.hasMore,
      warning: result.warning,
      page: result.page,
    );
  }

  Future<CatalogPage> _saved(Future<CatalogPage> request) async {
    final page = await request;
    unawaited(store.refreshDramas(page.items).catchError((Object _) {}));
    return page;
  }

  void _storeChanged() {
    final beforeSource = _catalog?.source.id;
    _open();
    final nextSignature = _captureStoreSignature();
    if (_catalog?.source.id != beforeSource ||
        nextSignature != _storeSignature) {
      _storeSignature = nextSignature;
      _notify(structural: true);
    }
  }

  void _metadataChanged() {
    final drama = repository.catalogUpdates.latest;
    if (drama == null || drama.source != source?.id) return;
    _catalog?.remember([drama]);
    for (final feed in _feeds.values) {
      feed.update(drama);
    }
    unawaited(store.refreshDrama(drama).catchError((Object _) {}));
  }

  void _dropFeeds() {
    for (final feed in _feeds.values) {
      feed.dispose();
    }
    _feeds.clear();
    _rankings.clear();
    _feed = null;
  }

  void _notify({bool structural = false}) {
    if (_disposed) return;
    notifyListeners();
    if (structural) _structure.emit();
  }

  @override
  void dispose() {
    _disposed = true;
    store.removeListener(_storeChanged);
    repository.catalogUpdates.removeListener(_metadataChanged);
    _dropFeeds();
    _structure.dispose();
    unawaited(repository.cancelCatalog());
    unawaited(repository.cancelCategories());
    unawaited(repository.cancelRecommendations());
    super.dispose();
  }
}
