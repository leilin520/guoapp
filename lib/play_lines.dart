import 'dart:async';

import 'core_bridge.dart';
import 'models.dart';

/// 多播放源（线路）探活排序：可用的按速度从快到慢在前，
/// 还没测完的保持原序居中，不能用的移到最后。
List<PlayLine> sortPlayLines(
  List<PlayLine> lines,
  Map<PlayLine, LineProbeResult?> probes, {
  Map<PlayLine, int>? originalOrder,
}) {
  final order =
      originalOrder ??
      {for (var i = 0; i < lines.length; i++) lines[i]: i};
  int rank(PlayLine line) => switch (probes[line]?.status) {
    LineProbeStatus.ok => 0,
    LineProbeStatus.failed => 2,
    _ => 1,
  };
  return [...lines]..sort((a, b) {
    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    if (rank(a) == 0) {
      final bySpeed = (probes[b]?.bytesPerSecond ?? 0).compareTo(
        probes[a]?.bytesPerSecond ?? 0,
      );
      if (bySpeed != 0) return bySpeed;
      final byLatency = (probes[a]?.latencyMs ?? 0).compareTo(
        probes[b]?.latencyMs ?? 0,
      );
      if (byLatency != 0) return byLatency;
    }
    return (order[a] ?? 0).compareTo(order[b] ?? 0);
  });
}

/// 并发探活每条线路（用同一集），结果逐条回调，方便界面边测边排。
/// [cancelled] 为真后不再发起新探活，已发出的结果也不再回调。
Future<void> probePlayLines({
  required AppRepository repository,
  required Drama drama,
  required List<PlayLine> lines,
  required Episode Function(PlayLine line) episodeFor,
  required bool Function() cancelled,
  required void Function(PlayLine line, LineProbeResult result) onResult,
  int concurrency = 3,
}) async {
  // 线路数与并发都钳制：详情/播放两处同时探活时不叠加
  // 成多路 playerContent 并行冲击站源与原生运行时。
  final capped = lines.length > 16 ? lines.sublist(0, 16) : lines;
  var next = 0;
  Future<void> worker() async {
    while (!cancelled() && next < capped.length) {
      final line = capped[next++];
      LineProbeResult result;
      try {
        result = await repository.probe(drama, episodeFor(line));
      } catch (error) {
        result = LineProbeResult.failed(error.toString());
      }
      if (!cancelled()) {
        try {
          onResult(line, result);
        } catch (_) {
          // 回调异常不能变成未捕获异步错误带崩探活/界面。
        }
      }
    }
  }

  final workers = concurrency.clamp(
    1,
    capped.isEmpty ? 1 : (capped.length < 3 ? capped.length : 3),
  );
  await Future.wait([for (var i = 0; i < workers; i++) worker()]);
}

enum LineSwitchDecision {
  /// 切到 [LineSwitchOutcome.next] 这一条。
  next,

  /// 全部试过且都失败：清标记、重探一轮、从头重试一遍。
  retryRound,

  /// 第二轮也全部失败：报错。
  giveUp,
}

class LineSwitchOutcome {
  const LineSwitchOutcome(this.decision, [this.next]);
  final LineSwitchDecision decision;
  final int? next;
}

/// 自动换源状态机（同映果插件版规则）：
/// 当前条失败就标记不可用并切下一条未试过的；全部试过后清标记
/// 重探一轮从头重试；第二轮全部失败才放弃。正常出进度后清零。
class LineSwitchPolicy {
  int _round = 1;
  final _tried = <int>{};

  int get round => _round;
  Set<int> get tried => Set.unmodifiable(_tried);

  void reset() {
    _round = 1;
    _tried.clear();
  }

  /// 已确认正常播放：之前的失败标记不再算数。
  void noteProgress() => reset();

  /// 手动选了一条：从这条重新开始一轮。
  void noteManualSelection() => reset();

  /// [current] 失败了。[order] 是当前展示顺序的下标列表
  /// （探活排序后可用在前、不可用在后），下一条按这个顺序环形找未试过的。
  LineSwitchOutcome markFailed({
    required int current,
    required List<int> order,
  }) {
    if (order.isEmpty) {
      return const LineSwitchOutcome(LineSwitchDecision.giveUp);
    }
    _tried.add(current);
    final position = order.indexOf(current);
    for (var step = 1; step <= order.length; step++) {
      final candidate = order[(position + step) % order.length];
      if (!_tried.contains(candidate)) {
        return LineSwitchOutcome(LineSwitchDecision.next, candidate);
      }
    }
    if (_round >= 2) {
      return const LineSwitchOutcome(LineSwitchDecision.giveUp);
    }
    _round = 2;
    _tried.clear();
    return LineSwitchOutcome(LineSwitchDecision.retryRound, order.first);
  }
}
