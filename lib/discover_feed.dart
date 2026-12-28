import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 发现页刮削数据：免费无 key 的公开榜单接口，数据与封面同源。
///
/// 原豆瓣 rexxar 榜单封面在 img*.doubanio.com，防盗链苛刻
/// （2026-12-27 VM 实测：无 Referer / Dart UA / 仅浏览器 UA
/// 均 418，浏览器 UA + Referer 才 200），真机经 Go 核心通道
/// 与直连都出不来。改用封面图床可裸直连的源（同日 VM 实测，
/// 无 UA 无 Referer / Dart UA 均 200）：
/// - 爱奇艺 pcw 推荐榜 pcw-api.iqiyi.com（channel 1 电影 /
///   2 电视剧 / 3 纪录片 / 4 动漫 / 6 综艺），封面
///   pic*.iqiyipic.com 120x160 竖图；
/// - B站 PGC 排行榜 api.bilibili.com/pgc/season/rank
///   （season_type 1 番剧 / 2 电影 / 3 纪录片 / 4 国创 /
///   5 电视剧 / 7 综艺），封面 i0.hdslb.com，带
///   @360w_480h_1c.jpg 缩略后缀（36KB，原图 PNG 713KB），
///   横图 ss_horizontal_cover 带 @720w_405h_1c.jpg；
/// - 猫眼 m.maoyan.com/ajax（movieOnInfoList 正在热映 /
///   comingList 即将上映 / mostExpected 最受期待），封面
///   p0.pipi.cn，imageMogr2 缩略到 360x480（47KB，
///   原图 899KB）。
/// 每分区多源顺序回退，任一源有数据即用；条目无封面直接
/// 丢弃，保证分区里每条都有可直连封面。点条目走全局搜索
/// 在已装站源里找播放源。
class DiscoverItem {
  const DiscoverItem({
    required this.id,
    required this.title,
    required this.cover,
    required this.rating,
    required this.year,
    required this.subtitle,
    required this.actors,
    this.backdrop = '',
    this.referer = '',
  });

  final String id;
  final String title;

  /// 竖版封面（可裸直连图床）。
  final String cover;

  /// 横版图（横幅轮播用），空时横幅回退 [cover]。
  final String backdrop;

  /// 封面直连/核心通道带上的 Referer（图床不校验，带上更稳）。
  final String referer;

  /// 评分（源站口径，0 表示暂无评分）。
  final double rating;
  final String year;

  /// 「2026 / 内地 / 更新至22集」一类信息行。
  final String subtitle;
  final List<String> actors;

  String get ratingLabel => rating > 0 ? rating.toStringAsFixed(1) : '';
}

class DiscoverSection {
  const DiscoverSection({required this.title, required this.items});
  final String title;
  final List<DiscoverItem> items;
}

class DiscoverFeed {
  const DiscoverFeed({required this.banner, required this.sections});

  /// 横幅轮播（热门电影前几条）。
  final List<DiscoverItem> banner;
  final List<DiscoverSection> sections;

  bool get isEmpty => banner.isEmpty && sections.every((s) => s.items.isEmpty);
}

typedef _Loader = Future<List<DiscoverItem>> Function();

/// 分区标题 → 候选源（顺序回退，首个有数据者胜出）。
final _sections = <(String, List<_Loader>)>[
  ('今日剧集', [() => _iqiyi(2, 1), () => _bili(5)]),
  ('热门电影', [() => _bili(2), () => _iqiyi(1, 1), _maoyanShowing]),
  ('热门剧集', [() => _bili(5), () => _iqiyi(2, 2)]),
  ('正在热映', [_maoyanShowing, _maoyanComing, _maoyanExpected]),
  ('热门综艺', [() => _iqiyi(6, 1), () => _bili(7)]),
  ('热门动漫', [() => _bili(4), () => _iqiyi(4, 1)]),
  ('热门番剧', [() => _bili(1), () => _iqiyi(4, 2)]),
  ('纪录片', [() => _iqiyi(3, 1), () => _bili(3)]),
];

/// 电视主页专属增补分类（手机/平板发现页不走这里、不受影响）：
/// 电视分类行只有 8 个偏少，用同源接口的后续页/猫眼子榜补到
/// 13 个。2026-12-28 VM 实测爱奇艺第 2 页与猫眼即将上映均
/// 有数据；单个增补分区失败只丢该分区，不拖垮主页。
final _televisionExtraSections = <(String, List<_Loader>)>[
  ('即将上映', [_maoyanComing, _maoyanExpected]),
  ('最受期待', [_maoyanExpected, _maoyanComing]),
  ('热播电影', [() => _iqiyi(1, 2), () => _iqiyi(1, 3)]),
  ('综艺精选', [() => _iqiyi(6, 2), () => _iqiyi(6, 3)]),
  ('动漫精选', [() => _iqiyi(4, 2), () => _iqiyi(4, 3)]),
];

/// 电视分类行顺序：增补分类插到同类基础分类旁边，不全堆尾部。
const televisionSectionOrder = <String>[
  '今日剧集',
  '热门电影',
  '正在热映',
  '即将上映',
  '最受期待',
  '热播电影',
  '热门剧集',
  '热门综艺',
  '综艺精选',
  '热门动漫',
  '动漫精选',
  '热门番剧',
  '纪录片',
];

List<String> get televisionExtraSectionTitles => [
  for (final (title, _) in _televisionExtraSections) title,
];

/// 合并基础分区与电视增补分区：同名以基础为准（不重复），
/// 按 [televisionSectionOrder] 排，未知标题排尾部保持原序。
List<DiscoverSection> mergeTelevisionSections(
  List<DiscoverSection> base,
  List<DiscoverSection> extra,
) {
  final byTitle = <String, DiscoverSection>{};
  for (final section in [...base, ...extra]) {
    byTitle.putIfAbsent(section.title, () => section);
  }
  final sections = byTitle.values.toList();
  int rank(DiscoverSection section) {
    final index = televisionSectionOrder.indexOf(section.title);
    return index < 0 ? televisionSectionOrder.length : index;
  }

  final indexed = sections.indexed.toList()
    ..sort((a, b) {
      final byRank = rank(a.$2).compareTo(rank(b.$2));
      return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
    });
  return [for (final (_, section) in indexed) section];
}

DiscoverFeed? _cache;
DateTime? _cacheAt;
Future<DiscoverFeed>? _inflight;
List<DiscoverSection>? _televisionExtraCache;
DateTime? _televisionExtraCacheAt;
Future<List<DiscoverSection>>? _televisionExtraInflight;

/// 拉取发现页数据；[force] 时绕过 30 分钟内存缓存（刷新按钮）。
/// 单个分区全部候选源失败只丢该分区，全部失败才抛错。
Future<DiscoverFeed> loadDiscoverFeed({bool force = false}) {
  final cached = _cache;
  final at = _cacheAt;
  if (!force &&
      cached != null &&
      at != null &&
      DateTime.now().difference(at) < const Duration(minutes: 30)) {
    return Future.value(cached);
  }
  if (!force && _inflight != null) return _inflight!;
  final future = _fetch()
      .then((feed) {
        if (!feed.isEmpty) {
          _cache = feed;
          _cacheAt = DateTime.now();
        }
        return feed;
      })
      .whenComplete(() => _inflight = null);
  _inflight = future;
  return future;
}

/// 电视主页发现数据：基础分区（与发现页共用缓存）+ 电视
/// 专属增补分类并行拉取。增补全失败只少几个分类；基础失败
/// 但增补有数据时仍返回增补分区，主页不整页报错。
Future<DiscoverFeed> loadTelevisionDiscoverFeed({bool force = false}) async {
  final results = await Future.wait<Object?>([
    loadDiscoverFeed(force: force).then<DiscoverFeed?>(
      (feed) => feed,
      onError: (Object _) => null,
    ),
    _loadTelevisionExtra(force: force),
  ]);
  final base = results[0] as DiscoverFeed?;
  final extra = results[1] as List<DiscoverSection>;
  final sections = mergeTelevisionSections(base?.sections ?? const [], extra);
  if (sections.isEmpty) {
    throw const HttpException('television discover feed empty');
  }
  return DiscoverFeed(
    banner: base?.banner ?? sections.first.items.take(8).toList(),
    sections: sections,
  );
}

Future<List<DiscoverSection>> _loadTelevisionExtra({
  required bool force,
}) async {
  final cached = _televisionExtraCache;
  final at = _televisionExtraCacheAt;
  if (!force &&
      cached != null &&
      at != null &&
      DateTime.now().difference(at) < const Duration(minutes: 30)) {
    return cached;
  }
  if (!force && _televisionExtraInflight != null) {
    return _televisionExtraInflight!;
  }
  final future = () async {
    final results = await Future.wait([
      for (final (_, loaders) in _televisionExtraSections)
        _fetchSection(loaders),
    ]);
    final sections = <DiscoverSection>[];
    for (var i = 0; i < _televisionExtraSections.length; i++) {
      final items = results[i];
      if (items.isNotEmpty) {
        sections.add(
          DiscoverSection(title: _televisionExtraSections[i].$1, items: items),
        );
      }
    }
    if (sections.isNotEmpty) {
      _televisionExtraCache = sections;
      _televisionExtraCacheAt = DateTime.now();
    }
    return sections;
  }();
  _televisionExtraInflight = future.whenComplete(
    () => _televisionExtraInflight = null,
  );
  return _televisionExtraInflight!;
}

Future<DiscoverFeed> _fetch() async {
  final results = await Future.wait([
    for (final (_, loaders) in _sections) _fetchSection(loaders),
  ]);
  final sections = <DiscoverSection>[];
  for (var i = 0; i < _sections.length; i++) {
    final items = results[i];
    if (items.isNotEmpty) {
      sections.add(DiscoverSection(title: _sections[i].$1, items: items));
    }
  }
  final hot = sections.where((s) => s.title == '热门电影').firstOrNull?.items;
  final banner = (hot ?? sections.firstOrNull?.items ?? const <DiscoverItem>[])
      .take(8)
      .toList();
  final feed = DiscoverFeed(banner: banner, sections: sections);
  if (feed.isEmpty) {
    throw const HttpException('discover feed empty');
  }
  return feed;
}

Future<List<DiscoverItem>> _fetchSection(List<_Loader> loaders) async {
  // 主源偶发断连（VM 实测爱奇艺 pcw 并行请求偶有空响应）
  // 时先重试一次主源再落回退源，避免分区与相邻分区同源
  // 重复；断连失败返回快，重试不显著拖慢。
  for (final load in [loaders.first, ...loaders]) {
    try {
      final items = await load();
      if (items.isNotEmpty) return items;
    } catch (_) {
      // 该源失败，试下一个候选源。
    }
  }
  return const [];
}

const _userAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
    'Mobile/15E148 Safari/604.1';

Future<Map?> _getJson(String url, String referer) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    request.headers.set(HttpHeaders.refererHeader, referer);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) return null;
    final body = await response.transform(utf8.decoder).join();
    final decoded = jsonDecode(body);
    return decoded is Map ? decoded : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

String _text(Object? value) => value == null ? '' : '$value'.trim();

double _number(Object? value) => value is num
    ? value.toDouble()
    : double.tryParse(_text(value).replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;

String _https(String url) {
  var result = url.trim();
  if (result.startsWith('//')) result = 'https:$result';
  if (result.startsWith('http://')) {
    result = 'https://${result.substring(7)}';
  }
  return result;
}

/// 去重（同 id 或同名）、丢无封面、截断到分区上限。
List<DiscoverItem> _finish(List<DiscoverItem> items) {
  final seen = <String>{};
  final result = <DiscoverItem>[];
  for (final item in items) {
    if (item.title.isEmpty || item.cover.isEmpty) continue;
    if (!seen.add(item.id) || !seen.add('title:${item.title}')) continue;
    result.add(item);
    if (result.length >= 24) break;
  }
  return result;
}

// ---- 爱奇艺 pcw 推荐榜 ----

Future<List<DiscoverItem>> _iqiyi(int channel, int page) async {
  final json = await _getJson(
    'https://pcw-api.iqiyi.com/search/recommend/list'
        '?channel_id=$channel&data_type=1&mode=24&page_id=$page&ret_num=24',
    'https://www.iqiyi.com/',
  );
  return json == null ? const [] : parseIqiyiItems(json);
}

/// 解析爱奇艺 pcw 推荐榜响应（data.list）。
List<DiscoverItem> parseIqiyiItems(Map json) {
  final data = json['data'];
  final raw = data is Map ? data['list'] : null;
  if (raw is! List) return const [];
  final items = <DiscoverItem>[];
  for (final entry in raw) {
    if (entry is! Map) continue;
    final title = _text(entry['name']).isNotEmpty
        ? _text(entry['name'])
        : _text(entry['title']);
    final cover = _https(
      _text(entry['imageUrl']).isNotEmpty
          ? _text(entry['imageUrl'])
          : _text(entry['albumImageUrl']),
    );
    final period = _text(entry['period']);
    final year = period.length >= 4 ? period.substring(0, 4) : '';
    final categories = entry['categories'];
    final latest = _number(entry['latestOrder']).toInt();
    final total = _number(entry['videoCount']).toInt();
    final subtitle = [
      if (year.isNotEmpty) year,
      if (categories is List)
        ...categories.take(2).map(_text).where((c) => c.isNotEmpty),
      if (latest > 0) '更新至$latest集' else if (total > 1) '全$total集',
    ].join(' / ');
    final people = entry['people'];
    final cast = people is Map ? people['main_charactor'] : null;
    items.add(
      DiscoverItem(
        id: 'iqiyi-${_text(entry['albumId'])}-$title',
        title: title,
        cover: cover,
        rating: _number(entry['score']),
        year: year,
        subtitle: subtitle.isNotEmpty ? subtitle : _text(entry['focus']),
        actors: cast is List
            ? [
                for (final person in cast)
                  if (person is Map && _text(person['name']).isNotEmpty)
                    _text(person['name']),
              ]
            : const [],
        referer: 'https://www.iqiyi.com/',
      ),
    );
  }
  return _finish(items);
}

// ---- B站 PGC 排行榜 ----

Future<List<DiscoverItem>> _bili(int seasonType) async {
  final json = await _getJson(
    'https://api.bilibili.com/pgc/season/rank/web/list'
        '?season_type=$seasonType&day=3',
    'https://www.bilibili.com/',
  );
  return json == null ? const [] : parseBiliItems(json);
}

/// hdslb 图床缩略后缀：原图 PNG 动辄 700KB+，缩略 JPEG
/// 36KB 且可裸直连（VM 实测无 UA/Referer 200）。
String _hdslb(String url, String suffix) {
  final https = _https(url);
  if (https.isEmpty || https.contains('@') || https.contains('?')) {
    return https;
  }
  return '$https$suffix';
}

/// 解析 B站 PGC 排行榜响应（data.list）。
List<DiscoverItem> parseBiliItems(Map json) {
  final data = json['data'];
  final raw = data is Map ? data['list'] : null;
  if (raw is! List) return const [];
  final items = <DiscoverItem>[];
  for (final entry in raw) {
    if (entry is! Map) continue;
    final title = _text(entry['title']);
    final newEp = entry['new_ep'];
    final indexShow = newEp is Map ? _text(newEp['index_show']) : '';
    final desc = _text(entry['desc']);
    items.add(
      DiscoverItem(
        id: 'bili-${_text(entry['season_id'])}-$title',
        title: title,
        cover: _hdslb(_text(entry['cover']), '@360w_480h_1c.jpg'),
        backdrop: _hdslb(
          _text(entry['ss_horizontal_cover']),
          '@720w_405h_1c.jpg',
        ),
        rating: _number(entry['rating']),
        year: '',
        subtitle: [
          if (desc.isNotEmpty) desc,
          if (indexShow.isNotEmpty && indexShow != desc) indexShow,
        ].join(' / '),
        actors: const [],
        referer: 'https://www.bilibili.com/',
      ),
    );
  }
  return _finish(items);
}

// ---- 猫眼 ----

Future<List<DiscoverItem>> _maoyanShowing() =>
    _maoyan('https://m.maoyan.com/ajax/movieOnInfoList?token=', 'movieList');

Future<List<DiscoverItem>> _maoyanComing() => _maoyan(
  'https://m.maoyan.com/ajax/comingList?ci=1&token=&limit=24',
  'coming',
);

Future<List<DiscoverItem>> _maoyanExpected() => _maoyan(
  'https://m.maoyan.com/ajax/mostExpected?ci=1&limit=24&offset=0&token=',
  'coming',
);

Future<List<DiscoverItem>> _maoyan(String url, String key) async {
  final json = await _getJson(url, 'https://m.maoyan.com/');
  return json == null ? const [] : parseMaoyanItems(json, key);
}

/// pipi.cn 图床 imageMogr2 缩略：原图 2000px+ 近 900KB，
/// 缩到 360x480 约 47KB 且可裸直连（VM 实测 200）。
String _pipi(String url) {
  final https = _https(url);
  if (!https.contains('imageMogr2')) return https;
  final base = https.split('?').first;
  return '$base?imageMogr2/thumbnail/360x480%3E/quality/80';
}

/// 解析猫眼 ajax 响应（movieList / coming）。
List<DiscoverItem> parseMaoyanItems(Map json, String key) {
  final raw = json[key];
  if (raw is! List) return const [];
  final items = <DiscoverItem>[];
  for (final entry in raw) {
    if (entry is! Map) continue;
    final title = _text(entry['nm']);
    final release = _text(entry['rt']);
    final year = release.length >= 4 ? release.substring(0, 4) : '';
    final star = _text(entry['star']);
    items.add(
      DiscoverItem(
        id: 'maoyan-${_text(entry['id'])}-$title',
        title: title,
        cover: _pipi(_text(entry['img'])),
        rating: _number(entry['sc']),
        year: year,
        subtitle: [
          if (release.isNotEmpty) release,
          if (_text(entry['showInfo']).isNotEmpty)
            _text(entry['showInfo'])
          else if (_text(entry['comingTitle']).isNotEmpty)
            _text(entry['comingTitle']),
        ].join(' / '),
        actors: star.isEmpty
            ? const []
            : star
                  .split(',')
                  .map((a) => a.trim())
                  .where((a) => a.isNotEmpty)
                  .toList(),
        referer: 'https://m.maoyan.com/',
      ),
    );
  }
  return _finish(items);
}
