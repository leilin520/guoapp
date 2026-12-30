import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import 'app_language.dart';
import 'models.dart';

/// 直播源（m3u / txt 播放列表）的解析、抓取与本机持久化。
///
/// txt 格式（TVBox 直播源惯例）：
///   分组名,#genre#
///   频道名,http://.../index.m3u8
/// 频道名可含逗号，以第一个「,协议://」为界；一条频道可用 # 分隔
/// 多条备用线路，每条可带 $线路名 后缀。
///
/// m3u 格式：
///   #EXTM3U
///   #EXTINF:-1 tvg-logo="..." group-title="分组",频道名
///   http://.../index.m3u8
/// 另支持 #EXTGRP、#EXTVLCOPT 的 http-user-agent/http-referrer、
/// #EXTHTTP 的 JSON 请求头，以及地址后的 |User-Agent=... 管道头。
const livePlaylistMaxBytes = 32 * 1024 * 1024;
const livePlaylistMaxChannels = 200000;

class LiveSourceException implements Exception {
  LiveSourceException(this.message);
  final String message;
  @override
  String toString() => message;
}

class LiveChannel {
  LiveChannel({
    required this.name,
    this.group = '',
    required this.urls,
    this.lineNames = const [],
    this.logo = '',
    this.headers = const {},
    this.tvgId = '',
  }) : searchText = '$name $group'.toLowerCase();

  final String name;

  /// 所属分组；空表示未分组（界面显示「未分组」）。
  final String group;

  /// 播放地址，第一个为主线路，其余为备用线路。
  final List<String> urls;

  /// 与 [urls] 同序的线路名，可为空串。
  final List<String> lineNames;
  final String logo;
  final Map<String, String> headers;

  /// m3u 的 tvg-id，节目单（XMLTV）按它对频道；txt 源为空。
  final String tvgId;

  /// 频道搜索用的小写索引文本（频道名 + 分组名），导入时预计算。
  final String searchText;
}

class LiveGroup {
  const LiveGroup(this.name, this.channels);
  final String name;
  final List<LiveChannel> channels;
}

class LivePlaylist {
  LivePlaylist(this.groups, {this.truncated = false, this.epgUrl = ''})
    : channels = [for (final group in groups) ...group.channels];

  /// #EXTM3U 头里声明的节目单（XMLTV）地址；没有则为空。
  final String epgUrl;

  final List<LiveGroup> groups;

  /// 全部频道（按分组顺序展开），搜索与「全部」列表用。
  final List<LiveChannel> channels;

  /// 频道数超过上限被截断。
  final bool truncated;

  int get channelCount => channels.length;
  bool get isEmpty => channels.isEmpty;
}

/// 一条已导入的直播源（本地文件或订阅地址）。
class LiveSource {
  const LiveSource({
    required this.id,
    required this.name,
    this.url = '',
    this.updatedAt = 0,
    this.channelCount = 0,
    this.groupCount = 0,
    this.ua = '',
  });

  final String id;
  final String name;

  /// 订阅地址；本地文件导入为空串。
  final String url;

  /// 抓取订阅时用的 User-Agent（TVBox lives 的 ua 字段）；
  /// 空表示用默认 UA。刷新订阅时沿用。
  final String ua;

  /// 最近导入/刷新时间（毫秒）。
  final int updatedAt;
  final int channelCount;
  final int groupCount;

  bool get remote => url.isNotEmpty;

  LiveSource copyWith({
    String? name,
    String? url,
    int? updatedAt,
    int? channelCount,
    int? groupCount,
    String? ua,
  }) => LiveSource(
    id: id,
    name: name ?? this.name,
    url: url ?? this.url,
    updatedAt: updatedAt ?? this.updatedAt,
    channelCount: channelCount ?? this.channelCount,
    groupCount: groupCount ?? this.groupCount,
    ua: ua ?? this.ua,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'updatedAt': updatedAt,
    'channelCount': channelCount,
    'groupCount': groupCount,
    if (ua.isNotEmpty) 'ua': ua,
  };

  factory LiveSource.fromJson(Map<String, dynamic> json) => LiveSource(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    url: json['url'] as String? ?? '',
    updatedAt: intValue(json['updatedAt']),
    channelCount: intValue(json['channelCount']),
    groupCount: intValue(json['groupCount']),
    ua: json['ua'] as String? ?? '',
  );
}

String newLiveSourceId() =>
    DateTime.now().microsecondsSinceEpoch.toRadixString(36);

/// 上次播放的直播频道：底栏点直播直接续播这个频道，
/// 找不到（源已删/频道已不在列表）时回落到第一个频道。
class LiveLastChannel {
  const LiveLastChannel({
    required this.sourceId,
    required this.group,
    required this.name,
    required this.url,
  });

  final String sourceId;
  final String group;
  final String name;

  /// 频道主线路地址，与名称一起定位频道。
  final String url;
}

/// 直播源落盘：`<store>/users/<用户>/live_sources/sources.json` 存元数据，
/// 每条源的原始播放列表文本存同目录 `<id>.txt`，打开直播页时再解析。
/// 跟随用户目录，删除用户时一并清理；全量备份带本体
/// （见 local_store 的 _exportLiveSources），普通备份/
/// WebDAV 不同步，恢复普通/旧备份时保留本机现有直播源。
class LiveSourceStore {
  LiveSourceStore(this.root, this.profileId);

  final Directory root;
  final String profileId;

  Directory get _directory =>
      Directory(path.join(root.path, 'users', profileId, 'live_sources'));

  File get _metaFile => File(path.join(_directory.path, 'sources.json'));

  File _contentFile(String id) =>
      File(path.join(_directory.path, '$id.txt'));

  Future<List<LiveSource>> load() async {
    try {
      final text = await _metaFile.readAsString();
      final rows = jsonDecode(text);
      if (rows is! List) return const [];
      return [
        for (final row in rows)
          if (row is Map)
            LiveSource.fromJson(Map<String, dynamic>.from(row)),
      ].where((source) => source.id.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveAll(List<LiveSource> sources) async {
    await _directory.create(recursive: true);
    await _writeAtomically(
      _metaFile,
      jsonEncode([for (final source in sources) source.toJson()]),
    );
  }

  Future<String?> readText(String id) async {
    try {
      return await _contentFile(id).readAsString();
    } catch (_) {
      return null;
    }
  }

  Future<void> writeText(String id, String text) async {
    await _directory.create(recursive: true);
    await _writeAtomically(_contentFile(id), text);
  }

  Future<void> deleteText(String id) async {
    try {
      await _contentFile(id).delete();
    } catch (_) {}
  }

  File get _lastChannelFile =>
      File(path.join(_directory.path, 'last_channel.json'));

  Future<LiveLastChannel?> loadLastChannel() async {
    try {
      final decoded = jsonDecode(await _lastChannelFile.readAsString());
      if (decoded is! Map) return null;
      final sourceId = decoded['sourceId'] as String? ?? '';
      final url = decoded['url'] as String? ?? '';
      if (sourceId.isEmpty || url.isEmpty) return null;
      return LiveLastChannel(
        sourceId: sourceId,
        group: decoded['group'] as String? ?? '',
        name: decoded['name'] as String? ?? '',
        url: url,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> saveLastChannel(LiveLastChannel last) async {
    try {
      await _directory.create(recursive: true);
      await _writeAtomically(
        _lastChannelFile,
        jsonEncode({
          'sourceId': last.sourceId,
          'group': last.group,
          'name': last.name,
          'url': last.url,
        }),
      );
    } catch (_) {
      // 记不住上次频道不影响播放，下次回落第一个频道。
    }
  }

  Future<void> _writeAtomically(File file, String content) async {
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(content, flush: true);
    try {
      await temp.rename(file.path);
    } on FileSystemException {
      // Windows 上 rename 不能覆盖已有文件，先删旧的再改名。
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    }
  }
}

final _schemePattern = RegExp(
  r'^(?:https?|rtmp|rtsp|udp|rtp|mms)://',
  caseSensitive: false,
);
final _txtChannelPattern = RegExp(
  r',\s*((?:https?|rtmp|rtsp|udp|rtp|mms)://.*)$',
  caseSensitive: false,
);
final _attributePattern = RegExp(r'''([\w-]+)="([^"]*)"|([\w-]+)=([^\s,]+)''');

/// 解析播放列表文本。[baseUrl] 为订阅地址时，相对频道地址按它补全。
LivePlaylist parseLivePlaylist(String text, {String baseUrl = ''}) {
  final lines = text.split(RegExp(r'\r\n|\r|\n'));
  final looksM3u = lines.any(
    (line) =>
        line.startsWith('#EXTM3U') ||
        line.startsWith('#EXTINF') ||
        line.startsWith('#EXTGRP'),
  );
  final builder = _PlaylistBuilder(baseUrl);
  if (looksM3u) {
    builder.parseM3u(lines);
  } else {
    builder.parseTxt(lines);
  }
  return builder.build();
}

/// compute() 入口：(文本, 订阅地址)。
LivePlaylist parseLivePlaylistEntry((String, String) input) =>
    parseLivePlaylist(input.$1, baseUrl: input.$2);

class _PlaylistBuilder {
  _PlaylistBuilder(this.baseUrl);

  final String baseUrl;
  final _groups = <String, List<LiveChannel>>{};
  var _count = 0;
  var _truncated = false;

  var _epgUrl = '';

  LivePlaylist build() => LivePlaylist(
    [
      for (final entry in _groups.entries)
        if (entry.value.isNotEmpty) LiveGroup(entry.key, entry.value),
    ],
    truncated: _truncated,
    epgUrl: _epgUrl,
  );

  bool _add(LiveChannel channel) {
    if (channel.urls.isEmpty) return true;
    if (_count >= livePlaylistMaxChannels) {
      _truncated = true;
      return false;
    }
    (_groups[channel.group] ??= []).add(channel);
    _count++;
    return true;
  }

  String _resolve(String url) {
    final value = url.trim();
    if (value.isEmpty || _schemePattern.hasMatch(value)) return value;
    if (value.startsWith('//')) {
      final scheme = Uri.tryParse(baseUrl)?.scheme;
      return '${scheme == null || scheme.isEmpty ? 'https' : scheme}:$value';
    }
    final base = Uri.tryParse(baseUrl);
    if (base == null || !base.hasScheme) return value;
    try {
      return base.resolve(value).toString();
    } catch (_) {
      return value;
    }
  }

  /// 拆一条地址尾部的管道请求头：`url|User-Agent=..&Referer=..`。
  (String, Map<String, String>) _splitPipeHeaders(String raw) {
    final pipe = raw.indexOf('|');
    if (pipe < 0) return (raw.trim(), const {});
    final headers = <String, String>{};
    for (final pair in raw.substring(pipe + 1).split('&')) {
      final equals = pair.indexOf('=');
      if (equals <= 0) continue;
      final key = pair.substring(0, equals).trim();
      var value = pair.substring(equals + 1).trim();
      try {
        value = Uri.decodeComponent(value);
      } catch (_) {}
      if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
    }
    return (raw.substring(0, pipe).trim(), headers);
  }

  void parseTxt(List<String> lines) {
    var group = '';
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final genre = line.indexOf(',#genre#');
      if (genre >= 0) {
        group = line.substring(0, genre).trim();
        continue;
      }
      if (line.startsWith('#') || line.startsWith('//')) continue;
      final String name;
      final String rest;
      final match = _txtChannelPattern.firstMatch(line);
      if (match != null) {
        name = line.substring(0, match.start).trim();
        rest = match.group(1)!.trim();
      } else if (_schemePattern.hasMatch(line)) {
        name = '';
        rest = line;
      } else {
        continue;
      }
      final urls = <String>[];
      final lineNames = <String>[];
      var headers = const <String, String>{};
      for (final part in rest.split('#')) {
        var segment = part.trim();
        if (segment.isEmpty) continue;
        var label = '';
        final dollar = segment.indexOf('\$');
        if (dollar > 0) {
          final suffix = segment.substring(dollar + 1);
          // $ 后是线路名（不含 / ? & =）；否则视为地址本身的一部分。
          if (!suffix.contains(RegExp(r'[/?&=]'))) {
            label = suffix.trim();
            segment = segment.substring(0, dollar).trim();
          }
        }
        final (url, pipeHeaders) = _splitPipeHeaders(segment);
        final resolved = _resolve(url);
        if (resolved.isEmpty || urls.contains(resolved)) continue;
        urls.add(resolved);
        lineNames.add(label);
        if (headers.isEmpty && pipeHeaders.isNotEmpty) headers = pipeHeaders;
      }
      if (urls.isEmpty) continue;
      final channel = LiveChannel(
        name: name.isEmpty ? _nameFromUrl(urls.first) : name,
        group: group,
        urls: urls,
        lineNames: lineNames,
        headers: headers,
      );
      if (!_add(channel)) return;
    }
  }

  void parseM3u(List<String> lines) {
    var group = '';
    String? pendingName;
    String? pendingGroup;
    var pendingLogo = '';
    var pendingTvgId = '';
    var pendingHeaders = <String, String>{};
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTM3U')) {
        // 节目单地址：x-tvg-url / url-tvg / tvg-url 任一写法，
        // 可带多个地址（空格或逗号分隔），取第一个 http(s)。
        for (final match in _attributePattern.allMatches(line)) {
          final key = (match.group(1) ?? match.group(3) ?? '').toLowerCase();
          if (key != 'x-tvg-url' && key != 'url-tvg' && key != 'tvg-url') {
            continue;
          }
          final value = (match.group(2) ?? match.group(4) ?? '').trim();
          for (final candidate in value.split(RegExp(r'[\s,]+'))) {
            final resolved = _resolve(candidate);
            if (resolved.startsWith('http://') ||
                resolved.startsWith('https://')) {
              _epgUrl = resolved;
              break;
            }
          }
          if (_epgUrl.isNotEmpty) break;
        }
        continue;
      }
      if (line.startsWith('#EXTINF')) {
        final attributes = <String, String>{};
        for (final match in _attributePattern.allMatches(line)) {
          final key = (match.group(1) ?? match.group(3) ?? '').toLowerCase();
          final value = match.group(2) ?? match.group(4) ?? '';
          if (key.isNotEmpty) attributes[key] = value.trim();
        }
        pendingName = _extinfName(line);
        if (pendingName.isEmpty) {
          pendingName = attributes['tvg-name'] ?? '';
        }
        // group-title="" 视为没写，别盖掉 #EXTGRP 的分组。
        final groupTitle = attributes['group-title']?.trim();
        pendingGroup = groupTitle == null || groupTitle.isEmpty
            ? null
            : groupTitle;
        pendingLogo = attributes['tvg-logo'] ?? '';
        pendingTvgId = attributes['tvg-id'] ?? '';
        // 请求头可能写在 #EXTINF 之前，不在这里清掉，地址行消费后清。
        continue;
      }
      if (line.startsWith('#EXTGRP:')) {
        group = line.substring('#EXTGRP:'.length).trim();
        continue;
      }
      if (line.startsWith('#EXTVLCOPT:')) {
        final option = line.substring('#EXTVLCOPT:'.length);
        final equals = option.indexOf('=');
        if (equals > 0) {
          final key = option.substring(0, equals).trim().toLowerCase();
          final value = option.substring(equals + 1).trim();
          if (value.isNotEmpty) {
            if (key == 'http-user-agent') {
              pendingHeaders['User-Agent'] = value;
            } else if (key == 'http-referrer' || key == 'http-referer') {
              pendingHeaders['Referer'] = value;
            }
          }
        }
        continue;
      }
      if (line.startsWith('#EXTHTTP:')) {
        try {
          final decoded = jsonDecode(line.substring('#EXTHTTP:'.length));
          if (decoded is Map) {
            for (final entry in decoded.entries) {
              final value = entry.value?.toString() ?? '';
              if (value.isNotEmpty) {
                pendingHeaders[entry.key.toString()] = value;
              }
            }
          }
        } catch (_) {}
        continue;
      }
      if (line.startsWith('#')) continue;
      final (url, pipeHeaders) = _splitPipeHeaders(line);
      final resolved = _resolve(url);
      if (resolved.isEmpty) continue;
      final name = (pendingName ?? '').trim();
      final channel = LiveChannel(
        name: name.isEmpty ? _nameFromUrl(resolved) : name,
        group: (pendingGroup ?? group).trim(),
        urls: [resolved],
        logo: pendingLogo,
        headers: {...pendingHeaders, ...pipeHeaders},
        tvgId: pendingTvgId,
      );
      pendingName = null;
      pendingGroup = null;
      pendingLogo = '';
      pendingTvgId = '';
      pendingHeaders = {};
      if (!_add(channel)) return;
    }
  }

  /// #EXTINF 行里引号外的第一个逗号之后是频道名（名可含逗号）。
  String _extinfName(String line) {
    var quoted = false;
    for (var i = 0; i < line.length; i++) {
      final char = line[i];
      if (char == '"') quoted = !quoted;
      if (char == ',' && !quoted) return line.substring(i + 1).trim();
    }
    return '';
  }

  String _nameFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final segments = uri.pathSegments.where((part) => part.isNotEmpty);
    if (segments.isNotEmpty) return segments.last;
    return uri.host.isEmpty ? url : uri.host;
  }
}

/// 播放列表字节解码：UTF-8（含 BOM）与 UTF-16；GBK 等旧编码无内置
/// 解码器，按 UTF-8 容错解码（频道名可能乱码，地址不受影响）。
String decodeLivePlaylistBytes(List<int> bytes) {
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _decodeUtf16(bytes, littleEndian: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _decodeUtf16(bytes, littleEndian: false);
  }
  var start = 0;
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    start = 3;
  }
  return utf8.decode(bytes.sublist(start), allowMalformed: true);
}

String _decodeUtf16(List<int> bytes, {required bool littleEndian}) {
  final units = <int>[];
  for (var i = 2; i + 1 < bytes.length; i += 2) {
    units.add(
      littleEndian
          ? bytes[i] | (bytes[i + 1] << 8)
          : (bytes[i] << 8) | bytes[i + 1],
    );
  }
  return String.fromCharCodes(units);
}

/// 抓取订阅地址的播放列表文本（跟随重定向，限大小与超时）。
/// [ua] 非空时用它作 User-Agent（TVBox lives 的 ua 字段）。
Future<String> fetchLivePlaylist(String url, {String ua = ''}) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    throw LiveSourceException(tr('直播源地址无效，请输入 http(s) 地址'));
  }
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = ua.isNotEmpty
        ? ua
        : 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
              'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
              'Mobile/15E148 Safari/604.1';
  try {
    final request = await client
        .getUrl(uri)
        .timeout(const Duration(seconds: 20));
    request.headers.set(HttpHeaders.acceptHeader, '*/*');
    final response = await request.close().timeout(
      const Duration(seconds: 30),
    );
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().catchError((Object _) {});
      throw LiveSourceException(
        tr('直播源下载失败（HTTP {0}）', [response.statusCode]),
      );
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(
      const Duration(seconds: 30),
    )) {
      bytes.addAll(chunk);
      if (bytes.length > livePlaylistMaxBytes) {
        throw LiveSourceException(tr('直播源文件过大，未能导入'));
      }
    }
    return decodeLivePlaylistBytes(bytes);
  } on LiveSourceException {
    rethrow;
  } catch (error) {
    throw LiveSourceException(tr('直播源下载失败：{0}', [error]));
  } finally {
    client.close(force: true);
  }
}

/// 把频道包装成现有播放页能播的单集详情：多条备用线路映射为播放源
/// （线路），播放页的换源/自动换源逻辑可直接复用；不记观看进度。
DramaDetail liveChannelDetail({
  required LiveSource source,
  required LiveChannel channel,
}) {
  final digest = sha1
      .convert(
        utf8.encode('${channel.group}\n${channel.name}\n${channel.urls.first}'),
      )
      .toString()
      .substring(0, 16);
  final drama = Drama(
    id: 'live:${source.id}:$digest',
    source: liveSourceId,
    title: channel.name,
    description: source.name,
    cover: channel.logo,
    episodes: 1,
    category: channel.group,
  );
  Episode episodeFor(int index) => Episode(
    {
      'id': 'live-$index',
      'title': channel.group.isEmpty ? tr('直播') : channel.group,
      'currentEpisode': 1,
      'liveUrl': channel.urls[index],
      if (channel.headers.isNotEmpty) 'liveHeaders': channel.headers,
    },
    1,
  );
  if (channel.urls.length < 2) {
    return DramaDetail(drama, [episodeFor(0)]);
  }
  final lines = [
    for (var i = 0; i < channel.urls.length; i++)
      PlayLine(
        name: i < channel.lineNames.length && channel.lineNames[i].isNotEmpty
            ? channel.lineNames[i]
            : tr('线路 {0}', [i + 1]),
        episodes: [episodeFor(i)],
      ),
  ];
  return DramaDetail(drama, lines.first.episodes, lines: lines);
}

/// 直播集的直链播放计划；非直播集返回 null，走原有解析。
PlaybackPlan? livePlaybackPlan(Episode episode) {
  final url = episode.raw['liveUrl'];
  if (url is! String || url.isEmpty) return null;
  final rawHeaders = episode.raw['liveHeaders'];
  return PlaybackPlan(
    url: url,
    headers: rawHeaders is Map
        ? {
            for (final entry in rawHeaders.entries)
              entry.key.toString(): entry.value.toString(),
          }
        : const {},
  );
}
