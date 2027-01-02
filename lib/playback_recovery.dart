/// 自动/手动换源时 play() 的恢复方式：
/// alternative = 同一集的下一条线路（variants），
/// line = 切到另一条播放源（分集列表随之换），
/// refresh = 重新解析当前集（第二轮从头重试），stop = 报错。
enum PlaybackRecoveryAction { alternative, refresh, stop, line }

class PlaybackHealth {
  static const stallTimeout = Duration(seconds: 20);

  /// 起播后约 6 秒还没有进度，判定这条播放源播不了，自动换源。
  static const startupTimeout = Duration(seconds: 6);
  Duration? _position;
  DateTime? _lastProgress;

  void reset() {
    _position = null;
    _lastProgress = null;
  }

  bool stalled({
    required Duration position,
    required bool playing,
    required bool foreground,
    required DateTime now,
  }) {
    if (!playing || !foreground || position != _position) {
      _position = position;
      _lastProgress = now;
      return false;
    }
    _lastProgress ??= now;
    return now.difference(_lastProgress!) >= stallTimeout;
  }
}

/// queue/standby 切集后的起播看门狗判定：buffer 增长续命
/// （重置无增长计时）；buffering 无增长 8 秒、非 playing
/// 无增长 5 秒判定起播超时。playing 且非 buffering 不超时
/// （进度停滞由 PlaybackHealth 的 20 秒检测兜底）。
class HandoffStartWatchdog {
  static const bufferingLimit = Duration(seconds: 8);
  static const notPlayingLimit = Duration(seconds: 5);

  Duration _buffer = Duration.zero;
  DateTime _stallSince = DateTime(2000);
  bool _armed = false;

  void arm(DateTime now, Duration buffer) {
    _armed = true;
    _buffer = buffer;
    _stallSince = now;
  }

  void disarm() => _armed = false;

  /// 返回 true 表示起播超时，调用方应走恢复。
  bool check(
    DateTime now, {
    required Duration buffer,
    required bool playing,
    required bool buffering,
  }) {
    if (!_armed) return false;
    if (buffer > _buffer + const Duration(milliseconds: 250)) {
      _buffer = buffer;
      _stallSince = now;
      return false;
    }
    if (buffer < _buffer) _buffer = buffer;
    if (playing && !buffering) {
      _stallSince = now;
      return false;
    }
    final limit = buffering ? bufferingLimit : notPlayingLimit;
    return now.difference(_stallSince) >= limit;
  }
}
