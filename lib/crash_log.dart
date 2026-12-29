import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'diary_service.dart';

/// 崩溃日志：Dart/Flutter 未处理异常落盘（下次启动可导出），
/// 导出时合并安卓原生崩溃（UncaughtExceptionHandler 落盘 +
/// ApplicationExitInfo 历史退出原因 + logcat 尾部，见
/// MainActivity 的 duanju/crashlog 通道）、Go 核心 panic 落盘
/// （logs/crash-go.log）与运行日记。闪退后重进设置→关于→
/// 导出崩溃日志即可分享/保存，不用连电脑抓 logcat。
class CrashLog {
  static const _channel = MethodChannel('duanju/crashlog');
  static const _maxBytes = 512 * 1024;
  static File? _file;
  static bool _installed = false;
  // 文件路径就绪前的异常先排队，就绪后回放落盘。
  static final List<String> _pending = [];

  /// main() 最早期调用（runApp 之前）：先装异常钩子，文件
  /// 路径异步就绪后回填，期间异常先记日记。
  static void install() {
    if (_installed) return;
    _installed = true;
    final previousFlutter = FlutterError.onError;
    FlutterError.onError = (details) {
      record('Flutter', details.exception, details.stack);
      previousFlutter?.call(details);
    };
    final previousPlatform = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      record('Platform', error, stack);
      return previousPlatform?.call(error, stack) ?? true;
    };
    unawaited(_prepareFile());
  }

  /// runZonedGuarded 的 onError：zone 内未捕获异步异常。
  static void zoneError(Object error, StackTrace stack) =>
      record('Zone', error, stack);

  static Future<void> _prepareFile() async {
    try {
      final directory = await getApplicationSupportDirectory();
      final crashDir = Directory(path.join(directory.path, 'crash'));
      await crashDir.create(recursive: true);
      _file = File(path.join(crashDir.path, 'crash-dart.log'));
      for (final text in _pending) {
        _append(text);
      }
      _pending.clear();
    } catch (_) {
      // 路径拿不到时只记日记，不影响启动。
    }
  }

  static void record(String source, Object error, StackTrace? stack) {
    final text = '[${DateTime.now().toIso8601String()}] [$source] '
        '$error\n${stack ?? ''}\n';
    DiaryService.add('[Crash] $source 异常：$error');
    if (_file == null) {
      if (_pending.length < 32) _pending.add(text);
      return;
    }
    _append(text);
  }

  static void _append(String text) {
    final file = _file;
    if (file == null) return;
    try {
      // 同步追加：进程可能马上被系统杀掉，异步写会丢。
      if (file.existsSync() && file.lengthSync() > _maxBytes) {
        final rotated = File('${file.path}.1');
        if (rotated.existsSync()) rotated.deleteSync();
        file.renameSync(rotated.path);
      }
      file.writeAsStringSync(text, mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  static Future<String> _tail(File file, int maxBytes) async {
    try {
      if (!await file.exists()) return '';
      final size = await file.length();
      final start = size > maxBytes ? size - maxBytes : 0;
      final raf = await file.open();
      try {
        await raf.setPosition(start);
        return utf8.decode(await raf.read(size - start), allowMalformed: true);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return '';
    }
  }

  /// 组装完整导出文本。任一来源缺失只标注无记录，不抛错。
  static Future<String> compose({required String version}) async {
    final buffer = StringBuffer()
      ..writeln('映果崩溃日志')
      ..writeln('导出时间：${DateTime.now().toIso8601String()}')
      ..writeln('版本：$version')
      ..writeln('平台：${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}')
      ..writeln();
    Directory? support;
    try {
      support = await getApplicationSupportDirectory();
    } catch (_) {}
    Future<void> section(String title, Future<String> body) async {
      final text = (await body).trim();
      buffer
        ..writeln('==== $title ====')
        ..writeln(text.isEmpty ? '（无记录）' : text)
        ..writeln();
    }

    await section('Dart/Flutter 异常', () async {
      if (support == null) return '';
      final current = File(
        path.join(support.path, 'crash', 'crash-dart.log'),
      );
      final rotated = File('${current.path}.1');
      return '${await _tail(rotated, 128 * 1024)}'
          '${await _tail(current, 256 * 1024)}';
    }());
    if (Platform.isAndroid) {
      await section('安卓原生崩溃与退出原因', () async {
        try {
          final text = await _channel
              .invokeMethod<String>('collect')
              .timeout(const Duration(seconds: 8));
          return text ?? '';
        } catch (error) {
          return '（安卓日志通道不可用：$error）';
        }
      }());
    }
    await section('Go 核心 panic', () async {
      if (support == null) return '';
      return _tail(
        File(path.join(support.path, 'logs', 'crash-go.log')),
        256 * 1024,
      );
    }());
    await DiaryService.refreshNativeLogs();
    await section('运行日记', Future.value(DiaryService.fullText));
    return buffer.toString();
  }

  /// 导出副本落盘（电视无文件管理器时也能按路径找到）。
  static Future<String?> saveCopy(String content) async {
    try {
      // 安卓优先外部应用目录（文件管理器/USB 可见），
      // 私有 filesDir 电视上无 root 取不出来。
      final base = (Platform.isAndroid
              ? await getExternalStorageDirectory()
              : null) ??
          await getApplicationSupportDirectory();
      final dir = Directory(path.join(base.path, 'crash'));
      await dir.create(recursive: true);
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(RegExp(r'[:.]'), '-');
      final file = File(path.join(dir.path, 'yingguo-crash-$stamp.txt'));
      await file.writeAsString(content, flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }
}
