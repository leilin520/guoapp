import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'app_language.dart';

import 'package:path/path.dart' as path;

sealed class LanModulePayload {
  const LanModulePayload();
}

final class LanModuleUrl extends LanModulePayload {
  const LanModuleUrl(this.url);
  final String url;
}

final class LanModuleFile extends LanModulePayload {
  const LanModuleFile(this.path, {this.name = ''});
  final String path;

  /// 上传时的原始文件名（带扩展名），导入时按它命名/分发。
  final String name;
}

/// 局域网接收的用途配置：模块安装（默认）与直播源导入共用
/// 同一套服务，只差允许的扩展名、大小上限与页面文案。
class LanTransferConfig {
  const LanTransferConfig({
    this.extensions = const ['zip', 'js', 'py', 'json', 'txt'],
    this.maxBytes = 8 * 1024 * 1024,
    this.title = '局域网传输安装',
    this.hint = '提交下载地址或本地文件，提交后请在目标设备确认。',
    this.urlPlaceholder = 'https://…',
    this.fileHint = '',
    this.allowUrl = true,
  });

  /// 允许上传的扩展名（小写、不带点）。
  final List<String> extensions;
  final int maxBytes;
  final String title;
  final String hint;
  final String urlPlaceholder;

  /// 上传卡片下的补充说明（可空）。
  final String fileHint;

  /// 是否接受「发送下载地址」。局域网恢复只收上传的
  /// 备份文件，关掉后页面不显示地址卡片、接口也拒绝。
  final bool allowUrl;

  String get accept =>
      [for (final extension in extensions) '.$extension'].join(',');

  String get extensionLabel =>
      [for (final extension in extensions) '.$extension'].join(' / ');
}

const _maxUrlLength = 2048;

bool isPrivateIpv4(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return false;
  final octets = [for (final part in parts) int.tryParse(part)];
  if (octets.any((value) => value == null || value < 0 || value > 255)) {
    return false;
  }
  final a = octets[0]!;
  final b = octets[1]!;
  if (a == 10) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  if (a == 192 && b == 168) return true;
  return false;
}

Future<List<String>> localLanAddresses() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
    includeLinkLocal: false,
  );
  final preferred = <String>[];
  final fallback = <String>[];
  for (final interface in interfaces) {
    for (final address in interface.addresses) {
      final host = address.address;
      if (host.startsWith('169.254.') || host.startsWith('127.')) continue;
      if (isPrivateIpv4(host)) {
        if (!preferred.contains(host)) preferred.add(host);
      } else {
        if (!fallback.contains(host)) fallback.add(host);
      }
    }
  }
  return [...preferred, ...fallback];
}

class LanModuleServer {
  LanModuleServer._(
    this._server,
    this.token,
    this.addresses,
    this._directory,
    this.config,
  ) {
    _server.listen(_handle, onError: (_, _) {});
  }

  final HttpServer _server;
  final String token;
  final List<String> addresses;
  final Directory _directory;
  final LanTransferConfig config;
  final _received = Completer<LanModulePayload>();
  var _closed = false;

  /// 已有提交进入落盘/完成阶段：并发提交（两台设备/两个
  /// 标签页同时传）只有一个能赢，其余回 409，避免同名文件
  /// 互相截断覆盖、输家文件成孤儿。校验失败不占位，可重试。
  var _claimed = false;

  int get port => _server.port;

  Future<LanModulePayload> get received => _received.future;

  List<String> get urls => [
    for (final host in addresses) 'http://$host:$port/$token/',
  ];

  static Future<LanModuleServer> start({
    required Directory cacheDirectory,
    Future<List<String>> Function()? resolveAddresses,
    InternetAddress? bindAddress,
    LanTransferConfig config = const LanTransferConfig(),
  }) async {
    final addresses = await (resolveAddresses ?? localLanAddresses)();
    final server = await HttpServer.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      0,
    );
    final token = _randomToken();
    return LanModuleServer._(server, token, addresses, cacheDirectory, config);
  }

  static String _randomToken() {
    final random = Random.secure();
    return List.generate(
      12,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final segments = request.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .toList();
      if (segments.isEmpty || segments.first != token) {
        await _respond(request, HttpStatus.notFound, tr('页面不存在'));
        return;
      }
      final route = segments.length == 1 ? '' : segments.sublist(1).join('/');
      if (request.method == 'GET' && route.isEmpty) {
        await _respond(
          request,
          HttpStatus.ok,
          _pageHtml(token, config),
          contentType: ContentType.html,
        );
        return;
      }
      if (request.method == 'POST' && route == 'url') {
        await _handleUrl(request);
        return;
      }
      if (request.method == 'POST' && route == 'upload') {
        await _handleUpload(request);
        return;
      }
      await _respond(request, HttpStatus.methodNotAllowed, tr('不支持的请求'));
    } catch (_) {
      try {
        await _respond(request, HttpStatus.internalServerError, tr('处理失败，请重试'));
      } catch (_) {}
    }
  }

  Future<void> _handleUrl(HttpRequest request) async {
    if (!config.allowUrl) {
      await _respond(request, HttpStatus.methodNotAllowed, tr('不支持的请求'));
      return;
    }
    if (_received.isCompleted) {
      await _respond(request, HttpStatus.conflict, tr('已收到文件，请在目标设备确认'));
      return;
    }
    final bytes = await _readLimited(request, _maxUrlLength * 4);
    if (bytes == null) {
      await _respond(request, HttpStatus.requestEntityTooLarge, tr('地址过长'));
      return;
    }
    final contentType = request.headers.contentType?.mimeType ?? '';
    String raw;
    if (contentType == 'application/x-www-form-urlencoded') {
      raw =
          Uri.splitQueryString(
            utf8.decode(bytes, allowMalformed: true),
          )['url'] ??
          '';
    } else {
      raw = utf8.decode(bytes, allowMalformed: true);
    }
    final trimmed = raw.trim();
    final parsed = Uri.tryParse(trimmed);
    if (trimmed.isEmpty ||
        trimmed.length > _maxUrlLength ||
        parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      await _respond(
        request,
        HttpStatus.badRequest,
        tr('请填写以 http:// 或 https:// 开头的下载地址'),
      );
      return;
    }
    if (_claimed || _received.isCompleted) {
      await _respond(request, HttpStatus.conflict, tr('已收到文件，请在目标设备确认'));
      return;
    }
    _claimed = true;
    _received.complete(LanModuleUrl(trimmed));
    await _respond(request, HttpStatus.ok, tr('已发送下载地址，请在设备屏幕上确认'));
  }

  Future<void> _handleUpload(HttpRequest request) async {
    if (_received.isCompleted) {
      await _respond(request, HttpStatus.conflict, tr('已收到文件，请在目标设备确认'));
      return;
    }
    final declared = request.contentLength;
    if (declared > config.maxBytes) {
      await _respond(
        request,
        HttpStatus.requestEntityTooLarge,
        tr('文件超过 {0} MB', [config.maxBytes ~/ (1024 * 1024)]),
      );
      return;
    }
    // 原始文件名走 X-File-Name 头（encodeURIComponent 编码），
    // 扩展名决定能不能收、落盘后按什么类型导入。
    var rawName = request.headers.value('x-file-name') ?? '';
    try {
      rawName = Uri.decodeComponent(rawName);
    } catch (_) {}
    final name = sanitizeLanFileName(rawName);
    final extension = path.extension(name).replaceFirst('.', '').toLowerCase();
    if (name.isEmpty || !config.extensions.contains(extension)) {
      await _respond(
        request,
        HttpStatus.badRequest,
        tr('只支持 {0} 文件', [config.extensionLabel]),
      );
      return;
    }
    final bytes = await _readLimited(request, config.maxBytes);
    if (bytes == null) {
      await _respond(
        request,
        HttpStatus.requestEntityTooLarge,
        tr('文件超过 {0} MB', [config.maxBytes ~/ (1024 * 1024)]),
      );
      return;
    }
    if (bytes.isEmpty) {
      await _respond(request, HttpStatus.badRequest, tr('文件是空的'));
      return;
    }
    if (extension == 'zip' &&
        (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B)) {
      await _respond(request, HttpStatus.badRequest, tr('请选择有效的 .zip 模块安装包'));
      return;
    }
    // 落盘前同步占位（校验已全部通过）：并发的另一提交
    // 在此被拒，不写文件、不覆盖先到者。
    if (_claimed || _received.isCompleted) {
      await _respond(request, HttpStatus.conflict, tr('已收到文件，请在目标设备确认'));
      return;
    }
    _claimed = true;
    try {
      // 弹窗已取消/服务已关闭时不再落盘，避免含敏感
      // 内容的上传文件成孤儿留在缓存目录。
      if (_closed) return;
      if (!await _directory.exists()) {
        await _directory.create(recursive: true);
      }
      final file = File(path.join(_directory.path, 'lan-$token-$name'));
      await file.writeAsBytes(bytes, flush: true);
      if (_closed) {
        try {
          await file.delete();
        } catch (_) {}
        return;
      }
      _received.complete(LanModuleFile(file.path, name: name));
    } catch (_) {
      _claimed = false;
      rethrow;
    }
    await _respond(request, HttpStatus.ok, tr('已上传文件，请在设备屏幕上确认'));
  }

  Future<List<int>?> _readLimited(HttpRequest request, int limit) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in request) {
      if (buffer.length + chunk.length > limit) return null;
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }

  Future<void> _respond(
    HttpRequest request,
    int status,
    String body, {
    ContentType? contentType,
  }) async {
    request.response
      ..statusCode = status
      ..headers.contentType = contentType ?? ContentType.text
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..write(body);
    await request.response.close();
  }
}

/// 上传文件名清洗：只留最后一段、去掉路径分隔与控制字符，
/// 防止借文件名写到缓存目录外；无扩展名时返回空串。
String sanitizeLanFileName(String raw) {
  var name = raw.trim().replaceAll('\\', '/');
  name = name.split('/').last.trim();
  name = name.replaceAll(RegExp(r'[\x00-\x1F<>:"|?*]'), '_');
  if (name.length > 120) {
    final extension = path.extension(name);
    name =
        name.substring(0, 120 - extension.length) + extension;
  }
  if (name.startsWith('.') || !name.contains('.')) return '';
  return name;
}

String _pageHtml(String token, LanTransferConfig config) {
  final urlCard = config.allowUrl
      ? '<section class="card">\n'
            '<h2>${tr('发送下载地址')}</h2>\n'
            '<input id="url" type="url" placeholder="${config.urlPlaceholder}" autocomplete="off">\n'
            '<button id="sendUrl" type="button">${tr('发送地址')}</button>\n'
            '</section>'
      : '';
  return '''<!doctype html>
<html lang="${englishActive ? 'en' : 'zh-CN'}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${tr(config.title)}</title>
<style>
*{box-sizing:border-box}
body{margin:0;padding:24px 16px;font:16px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;background:#f5f5f7;color:#1d1d1f}
main{max-width:460px;margin:0 auto;display:grid;gap:16px}
h1{margin:0;font-size:22px}
.card{background:#fff;border-radius:16px;padding:18px;box-shadow:0 1px 4px rgba(0,0,0,.06);display:grid;gap:12px}
h2{margin:0;font-size:16px}
input[type=url],input[type=file]{width:100%;padding:12px;border:1px solid #d2d2d7;border-radius:10px;font-size:15px;background:#fff}
button{width:100%;padding:12px;border:0;border-radius:10px;background:#0071e3;color:#fff;font-size:15px;font-weight:600;cursor:pointer}
button:disabled{opacity:.5;cursor:default}
#msg{min-height:24px;font-size:14px;color:#0071e3}
#msg.err{color:#d70015}
.hint{margin:0;font-size:13px;color:#6e6e73}
</style>
</head>
<body>
<main>
<h1>${tr(config.title)}</h1>
<p class="hint">${tr(config.hint)}</p>
$urlCard
<section class="card">
<h2>${tr('上传本地文件')}</h2>
<input id="file" type="file" accept="${config.accept}">
<p class="hint">${tr('支持 {0}，最大 {1} MB', [config.extensionLabel, config.maxBytes ~/ (1024 * 1024)])}${config.fileHint.isEmpty ? '' : ' · ${tr(config.fileHint)}'}</p>
<button id="sendFile" type="button">${tr('上传文件')}</button>
</section>
<div id="msg" role="status"></div>
</main>
<script>
const base = '/$token/';
const msg = document.getElementById('msg');
const urlBtn = document.getElementById('sendUrl');
const fileBtn = document.getElementById('sendFile');
function setMsg(text, err) {
  msg.textContent = text;
  msg.className = err ? 'err' : '';
}
function lock(on) {
  if (urlBtn) urlBtn.disabled = on;
  fileBtn.disabled = on;
}
if (urlBtn) urlBtn.onclick = async () => {
  const value = document.getElementById('url').value.trim();
  if (!value) return setMsg(${jsonEncode(tr('请先输入下载地址'))}, true);
  lock(true);
  setMsg(${jsonEncode(tr('正在发送…'))}, false);
  try {
    const res = await fetch(base + 'url', { method: 'POST', headers: { 'Content-Type': 'text/plain; charset=utf-8' }, body: value });
    const text = await res.text();
    setMsg(text, !res.ok);
    if (!res.ok) lock(false);
  } catch (e) {
    setMsg(${jsonEncode(tr('发送失败，请确认与目标设备在同一局域网'))}, true);
    lock(false);
  }
};
fileBtn.onclick = async () => {
  const file = document.getElementById('file').files[0];
  if (!file) return setMsg(${jsonEncode(tr('请先选择文件'))}, true);
  if (file.size > ${config.maxBytes}) return setMsg(${jsonEncode(tr('文件超过 {0} MB', [config.maxBytes ~/ (1024 * 1024)]))}, true);
  lock(true);
  setMsg(${jsonEncode(tr('正在上传…'))}, false);
  try {
    const res = await fetch(base + 'upload', { method: 'POST', headers: { 'Content-Type': 'application/octet-stream', 'X-File-Name': encodeURIComponent(file.name) }, body: file });
    const text = await res.text();
    setMsg(text, !res.ok);
    if (!res.ok) lock(false);
  } catch (e) {
    setMsg(${jsonEncode(tr('上传失败，请确认与目标设备在同一局域网'))}, true);
    lock(false);
  }
};
</script>
</body>
</html>
''';
}
