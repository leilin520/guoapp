import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart' show openDramaDetail;
import '../modules/modules_page.dart';
import '../shell/app_shell.dart' show openPage;
import '../widgets/bar_button.dart';
import '../widgets/cover_image.dart';
import '../widgets/focus_ring.dart';
import '../widgets/page_header.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/search_field.dart';
import '../widgets/status_view.dart';

/// 音乐页（底栏「音乐」/电视主页音乐入口）：界面结构参考
/// Coda 的推荐/探索/我的三分区，但删掉其底部一行分区栏——
/// 当前分区作大标题，另外两个分区以文字按钮放在右上方切换。
/// 本身不带音源：聚合已装源中音乐/电台/音频/歌曲/有声类
/// 分类的第一页条目（见 [_MusicPageState._load]），点条目走
/// 现有详情的音频播放链（openDramaDetail autoplay）。
/// 迷你播放条复用 Shell 已有的 DockedPlaybackBar（底栏上方），
/// 本页不另做；歌词源数据里没有，播放页不伪造（见报告）。

const _musicWords = [
  '音乐',
  '音樂',
  '音源',
  '落雪',
  '电台',
  '電台',
  '音频',
  '音頻',
  '歌曲',
  '有声',
  '有聲',
  '广播',
  '廣播',
  '听书',
  '聽書',
  'music',
  'radio',
  'audio',
  'podcast',
];

bool musicLabelHit(String label) {
  final lower = label.toLowerCase();
  return _musicWords.any(lower.contains);
}

/// 条目本身算不算音乐/音频：显式 contentKind 判音频，或
/// 分类/徽标命中音乐词（与 models 的音频识别口径互补，
/// 补上「音乐/歌曲」这类 contentKind 未覆盖的词）。
bool isMusicDrama(Drama drama) =>
    drama.isAudio ||
    musicLabelHit(drama.category) ||
    musicLabelHit(drama.badge);

enum _Section { recommend, explore, mine }

extension on _Section {
  String get title => switch (this) {
    _Section.recommend => tr('推荐'),
    _Section.explore => tr('探索'),
    _Section.mine => tr('我的'),
  };
}

/// 一条聚合通道：某源的一个音乐类分类（或专用音乐源的
/// 首个分类）。[dedicated] 为源名/简介本身命中音乐词，
/// 这类源的条目不再逐条过滤（分类名可能为空/不带音乐词）。
typedef _Lane = ({
  SourceSite source,
  CatalogCategory category,
  bool dedicated,
});

class MusicPage extends StatefulWidget {
  const MusicPage({super.key, required this.store, this.showBack = false});
  final LocalStore store;

  /// 电视主页推二级页进入时显示返回按钮；底栏标签页不显示。
  final bool showBack;

  @override
  State<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends State<MusicPage> {
  var _section = _Section.recommend;
  var _loading = true;
  var _generation = 0;
  var _lanes = const <_Lane>[];
  var _pool = const <Drama>[];

  final _search = TextEditingController();
  var _searching = false;
  var _searchGeneration = 0;
  List<Drama>? _searchResults;
  var _sourceFilter = '';
  var _categoryFilter = '';
  final _random = math.Random();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _generation++;
    _searchGeneration++;
    _search.dispose();
    super.dispose();
  }

  List<SourceSite> get _audioSources {
    final seen = <String>{};
    return [
      for (final lane in _lanes)
        if (seen.add(lane.source.id)) lane.source,
    ];
  }

  bool _dedicated(String sourceId) =>
      _lanes.any((lane) => lane.source.id == sourceId && lane.dedicated);

  /// 聚合已装源的音乐类分类第一页：先并行探分类（限源数、
  /// 单源超时、限并发，防源多时卡住），再并行拉命中分类的
  /// 第一页，逐条到达即上屏。任一源失败/超时只跳过该源。
  Future<void> _load({bool force = false}) async {
    final generation = ++_generation;
    final repository = AppScope.of(context).repository;
    // permittedSources 是已装且当前用户可用的源；再过
    // allowsSource 排除被停用/青少年模式隐藏的源。
    final permitted = [
      for (final site in widget.store.permittedSources)
        if (widget.store.allowsSource(site.id)) site,
    ];
    // 源名/简介命中音乐词的排前面，限源数时先探它们。
    permitted.sort((a, b) {
      int rank(SourceSite site) =>
          musicLabelHit(site.name) || musicLabelHit(site.description)
          ? 0
          : 1;
      return rank(a).compareTo(rank(b));
    });
    final sources = permitted.take(24).toList();
    setState(() {
      _loading = true;
      _lanes = const [];
      _pool = const [];
    });

    final lanes = <_Lane>[];
    var cursor = 0;
    Future<void> probe() async {
      while (cursor < sources.length && generation == _generation) {
        final source = sources[cursor++];
        final dedicated =
            musicLabelHit(source.name) || musicLabelHit(source.description);
        var categories = const <CatalogCategory>[];
        try {
          categories = await repository
              .categories(source.id, force: force)
              .timeout(const Duration(seconds: 8));
        } catch (_) {
          // 单源分类失败/超时跳过，不影响其他源。
        }
        if (!mounted || generation != _generation) return;
        final hits = [
          for (final category in categories)
            if (musicLabelHit(category.name)) category,
        ].take(2);
        if (hits.isNotEmpty) {
          lanes.addAll([
            for (final category in hits)
              (source: source, category: category, dedicated: dedicated),
          ]);
        } else if (dedicated) {
          lanes.add((
            source: source,
            category: categories.firstOrNull ?? CatalogCategory.all,
            dedicated: true,
          ));
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < 6 && i < sources.length; i++) probe(),
    ]);
    if (!mounted || generation != _generation) return;
    // 通道上限：专用音乐源优先，其余按源顺序。
    lanes.sort((a, b) {
      final rank = (b.dedicated ? 1 : 0).compareTo(a.dedicated ? 1 : 0);
      if (rank != 0) return rank;
      return sources
          .indexOf(a.source)
          .compareTo(sources.indexOf(b.source));
    });
    final keptLanes = lanes.take(16).toList();
    setState(() => _lanes = keptLanes);

    final bySource = <String, List<Drama>>{};
    final seen = <String>{};
    var laneCursor = 0;
    Future<void> fetch() async {
      while (laneCursor < keptLanes.length && generation == _generation) {
        final lane = keptLanes[laneCursor++];
        var items = const <Drama>[];
        try {
          final page = await repository
              .catalog(
                lane.source.id,
                category: lane.category.id,
                page: 1,
                force: force,
              )
              .timeout(const Duration(seconds: 10));
          items = page.items;
        } catch (_) {
          // 单通道失败/超时跳过。
        }
        if (!mounted || generation != _generation) return;
        // 通道分类本身命中音乐词（或专用音乐源）：整页都算
        // 音乐；否则逐条按 isAudio/分类/徽标过滤。
        final acceptAll = lane.dedicated || musicLabelHit(lane.category.name);
        final bucket = bySource.putIfAbsent(lane.source.id, () => []);
        for (final drama in items) {
          if (bucket.length >= 30 || seen.length >= 120) break;
          if (drama.id.isEmpty || drama.title.isEmpty) continue;
          if (widget.store.youthHidden(drama.source)) continue;
          if (!acceptAll && !isMusicDrama(drama)) continue;
          if (seen.add(drama.id)) bucket.add(drama);
        }
        setState(() => _pool = _interleave(bySource));
      }
    }

    await Future.wait([
      for (var i = 0; i < 6 && i < keptLanes.length; i++) fetch(),
    ]);
    if (!mounted || generation != _generation) return;
    setState(() => _loading = false);
  }

  /// 多源条目轮流排，避免单个源占满推荐列表前排。
  List<Drama> _interleave(Map<String, List<Drama>> bySource) {
    final buckets = bySource.values.where((b) => b.isNotEmpty).toList();
    final result = <Drama>[];
    for (var i = 0; result.length < 120; i++) {
      var added = false;
      for (final bucket in buckets) {
        if (i < bucket.length) {
          result.add(bucket[i]);
          added = true;
        }
      }
      if (!added) break;
    }
    return result;
  }

  /// 探索搜索：在已发现的音乐源里搜（选了来源 chip 只搜
  /// 该源），结果逐条过滤音频后增量上屏。
  Future<void> _submitSearch(String text) async {
    final query = text.trim();
    if (query.isEmpty) {
      setState(() => _searchResults = null);
      return;
    }
    final generation = ++_searchGeneration;
    final repository = AppScope.of(context).repository;
    var sources = _audioSources;
    if (_sourceFilter.isNotEmpty) {
      sources = [
        for (final source in sources)
          if (source.id == _sourceFilter) source,
      ];
    }
    sources = sources.take(12).toList();
    setState(() {
      _searching = true;
      _searchResults = const [];
    });
    final seen = <String>{};
    final results = <Drama>[];
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < sources.length && generation == _searchGeneration) {
        final source = sources[cursor++];
        var items = const <Drama>[];
        try {
          final page = await repository
              .catalog(source.id, query: query, page: 1)
              .timeout(const Duration(seconds: 15));
          items = page.items;
        } catch (_) {
          // 单源搜索失败/超时跳过。
        }
        if (!mounted || generation != _searchGeneration) return;
        final acceptAll = _dedicated(source.id);
        for (final drama in items) {
          if (drama.id.isEmpty || drama.title.isEmpty) continue;
          if (widget.store.youthHidden(drama.source)) continue;
          if (!acceptAll && !isMusicDrama(drama)) continue;
          if (seen.add(drama.id)) results.add(drama);
        }
        setState(() => _searchResults = List.of(results));
      }
    }

    await Future.wait([
      for (var i = 0; i < 4 && i < sources.length; i++) worker(),
    ]);
    if (!mounted || generation != _searchGeneration) return;
    setState(() => _searching = false);
  }

  void _play(Drama drama) =>
      openDramaDetail(context, widget.store, drama, autoplay: true);

  Future<void> _openModules() async {
    await openPage<void>(context, (_) => ModulesPage(store: widget.store));
    if (mounted) unawaited(_load(force: true));
  }

  double get _inset => switch (AppScope.formFactorOf(context)) {
    FormFactor.phone => 16,
    FormFactor.television => 48,
    _ => 32,
  };

  double get _bottomInset =>
      AppScope.formFactorOf(context) == FormFactor.phone ? 110 : 32;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final others = [
      for (final section in _Section.values)
        if (section != _section) section,
    ];
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            PageHeader(
              title: _section.title,
              leading: widget.showBack
                  ? IconButton(
                      tooltip: tr('返回'),
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.arrow_back_rounded),
                    )
                  : null,
              actions: [
                BarButton(
                  icon: Icons.refresh_rounded,
                  tooltip: tr('刷新'),
                  // 加载中保持可用（空操作）：disabled 会让
                  // 电视遥控焦点被 unfocus 且加载完不恢复。
                  onPressed: _loading ? () {} : () => _load(force: true),
                ),
                for (final (index, section) in others.indexed)
                  FocusRing(
                    radius: 999,
                    child: TextButton(
                      // 电视推二级页进入时先落右上第一个分区
                      // 按钮，焦点可见、下移进内容区。
                      autofocus: television && widget.showBack && index == 0,
                      onPressed: () => setState(() => _section = section),
                      style: TextButton.styleFrom(
                        foregroundColor: Theme.of(
                          context,
                        ).colorScheme.onSurface,
                        textStyle: TextStyle(
                          fontSize: television ? 18 : 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      child: Text(section.title),
                    ),
                  ),
              ],
            ),
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: switch (_section) {
                _Section.recommend => _recommend(),
                _Section.explore => _explore(),
                _Section.mine => _mine(),
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _emptySource() => StatusView(
    title: tr('还没有音乐源'),
    message: tr('去模块安装带音乐/电台分类的源，或在模块手动导入落雪音乐源 JS，装好后回来刷新'),
    icon: Icons.music_note_outlined,
    action: tr('去模块'),
    autofocus: AppScope.of(context).television,
    onAction: _openModules,
  );

  // ---- 推荐 ----

  Widget _recommend() {
    if (_pool.isEmpty) {
      if (_loading) return StatusView.loading(title: tr('正在加载'));
      if (_lanes.isEmpty) return _emptySource();
      return StatusView(
        title: tr('暂无音乐'),
        message: tr('音乐源暂时没有返回条目，稍后刷新试试'),
        icon: Icons.music_off_outlined,
        action: tr('重试'),
        autofocus: AppScope.of(context).television,
        onAction: () => _load(force: true),
      );
    }
    final pool = _pool;
    return PullRefresh(
      onRefresh: () => _load(force: true),
      child: ListView.builder(
        padding: EdgeInsets.fromLTRB(_inset, 4, _inset, _bottomInset),
        itemCount: pool.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _cards(pool),
                const SizedBox(height: 22),
                Text(
                  tr('歌曲'),
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 6),
              ],
            );
          }
          final drama = pool[index - 1];
          return _SongRow(drama: drama, onTap: () => _play(drama));
        },
      ),
    );
  }

  Widget _cards(List<Drama> pool) {
    final days = DateTime.now().difference(DateTime(2024)).inDays;
    final daily = pool[days.abs() % pool.length];
    final roamCover = pool[(days.abs() + 7) % pool.length];
    final favorites = [
      for (final drama in widget.store.favorites)
        if (isMusicDrama(drama)) drama,
    ];
    final wide = AppScope.formFactorOf(context) != FormFactor.phone;
    return SizedBox(
      height: wide ? 168 : 148,
      child: ListView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        children: [
          _BigCard(
            title: tr('每日推荐'),
            subtitle: tr('{0} 首 · 点按播放', [pool.length]),
            cover: daily,
            wide: wide,
            onTap: () => _play(daily),
          ),
          const SizedBox(width: 14),
          _BigCard(
            title: tr('私人漫游'),
            subtitle: tr('随机播放一首'),
            cover: roamCover,
            wide: wide,
            onTap: () => _play(pool[_random.nextInt(pool.length)]),
          ),
          const SizedBox(width: 14),
          _BigCard(
            title: tr('喜欢的音乐'),
            subtitle: tr('{0} 首', [favorites.length]),
            cover: favorites.firstOrNull ?? pool.last,
            wide: wide,
            onTap: () => setState(() => _section = _Section.mine),
          ),
        ],
      ),
    );
  }

  // ---- 探索 ----

  Widget _explore() {
    final base = _searchResults ?? _pool;
    final displayed = [
      for (final drama in base)
        if ((_sourceFilter.isEmpty || drama.source == _sourceFilter) &&
            (_categoryFilter.isEmpty || drama.category == _categoryFilter))
          drama,
    ];
    final categories = <String>{
      for (final drama in base)
        if (drama.category.isNotEmpty) drama.category,
    }.toList();
    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(_inset, 0, _inset, 10),
          child: SearchField(
            hint: tr('在音乐源中搜索'),
            controller: _search,
            onSubmitted: _submitSearch,
            onChanged: (text) {
              if (text.trim().isEmpty && _searchResults != null) {
                _searchGeneration++;
                setState(() {
                  _searchResults = null;
                  _searching = false;
                });
              }
            },
            letterKeyboard: widget.store.televisionKeyboard,
          ),
        ),
        if (_audioSources.length > 1)
          _chipRow([
            (tr('全部'), _sourceFilter.isEmpty, () {
              setState(() => _sourceFilter = '');
            }),
            for (final source in _audioSources)
              (
                source.name,
                _sourceFilter == source.id,
                () => setState(() => _sourceFilter = source.id),
              ),
          ]),
        if (categories.length > 1)
          _chipRow([
            (tr('全部'), _categoryFilter.isEmpty, () {
              setState(() => _categoryFilter = '');
            }),
            for (final category in categories)
              (
                category,
                _categoryFilter == category,
                () => setState(() => _categoryFilter = category),
              ),
          ]),
        Expanded(child: _exploreBody(displayed)),
      ],
    );
  }

  Widget _exploreBody(List<Drama> displayed) {
    if (displayed.isEmpty) {
      if (_loading || _searching) {
        return StatusView.loading(title: tr('正在加载'));
      }
      if (_lanes.isEmpty) return _emptySource();
      return StatusView(
        title: tr('没有找到相关音乐'),
        message: tr('换个关键词或分类试试'),
        icon: Icons.search_off_rounded,
      );
    }
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(_inset, 4, _inset, _bottomInset),
      itemCount: displayed.length,
      itemBuilder: (context, index) {
        final drama = displayed[index];
        return _SongRow(drama: drama, onTap: () => _play(drama));
      },
    );
  }

  Widget _chipRow(List<(String, bool, VoidCallback)> chips) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        padding: EdgeInsets.symmetric(horizontal: _inset),
        children: [
          for (final (label, selected, onTap) in chips)
            Padding(
              padding: const EdgeInsets.only(right: 8, top: 4, bottom: 4),
              child: FocusRing(
                radius: 999,
                scale: 1.03,
                child: Material(
                  color: selected
                      ? colors.primaryContainer
                      : colors.surfaceContainer,
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onTap,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      child: Text(
                        label,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: selected
                              ? colors.onPrimaryContainer
                              : colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---- 我的 ----

  Widget _mine() {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final favorites = [
          for (final drama in widget.store.favorites)
            if (isMusicDrama(drama)) drama,
        ];
        final seen = <String>{};
        final recent = [
          for (final entry in widget.store.history)
            if (isMusicDrama(entry.drama) && seen.add(entry.drama.id))
              entry.drama,
        ];
        if (favorites.isEmpty && recent.isEmpty) {
          return StatusView(
            title: tr('喜欢的音乐'),
            message: tr('收藏或播放过的音乐会出现在这里'),
            icon: Icons.favorite_border_rounded,
          );
        }
        return ListView(
          padding: EdgeInsets.fromLTRB(_inset, 4, _inset, _bottomInset),
          children: [
            _mineSection(
              tr('喜欢的音乐'),
              favorites,
              tr('收藏的音乐会出现在这里'),
            ),
            const SizedBox(height: 18),
            _mineSection(tr('最近播放'), recent, tr('播放过的音乐会出现在这里')),
          ],
        );
      },
    );
  }

  Widget _mineSection(String title, List<Drama> items, String emptyHint) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: Theme.of(
            context,
          ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 6),
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text(
              emptyHint,
              style: TextStyle(color: colors.onSurfaceVariant),
            ),
          )
        else
          for (final drama in items)
            _SongRow(drama: drama, onTap: () => _play(drama)),
      ],
    );
  }
}

/// 推荐大卡：池中封面铺底 + 底部渐隐 + 标题/副标题。
class _BigCard extends StatelessWidget {
  const _BigCard({
    required this.title,
    required this.subtitle,
    required this.cover,
    required this.wide,
    required this.onTap,
  });
  final String title;
  final String subtitle;
  final Drama cover;
  final bool wide;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return FocusRing(
      radius: 20,
      scale: 1.03,
      child: SizedBox(
        width: wide ? 300 : 248,
        child: Material(
          borderRadius: BorderRadius.circular(20),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DramaCover(drama: cover, radius: 0, details: false),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [0.35, 1],
                      colors: [Colors.transparent, Color(0xB3000000)],
                    ),
                  ),
                ),
                Positioned(
                  left: 18,
                  right: 18,
                  bottom: 14,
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
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xD9FFFFFF),
                          fontSize: 13,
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
}

/// 歌曲行：方形封面 + 歌名 + 来源/分类。
class _SongRow extends StatelessWidget {
  const _SongRow({required this.drama, required this.onTap});
  final Drama drama;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final subtitle = [
      SourceSite.byId(drama.source).name,
      drama.category,
    ].where((part) => part.isNotEmpty).join(' · ');
    return FocusRing(
      radius: 14,
      scale: 1.02,
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: 52,
                  child: DramaCover(drama: drama, radius: 10, details: false),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        drama.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  Icons.play_arrow_rounded,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
