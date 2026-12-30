import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../models.dart';

const _userAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
    'Mobile/15E148 Safari/604.1';

Map<String, String> comicImageHeaders(ComicPage page) => {
  'User-Agent': _userAgent,
  if (page.referer.isNotEmpty) 'Referer': page.referer,
};

/// 漫画/图集单页图片：带 Referer 直连图床；[ComicPage.bands]
/// 大于 1 时下载后按横条颠倒还原（禁漫式 scramble）。
class ComicPageImage extends StatefulWidget {
  const ComicPageImage({super.key, required this.page, this.fit});
  final ComicPage page;
  final BoxFit? fit;

  @override
  State<ComicPageImage> createState() => _ComicPageImageState();
}

class _ComicPageImageState extends State<ComicPageImage> {
  var _revision = 0;
  Future<ui.Image>? _banded;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  @override
  void didUpdateWidget(covariant ComicPageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.page.url != widget.page.url ||
        oldWidget.page.bands != widget.page.bands) {
      _revision = 0;
      _prepare();
    }
  }

  void _prepare() {
    _banded = widget.page.bands > 1
        ? _BandedImageCache.load(widget.page)
        : null;
  }

  void _retry() {
    _BandedImageCache.forget(widget.page);
    setState(() {
      _revision++;
      _prepare();
    });
  }

  Widget _placeholder(BuildContext context, {bool failed = false}) {
    final colors = Theme.of(context).colorScheme;
    final aspect = widget.page.width > 0 && widget.page.height > 0
        ? widget.page.width / widget.page.height
        : 3 / 4;
    return AspectRatio(
      aspectRatio: aspect,
      child: ColoredBox(
        color: colors.surfaceContainerHighest,
        child: Center(
          child: failed
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.broken_image_outlined,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      tr('图片加载失败'),
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                    TextButton(onPressed: _retry, child: Text(tr('重试'))),
                  ],
                )
              : const CircularProgressIndicator(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final page = widget.page;
    if (page.bands > 1) {
      return FutureBuilder<ui.Image>(
        key: ValueKey('banded-${page.url}-$_revision'),
        future: _banded,
        builder: (context, snapshot) {
          if (snapshot.hasError) return _placeholder(context, failed: true);
          final image = snapshot.data;
          if (image == null) return _placeholder(context);
          return RawImage(
            image: image,
            fit: widget.fit ?? BoxFit.fitWidth,
            filterQuality: FilterQuality.medium,
          );
        },
      );
    }
    return Image.network(
      page.url,
      key: ValueKey('page-${page.url}-$_revision'),
      cacheWidth: 1600,
      headers: comicImageHeaders(page),
      fit: widget.fit ?? BoxFit.fitWidth,
      filterQuality: FilterQuality.medium,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          frame == null && !wasSynchronouslyLoaded
          ? _placeholder(context)
          : child,
      errorBuilder: (_, _, _) => _placeholder(context, failed: true),
    );
  }
}

/// bands 还原后的图片缓存（按 URL+bands），上限 24 张。
class _BandedImageCache {
  static final _cache = <String, Future<ui.Image>>{};
  static final _bytes = <String, int>{};
  static const _budget = 48 * 1024 * 1024;

  static String _key(ComicPage page) => '${page.url}\u0000${page.bands}';

  static Future<ui.Image> load(ComicPage page) {
    final key = _key(page);
    final cached = _cache.remove(key);
    if (cached != null) {
      _cache[key] = cached;
      return cached;
    }
    final future = _decode(page);
    _cache[key] = future;
    unawaited(
      future.then<void>(
        (image) {
          if (!identical(_cache[key], future)) return;
          _bytes[key] = image.width * image.height * 4;
          // 字节预算 LRU：长条漫单张可达数十 MB，只限张数
          // 会绕过 ImageCache 上限把进程顶到被系统杀。
          var total = _bytes.values.fold(0, (a, b) => a + b);
          while (total > _budget && _cache.length > 1) {
            // 刚解码完的 key 可能已被摸到队首（慢解码期间
            // 旧条目被 hit 摸到队尾）：跳过它淘汰其余条目，
            // 不要整轮放弃、等下一次解码才自愈。
            final oldest = _cache.keys.firstWhere(
              (candidate) => candidate != key,
              orElse: () => key,
            );
            if (oldest == key) break;
            _cache.remove(oldest);
            total -= _bytes.remove(oldest) ?? 0;
          }
        },
        onError: (Object _) {
          if (identical(_cache[key], future)) _cache.remove(key);
        },
      ),
    );
    while (_cache.length > 24) {
      final oldest = _cache.keys.first;
      _cache.remove(oldest);
      _bytes.remove(oldest);
    }
    return future;
  }

  static void forget(ComicPage page) {
    _cache.remove(_key(page));
    _bytes.remove(_key(page));
  }

  static Future<ui.Image> _decode(ComicPage page) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(Uri.parse(page.url));
      comicImageHeaders(page).forEach(request.headers.set);
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('HTTP ${response.statusCode}', uri: request.uri);
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        builder.add(chunk);
        if (builder.length > 64 * 1024 * 1024) {
          throw const HttpException('image too large');
        }
      }
      final codec = await ui.instantiateImageCodec(
        builder.takeBytes(),
        targetWidth: 1600,
        // 只限宽不放大：原图窄于 1600 时放大解码像素数
        // 翻倍、无清晰度收益，还加速 48MB 预算淘汰。
        allowUpscaling: false,
      );
      final frame = await codec.getNextFrame();
      final source = frame.image;
      try {
        return await _reverseBands(source, page.bands);
      } finally {
        source.dispose();
        codec.dispose();
      }
    } finally {
      client.close(force: true);
    }
  }

  /// 横条颠倒还原：图片被切成 [bands] 条、条序颠倒存放；
  /// 余数像素并入第一条（与原站 scramble 算法对应）。
  static Future<ui.Image> _reverseBands(ui.Image source, int bands) async {
    final width = source.width;
    final height = source.height;
    if (bands <= 1 || height < bands) return source.clone();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final paint = Paint()..filterQuality = FilterQuality.none;
    final slice = height ~/ bands;
    final remainder = height % bands;
    for (var i = 0; i < bands; i++) {
      var move = slice;
      final ySource = height - slice * (i + 1) - remainder;
      var yTarget = slice * i;
      if (i == 0) {
        move += remainder;
      } else {
        yTarget += remainder;
      }
      canvas.drawImageRect(
        source,
        Rect.fromLTWH(0, ySource.toDouble(), width.toDouble(), move.toDouble()),
        Rect.fromLTWH(0, yTarget.toDouble(), width.toDouble(), move.toDouble()),
        paint,
      );
    }
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(width, height);
    } finally {
      picture.dispose();
    }
  }
}
