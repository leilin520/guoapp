import 'dart:async';
import 'dart:io';

import 'live_sources.dart';

/// 直播节目单（XMLTV）：m3u 头声明 x-tvg-url 时按需抓取解析，
/// 播放页左下频道信息卡显示当前/接下来节目。没有声明或抓取
/// 失败时界面显示「暂无节目单」，不影响播放。
class LiveProgram {
  const LiveProgram({
    required this.start,
    required this.stop,
    required this.title,
  });

  final DateTime start;
  final DateTime stop;
  final String title;

  bool isOnAt(DateTime moment) =>
      !moment.isBefore(start) && moment.isBefore(stop);
}

/// 解析后的节目单：按频道 id 与频道名（小写）双索引，
/// 对频道时先 tvg-id、再频道名。
class LiveEpg {
  const LiveEpg(this._byKey);

  final Map<String, List<LiveProgram>> _byKey;

  bool get isEmpty => _byKey.isEmpty;

  List<LiveProgram> programsFor(LiveChannel channel) {
    if (channel.tvgId.isNotEmpty) {
      final byId = _byKey[channel.tvgId.toLowerCase()];
      if (byId != null && byId.isNotEmpty) return byId;
    }
    return _byKey[channel.name.trim().toLowerCase()] ?? const [];
  }

  /// 当前节目起的接下来 [count] 条（当前在播排第一）；
  /// 全部已播完或没有数据时为空。
  List<LiveProgram> upcoming(LiveChannel channel, DateTime now, int count) {
    final programs = programsFor(channel);
    final result = <LiveProgram>[];
    for (final program in programs) {
      if (program.stop.isAfter(now)) {
        result.add(program);
        if (result.length >= count) break;
      }
    }
    return result;
  }
}

final _channelPattern = RegExp(
  r'<channel\b[^>]*\bid="([^"]*)"[^>]*>(.*?)</channel>',
  dotAll: true,
);
final _displayNamePattern = RegExp(
  r'<display-name\b[^>]*>(.*?)</display-name>',
  dotAll: true,
);
final _programmePattern = RegExp(
  r'<programme\b([^>]*)>(.*?)</programme>',
  dotAll: true,
);
final _titlePattern = RegExp(r'<title\b[^>]*>(.*?)</title>', dotAll: true);
final _attributeValue = RegExp(r'(\w[\w-]*)="([^"]*)"');

String _decodeXmlText(String raw) {
  var text = raw.trim();
  if (text.startsWith('<![CDATA[') && text.endsWith(']]>')) {
    text = text.substring(9, text.length - 3).trim();
  }
  return text
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&')
      .trim();
}

/// XMLTV 时间：`yyyyMMddHHmmss +0800`，时区可省（按本地）。
DateTime? parseXmltvTime(String raw) {
  final match = RegExp(
    r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})?\s*([+-]\d{4})?',
  ).firstMatch(raw.trim());
  if (match == null) return null;
  int part(int index) => int.parse(match.group(index)!);
  final wall = DateTime.utc(
    part(1),
    part(2),
    part(3),
    part(4),
    part(5),
    match.group(6) == null ? 0 : part(6),
  );
  final zone = match.group(7);
  if (zone == null) {
    // 无时区按本地墙钟：先当 UTC 读出字段，再组本地时间。
    return DateTime(
      wall.year,
      wall.month,
      wall.day,
      wall.hour,
      wall.minute,
      wall.second,
    );
  }
  final sign = zone.startsWith('-') ? -1 : 1;
  final offset = Duration(
    hours: int.parse(zone.substring(1, 3)),
    minutes: int.parse(zone.substring(3, 5)),
  );
  return wall.subtract(offset * sign).toLocal();
}

/// 解析 XMLTV 文本。只保留今天前后两天的节目，避免整份
/// 节目单（常有上万条）常驻内存。
LiveEpg parseXmltv(String text, {DateTime? now}) {
  final moment = now ?? DateTime.now();
  final windowStart = moment.subtract(const Duration(days: 1));
  final windowEnd = moment.add(const Duration(days: 2));
  final namesById = <String, List<String>>{};
  for (final match in _channelPattern.allMatches(text)) {
    final id = match.group(1)!.trim();
    if (id.isEmpty) continue;
    final names = [
      for (final name in _displayNamePattern.allMatches(match.group(2)!))
        _decodeXmlText(name.group(1)!),
    ].where((name) => name.isNotEmpty).toList();
    if (names.isNotEmpty) namesById[id] = names;
  }
  final byKey = <String, List<LiveProgram>>{};
  for (final match in _programmePattern.allMatches(text)) {
    final attributes = <String, String>{
      for (final attribute in _attributeValue.allMatches(match.group(1)!))
        attribute.group(1)!.toLowerCase(): attribute.group(2)!,
    };
    final channelId = (attributes['channel'] ?? '').trim();
    final start = parseXmltvTime(attributes['start'] ?? '');
    final stop = parseXmltvTime(attributes['stop'] ?? '');
    if (channelId.isEmpty || start == null || stop == null) continue;
    if (!stop.isAfter(windowStart) || start.isAfter(windowEnd)) continue;
    final titleMatch = _titlePattern.firstMatch(match.group(2)!);
    final title = titleMatch == null
        ? ''
        : _decodeXmlText(titleMatch.group(1)!);
    if (title.isEmpty) continue;
    final program = LiveProgram(start: start, stop: stop, title: title);
    (byKey[channelId.toLowerCase()] ??= []).add(program);
    for (final name in namesById[channelId] ?? const <String>[]) {
      final key = name.trim().toLowerCase();
      if (key != channelId.toLowerCase()) (byKey[key] ??= []).add(program);
    }
  }
  for (final programs in byKey.values) {
    programs.sort((a, b) => a.start.compareTo(b.start));
  }
  return LiveEpg(byKey);
}

const _epgMaxBytes = 32 * 1024 * 1024;
final _epgCache = <String, ({DateTime at, Future<LiveEpg?> future})>{};

/// 抓取并缓存节目单（同地址 3 小时内复用，失败也缓存一小会
/// 避免切台反复重试；切到声明了节目单的源时才调用）。
Future<LiveEpg?> loadLiveEpg(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return Future.value(null);
  final now = DateTime.now();
  // 顺手淘汰过期项，缓存不随换源无限增长。
  _epgCache.removeWhere(
    (key, entry) =>
        key != trimmed &&
        now.difference(entry.at) >= const Duration(hours: 3),
  );
  final cached = _epgCache[trimmed];
  if (cached != null &&
      now.difference(cached.at) < const Duration(hours: 3)) {
    return cached.future;
  }
  final future = _fetchLiveEpg(trimmed);
  _epgCache[trimmed] = (at: now, future: future);
  // 失败只缓存约 5 分钟（把时间戳回拨到接近过期），网络
  // 恢复后切台即可重试，不被一次瞬断锁满 3 小时。
  unawaited(
    future.then(
      (result) {
        if (result == null &&
            identical(_epgCache[trimmed]?.future, future)) {
          _epgCache[trimmed] = (
            at: DateTime.now().subtract(
              const Duration(hours: 2, minutes: 55),
            ),
            future: future,
          );
        }
      },
      onError: (Object _) {},
    ),
  );
  return future;
}

Future<LiveEpg?> _fetchLiveEpg(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return null;
  }
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent =
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
        'Mobile/15E148 Safari/604.1';
  try {
    final request = await client.getUrl(uri).timeout(
      const Duration(seconds: 20),
    );
    request.headers.set(HttpHeaders.acceptHeader, '*/*');
    final response = await request.close().timeout(
      const Duration(seconds: 30),
    );
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().catchError((Object _) {});
      return null;
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(
      const Duration(seconds: 30),
    )) {
      bytes.addAll(chunk);
      if (bytes.length > _epgMaxBytes) return null;
    }
    final gzipped =
        bytes.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B;
    final plain = gzipped ? gzip.decode(bytes) : bytes;
    if (plain.length > _epgMaxBytes * 4) return null;
    return parseXmltv(decodeLivePlaylistBytes(plain));
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}
