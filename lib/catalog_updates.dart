import 'package:flutter/foundation.dart';

import 'models.dart';

class CatalogUpdates extends ChangeNotifier {
  // 电视/桌面常驻运行：详情元数据只留最近 512 条（LRU），
  // 不随浏览量无界增长；淘汰后 current 回退原剧对象，
  // 重新进详情会再 publish。
  static const _itemLimit = 512;
  final _items = <String, Drama>{};
  final _coverRetries = <String, int>{};
  final _coverForces = <String, int>{};
  final _dramaListeners = <String, List<VoidCallback>>{};
  Drama? latest;

  Drama current(Drama drama) =>
      _items[drama.id] == null ? drama : drama.merge(_items[drama.id]!);

  int coverRevision(String id) => _coverRetries[id] ?? 0;

  int coverForceRevision(String id) => _coverForces[id] ?? 0;

  /// 手动下拉刷新：强制该剧封面重新获取（绕过成功锁存）。
  void forceCover(String id) {
    _coverForces[id] = coverForceRevision(id) + 1;
    if (_dramaListeners[id] case final listeners?) {
      for (final listener in List.of(listeners)) {
        listener();
      }
    }
  }

  void addDramaListener(String id, VoidCallback listener) {
    (_dramaListeners[id] ??= []).add(listener);
  }

  void removeDramaListener(String id, VoidCallback listener) {
    final list = _dramaListeners[id];
    if (list == null) return;
    list.remove(listener);
    if (list.isEmpty) _dramaListeners.remove(id);
  }

  void publish(Drama drama, {bool retryCover = false}) {
    final previous = _items.remove(drama.id);
    latest = previous?.merge(drama) ?? drama;
    _items[drama.id] = latest!;
    if (_items.length > _itemLimit) _items.remove(_items.keys.first);
    if (retryCover) _coverRetries[drama.id] = coverRevision(drama.id) + 1;
    notifyListeners();
    if (_dramaListeners[drama.id] case final listeners?) {
      for (final listener in List.of(listeners)) {
        listener();
      }
    }
  }
}
