import 'dart:convert';
import 'dart:io';

/// 歌词（lei 2027-01-02）：Coda 多平台自动优选+AMLL TTML，
/// 映匣靠来源插件给歌词。本端源无歌词字段时用公开 LRCLIB
/// （lrclib.net，免 key）按歌名/歌手/时长匹配同步 LRC；
/// 匹配不到就如实无歌词，不伪造。
class LyricLine {
  const LyricLine(this.time, this.text);
  final Duration time;
  final String text;
}

List<LyricLine> parseLrc(String raw) {
  final tag = RegExp(r'\[(\d+):(\d{1,2})(?:[.:](\d{1,3}))?\]');
  final lines = <LyricLine>[];
  for (final row in raw.split('\n')) {
    final matches = tag.allMatches(row).toList();
    if (matches.isEmpty) continue;
    final text = row.replaceAll(tag, '').trim();
    if (text.isEmpty) continue;
    for (final m in matches) {
      final ms = (m.group(3) ?? '0').padRight(3, '0');
      lines.add(
        LyricLine(
          Duration(
            minutes: int.parse(m.group(1)!),
            seconds: int.parse(m.group(2)!),
            milliseconds: int.parse(ms),
          ),
          text,
        ),
      );
    }
  }
  lines.sort((a, b) => a.time.compareTo(b.time));
  return lines;
}

class LyricsService {
  static final _cache = <String, List<LyricLine>>{};

  /// 源内歌词字段优先（episode raw 的 lyric/lyrics/lrc），
  /// 其次 LRCLIB。title 可能是「歌手 - 歌名」。
  static Future<List<LyricLine>> fetch({
    required String title,
    required String artist,
    required Duration duration,
    String sourceLyric = '',
  }) async {
    if (sourceLyric.trim().isNotEmpty) {
      final parsed = parseLrc(sourceLyric);
      if (parsed.isNotEmpty) return parsed;
      return [
        for (final row in sourceLyric.split('\n'))
          if (row.trim().isNotEmpty) LyricLine(Duration.zero, row.trim()),
      ];
    }
    final key = '$title|$artist|${duration.inSeconds}';
    if (_cache[key] case final hit?) return hit;
    var track = title.trim();
    var singer = artist.trim();
    final split = RegExp(r'^(.+?)\s*[-–—]\s*(.+)$').firstMatch(track);
    if (split != null) {
      singer = split.group(1)!.trim();
      track = split.group(2)!.trim();
    }
    track = track.replaceAll(RegExp(r'[《》〈〉]'), '').trim();
    if (track.isEmpty) return const [];
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      Future<dynamic> get(Uri uri) async {
        final request = await client.getUrl(uri);
        request.headers.set(
          HttpHeaders.userAgentHeader,
          'Yingguo/1.1 (https://github.com/leilin520/guoapp)',
        );
        final response = await request.close().timeout(
          const Duration(seconds: 10),
        );
        if (response.statusCode != 200) return null;
        return jsonDecode(await response.transform(utf8.decoder).join());
      }

      List<LyricLine> from(dynamic data) {
        if (data is! Map) return const [];
        final synced = '${data['syncedLyrics'] ?? ''}';
        if (synced.trim().isNotEmpty) return parseLrc(synced);
        return const [];
      }

      if (singer.isNotEmpty) {
        final exact = await get(
          Uri.https('lrclib.net', '/api/get', {
            'track_name': track,
            'artist_name': singer,
            if (duration.inSeconds > 0) 'duration': '${duration.inSeconds}',
          }),
        );
        final lines = from(exact);
        if (lines.isNotEmpty) return _cache[key] = lines;
      }
      final results = await get(
        Uri.https('lrclib.net', '/api/search', {
          'track_name': track,
          if (singer.isNotEmpty) 'artist_name': singer,
        }),
      );
      if (results is List) {
        Map? best;
        var bestScore = 1 << 30;
        for (final item in results.whereType<Map>()) {
          if ('${item['syncedLyrics'] ?? ''}'.trim().isEmpty) continue;
          final itemDuration = (item['duration'] as num?)?.toDouble() ?? 0;
          final diff = duration.inSeconds > 0 && itemDuration > 0
              ? (itemDuration - duration.inSeconds).abs().round()
              : 30;
          if (diff < bestScore) {
            bestScore = diff;
            best = item;
          }
        }
        // 时长差太大的多半不是同一录音，不拿错歌词顶替。
        if (best != null && (duration.inSeconds == 0 || bestScore <= 15)) {
          final lines = from(best);
          if (lines.isNotEmpty) return _cache[key] = lines;
        }
      }
    } catch (_) {
      // 网络失败如实无歌词。
    } finally {
      client.close(force: true);
    }
    return _cache[key] = const [];
  }
}
