import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'app_language.dart';
import 'core_bridge.dart';

class AppDevice {
  const AppDevice({
    this.television = false,
    this.version = '',
    this.usesCompatibleRendering = false,
  });
  final bool television;
  final String version;
  final bool usesCompatibleRendering;
  static const channel = MethodChannel('duanju/device');

  /// androidVideoOutput=auto 的机型判定缓存：true 表示该机型
  /// （H726/海精灵）需走 compatible/SurfaceTexture 输出，
  /// null 表示 deviceInfo 还没读到。detect() 启动时填充，
  /// 播放会话创建时同步读取、会话内固定。
  static bool? _compatibleVideoOutput;
  static bool? get compatibleVideoOutputHint => _compatibleVideoOutput;

  static void _cacheVideoOutputHint(Map<String, dynamic>? data) {
    if (data == null) return;
    final fields = [
      data['brand'],
      data['manufacturer'],
      data['model'],
      data['device'],
      data['product'],
      data['hardware'],
      data['board'],
      data['socModel'],
      data['socManufacturer'],
    ];
    if (fields.every((field) => field is! String)) return;
    _compatibleVideoOutput = fields.any(
      (field) =>
          field is String &&
          (field.toLowerCase().contains('h726') || field.contains('海精灵')),
    );
  }

  /// 判定缓存为空时异步补读 deviceInfo（供下个播放会话用）；
  /// 读不到保持 null，Exo 传 auto 由原生兜底、mpv 默认标准。
  static Future<void> refreshCompatibleVideoOutputHint() async {
    if (_compatibleVideoOutput != null ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      final data = await channel
          .invokeMapMethod<String, dynamic>('deviceInfo')
          .timeout(const Duration(seconds: 2));
      _cacheVideoOutputHint(data);
    } catch (_) {}
  }

  static var _televisionMode = false;
  static var _phoneMode = false;
  static var _orientation = PlayerOrientation.auto;
  static PlayerOrientation? _heldOrientation;

  static Future<AppDevice> detect({
    AppDevice fallback = const AppDevice(),
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      try {
        final info = await PackageInfo.fromPlatform();
        return AppDevice(version: info.version);
      } catch (_) {
        return fallback;
      }
    }
    try {
      final data = await channel
          .invokeMapMethod<String, dynamic>('deviceInfo')
          .timeout(const Duration(seconds: 2));
      _cacheVideoOutputHint(data);
      final television = data?['television'];
      if (television is! bool) return fallback;
      final version = data?['version'];
      final compatible = data?['compatibleRendering'];
      return AppDevice(
        television: television,
        version: version is String && version.isNotEmpty
            ? version
            : fallback.version,
        usesCompatibleRendering: compatible is bool
            ? compatible
            : fallback.usesCompatibleRendering,
      );
    } on PlatformException {
      return fallback;
    } on MissingPluginException {
      return fallback;
    } on TimeoutException {
      return fallback;
    }
  }

  static Future<bool> compatibleRendering() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await channel.invokeMethod<bool>('compatibleRendering') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> setCompatibleRendering(bool enabled) async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      await channel.invokeMethod('setCompatibleRendering', {
        'enabled': enabled,
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setTelevisionMode(bool enabled) async {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      _televisionMode = enabled;
      return setPlayerOrientation(PlayerOrientation.auto);
    }
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await SystemChrome.setEnabledSystemUIMode(
        enabled ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
    } catch (_) {}
    try {
      await channel.invokeMethod<void>('setTelevisionMode', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  static Future<void> setPhoneMode(bool enabled) {
    _phoneMode = enabled;
    return releaseOrientation();
  }

  static Future<void> releaseOrientation() => setPlayerOrientation(
    _phoneMode ? PlayerOrientation.lockedPortrait : PlayerOrientation.auto,
  );

  static Future<void> setPlayerOrientation(PlayerOrientation orientation) {
    _orientation = orientation;
    _heldOrientation = null;
    return defaultTargetPlatform == TargetPlatform.android
        ? _sendOrientation(orientation.name)
        : _preferOrientation(orientation);
  }

  static Future<void> holdOrientation({required bool landscape}) {
    _heldOrientation ??= _orientation;
    return defaultTargetPlatform == TargetPlatform.android
        ? _sendOrientation('hold')
        : _preferOrientation(
            landscape
                ? PlayerOrientation.lockedLandscape
                : PlayerOrientation.lockedPortrait,
          );
  }

  static Future<void> releaseHeldOrientation() async {
    final held = _heldOrientation;
    if (held == null) return;
    _heldOrientation = null;
    return defaultTargetPlatform == TargetPlatform.android
        ? _sendOrientation('release')
        : _preferOrientation(held);
  }

  static Future<void> _sendOrientation(String mode) async {
    try {
      await channel.invokeMethod<void>('setPlayerOrientation', {'mode': mode});
    } catch (_) {}
  }

  static Future<void> _preferOrientation(PlayerOrientation orientation) async {
    try {
      await SystemChrome.setPreferredOrientations(switch (_televisionMode
          ? PlayerOrientation.landscape
          : orientation) {
        PlayerOrientation.landscape ||
        PlayerOrientation.lockedLandscape => const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ],
        PlayerOrientation.portrait || PlayerOrientation.lockedPortrait =>
          const [DeviceOrientation.portraitUp],
        PlayerOrientation.auto => const [],
      });
    } catch (_) {}
  }

  static Future<double?> brightness() async {
    try {
      return await channel.invokeMethod<double>('getBrightness');
    } catch (_) {
      return null;
    }
  }

  static Future<void> setBrightness(double value) async {
    try {
      await channel.invokeMethod<void>('setBrightness', {'brightness': value});
    } catch (_) {}
  }

  static Future<void> resetBrightness() async {
    try {
      await channel.invokeMethod<void>('resetBrightness');
    } catch (_) {}
  }

  static Future<double?> volume() async {
    try {
      return await channel.invokeMethod<double>('volume');
    } catch (_) {
      return null;
    }
  }

  static Future<void> setVolume(double value) async {
    try {
      await channel.invokeMethod<void>('setVolume', {'volume': value});
    } catch (_) {}
  }

  static Future<String?> createDocument(String name, String mimeType) async {
    try {
      return await channel.invokeMethod<String>('createDocument', {
        'name': name,
        'mimeType': mimeType,
      });
    } on PlatformException catch (error) {
      throw AppFailure(error.message ?? tr('无法创建文件'));
    }
  }

  /// 内置文件浏览能否直读共享存储（电视无文件管理器时用）。
  /// 非 Android 平台恒为 true（桌面/iOS 沙盒内目录可读）。
  static Future<bool> storageReadGranted() async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      return await channel.invokeMethod<bool>('storageReadGranted') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 申请共享存储读取：Android 11+ 跳系统「所有文件访问」设置页
  /// （返回 false，回来后用 [storageReadGranted] 复查），旧版本
  /// 弹运行时权限框并返回结果。
  static Future<bool> requestStorageRead() async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      return await channel.invokeMethod<bool>('requestStorageRead') ?? false;
    } on PlatformException catch (error) {
      // 设置页打不开要让界面提示，不能与「已跳设置页待授权」
      // 的 false 混为一谈；permission_pending 仍按 false 处理。
      if (error.code == 'settings_unavailable') rethrow;
      return false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestVideoExport() async {
    try {
      return await channel.invokeMethod<bool>('requestVideoExport') ?? false;
    } on PlatformException catch (error) {
      throw AppFailure(error.message ?? tr('无法申请存储权限'));
    }
  }

  static Future<void> exportVideo(
    String source,
    String folder,
    String name,
  ) async {
    try {
      await channel.invokeMethod<void>('exportVideo', {
        'source': source,
        'folder': folder,
        'name': name,
      });
    } on PlatformException catch (error) {
      throw AppFailure(error.message ?? tr('导出失败'));
    }
  }

  static Future<void> deleteDocument(String uri) async {
    try {
      await channel.invokeMethod<bool>('deleteDocument', {'uri': uri});
    } catch (_) {}
  }

  static Future<({int level, bool charging})?> battery() async {
    try {
      final data = await channel.invokeMapMethod<String, dynamic>('battery');
      final level = data?['level'];
      if (level is! int) return null;
      return (level: level, charging: data?['charging'] == true);
    } catch (_) {
      return null;
    }
  }
}

enum PlayerOrientation {
  landscape,
  lockedLandscape,
  portrait,
  lockedPortrait,
  auto,
}
