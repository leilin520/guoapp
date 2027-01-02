import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'app_language.dart';
import 'webdav_sync_data.dart';

class WebDavException implements Exception {
  const WebDavException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class _SyncBuffer implements Sink<List<int>> {
  final _bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (_bytes.length + chunk.length > webDavMaxSyncBytes) {
      throw WebDavException(tr('云端同步文件过大'));
    }
    _bytes.add(chunk);
  }

  @override
  void close() {}

  static List<int> decompress(List<int> bytes) {
    final output = _SyncBuffer();
    gzip.decoder.startChunkedConversion(output)
      ..add(bytes)
      ..close();
    if (bytes.length < 18) throw const FormatException();
    final size = Uint8List.fromList(bytes.sublist(bytes.length - 4));
    if (ByteData.sublistView(size).getUint32(0, Endian.little) !=
        output._bytes.length) {
      throw const FormatException();
    }
    return output._bytes.takeBytes();
  }
}

/// ETag 是否可作写条件（If-Match）：强 ETag 与坚果云等服务器
/// 返回的裸 ETag（无引号）可用；弱 ETag（W/ 前缀）按 HTTP
/// 强比较规则永不匹配，不作写条件。返回原样保留服务器给的
/// 形式（裸 ETag 就发裸的，服务器按自己的形式比对）。
String? webDavWriteEtag(String? etag) {
  final value = etag?.trim() ?? '';
  if (value.isEmpty || value.startsWith('W/') || value.startsWith('w/')) {
    return null;
  }
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    final inner = value.substring(1, value.length - 1);
    return inner.isNotEmpty && !inner.contains('"') ? value : null;
  }
  // 裸 ETag：无空白/引号/逗号的可见 ASCII 串。
  if (value.codeUnits.every((c) => c > 0x20 && c < 0x7f) &&
      !value.contains('"') &&
      !value.contains(',')) {
    return value;
  }
  return null;
}

/// 两个 ETag 是否指向同一版本（忽略引号/弱前缀形式差异，
/// 如 GET 给裸 ETag、PROPFIND getetag 给带引号形式）。
bool webDavEtagEquals(String? a, String? b) {
  String? opaque(String? etag) {
    var value = etag?.trim() ?? '';
    if (value.startsWith('W/') || value.startsWith('w/')) {
      value = value.substring(2).trim();
    }
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    return value.isEmpty ? null : value;
  }

  final left = opaque(a);
  return left != null && left == opaque(b);
}

class WebDavDownload {
  const WebDavDownload({
    this.content,
    this.etag,
    this.notFound = false,
    this.notModified = false,
  });

  final String? content;
  final String? etag;
  final bool notFound;
  final bool notModified;
}

class WebDavClient {
  WebDavClient(
    this.config, {
    Duration? timeout,
    HttpClient Function()? httpClientFactory,
  }) : _timeout = timeout ?? const Duration(seconds: 20),
       _httpClientFactory = httpClientFactory ?? HttpClient.new;

  final WebDavConfig config;
  final Duration _timeout;
  final HttpClient Function() _httpClientFactory;

  bool get _hasCredentials =>
      config.username.isNotEmpty || config.password.isNotEmpty;

  String get _basicHeader =>
      'Basic ${base64Encode(utf8.encode('${config.username}:${config.password}'))}';

  Future<void> testConnection() async {
    config.validate();
    await _withClient((client) async {
      final base = config.baseUri();
      final probe = await _send(
        client,
        'PROPFIND',
        base,
        headers: const {'Depth': '0'},
      );
      if (probe.status == HttpStatus.methodNotAllowed ||
          probe.status == HttpStatus.notImplemented) {
        final fallback = await _send(client, 'OPTIONS', base);
        _expectStatus(fallback.status, const {200, 204, 207});
      } else {
        _expectStatus(probe.status, const {200, 204, 207});
      }
      await _ensureDirectory(client);
    });
  }

  Future<WebDavDownload> download(
    String fileName, {
    String? ifNoneMatch,
  }) async {
    config.validate();
    return _withClient((client) async {
      final uri = config.fileUri(fileName);
      // 无缓存验证器时先 PROPFIND 拿 getetag 作版本：GET 响应
      // 不给 ETag（或只给弱 ETag）时以它为准；它取自 GET 之前，
      // 文件中途被改时写条件仍是旧版本，会 412 触发重读合并，
      // 不会拿新版本去覆盖没读到的内容。
      String? propfindEtag;
      var propfindTried = false;
      if (ifNoneMatch == null || ifNoneMatch.isEmpty) {
        propfindTried = true;
        propfindEtag = (await _propfindEtag(client, uri)).etag;
      }
      final response = await _get(client, uri, ifNoneMatch: ifNoneMatch);
      if (response.status == HttpStatus.notModified) {
        var etag = response.etag ?? ifNoneMatch;
        if (webDavWriteEtag(etag) == null && !propfindTried) {
          propfindTried = true;
          final probed = (await _propfindEtag(client, uri)).etag;
          if (webDavWriteEtag(probed) != null) etag = probed;
        }
        return WebDavDownload(notModified: true, etag: etag);
      }
      if (response.status == HttpStatus.notFound ||
          response.status == HttpStatus.gone) {
        return const WebDavDownload(notFound: true);
      }
      _expectStatus(response.status, const {200});
      var content = _decodeSyncContent(response.body);
      var etag = response.etag;
      if (webDavWriteEtag(etag) == null) {
        if (!propfindTried) {
          // GET 后才探到的版本可能比内容新：用 If-None-Match
          // 验证内容就是该版本（304）才采用；验证返回 200 则
          // 换用新内容，版本仍取探针值（偏旧，写时会 412 重读，
          // 不会覆盖没读到的更新）。
          propfindTried = true;
          propfindEtag = (await _propfindEtag(client, uri)).etag;
          if (webDavWriteEtag(propfindEtag) != null) {
            final verify = await _get(
              client,
              uri,
              ifNoneMatch: propfindEtag,
            );
            if (verify.status == HttpStatus.ok) {
              content = _decodeSyncContent(verify.body);
              etag = webDavWriteEtag(verify.etag) != null
                  ? verify.etag
                  : propfindEtag;
            } else if (verify.status == HttpStatus.notModified) {
              etag = propfindEtag;
            }
          }
        } else if (webDavWriteEtag(propfindEtag) != null) {
          etag = propfindEtag;
        }
      }
      return WebDavDownload(content: content, etag: etag);
    });
  }

  String _decodeSyncContent(List<int>? bytes) {
    if (bytes == null) {
      throw WebDavException(tr('云端同步文件过大'));
    }
    try {
      // 上传已改明文 JSON；旧版本写下的 gzip 文件仍可读。
      final compressed =
          bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
      final data = compressed ? _SyncBuffer.decompress(bytes) : bytes;
      return utf8.decode(data);
    } on FormatException {
      throw WebDavException(tr('云端同步文件编码无效'));
    }
  }

  /// GET 一次；带 If-None-Match 时服务器回 412（部分服务器
  /// 不按规范回 304）则去掉条件重 GET 一次。
  Future<({int status, String? etag, List<int>? body})> _get(
    HttpClient client,
    Uri uri, {
    String? ifNoneMatch,
  }) async {
    final conditional = ifNoneMatch != null && ifNoneMatch.isNotEmpty;
    var response = await _send(
      client,
      'GET',
      uri,
      headers: {
        HttpHeaders.acceptEncodingHeader: 'identity',
        if (conditional) HttpHeaders.ifNoneMatchHeader: ifNoneMatch,
      },
      readLimit: webDavMaxSyncBytes,
    );
    if (conditional &&
        response.status == HttpStatus.preconditionFailed) {
      response = await _send(
        client,
        'GET',
        uri,
        headers: const {HttpHeaders.acceptEncodingHeader: 'identity'},
        readLimit: webDavMaxSyncBytes,
      );
    }
    return response;
  }

  /// PROPFIND Depth:0 取 getetag（手写解析，不引 xml 包）。
  /// 探不到不抛错，返回 status 供调用方区分文件不存在。
  Future<({int status, String? etag})> _propfindEtag(
    HttpClient client,
    Uri uri,
  ) async {
    try {
      final response = await _send(
        client,
        'PROPFIND',
        uri,
        headers: const {
          'Depth': '0',
          HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
        },
        body: utf8.encode(
          '<?xml version="1.0" encoding="utf-8"?>'
          '<propfind xmlns="DAV:"><prop><getetag/></prop></propfind>',
        ),
        readLimit: 256 * 1024,
      );
      if (response.status != 207 && response.status != HttpStatus.ok) {
        return (status: response.status, etag: null);
      }
      final body = response.body;
      if (body == null || body.isEmpty) {
        return (status: response.status, etag: null);
      }
      final text = utf8.decode(body, allowMalformed: true);
      final match = RegExp(
        r'<(?:[A-Za-z_][\w.-]*:)?getetag[^>]*>([^<]*)</(?:[A-Za-z_][\w.-]*:)?getetag>',
      ).firstMatch(text);
      final etag = match == null ? null : _xmlUnescape(match.group(1)!).trim();
      return (
        status: response.status,
        etag: etag == null || etag.isEmpty ? null : etag,
      );
    } catch (_) {
      return (status: 0, etag: null);
    }
  }

  static String _xmlUnescape(String text) => text
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');

  /// 原子上传：先写临时文件（If-None-Match:* 暂存），再 MOVE
  /// 覆盖目标（带 If-Match/新建条件），避免写一半被其他设备
  /// 读到或覆盖。服务器不支持暂存/MOVE/条件时回退直传，
  /// 直传仍带同样的写条件。明文 JSON，不再 gzip。
  Future<String?> upload(
    String fileName,
    String content, {
    String? ifMatch,
    bool createOnly = false,
  }) async {
    config.validate();
    final bytes = utf8.encode(content);
    if (bytes.length > webDavMaxSyncBytes) {
      throw WebDavException(tr('同步数据超过 8 MiB 上限，请先整理记录'));
    }
    final writeEtag = webDavWriteEtag(ifMatch);
    final conditionHeaders = <String, String>{
      if (writeEtag != null) HttpHeaders.ifMatchHeader: writeEtag,
      if (createOnly) HttpHeaders.ifNoneMatchHeader: '*',
    };
    return _withClient((client) async {
      final started = DateTime.now();
      final uri = config.fileUri(fileName);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final tmpName =
          '$fileName.tmp-$stamp-${Random.secure().nextInt(1 << 30)}';
      final tmpUri = config.fileUri(tmpName);

      Future<String?> directPut() async {
        var response = await _send(
          client,
          'PUT',
          uri,
          headers: {
            HttpHeaders.contentTypeHeader: 'application/json; charset=utf-8',
            ...conditionHeaders,
          },
          body: bytes,
        );
        if (response.status == HttpStatus.notFound ||
            response.status == HttpStatus.conflict) {
          await _ensureDirectory(client);
          response = await _send(
            client,
            'PUT',
            uri,
            headers: {
              HttpHeaders.contentTypeHeader:
                  'application/json; charset=utf-8',
              ...conditionHeaders,
            },
            body: bytes,
          );
        }
        _expectStatus(response.status, const {200, 201, 204});
        return _resultEtag(client, uri, response.etag);
      }

      // 清理不值得拖到整体超时：上传已接近时限就跳过，
      // 残留临时文件下次上传再清。
      Future<void> cleanup() async {
        if (DateTime.now().difference(started) <
            const Duration(seconds: 12)) {
          await _cleanupResidualTmp(client, fileName);
        }
      }

      Future<void> deleteTmp() async {
        try {
          await _send(client, 'DELETE', tmpUri);
        } catch (_) {}
      }

      // 暂存临时文件。
      var staging = await _send(
        client,
        'PUT',
        tmpUri,
        headers: const {
          HttpHeaders.contentTypeHeader: 'application/json; charset=utf-8',
          HttpHeaders.ifNoneMatchHeader: '*',
        },
        body: bytes,
      );
      if (staging.status == HttpStatus.notFound ||
          staging.status == HttpStatus.conflict) {
        await _ensureDirectory(client);
        staging = await _send(
          client,
          'PUT',
          tmpUri,
          headers: const {
            HttpHeaders.contentTypeHeader: 'application/json; charset=utf-8',
            HttpHeaders.ifNoneMatchHeader: '*',
          },
          body: bytes,
        );
      }
      if (const {
        HttpStatus.methodNotAllowed,
        HttpStatus.notImplemented,
        HttpStatus.preconditionFailed,
        HttpStatus.conflict,
      }.contains(staging.status)) {
        // 405/501 不支持、探针 412 条件不被接受、409 条件写
        // 冲突：回退带条件直传。
        await deleteTmp();
        final etag = await directPut();
        await cleanup();
        return etag;
      }
      _expectStatus(staging.status, const {200, 201, 204});

      final move = await _send(
        client,
        'MOVE',
        tmpUri,
        headers: {
          'Destination': uri.toString(),
          'Overwrite': 'T',
          ...conditionHeaders,
        },
      );
      if (const {
        HttpStatus.methodNotAllowed,
        HttpStatus.notImplemented,
        HttpStatus.conflict,
      }.contains(move.status)) {
        await deleteTmp();
        if (move.status == HttpStatus.conflict) {
          await _ensureDirectory(client);
        }
        final etag = await directPut();
        await cleanup();
        return etag;
      }
      if (move.status == HttpStatus.preconditionFailed) {
        // 真冲突，还是服务器把 If-Match 拿去和源（临时文件）
        // 比对？探目标当前版本：没变说明条件被误判，回退直传；
        // 已变/新建已存在则是真冲突，抛 412 让上层重读合并。
        final probe = await _propfindEtag(client, uri);
        final misjudged = createOnly
            ? probe.status == HttpStatus.notFound ||
                  probe.status == HttpStatus.gone
            : writeEtag != null &&
                  webDavEtagEquals(probe.etag, writeEtag);
        await deleteTmp();
        if (misjudged) {
          final etag = await directPut();
          await cleanup();
          return etag;
        }
        throw WebDavException(
          tr('WebDAV 请求失败（HTTP {0}）', [move.status]),
          statusCode: move.status,
        );
      }
      _expectStatus(move.status, const {200, 201, 204});
      final etag = await _resultEtag(client, uri, move.etag);
      await cleanup();
      return etag;
    });
  }

  /// 上传结果的版本：响应 ETag 可用就用它，否则 PROPFIND
  /// getetag；都拿不到返回 null（上层清基线，下次全量重读）。
  Future<String?> _resultEtag(
    HttpClient client,
    Uri uri,
    String? responseEtag,
  ) async {
    if (webDavWriteEtag(responseEtag) != null) return responseEtag!.trim();
    final probed = (await _propfindEtag(client, uri)).etag;
    return webDavWriteEtag(probed) != null ? probed : null;
  }

  /// 清理残留临时文件（崩溃/断网遗留）：只删同名、时间戳
  /// 超过 10 分钟的，每次最多 4 个，失败静默。
  Future<void> _cleanupResidualTmp(
    HttpClient client,
    String fileName,
  ) async {
    try {
      final dir = config.targetDirectoryUri();
      final response = await _send(
        client,
        'PROPFIND',
        dir,
        headers: const {
          'Depth': '1',
          HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
        },
        body: utf8.encode(
          '<?xml version="1.0" encoding="utf-8"?>'
          '<propfind xmlns="DAV:"><prop><getetag/></prop></propfind>',
        ),
        readLimit: 512 * 1024,
      );
      if (response.status != 207 && response.status != HttpStatus.ok) {
        return;
      }
      final body = response.body;
      if (body == null || body.isEmpty) return;
      final text = utf8.decode(body, allowMalformed: true);
      final prefix = '$fileName.tmp-';
      final cutoff =
          DateTime.now().millisecondsSinceEpoch -
          const Duration(minutes: 10).inMilliseconds;
      final stale = <({int stamp, String name})>[];
      for (final match in RegExp(
        r'<(?:[A-Za-z_][\w.-]*:)?href[^>]*>([^<]*)</(?:[A-Za-z_][\w.-]*:)?href>',
      ).allMatches(text)) {
        final href = _xmlUnescape(match.group(1)!).trim();
        final segment = href.split('/').where((s) => s.isNotEmpty).lastOrNull;
        if (segment == null) continue;
        String name;
        try {
          name = Uri.decodeComponent(segment);
        } catch (_) {
          continue;
        }
        if (!name.startsWith(prefix)) continue;
        final stamp = int.tryParse(
          name.substring(prefix.length).split('-').first,
        );
        if (stamp == null || stamp >= cutoff) continue;
        stale.add((stamp: stamp, name: name));
      }
      stale.sort((a, b) => a.stamp.compareTo(b.stamp));
      for (final entry in stale.take(4)) {
        try {
          await _send(client, 'DELETE', config.fileUri(entry.name));
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _ensureDirectory(HttpClient client) async {
    for (final dirUri in config.directoryUris()) {
      final res = await _send(client, 'MKCOL', dirUri);
      if (const {200, 201, 204, 301, 302, 405}.contains(res.status)) {
        continue;
      }
      _expectStatus(res.status, const {201});
    }
  }

  Future<T> _withClient<T>(Future<T> Function(HttpClient client) action) async {
    final client = _httpClientFactory();
    client.connectionTimeout = _timeout;
    try {
      return await action(client).timeout(_timeout);
    } on WebDavException {
      rethrow;
    } on TimeoutException {
      throw WebDavException(tr('连接 WebDAV 超时，请检查网络与服务器地址'));
    } on HandshakeException {
      throw WebDavException(tr('WebDAV TLS/HTTPS 证书校验失败'));
    } on SocketException catch (error) {
      throw WebDavException(tr('无法连接 WebDAV 服务器：{0}', [error.message]));
    } on HttpException catch (error) {
      throw WebDavException(tr('WebDAV 网络请求失败：{0}', [error.message]));
    } on FormatException catch (error) {
      throw WebDavException(error.message);
    } finally {
      client.close(force: true);
    }
  }

  Future<({int status, String? etag, List<int>? body})> _send(
    HttpClient client,
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int? readLimit,
    bool useDigestFallback = false,
    bool sendCredentials = true,
    int redirects = 0,
  }) async {
    final request = await client.openUrl(method, uri);
    request.followRedirects = false;
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    if (sendCredentials && !useDigestFallback && _hasCredentials) {
      request.headers.set(HttpHeaders.authorizationHeader, _basicHeader);
    }
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await request.close();
    final isRead = method == 'GET' || method == 'HEAD';
    final redirectable = response.statusCode == HttpStatus.seeOther
        ? isRead
        : const {301, 302, 307, 308}.contains(response.statusCode);
    if (redirects < 5 && redirectable) {
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location != null && location.isNotEmpty) {
        final next = uri.resolve(location);
        final validTarget =
            (next.scheme == 'http' || next.scheme == 'https') &&
            next.host.isNotEmpty;
        final sameHost = next.host.toLowerCase() == uri.host.toLowerCase();
        final samePort =
            next.port == uri.port ||
            (uri.scheme == 'http' &&
                next.scheme == 'https' &&
                uri.port == 80 &&
                next.port == 443);
        final sameAuthority = sameHost && samePort;
        final safeScheme =
            next.scheme == uri.scheme ||
            (uri.scheme == 'http' && next.scheme == 'https');
        if (validTarget && safeScheme && (sameAuthority || isRead)) {
          final nextSendCredentials = sendCredentials && sameAuthority;
          if (!nextSendCredentials) {
            client.authenticate = null;
          }
          final nextHeaders = nextSendCredentials
              ? headers
              : {
                  for (final entry in headers.entries)
                    if (entry.key.toLowerCase() !=
                            HttpHeaders.authorizationHeader &&
                        entry.key.toLowerCase() !=
                            HttpHeaders.ifNoneMatchHeader)
                      entry.key: entry.value,
                };
          await response.drain<void>();
          return _send(
            client,
            method,
            next,
            headers: nextHeaders,
            body: body,
            readLimit: readLimit,
            useDigestFallback: nextSendCredentials && useDigestFallback,
            sendCredentials: nextSendCredentials,
            redirects: redirects + 1,
          );
        }
      }
    }
    final wwwAuth = response.headers.value(HttpHeaders.wwwAuthenticateHeader);
    if (sendCredentials &&
        !useDigestFallback &&
        _hasCredentials &&
        response.statusCode == HttpStatus.unauthorized &&
        wwwAuth != null &&
        wwwAuth.toLowerCase().contains('digest')) {
      await response.drain<void>();
      final attempted = <String>{};
      client.authenticate = (authUri, scheme, realm) async {
        if (authUri.host.toLowerCase() != uri.host.toLowerCase() ||
            authUri.port != uri.port) {
          return false;
        }
        final key = '${authUri.origin}|$scheme|$realm';
        if (!attempted.add(key)) return false;
        if (scheme.toLowerCase() == 'digest') {
          client.addCredentials(
            authUri,
            realm ?? '',
            HttpClientDigestCredentials(config.username, config.password),
          );
          return true;
        }
        client.addCredentials(
          authUri,
          realm ?? '',
          HttpClientBasicCredentials(config.username, config.password),
        );
        return true;
      };
      return _send(
        client,
        method,
        uri,
        headers: headers,
        body: body,
        readLimit: readLimit,
        useDigestFallback: true,
        sendCredentials: true,
        redirects: redirects,
      );
    }
    if (readLimit == null) {
      await response.drain<void>();
      return (
        status: response.statusCode,
        etag: sendCredentials
            ? response.headers.value(HttpHeaders.etagHeader)
            : null,
        body: const <int>[],
      );
    }
    final bytes = await _readLimited(response, readLimit);
    return (
      status: response.statusCode,
      etag: sendCredentials
          ? response.headers.value(HttpHeaders.etagHeader)
          : null,
      body: bytes,
    );
  }

  Future<List<int>?> _readLimited(
    HttpClientResponse response,
    int limit,
  ) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (buffer.length + chunk.length > limit) return null;
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }

  void _expectStatus(int status, Set<int> allowed) {
    if (allowed.contains(status)) return;
    switch (status) {
      case HttpStatus.unauthorized:
        throw WebDavException(
          tr('WebDAV 账号或密码错误'),
          statusCode: HttpStatus.unauthorized,
        );
      case HttpStatus.forbidden:
        throw WebDavException(
          tr('WebDAV 没有访问或写入权限'),
          statusCode: HttpStatus.forbidden,
        );
      case HttpStatus.notFound:
        throw WebDavException(
          tr('WebDAV 路径不存在，请检查服务器地址'),
          statusCode: HttpStatus.notFound,
        );
      case HttpStatus.tooManyRequests:
        throw WebDavException(
          tr('WebDAV 请求过于频繁，请稍后再试'),
          statusCode: HttpStatus.tooManyRequests,
        );
      case HttpStatus.insufficientStorage:
        throw WebDavException(
          tr('WebDAV 云端存储空间不足'),
          statusCode: HttpStatus.insufficientStorage,
        );
      default:
        throw WebDavException(
          tr('WebDAV 请求失败（HTTP {0}）', [status]),
          statusCode: status,
        );
    }
  }
}
