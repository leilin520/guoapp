import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 发现页刮削数据：豆瓣公开榜单接口（rexxar，无需 key）免费取
/// 封面/评分/年份/演员/简介信息。TMDB 官方接口需要 key，暂不接；
/// 点条目走全局搜索在已装站源里找播放源。
class DiscoverItem {
  const DiscoverItem({
    required this.id,
    required this.title,
    required this.cover,
    required this.rating,
    required this.year,
    required this.subtitle,
    required this.actors,
  });

  final String id;
  final String title;
  final String cover;

  /// 豆瓣评分，0 表示暂无评分。
  final double rating;
  final String year;

  /// 「2026 / 西班牙 / 悬疑」一类信息行。
  final String subtitle;
  final List<String> actors;

  String get ratingLabel =>
      rating > 0 ? rating.toStringAsFixed(1) : '';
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

/// 分区标题 → 豆瓣榜单集合 id。
const _collections = <(String, String)>[
  ('今日剧集', 'tv_domestic'),
  ('豆瓣热门电影', 'movie_hot_gaia'),
  ('豆瓣热门剧集', 'tv_hot'),
  ('豆瓣热门综艺', 'show_hot'),
  ('正在热映', 'movie_showing'),
  ('热门动漫', 'tv_animation'),
  ('本周趋势', 'movie_weekly_best'),
];

DiscoverFeed? _cache;
DateTime? _cacheAt;
Future<DiscoverFeed>? _inflight;

/// 拉取发现页数据；[force] 时绕过 30 分钟内存缓存（刷新按钮）。
/// 单个分区失败只丢该分区，全部失败才抛错。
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
  final future = _fetch().then((feed) {
    if (!feed.isEmpty) {
      _cache = feed;
      _cacheAt = DateTime.now();
    }
    return feed;
  }).whenComplete(() => _inflight = null);
  _inflight = future;
  return future;
}

Future<DiscoverFeed> _fetch() async {
  final results = await Future.wait([
    for (final (_, id) in _collections) _fetchCollection(id),
  ]);
  final sections = <DiscoverSection>[];
  for (var i = 0; i < _collections.length; i++) {
    final items = results[i];
    if (items.isNotEmpty) {
      sections.add(DiscoverSection(title: _collections[i].$1, items: items));
    }
  }
  final hot = sections
      .where((s) => s.title == '豆瓣热门电影')
      .firstOrNull
      ?.items;
  final banner = (hot ?? sections.firstOrNull?.items ?? const <DiscoverItem>[])
      .take(8)
      .toList();
  final feed = DiscoverFeed(banner: banner, sections: sections);
  if (feed.isEmpty) {
    throw const HttpException('discover feed empty');
  }
  return feed;
}

Future<List<DiscoverItem>> _fetchCollection(String id) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  try {
    final uri = Uri.parse(
      'https://m.douban.com/rexxar/api/v2/subject_collection/$id/items'
      '?start=0&count=24',
    );
    final request = await client.getUrl(uri);
    request.headers.set(
      HttpHeaders.userAgentHeader,
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
      'Mobile/15E148 Safari/604.1',
    );
    request.headers.set(HttpHeaders.refererHeader, 'https://m.douban.com/');
    final response = await request.close().timeout(
      const Duration(seconds: 15),
    );
    if (response.statusCode != 200) return const [];
    final body = await response.transform(utf8.decoder).join();
    final decoded = jsonDecode(body);
    if (decoded is! Map) return const [];
    final raw = decoded['subject_collection_items'];
    if (raw is! List) return const [];
    final items = <DiscoverItem>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final title = '${entry['title'] ?? ''}'.trim();
      if (title.isEmpty) continue;
      final coverUrl = _coverUrl(entry);
      final ratingRaw = entry['rating'];
      final ratingValue = ratingRaw is Map ? ratingRaw['value'] : null;
      // value 可能是字符串数字，硬转 num 会抛错吞掉整分区。
      final rating = ratingValue is num
          ? ratingValue.toDouble()
          : double.tryParse('$ratingValue') ?? 0.0;
      final actorsRaw = entry['actors'];
      items.add(
        DiscoverItem(
          id: '${entry['id'] ?? ''}',
          title: title,
          cover: coverUrl,
          rating: rating,
          year: '${entry['year'] ?? ''}',
          subtitle: '${entry['card_subtitle'] ?? entry['info'] ?? ''}',
          actors: actorsRaw is List
              ? [for (final a in actorsRaw) '$a']
              : const [],
        ),
      );
    }
    return items;
  } catch (_) {
    return const [];
  } finally {
    client.close(force: true);
  }
}

/// 各集合封面字段不统一（实测 2026-12-27）：
/// movie_hot_gaia/movie_showing 是 cover.url，tv/show/animation
/// （tv_domestic/tv_hot/show_hot/tv_animation）只有 pic.large/
/// pic.normal，movie_weekly_best 是 cover_url + pic。只读
/// cover.url 会让后几类分区封面全空（占位图标）。逐个候选
/// 兼容：字符串直取，Map 取 url/large/normal，List 取首个。
/// pic.large 是 m_ratio_poster（中等尺寸）优先于可能是原图
/// 的 cover.url，下载更快；s_ratio_poster 升到 m_ratio。
String _coverUrl(Map entry) {
  String? pick(Object? value) => switch (value) {
    String text when text.trim().isNotEmpty => text.trim(),
    Map map =>
      pick(map['large']) ??
      pick(map['url']) ??
      pick(map['normal']) ??
      pick(map['medium']) ??
      pick(map['small']) ??
      pick(map['thumb']) ??
      pick(map['src']) ??
      pick(map['image']),
    // 首元素可能为空，逐个找第一个有效封面。
    List list => list.map(pick).whereType<String>().firstOrNull,
    _ => null,
  };
  final raw =
      pick(entry['pic']) ??
      pick(entry['cover']) ??
      pick(entry['cover_url']) ??
      pick(entry['coverUrl']) ??
      pick(entry['pic_url']) ??
      pick(entry['picUrl']) ??
      pick(entry['image']) ??
      pick(entry['image_url']) ??
      pick(entry['images']) ??
      pick(entry['poster']) ??
      pick(entry['poster_url']) ??
      pick(entry['photos']) ??
      '';
  var url = raw.replaceFirst('s_ratio_poster', 'm_ratio_poster');
  if (url.startsWith('//')) url = 'https:$url';
  if (url.startsWith('http://')) url = 'https://${url.substring(7)}';
  // 图床 host 在 img1/img3/img9 间轮换（同一 p 号各 host
  // 实测均 200），固定 img9 让同一封面跨分区/刷新同一
  // URL，Go 封面缓存身份不变、同步出图不重下。
  url = url.replaceFirst(
    RegExp(r'^https://img\d+\.doubanio\.com/'),
    'https://img9.doubanio.com/',
  );
  return url;
}
