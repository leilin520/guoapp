import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app_device.dart';
import 'boss_key.dart';
import 'core_bridge.dart';
import 'crash_log.dart';
import 'diary_service.dart';
import 'local_files.dart';
import 'local_store.dart';
import 'mini_edge_snap.dart';
import 'picture_in_picture.dart';
import 'playback_session.dart';
import 'portable_data.dart';
import 'ui/app.dart';
import 'ui/player/playback_handle.dart';
import 'ui/theme/app_theme.dart';
import 'window_frame.dart';
import 'window_on_top.dart';
import 'windows_data_migration.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  CrashLog.install();
  // iOS 与其他应用共享内存压力，图片缓存上限收紧，进后台还会整体清空。
  final imageCacheBytes = Platform.isIOS ? 64 << 20 : 128 << 20;
  PaintingBinding.instance.imageCache.maximumSizeBytes = imageCacheBytes;
  if (Platform.isMacOS || Platform.isLinux) {
    AppLifecycleListener(
      onExitRequested: () async {
        await PlaybackSession.disposeForAppExit();
        return AppExitResponse.exit;
      },
    );
  }
  final Future<void>? edgeToEdge = Platform.isAndroid
      ? SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)
      : null;
  if (Platform.isAndroid) {
    SystemChrome.setSystemUIOverlayStyle(AppTheme.systemBars(Brightness.dark));
  }
  if (Platform.isWindows) {
    enablePortableData();
    if (portableDataPath == null) await migrateWindowsData();
    await windowManager.ensureInitialized();
    await rememberWindowFrame(rememberMaximized: true);
  }
  if (Platform.isMacOS || Platform.isLinux) {
    await windowManager.ensureInitialized();
    try {
      await windowManager.waitUntilReadyToShow(
        const WindowOptions(
          size: Size(1280, 800),
          minimumSize: desktopMinimumSize,
          center: true,
        ),
        () async {
          if (Platform.isMacOS) await rememberWindowFrame();
          await windowManager.show();
        },
      );
    } catch (_) {}
    if (Platform.isLinux) {
      await _installLinuxExitGuard();
    }
  }
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    await restoreWindowOnTop();
    if (Platform.isWindows || Platform.isMacOS) await restoreBossKey();
    if (Platform.isWindows) await restoreMiniEdgeSnap();
  }
  if (!Platform.isAndroid) {
    ensureMediaKitInitialized();
  }
  final deviceFuture = AppDevice.detect();
  if (edgeToEdge != null) await edgeToEdge;
  final device = await deviceFuture;
  final rendering = Platform.isAndroid
      ? ', 渲染: ${device.usesCompatibleRendering ? 'skia' : 'impeller'}'
      : '';
  DiaryService.add(
    '[App] 应用启动，版本: ${device.version}, '
    '平台: ${Platform.operatingSystem}$rendering',
  );
  runZonedGuarded(
    () => runApp(AppBootstrap(device: device)),
    CrashLog.zoneError,
  );
}

Future<void> _installLinuxExitGuard() async {
  try {
    await windowManager.setPreventClose(true);
    windowManager.addListener(_LinuxExitGuard());
  } catch (_) {}
}

class _LinuxExitGuard with WindowListener {
  bool _closing = false;

  @override
  Future<void> onWindowClose() async {
    if (_closing) return;
    _closing = true;
    try {
      await PlaybackSession.disposeForAppExit();
    } finally {
      windowManager.removeListener(this);
      await windowManager.destroy();
    }
  }
}

class AppBootstrap extends StatefulWidget {
  const AppBootstrap({super.key, this.device = const AppDevice()});
  final AppDevice device;
  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap>
    with WidgetsBindingObserver {
  final repository = NativeRepository();
  LocalStore? store;
  Object? error;
  bool _backgroundTrimmed = false;
  late AppDevice device = widget.device;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialize();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    store?.dispose();
    super.dispose();
  }

  // 进后台或收到内存压力时释放可重建的缓存，降低常驻内存，
  // 避免系统因内存压力回收本应用或其他应用。播放中的缓冲不在这里动：
  // 非后台播放时播放会话自己暂停并缩小缓冲，后台播放/画中画继续播。
  void _trimMemory(String reason) {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    unawaited(repository.trimMemory().catchError((Object _) {}));
    DiaryService.add('[App] 释放内存缓存：$reason');
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    _trimMemory('内存压力');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    DiaryService.add('[App] 生命周期：${state.name}');
    if (state == AppLifecycleState.resumed) {
      _backgroundTrimmed = false;
      if (Platform.isAndroid) {
        unawaited(_refreshDevice());
      }
      if (Platform.isAndroid || Platform.isIOS) {
        unawaited(repository.resetNetwork().catchError((Object _) {}));
      }
    }
    final backgrounded =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused;
    if ((Platform.isIOS || Platform.isAndroid) &&
        backgrounded &&
        !_backgroundTrimmed) {
      _backgroundTrimmed = true;
      _trimMemory('进入后台');
    }
    if (!Platform.isIOS) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(
        NativeRepository(
          background: true,
        ).controlDownloads('pauseAll').catchError((Object _) {}),
      );
    }
  }

  Future<void> _refreshDevice() async {
    final detected = await AppDevice.detect(fallback: device);
    if (!mounted ||
        (device.television == detected.television &&
            device.version == detected.version)) {
      return;
    }
    setState(() => device = detected);
  }

  Future<void> _initialize() async {
    setState(() => error = null);
    try {
      final (preferences, support, cache, external) = await (
        SharedPreferences.getInstance(),
        getApplicationSupportDirectory(),
        getApplicationCacheDirectory(),
        Platform.isAndroid
            ? getExternalStorageDirectory()
            : Future<Directory?>.value(null),
      ).wait;
      final (_, local) = await (
        repository.initialize(
          supportDirectory: support,
          cacheDirectory: cache,
          externalDirectory: external,
        ),
        LocalStore.open(
          preferences,
          LocalFiles(Directory(path.join(support.path, 'store'))),
        ),
      ).wait;
      local.sourcesChanged();
      // 电视「强制清除缓存」启动兜底：Home 键/划掉任务退出没有
      // 钩子清缓存，冷启动在主页加载前先清一遍（保留源/收藏/
      // 历史/下载/设置），重进设置看已用即为清后值。
      if (local.forceClearCacheOnExit) {
        await repository.clearCacheForExit();
      }
      if (!mounted) return;
      setState(() {
        store = local;
        repository.access = local;
      });
    } catch (failure) {
      if (mounted) setState(() => error = failure);
    }
  }

  @override
  Widget build(BuildContext context) => DuanjuApp(
    repository: repository,
    store: store,
    bootstrapError: error?.toString(),
    onRetry: _initialize,
    television: device.television,
    version: device.version,
  );
}
