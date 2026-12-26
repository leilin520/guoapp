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
