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

  /// 剧身份按「源+id」：CMS 等源的 id 是数字 vod_id，
  /// 不同源同 id 是两部剧，只按 id 会串元数据/封面强制刷新。
  static String _key(Drama drama) => '${drama.source}\u0000${drama.id}';

  Drama current(Drama drama) =>
      _items[_key(drama)] == null ? drama : drama.merge(_items[_key(drama)]!);

  int coverRevision(Drama drama) => _coverRetries[_key(drama)] ?? 0;

  int coverForceRevision(Drama drama) => _coverForces[_key(drama)] ?? 0;

  /// 手动下拉刷新：强制该剧封面重新获取（绕过成功锁存）。
  void forceCover(Drama drama) {
    _coverForces[_key(drama)] = coverForceRevision(drama) + 1;
    _notifyDrama(drama);
  }

  void addDramaListener(Drama drama, VoidCallback listener) {
    (_dramaListeners[_key(drama)] ??= []).add(listener);
  }

  void removeDramaListener(Drama drama, VoidCallback listener) {
    final list = _dramaListeners[_key(drama)];
    if (list == null) return;
    list.remove(listener);
    if (list.isEmpty) _dramaListeners.remove(_key(drama));
  }

  void _notifyDrama(Drama drama) {
    if (_dramaListeners[_key(drama)] case final listeners?) {
      for (final listener in List.of(listeners)) {
        listener();
      }
    }
  }

  void publish(Drama drama, {bool retryCover = false}) {
    final previous = _items.remove(_key(drama));
    latest = previous?.merge(drama) ?? drama;
    _items[_key(drama)] = latest!;
    if (_items.length > _itemLimit) _items.remove(_items.keys.first);
    if (retryCover) {
      _coverRetries[_key(drama)] = coverRevision(drama) + 1;
    }
    notifyListeners();
    _notifyDrama(drama);
  }
}
