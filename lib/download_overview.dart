import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'local_store.dart';
import 'models.dart';

class DownloadOverview extends ChangeNotifier {
  DownloadOverview(this.repository, this.store, {this.interval = _interval}) {
    store.addListener(_sync);
    repository.addDownloadListener(_onDownloadsChanged);
    _sync();
  }

  static const _interval = Duration(seconds: 2);
  final AppRepository repository;
  final LocalStore store;
  final Duration interval;
  Timer? _timer;
  int? _epoch;
  String? _sourcesKey;
  int _request = 0;
  Future<void>? _inFlight;
  bool _refreshQueued = false;
  bool _foreground = true;
  int _watchers = 0;
  bool _disposed = false;
  List<DownloadJob> _jobs = const [];
  // 聚合值随 _replace 一次算好：build/轮询里反复 where/fold
  // 扫全表（任务多时每 2 秒多遍）纯属浪费。
  int _active = 0;
  int _completed = 0;
  int _completedBytes = 0;
  bool _hasActiveWork = false;
  DownloadJob? _current;

  bool get available => store.canDownload && repository.supportsDownloads;
  bool get polling => _timer?.isActive ?? false;
  List<DownloadJob> get jobs => _jobs;
  int get active => _active;
  int get completed => _completed;
  int get completedBytes => _completedBytes;
  DownloadJob? get current => _current;

  bool get _shouldPoll =>
      !_disposed &&
      available &&
      (_hasActiveWork || (_foreground && _watchers > 0));

  void setForeground(bool foreground) {
    if (_disposed || _foreground == foreground) return;
    _foreground = foreground;
    _updateTimer();
    if (foreground && available) {
      unawaited(refresh());
    }
  }

  void watch() {
    if (_disposed) return;
    _watchers++;
    _updateTimer();
    if (_foreground && available) {
      unawaited(refresh());
    }
  }

  void unwatch() {
    if (_watchers > 0) _watchers--;
    _updateTimer();
  }

  void _onDownloadsChanged() {
    if (!_disposed && available) unawaited(refresh());
  }

  void _updateTimer() {
    if (_shouldPoll) {
      _timer ??= Timer.periodic(interval, (_) {
        if (_inFlight == null) unawaited(refresh());
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _sync() {
    if (!available) {
      _stop();
      return;
    }
    final sourcesKey = [for (final site in store.sources) site.id].join(',');
    if (_epoch != store.profileEpoch) {
      _epoch = store.profileEpoch;
      _sourcesKey = sourcesKey;
      _request++;
      _inFlight = null;
      _refreshQueued = false;
      _replace(const []);
      _updateTimer();
      unawaited(refresh());
      return;
    }
    if (_sourcesKey != sourcesKey) {
      _sourcesKey = sourcesKey;
      unawaited(refresh());
    }
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    _epoch = null;
    _sourcesKey = null;
    _request++;
    _inFlight = null;
    _refreshQueued = false;
    _replace(const []);
  }

  // 与旧签名字符串同口径的字段比较，但不拼大字符串：
  // 轮询每 2 秒一次、任务多时旧写法每轮分配整表文本。
  static bool _sameJobs(List<DownloadJob> a, List<DownloadJob> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.id != y.id ||
          x.state != y.state ||
          x.progress != y.progress ||
          x.bytes != y.bytes ||
          x.total != y.total ||
          x.actualQuality != y.actualQuality ||
          x.error != y.error ||
          x.drama.title != y.drama.title ||
          x.revision != y.revision ||
          x.danmakuCached != y.danmakuCached ||
          x.danmakuCount != y.danmakuCount) {
        return false;
      }
    }
    return true;
  }

  void _replace(List<DownloadJob> jobs) {
    if (identical(jobs, _jobs) || _sameJobs(jobs, _jobs)) return;
    _jobs = jobs;
    _active = _completed = _completedBytes = 0;
    _hasActiveWork = false;
    DownloadJob? downloading;
    DownloadJob? firstActive;
    for (final job in jobs) {
      if (job.active || job.converting) _active++;
      if (job.completed) {
        _completed++;
        _completedBytes += job.bytes;
      }
      if (job.state == 'downloading') downloading ??= job;
      if (job.active) firstActive ??= job;
      if (job.state == 'removing') _hasActiveWork = true;
    }
    _hasActiveWork = _hasActiveWork || _active > 0;
    _current = downloading ?? firstActive;
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh() async {
    if (_disposed || !available) return;
    if (_inFlight != null) {
      _refreshQueued = true;
      await _inFlight;
      final followUp = _inFlight;
      if (followUp != null) await followUp;
      return;
    }
    final completer = Completer<void>();
    _inFlight = completer.future;
    try {
      do {
        _refreshQueued = false;
        final request = _request;
        try {
          final jobs = await repository.downloads();
          if (!_disposed && request == _request) _replace(jobs);
        } catch (_) {}
        if (!_disposed && request == _request) _updateTimer();
      } while (!_disposed &&
          available &&
          _refreshQueued &&
          identical(_inFlight, completer.future));
    } finally {
      if (identical(_inFlight, completer.future)) _inFlight = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    store.removeListener(_sync);
    repository.removeDownloadListener(_onDownloadsChanged);
    super.dispose();
  }
}
