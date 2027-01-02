import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'models.dart';

class ResourceSettings {
  const ResourceSettings({
    this.proxyMode = 'auto',
    this.proxyUrl = '',
    this.catalogConcurrency = 3,
    this.downloadConcurrency = 2,
    this.downloadBySource = false,
    this.filterHlsAds = true,
    this.playbackCacheMiB = 512,
    this.warning = '',
    this.systemProxyStatus = '',
    this.sourceProxies = const {},
  });
  final String proxyMode, proxyUrl, warning, systemProxyStatus;
  final int catalogConcurrency, downloadConcurrency;

  /// 跨会话播放磁盘缓存容量（MiB），0 关闭；与 Go 侧
  /// nativeResourceSettings.playbackCacheMiB 对应，保存必带。
  final int playbackCacheMiB;
  final bool downloadBySource, filterHlsAds;
  final Map<String, SourceProxy> sourceProxies;

  factory ResourceSettings.fromJson(Map<String, dynamic> data) =>
      ResourceSettings(
        proxyMode: data['proxyMode'] as String? ?? 'auto',
        proxyUrl: data['proxyUrl'] as String? ?? '',
        catalogConcurrency: intValue(data['catalogConcurrency']),
        downloadConcurrency: intValue(data['downloadConcurrency']),
        downloadBySource: data['downloadBySource'] == true,
        filterHlsAds: data['filterHlsAds'] != false,
        // 旧数据/旧核心不带此字段时按默认 512，不能落成 0（关闭）。
        playbackCacheMiB: data['playbackCacheMiB'] == null
            ? 512
            : intValue(data['playbackCacheMiB']),
        warning: data['warning'] as String? ?? '',
        systemProxyStatus: data['systemProxyStatus'] as String? ?? '',
        sourceProxies: {
          for (final MapEntry(:key, :value)
              in (data['sourceProxies'] as Map? ?? const {}).entries)
            if (key is String && value is Map)
              key: SourceProxy(
                value['mode'] as String? ?? 'auto',
                value['url'] as String? ?? '',
              ),
        },
      );

  ResourceSettings copyWith({
    String? proxyMode,
    String? proxyUrl,
    int? catalogConcurrency,
    int? downloadConcurrency,
    bool? downloadBySource,
    bool? filterHlsAds,
    int? playbackCacheMiB,
    Map<String, SourceProxy>? sourceProxies,
  }) => ResourceSettings(
    proxyMode: proxyMode ?? this.proxyMode,
    proxyUrl: proxyUrl ?? this.proxyUrl,
    catalogConcurrency: catalogConcurrency ?? this.catalogConcurrency,
    downloadConcurrency: downloadConcurrency ?? this.downloadConcurrency,
    downloadBySource: downloadBySource ?? this.downloadBySource,
    filterHlsAds: filterHlsAds ?? this.filterHlsAds,
    playbackCacheMiB: playbackCacheMiB ?? this.playbackCacheMiB,
    warning: warning,
    systemProxyStatus: systemProxyStatus,
    sourceProxies: sourceProxies ?? this.sourceProxies,
  );

  ResourceSettings withSourceProxy(String group, SourceProxy? proxy) =>
      copyWith(
        sourceProxies: {
          for (final entry in sourceProxies.entries)
            if (entry.key != group) entry.key: entry.value,
          group: ?proxy,
        },
      );

  Map<String, dynamic> toJson() => {
    'proxyMode': proxyMode,
    'proxyUrl': proxyUrl,
    'catalogConcurrency': catalogConcurrency,
    'downloadConcurrency': downloadConcurrency,
    'downloadBySource': downloadBySource,
    'filterHlsAds': filterHlsAds,
    // 必带：缺失时 Go 侧按默认 512 保存，会把用户选的档位冲掉。
    'playbackCacheMiB': playbackCacheMiB,
    'sourceProxies': {
      for (final MapEntry(:key, :value) in sourceProxies.entries)
        key: {'mode': value.mode, if (value.mode == 'manual') 'url': value.url},
    },
  };
}

class SourceProxy {
  const SourceProxy(this.mode, [this.url = '']);
  final String mode, url;
}

/// 系统代理轮询 + 切网事件监听。
///
/// 代理轮询（60s）只在有 `duanju/device` systemProxy 的平台
/// （Android/iOS/macOS）跑；切网通道 `duanju/network_changes`
/// 五平台都注册，通道不存在时静默忽略。切网事件（原生已做
/// 250ms 防抖）先走既有 [update] 路径刷新系统代理，再调
/// [resetNetwork]；启动时用 snapshot 建基线不触发重置，代理与
/// networkId 都没变（含已被轮询先行应用）时不重复重置。
class SystemProxyMonitor with WidgetsBindingObserver {
  SystemProxyMonitor._(
    this.update, {
    this.interval = _defaultInterval,
    Future<Map<String, dynamic>?> Function()? readProxy,
    this.resetNetwork,
    Future<Map<String, dynamic>?> Function()? readSnapshot,
    bool pollProxy = true,
  }) : _readProxy = readProxy ?? _defaultReadProxy,
       _readSnapshot = readSnapshot ?? _defaultReadSnapshot,
       _pollProxy = pollProxy;

  static const _defaultInterval = Duration(seconds: 60);
  static const _networkChannel = MethodChannel('duanju/network_changes');
  final Future<void> Function(Map<String, dynamic>) update;
  final Future<void> Function()? resetNetwork;
  final Duration interval;
  final Future<Map<String, dynamic>?> Function() _readProxy;
  final Future<Map<String, dynamic>?> Function() _readSnapshot;
  final bool _pollProxy;
  static SystemProxyMonitor? _current;
  Timer? _timer;
  Future<void>? _refreshing;
  bool _stopped = false;

  // 切网基线：上次已处理（或 snapshot）的 networkId + 代理。
  String? _networkId;
  String _networkProxy = '';
  bool _baselineKnown = false;
  final _baselineReady = Completer<void>();
  Map<String, dynamic>? _pendingNetworkEvent;
  bool _handlingNetwork = false;
  // 最近一次经 update 路径成功应用的系统代理 http 地址，
  // 用于识别「轮询已先行处理」避免双重重置。
  String? _lastProxyHttp;

  static Future<Map<String, dynamic>?> _defaultReadProxy() =>
      const MethodChannel(
        'duanju/device',
      ).invokeMapMethod<String, dynamic>('systemProxy');

  static Future<Map<String, dynamic>?> _defaultReadSnapshot() =>
      _networkChannel.invokeMapMethod<String, dynamic>('snapshot');

  static void start(
    Future<void> Function(Map<String, dynamic>) update, {
    Future<void> Function()? resetNetwork,
  }) {
    _start(
      update,
      resetNetwork: resetNetwork,
      pollProxy: Platform.isAndroid || Platform.isIOS || Platform.isMacOS,
    );
  }

  @visibleForTesting
  static SystemProxyMonitor startForTesting(
    Future<void> Function(Map<String, dynamic>) update, {
    Duration interval = _defaultInterval,
    Future<Map<String, dynamic>?> Function()? readProxy,
    Future<void> Function()? resetNetwork,
    Future<Map<String, dynamic>?> Function()? readSnapshot,
  }) => _start(
    update,
    interval: interval,
    readProxy: readProxy,
    resetNetwork: resetNetwork,
    readSnapshot: readSnapshot,
  );

  static SystemProxyMonitor _start(
    Future<void> Function(Map<String, dynamic>) update, {
    Duration interval = _defaultInterval,
    Future<Map<String, dynamic>?> Function()? readProxy,
    Future<void> Function()? resetNetwork,
    Future<Map<String, dynamic>?> Function()? readSnapshot,
    bool pollProxy = true,
  }) {
    stop();
    final monitor = SystemProxyMonitor._(
      update,
      interval: interval,
      readProxy: readProxy,
      resetNetwork: resetNetwork,
      readSnapshot: readSnapshot,
      pollProxy: pollProxy,
    );
    _current = monitor;
    WidgetsBinding.instance.addObserver(monitor);
    _networkChannel.setMethodCallHandler(monitor._handleNetworkCall);
    unawaited(monitor._loadBaseline());
    if (pollProxy) {
      final state = WidgetsBinding.instance.lifecycleState;
      if (state == null || state == AppLifecycleState.resumed) {
        monitor._startTimer();
      }
      unawaited(monitor.refresh());
    }
    return monitor;
  }

  static void stop() {
    final current = _current;
    if (current == null) return;
    _current = null;
    current._stopped = true;
    current._pendingNetworkEvent = null;
    _networkChannel.setMethodCallHandler(null);
    current._stopTimer();
    WidgetsBinding.instance.removeObserver(current);
  }

  @visibleForTesting
  bool get polling => _timer?.isActive ?? false;

  void _startTimer() {
    _timer ??= Timer.periodic(interval, (_) => unawaited(refresh()));
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  /// 刷新系统代理并经 [update] 应用；并发调用合并为同一次，
  /// 切网处理等待的正是轮询在途的那次，不会漏掉最新代理。
  Future<void> refresh() {
    final current = _refreshing;
    if (current != null) return current;
    late final Future<void> task;
    task = _refresh().whenComplete(() {
      if (identical(_refreshing, task)) _refreshing = null;
    });
    _refreshing = task;
    return task;
  }

  Future<void> _refresh() async {
    try {
      final result = await _readProxy();
      if (result == null) return;
      await update(result);
      final http = result['http'];
      if (http is String) _lastProxyHttp = http;
    } catch (_) {}
  }

  Future<void> _loadBaseline() async {
    try {
      final snapshot = await _readSnapshot().timeout(
        const Duration(seconds: 2),
      );
      if (snapshot != null && !_stopped && !_baselineKnown) {
        _networkId = _eventNetworkId(snapshot);
        _networkProxy = _eventProxy(snapshot);
        _baselineKnown = true;
      }
    } catch (_) {
      // 通道不存在/快照失败：基线未知，首个事件按变化处理。
    } finally {
      if (!_baselineReady.isCompleted) _baselineReady.complete();
    }
  }

  static String? _eventNetworkId(Map<String, dynamic> event) {
    final value = event['networkId'];
    return value is String ? value : null;
  }

  static String _eventProxy(Map<String, dynamic> event) {
    final value = event['proxy'];
    return value is String ? value : '';
  }

  Future<void> _handleNetworkCall(MethodCall call) async {
    if (call.method != 'networkChanged') return;
    final arguments = call.arguments;
    if (arguments is Map) {
      _queueNetworkEvent(Map<String, dynamic>.from(arguments));
    }
  }

  /// 测试入口：模拟原生 networkChanged 事件。
  @visibleForTesting
  void handleNetworkChangedForTesting(Map<String, dynamic> event) =>
      _queueNetworkEvent(event);

  void _queueNetworkEvent(Map<String, dynamic> event) {
    if (_stopped) return;
    // Dart 侧再合并 pending：处理期间只保留最新事件。
    _pendingNetworkEvent = event;
    if (_handlingNetwork) return;
    _handlingNetwork = true;
    unawaited(_drainNetworkEvents());
  }

  Future<void> _drainNetworkEvents() async {
    try {
      while (!_stopped && _pendingNetworkEvent != null) {
        final event = _pendingNetworkEvent!;
        _pendingNetworkEvent = null;
        await _applyNetworkEvent(event);
      }
    } finally {
      _handlingNetwork = false;
      final pending = _pendingNetworkEvent;
      if (pending != null && !_stopped) _queueNetworkEvent(pending);
    }
  }

  Future<void> _applyNetworkEvent(Map<String, dynamic> event) async {
    // 基线未建好前事件先合并等待，避免启动瞬间误重置。
    await _baselineReady.future;
    if (_stopped) return;
    final networkId = _eventNetworkId(event);
    final proxy = _eventProxy(event);
    if (_baselineKnown &&
        networkId == _networkId &&
        (proxy == _networkProxy || proxy == _lastProxyHttp)) {
      // 代理与 networkId 都没变（或代理已被 60s 轮询先行
      // 应用并重置），不重复重置。
      _networkProxy = proxy;
      return;
    }
    // 先刷新系统代理（既有 update 路径），再重置网络；
    // Windows/Linux 无 systemProxy 方法，靠 resetNetwork
    // 让核心重读系统代理。
    if (_pollProxy) await refresh();
    if (_stopped) return;
    try {
      await resetNetwork?.call();
    } catch (_) {}
    _networkId = networkId;
    _networkProxy = proxy;
    _baselineKnown = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_pollProxy) return;
    switch (state) {
      case AppLifecycleState.resumed:
        _startTimer();
        unawaited(refresh());
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _stopTimer();
    }
  }
}
