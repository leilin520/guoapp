import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 在线壁纸：必应每日壁纸（HPImageArchive 公开接口，无 key）。
///
/// idx=0 为今日、n=6 一次拿最近六天，每天滚动更换。2026-12-28
/// VM 实测：接口与图片均可裸直连（Dart UA 200），url 为
/// 1920x1080 原图路径，urlbase 拼 _640x360.jpg 是 16:9 缩略图
/// （约 58KB；480x270 不存在，404）。结果按本地日期做内存缓存，
/// 同一天重复进外观页不重复拉，日期一变必然换新六张；拉取失败
/// 不缓存，下次进入或点重试会再拉。
class BingWallpaper {
  const BingWallpaper({
    required this.startDate,
    required this.title,
    required this.copyright,
    required this.imageUrl,
    required this.thumbUrl,
  });

  /// 接口 startdate，yyyyMMdd；也用作落地文件名防缓存串图。
  final String startDate;
  final String title;
  final String copyright;

  /// 1920x1080 原图完整地址，设为背景时下载这一张。
  final String imageUrl;

  /// 640x360 缩略图完整地址，外观页网格里显示。
  final String thumbUrl;

  /// 落到 files.root 下的文件名，带日期。
  String get fileName => 'bing-wallpaper-$startDate.jpg';
}

const _userAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
    'Mobile/15E148 Safari/604.1';

List<BingWallpaper>? _cache;
String? _cacheDay;
Future<List<BingWallpaper>>? _inFlight;

/// 本地日期 key（yyyyMMdd），缓存与跨天刷新都按它判断。
String wallpaperDayKey() {
  final now = DateTime.now();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${now.year}${two(now.month)}${two(now.day)}';
}

/// 拉最近六天的必应壁纸（今日在前）。当天已拉过直接回缓存；
/// [forceRefresh] 跳过缓存重拉（失败重试用）。失败抛异常，
/// 调用方负责占位与重试，不影响其他设置。
Future<List<BingWallpaper>> fetchBingWallpapers({
  bool forceRefresh = false,
}) {
  final today = wallpaperDayKey();
  final cached = _cache;
  if (!forceRefresh && cached != null && _cacheDay == today) {
    return Future.value(cached);
  }
  final pending = _inFlight;
  if (pending != null) return pending;
  final future = _fetch(today);
  _inFlight = future;
  return future.whenComplete(() {
    if (identical(_inFlight, future)) _inFlight = null;
  });
}

Future<List<BingWallpaper>> _fetch(String day) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(
      Uri.parse(
        'https://www.bing.com/HPImageArchive.aspx'
        '?format=js&idx=0&n=6&mkt=zh-CN',
      ),
    );
    request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(
      const Duration(seconds: 15),
    );
    if (response.statusCode != 200) {
      throw HttpException('Bing wallpaper HTTP ${response.statusCode}');
    }
    final body = await response.transform(utf8.decoder).join();
    final decoded = jsonDecode(body);
    final images = decoded is Map ? decoded['images'] : null;
    if (images is! List) {
      throw const FormatException('Bing wallpaper: no images');
    }
    final wallpapers = <BingWallpaper>[];
    for (final image in images) {
      if (image is! Map) continue;
      final startDate = '${image['startdate'] ?? ''}'.trim();
      final url = '${image['url'] ?? ''}'.trim();
      final urlBase = '${image['urlbase'] ?? ''}'.trim();
      if (startDate.isEmpty || url.isEmpty) continue;
      wallpapers.add(
        BingWallpaper(
          startDate: startDate,
          title: '${image['title'] ?? ''}'.trim(),
          copyright: '${image['copyright'] ?? ''}'.trim(),
          imageUrl: 'https://www.bing.com$url',
          thumbUrl: urlBase.isEmpty
              ? 'https://www.bing.com$url'
              : 'https://www.bing.com${urlBase}_640x360.jpg',
        ),
      );
    }
    if (wallpapers.isEmpty) {
      throw const FormatException('Bing wallpaper: empty list');
    }
    _cache = wallpapers;
    _cacheDay = day;
    return wallpapers;
  } finally {
    client.close(force: true);
  }
}

/// 下载一张壁纸原图字节。非 200 或内容不是 JPEG 时抛异常，
/// 避免把错误页写成背景图。
Future<Uint8List> downloadBingWallpaper(BingWallpaper wallpaper) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(Uri.parse(wallpaper.imageUrl));
    request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    final response = await request.close().timeout(
      const Duration(seconds: 30),
    );
    if (response.statusCode != 200) {
      throw HttpException('Bing wallpaper HTTP ${response.statusCode}');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    // JPEG 魔数 FF D8；必应原图恒为 jpg。
    if (bytes.length < 3 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      throw const FormatException('Bing wallpaper: not a JPEG');
    }
    return bytes;
  } finally {
    client.close(force: true);
  }
}
