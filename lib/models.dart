import 'dart:convert';

import 'app_language.dart';

const hongguoSourceId = 'hongguo';

/// 用户导入的直播源（m3u/txt）在播放链路里的伪站源 id。
const liveSourceId = 'live';

final _sourceIdPattern = RegExp(r'^[a-z0-9_-]{1,64}$');

bool validSourceId(String id) => _sourceIdPattern.hasMatch(id);

class SourceSite {
  const SourceSite(
    this.id,
    this._name,
    this.description, {
    this.group = '',
    this.groupLabel = '',
    this.entryLabel = '',
    this.available = true,
    this.pagedSearch = false,
    this.searchCategories = const [],
    this.searchSuggestions = false,
    this.recommends = false,
    this.danmaku = false,
    this.devices = false,
    this.account = false,
    this.metadata = false,
    this.seasons = false,
    this.adult = false,
    this.vipPrompt = true,
    this.comic = false,
    this.image = false,
    this.convertedFrom = '',
  });
  factory SourceSite.fromJson(Map<String, dynamic> json) => SourceSite(
    json['id'] as String? ?? '',
    json['name'] as String? ?? '',
    json['description'] as String? ?? '',
    group: json['group'] as String? ?? '',
    groupLabel: json['groupName'] as String? ?? '',
    entryLabel: json['entryName'] as String? ?? '',
    available: json['available'] == true,
    pagedSearch: json['search'] == true,
    searchCategories: List.unmodifiable([
      for (final raw in json['searchCategories'] as List? ?? const [])
        if (raw is Map)
          CatalogCategory.fromJson(_jsonMap(raw)),
    ].where((item) => item.id.isNotEmpty && item.name.isNotEmpty)),
    searchSuggestions: json['suggestions'] == true,
    recommends: json['recommendations'] == true,
    danmaku: json['danmaku'] == true,
    devices: json['devices'] == true,
    account: json['account'] == true,
    metadata: json['metadata'] == true,
    seasons: json['seasons'] == true,
    adult: json['adult'] == true,
    vipPrompt: json['vipPrompt'] != false,
    comic: json['comic'] == true,
    image: json['image'] == true,
    convertedFrom: json['convertedFrom'] as String? ?? '',
  );
  final String id;
  final String _name;

  /// 显示名称：用户在模块页长按改名优先于源内名称/自动取名，
  /// 改名表由 LocalStore 同步，自动回填不得覆盖。
  String get name => _nameOverrides[id] ?? _name;
  final String description;
  final String group;
  final String groupLabel;
  final String entryLabel;
  final bool available;
  final bool pagedSearch;
  final List<CatalogCategory> searchCategories;
  final bool searchSuggestions;
  final bool recommends;
  final bool danmaku;
  final bool devices;
  final bool account;
  final bool metadata;
  final bool seasons;
  final bool adult;
  final bool vipPrompt;

  /// 漫画/图集源：详情进章节列表 + 图片阅读器，不走播放器。
  /// [image] 为图集（单图阅读）。
  final String convertedFrom;
  final bool comic;
  final bool image;
  bool get onlineSearch => pagedSearch;
  String get groupId => group.isEmpty ? id : group;
  String get groupName => _nameOverrides[id] ?? (groupLabel.isEmpty ? name : groupLabel);
  String get entryName => _nameOverrides[id] ?? (entryLabel.isEmpty ? name : entryLabel);

  /// 手动标记的限制级站源 id（cms/js-py 源卡开关），由 LocalStore
  /// 加载/变更时同步；与 install 相互独立，任一先到都不丢标记。
  static Set<String> _restrictedOverrides = const {};
  static Map<String, String> _nameOverrides = const {};

  static void setNameOverrides(Map<String, String> names) {
    _nameOverrides = Map.unmodifiable({
      for (final entry in names.entries)
        if (entry.key.isNotEmpty && entry.value.trim().isNotEmpty)
          entry.key: entry.value.trim(),
    });
  }

  static String? nameOverride(String id) => _nameOverrides[id];
  static List<SourceSite> _installed = const [];
  static List<String> _order = const [];
  static List<SourceSite> _all = const [];
  static List<SourceSite> _available = const [];
  static Map<String, SourceSite> _byId = const {};
  static Set<String> _availableIds = const {};

  static void install(Iterable<SourceSite> sites) {
    _installed = List.unmodifiable(sites.where((site) => site.id.isNotEmpty));
    _arrange();
  }

  static void arrange(Iterable<String> order) {
    _order = List.unmodifiable(order);
    _arrange();
  }

  static void _arrange() {
    final orderIndex = <String, int>{
      for (var i = 0; i < _order.length; i++) _order[i]: i,
    };
    final installedIndex = <SourceSite, int>{
      for (var i = 0; i < _installed.length; i++) _installed[i]: i,
    };
    int rank(SourceSite site) =>
        orderIndex[site.id] ?? _order.length + (installedIndex[site] ?? 0);

    _all = List.unmodifiable(
      [..._installed]..sort((a, b) => rank(a).compareTo(rank(b))),
    );
    _available = List.unmodifiable(_all.where((site) => site.available));
    _byId = {for (final site in _all) site.id: site};
    _availableIds = {for (final site in _available) site.id};
  }

  static List<SourceSite> get allValues => _all;
  static List<SourceSite> get values => _available;
  static bool isAvailable(String id) => _availableIds.contains(id);
  static bool isKnown(String id) => _byId.containsKey(id);
  static void setRestrictedOverrides(Iterable<String> ids) {
    _restrictedOverrides = Set.unmodifiable(ids.where((id) => id.isNotEmpty));
  }

  static bool restrictedOverride(String id) =>
      _restrictedOverrides.contains(id);

  /// 有效限制级：模块自带 adult、手动标记，或同组（group）任一
  /// 站源限制级。drama.source 一般是站源 id，偶有 group id 口径，
  /// 两种都认，避免青少年模式漏过滤。
  static bool isAdult(String id) {
    if (_restrictedOverrides.contains(id)) return true;
    final site = _byId[id];
    if (site != null) {
      return site.adult || _restrictedOverrides.contains(site.groupId);
    }
    return _all.any(
      (site) =>
          site.groupId == id &&
          (site.adult || _restrictedOverrides.contains(site.id)),
    );
  }
  static SourceSite byId(String id) =>
      _byId[id] ?? SourceSite(id, id, '', available: false);
}

class SourceGroup {
  const SourceGroup(this.id, this.name, this.sources);
  final String id;
  final String name;
  final List<SourceSite> sources;

  static List<SourceGroup> fromSources(Iterable<SourceSite> sources) {
    final groups = <String, List<SourceSite>>{};
    for (final source in sources) {
      (groups[source.groupId] ??= []).add(source);
    }
    return [
      for (final group in groups.entries)
        SourceGroup(group.key, group.value.first.groupName, group.value),
    ];
  }
}

class CatalogCategory {
  const CatalogCategory(this.id, this.name, {this.local = false});
  static const all = CatalogCategory('', '全部');
  final String id;
  final String name;
  final bool local;
  factory CatalogCategory.fromJson(Map<String, dynamic> json) =>
      CatalogCategory(
        json['id'] as String? ?? '',
        json['name'] as String? ?? '全部',
      );
}

int intValue(Object? value) =>
    value is num ? value.toInt() : int.tryParse('$value') ?? 0;

Map<String, dynamic> _jsonMap(Object? value) => value is Map<String, dynamic>
    ? value
    : Map<String, dynamic>.from(value as Map);

String _contentKind(Map<String, dynamic> json) {
  final kind = (json['contentKind'] as String? ?? '').trim().toLowerCase();
  // 与 Go explicitContentKind 对齐（含别名）。
  const aliases = {
    'image': 'gallery',
    'photo': 'gallery',
    'picture': 'gallery',
    'manga': 'comic',
    'novel': 'text',
    'book': 'text',
    'article': 'text',
    'radio': 'audio',
    'music': 'audio',
    'podcast': 'audio',
  };
  if (const {'video', 'gallery', 'text', 'audio', 'comic'}.contains(kind)) {
    return kind;
  }
  if (aliases[kind] case final alias?) return alias;
  // 旧缓存/旧源没有 contentKind：先分类名、后徽标兜底
  // 识别（同 Go nativeContentKind）——影视分类带「小说
  // 改编」徽标仍是视频，不能被徽标词抢成阅读。
  for (final label in ['${json['category'] ?? ''}', '${json['badge'] ?? ''}']) {
    bool has(List<String> words) => words.any(label.contains);
    if (has(['电台', '電台', '音频', '音頻', '有声', '有聲', '广播', '廣播', '听书', '聽書'])) {
      return 'audio';
    }
    if (has(['图文', '圖文', '写真', '寫真', '图集', '圖集', '相册', '相冊'])) {
      return 'gallery';
    }
    if (has(['阅读', '閱讀', '小说', '小說', '文章', '文本'])) return 'text';
    if (has(['漫剧', '动漫', '動漫', '影视', '点播', '點播', '电影', '电视', '電視', '短剧', '综艺', '綜藝'])) {
      return 'video';
    }
    if (has(['漫画', '漫畫'])) return 'comic';
  }
  return 'video';
}

class Drama {
  const Drama({
    required this.id,
    required this.source,
    required this.title,
    this.sourceId = '',
    this.description = '',
    this.cover = '',
    this.episodes = 0,
    this.category = '',
    bool? vip,
    this.heat = '',
    this.views = '',
    this.onlineDate = '',
    this.score = '',
    this.tags = const [],
    this.releaseStatus = '',
    this.badge = '',
    this.contentKind = 'video',
    this.images = const [],
    this.content = '',
  }) : vipStatus = vip;
  final String id;
  final String source;
  final String sourceId;
  final String title;
  final String description;
  final String cover;
  final int episodes;
  final String category;
  final bool? vipStatus;
  bool get vip => vipStatus == true;
  final String heat;
  final String views;
  final String onlineDate;
  final String score;
  final List<String> tags;
  final String releaseStatus;
  final String badge;

  /// 混合内容类型（lei 2027-01-02）：video/gallery/text/
  /// audio/comic。Go 侧按模块显式字段或分类名识别。
  final String contentKind;
  final List<String> images;
  final String content;
  bool get isGallery => contentKind == 'gallery';
  bool get isText => contentKind == 'text';
  bool get isAudio => contentKind == 'audio';
  bool get isComicContent => contentKind == 'comic';
  bool get isReaderContent => isGallery || isText || isComicContent;
  String get releaseLabel => switch (releaseStatus) {
    'finished' || 'completed' => tr('已完结'),
    'ongoing' => tr('连载中'),
    _ => tr('状态未知'),
  };

  factory Drama.fromJson(Map<String, dynamic> json) => Drama(
    id: json['id'] as String? ?? '',
    source: json['source'] as String? ?? 'hongguo',
    sourceId: json['sourceId'] as String? ?? '',
    title: json['title'] as String? ?? '短剧',
    description: json['description'] as String? ?? '',
    cover: json['cover'] as String? ?? '',
    episodes: intValue(json['episodes']),
    category: json['category'] as String? ?? '',
    vip: json['vip'] == true
        ? true
        : json['vip'] == false &&
              (json['source'] != 'huangdou' ||
                  intValue(json['metadataSchema']) >= 1)
        ? false
        : null,
    heat: json['heat']?.toString() ?? '',
    views: json['views']?.toString() ?? '',
    onlineDate: json['onlineDate'] as String? ?? '',
    score: json['score'] as String? ?? '',
    tags: (json['tags'] as List? ?? const []).whereType<String>().toList(),
    releaseStatus: json['releaseStatus'] as String? ?? '',
    badge: json['badge'] as String? ?? '',
    contentKind: _contentKind(json),
    images: (json['images'] as List? ?? const [])
        .whereType<String>()
        .where((url) => url.isNotEmpty)
        .toList(),
    content: json['content'] as String? ?? '',
  );
  Map<String, dynamic> toJson() => {
    'metadataSchema': 1,
    'id': id,
    'source': source,
    'sourceId': sourceId,
    'title': title,
    'description': description,
    'cover': cover,
    'episodes': episodes,
    'category': category,
    'vip': vipStatus,
    'heat': heat,
    'views': views,
    'onlineDate': onlineDate,
    'score': score,
    'tags': tags,
    'releaseStatus': releaseStatus,
    'badge': badge,
    'contentKind': contentKind,
    'images': images,
    'content': content,
  };

  Drama merge(Drama fresh) {
    if (id != fresh.id) return fresh;
    const genericCategories = {
      '短剧',
      '真人剧',
      '漫剧',
      'AI剧',
      'AI 剧',
      'AI短剧',
      'AI 短剧',
      'AI漫剧',
      'AI 漫剧',
    };
    return Drama(
      id: id,
      source: fresh.source.isEmpty ? source : fresh.source,
      sourceId: fresh.sourceId.isEmpty ? sourceId : fresh.sourceId,
      title: fresh.title.isEmpty || fresh.title == '短剧' ? title : fresh.title,
      description: fresh.description.isEmpty ? description : fresh.description,
      // 同图新签名优先：稳定身份 key 已保证换签名不闪，
      // 保留旧签名只会让重试拿过期 URL 永远失败。
      cover: fresh.cover.isEmpty ? cover : fresh.cover,
      episodes: fresh.episodes > 0 ? fresh.episodes : episodes,
      category:
          fresh.category.isEmpty ||
              genericCategories.contains(fresh.category) &&
                  category.isNotEmpty &&
                  !genericCategories.contains(category)
          ? category
          : fresh.category,
      vip: fresh.vipStatus ?? vipStatus,
      heat: fresh.heat.isEmpty ? heat : fresh.heat,
      views: fresh.views.isEmpty ? views : fresh.views,
      onlineDate: fresh.onlineDate.isEmpty ? onlineDate : fresh.onlineDate,
      score: fresh.score.isEmpty ? score : fresh.score,
      tags: fresh.tags.isEmpty ? tags : fresh.tags,
      releaseStatus:
          fresh.releaseStatus.isEmpty || fresh.releaseStatus == 'unknown'
          ? releaseStatus
          : fresh.releaseStatus,
      badge: fresh.badge.isEmpty ? badge : fresh.badge,
      contentKind: fresh.contentKind == 'video' && contentKind != 'video'
          ? contentKind
          : fresh.contentKind,
      images: fresh.images.isEmpty ? images : fresh.images,
      content: fresh.content.isEmpty ? content : fresh.content,
    );
  }
}

class Episode {
  Episode(this.raw, int fallback)
    : id = raw['id'] as String? ?? '',
      title = raw['title'] as String? ?? tr('第{0}集', [fallback]),
      number = intValue(raw['currentEpisode']) > 0
          ? intValue(raw['currentEpisode'])
          : fallback,
      vip = raw['vip'] == true,
      vertical = raw['vertical'] as bool?,
      audio = raw['mediaType'] == 'audio' || raw['contentKind'] == 'audio';
  final Map<String, dynamic> raw;
  final String id;
  final String title;
  final int number;
  final bool vip;
  final bool? vertical;
  final bool audio;

  static final _numbered = RegExp(
    r'^(第|ep\.?|e)?\s*\d+\s*[集章话話回期节節]?$',
    caseSensitive: false,
  );

  bool get named {
    final text = title.trim();
    return text.isNotEmpty && !_numbered.hasMatch(text);
  }

  String get label => named ? title.trim() : tr('第 {0} 集', [number]);
}

final _episodesNamedCache = Expando<bool>();

bool episodesNamed(List<Episode> episodes) {
  if (episodes.isEmpty) return false;
  if (_episodesNamedCache[episodes] case final cached?) return cached;
  final threshold = episodes.length ~/ 2;
  var named = 0;
  var remaining = episodes.length;
  for (final episode in episodes) {
    if (episode.named && ++named > threshold) {
      return _episodesNamedCache[episodes] = true;
    }
    remaining--;
    if (named + remaining <= threshold) {
      return _episodesNamedCache[episodes] = false;
    }
  }
  return _episodesNamedCache[episodes] = named * 2 > episodes.length;
}

/// 一条播放源（线路）：有自己的分集列表，集号与其它线路对应。
class PlayLine {
  const PlayLine({required this.name, required this.episodes});
  final String name;
  final List<Episode> episodes;

  factory PlayLine.fromJson(Map<String, dynamic> json) {
    final rows = json['chapters'] as List? ?? const [];
    return PlayLine(
      name: json['name'] as String? ?? '',
      episodes: [
        for (var i = 0; i < rows.length; i++) Episode(_jsonMap(rows[i]), i + 1),
      ],
    );
  }

  /// 同一集在这条线路里的下标：先按集号，再按标题，最后按原下标钳制。
  int indexForEpisode(Episode episode, int fallbackIndex) {
    final byNumber = episodes.indexWhere(
      (item) => item.number == episode.number,
    );
    if (byNumber >= 0) return byNumber;
    final byTitle = episodes.indexWhere((item) => item.title == episode.title);
    if (byTitle >= 0) return byTitle;
    if (episodes.isEmpty) return 0;
    return fallbackIndex.clamp(0, episodes.length - 1);
  }
}

enum LineProbeStatus { probing, ok, failed }

/// 一条播放源的探活结果：是否可用 + 延迟/速度（详情页排序与展示用）。
class LineProbeResult {
  const LineProbeResult({
    required this.status,
    this.latencyMs = 0,
    this.bytesPerSecond = 0,
    this.error = '',
    this.routeCount = 1,
  });
  const LineProbeResult.probing() : this(status: LineProbeStatus.probing);
  const LineProbeResult.failed([String error = ''])
    : this(status: LineProbeStatus.failed, error: error);

  final LineProbeStatus status;
  final int latencyMs;
  final int bytesPerSecond;
  final String error;
  final int routeCount;

  bool get ok => status == LineProbeStatus.ok;
  bool get probing => status == LineProbeStatus.probing;
  bool get failed => status == LineProbeStatus.failed;

  String get speedLabel {
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).round()} KB/s';
    }
    return latencyMs > 0 ? '${latencyMs}ms' : tr('可用');
  }

  String get label => switch (status) {
    LineProbeStatus.probing => tr('检测中'),
    LineProbeStatus.ok => speedLabel,
    LineProbeStatus.failed => tr('不可用'),
  };

  factory LineProbeResult.fromJson(Map<String, dynamic> json) =>
      LineProbeResult(
        status: json['ok'] == true
            ? LineProbeStatus.ok
            : LineProbeStatus.failed,
        latencyMs: intValue(json['latencyMs']),
        bytesPerSecond: intValue(json['bytesPerSecond']),
        error: json['error'] as String? ?? '',
        routeCount: intValue(json['routeCount']) > 0
            ? intValue(json['routeCount'])
            : 1,
      );
}

class DramaDetail {
  DramaDetail(
    this.drama,
    this.episodes, {
    this.warning = '',
    this.seasons = const [],
    this.lines = const [],
    this.lineIndex = 0,
    this.lineProbes = const [],
  });
  final Drama drama;
  final List<Episode> episodes;
  final String warning;
  final List<DramaSeason> seasons;

  /// 多条播放源（线路）；单线路源为空，[episodes] 即全部分集。
  /// 多线路时 [episodes] 是当前选中线路（[lineIndex]）的分集。
  final List<PlayLine> lines;
  final int lineIndex;

  /// 与 [lines] 同序的探活结果（详情页探活后带入播放页），可为空。
  final List<LineProbeResult?> lineProbes;

  bool get hasLines => lines.length > 1;
  PlayLine? get currentLine =>
      hasLines && lineIndex >= 0 && lineIndex < lines.length
      ? lines[lineIndex]
      : null;

  DramaSeason? get nextSeason {
    final index = seasons.indexWhere((season) => season.drama.id == drama.id);
    return index < 0 || index + 1 >= seasons.length ? null : seasons[index + 1];
  }

  factory DramaDetail.fromJson(Map<String, dynamic> json) {
    final rows = json['chapters'] as List? ?? const [];
    final lines = [
      for (final row in json['lines'] as List? ?? const [])
        if (row is Map) PlayLine.fromJson(_jsonMap(row)),
    ].where((line) => line.episodes.isNotEmpty).toList();
    final episodes = [
      for (var i = 0; i < rows.length; i++) Episode(_jsonMap(rows[i]), i + 1),
    ];
    return DramaDetail(
      Drama.fromJson(_jsonMap(json['drama'])),
      episodes.isNotEmpty
          ? episodes
          : lines.isNotEmpty
          ? lines.first.episodes
          : episodes,
      warning: json['warning'] as String? ?? '',
      lines: lines.length > 1 ? lines : const [],
    );
  }
}

class DramaSeason {
  const DramaSeason({required this.number, required this.drama});
  final int number;
  final Drama drama;

  String get label => tr('第{0}季', [number]);

  bool get upcoming {
    final date = DateTime.tryParse(drama.onlineDate);
    if (date == null) return drama.episodes == 0;
    final now = DateTime.now();
    return date.isAfter(DateTime(now.year, now.month, now.day));
  }

  String? get onlineLabel {
    final date = DateTime.tryParse(drama.onlineDate);
    if (date == null) return null;
    String two(int value) => value.toString().padLeft(2, '0');
    final day = '${two(date.month)}-${two(date.day)}';
    return upcoming ? tr('{0} 待上线', [day]) : tr('{0} 上线', [day]);
  }

  factory DramaSeason.fromJson(Map<String, dynamic> json) => DramaSeason(
    number: json['number'] as int? ?? 0,
    drama: Drama.fromJson(_jsonMap(json['drama'])),
  );
}

class CatalogPage {
  CatalogPage(
    this.items, {
    this.hasMore = false,
    this.warning = '',
    this.page = 1,
    this.fresh = false,
  });
  final List<Drama> items;
  final bool hasMore;
  final String warning;
  final int page;
  final bool fresh;
  factory CatalogPage.fromJson(Map<String, dynamic> json) => CatalogPage(
    [
      for (final row in json['items'] as List? ?? const [])
        Drama.fromJson(_jsonMap(row)),
    ],
    hasMore: json['hasMore'] == true,
    warning: json['warning'] as String? ?? '',
    page: intValue(json['page']) > 0 ? intValue(json['page']) : 1,
    fresh: json['fresh'] == true,
  );
}

/// 播放地址钳制：超长/带控制字符的地址不进播放器，
/// 返回空串让上层按「未返回播放地址」报错换线。
String _boundedPlanUrl(Object? raw) {
  final url = raw is String ? raw.trim() : '';
  if (url.length > 64 * 1024) return '';
  for (final unit in url.codeUnits) {
    if (unit < 0x20 || unit == 0x7f) return '';
  }
  return url;
}

/// headers 过滤：坏名/坏值（CRLF 等控制字符）与超长项丢弃，
/// 避免原生播放器因非法请求头直接失败或闪退。
Map<String, String> _sanitizePlanHeaders(Object? raw) {
  if (raw is! Map) return const {};
  final out = <String, String>{};
  final namePattern = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]{1,128}$");
  for (final entry in raw.entries) {
    if (out.length >= 32) break;
    final name = entry.key.toString();
    final value = entry.value?.toString() ?? '';
    if (!namePattern.hasMatch(name) || value.length > 16 * 1024) continue;
    var bad = false;
    for (final unit in value.codeUnits) {
      if (unit < 0x20 || unit == 0x7f) {
        bad = true;
        break;
      }
    }
    if (!bad) out[name] = value;
  }
  return out;
}

class PlaybackPlan {
  const PlaybackPlan({
    required this.url,
    this.decryptedUrl = '',
    this.headers = const {},
    this.decryptionKey = '',
    this.quality = 0,
    this.qualities = const [],
    this.session = '',
    this.danmakuId = '',
    this.danmakuLocal = false,
    this.prefetchedBytes = 0,
    this.expiresAt = 0,
    this.routeIndex = 0,
    this.routeCount = 1,
    this.routeName = '',
    this.routes = const [],
    this.local = false,
  });
  final String url;
  final String decryptedUrl;
  final Map<String, String> headers;
  final String decryptionKey;
  final int quality;
  final List<int> qualities;
  final String session;
  final String danmakuId;
  final bool danmakuLocal;
  final int prefetchedBytes;
  final int expiresAt;
  final int routeIndex;
  final int routeCount;

  /// 当前线路名（源给了名字才有，如 CMS 线路名）；[routes] 与线路下标同序。
  final String routeName;
  final List<String> routes;
  final bool local;
  bool get hasDanmaku => session.isNotEmpty && danmakuId.isNotEmpty;
  bool get hasAlternative => session.isNotEmpty && routeIndex + 1 < routeCount;
  String get decryptedOrRawUrl => decryptedUrl.isNotEmpty ? decryptedUrl : url;
  factory PlaybackPlan.fromJson(Map<String, dynamic> json) => PlaybackPlan(
    url: _boundedPlanUrl(json['url']),
    decryptedUrl: _boundedPlanUrl(json['decryptedUrl']),
    local: json['local'] == true,
    headers: _sanitizePlanHeaders(json['headers']),
    decryptionKey: json['decryptionKey'] as String? ?? '',
    quality: intValue(json['quality']),
    qualities:
        (json['qualities'] as List? ?? [])
            .take(32)
            .map(intValue)
            .where((value) => value > 0 && value <= 100000)
            .toSet()
            .toList()
          ..sort((a, b) => b.compareTo(a)),
    session: json['session'] as String? ?? '',
    danmakuId: json['danmakuId'] as String? ?? '',
    danmakuLocal: json['danmakuLocal'] == true,
    prefetchedBytes: intValue(json['prefetchedBytes']),
    expiresAt: intValue(json['expiresAt']),
    routeIndex: intValue(json['routeIndex']),
    routeCount: intValue(json['routeCount']) > 0
        ? (intValue(json['routeCount']) > 32
              ? 32
              : intValue(json['routeCount']))
        : 1,
    routeName: json['routeName'] as String? ?? '',
    routes: (json['routes'] as List? ?? const [])
        .take(32)
        .map((value) {
          final name = value?.toString() ?? '';
          return name.length > 128 ? name.substring(0, 128) : name;
        })
        .toList(),
  );
}

/// 漫画/图集一章里的一页图片；[bands] > 1 表示图片横向
/// 切条乱序（条序颠倒），阅读器还原后显示。
class ComicPage {
  const ComicPage({
    required this.url,
    this.referer = '',
    this.bands = 0,
    this.width = 0,
    this.height = 0,
  });
  final String url;
  final String referer;
  final int bands;
  final int width;
  final int height;

  factory ComicPage.fromJson(Map<String, dynamic> json) => ComicPage(
    url: json['url'] as String? ?? '',
    referer: json['referer'] as String? ?? '',
    bands: intValue(json['bands']),
    width: intValue(json['width']),
    height: intValue(json['height']),
  );
}

class WatchEntry {
  WatchEntry({
    required this.drama,
    required this.episode,
    required this.position,
    required this.duration,
    required this.updatedAt,
  });
  final Drama drama;
  final int episode;
  final double position;
  final double duration;
  final DateTime updatedAt;
  bool get finished => duration > 1 && position >= duration - 1;
  Map<String, dynamic> toJson() => {
    'drama': drama.toJson(),
    'episode': episode,
    'position': position,
    'duration': duration,
    'updatedAt': updatedAt.toIso8601String(),
  };
  factory WatchEntry.fromJson(Map<String, dynamic> json) => WatchEntry(
    drama: Drama.fromJson(Map<String, dynamic>.from(json['drama'] as Map)),
    episode: intValue(json['episode']),
    position: (json['position'] as num?)?.toDouble() ?? 0,
    duration: (json['duration'] as num?)?.toDouble() ?? 0,
    updatedAt:
        DateTime.tryParse(json['updatedAt'].toString()) ?? DateTime(2000),
  );
}

class DownloadJob {
  const DownloadJob({
    required this.id,
    required this.drama,
    required this.episode,
    required this.state,
    this.bytes = 0,
    this.total = 0,
    this.progress = 0,
    this.quality = 0,
    this.actualQuality = 0,
    this.error = '',
    this.created = 0,
    this.revision = 0,
    this.archived = false,
    this.durationMs = 0,
    this.danmakuCached = false,
    this.danmakuCount = 0,
  });
  final int created;
  final int revision;
  final bool archived;
  final int durationMs;
  final bool danmakuCached;
  final int danmakuCount;
  final String id;
  final Drama drama;
  final Episode episode;
  final String state;
  final int bytes;
  final int total;
  final double progress;
  final int quality;
  final int actualQuality;
  final String error;
  bool get completed => state == 'completed';
  bool get active => state == 'queued' || state == 'downloading';
  bool get resumable => state == 'paused' || state == 'failed';
  bool get converting => state == 'converting';
  String get stateLabel => switch (state) {
    'queued' => tr('等待下载'),
    'downloading' => tr('正在下载'),
    'converting' => tr('正在处理'),
    'paused' => tr('已暂停'),
    'failed' => tr('下载失败'),
    'completed' => tr('已下载'),
    'removing' => tr('正在取消'),
    _ => tr('等待更新'),
  };
  factory DownloadJob.fromJson(Map<String, dynamic> value) => DownloadJob(
    id: value['id'] as String? ?? '',
    drama: Drama.fromJson(Map<String, dynamic>.from(value['drama'] as Map)),
    episode: Episode(
      Map<String, dynamic>.from(value['chapter'] as Map),
      intValue(value['index']),
    ),
    state: value['state'] as String? ?? 'failed',
    bytes: intValue(value['bytes']),
    total: intValue(value['total']),
    progress: ((value['progress'] as num?)?.toDouble() ?? 0).clamp(0, 1),
    quality: intValue(value['quality']),
    actualQuality: intValue(value['actualQuality']),
    error: value['error'] as String? ?? '',
    created: intValue(value['created']),
    revision: intValue(value['revision']),
    archived: value['archived'] == true,
    durationMs: intValue(value['durationMs']),
    danmakuCached: value['danmakuCached'] == true,
    danmakuCount: intValue(value['danmakuCount']),
  );
}

typedef DownloadConversion = ({String input, String key, String output});
typedef CastDevice = ({String id, String name});
typedef CastStatus = ({String state, double position, double duration});

List<Map<String, dynamic>> readJsonList(String? value) {
  try {
    return (jsonDecode(value ?? '[]') as List)
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  } catch (_) {
    return [];
  }
}
