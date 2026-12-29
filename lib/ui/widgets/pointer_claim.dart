import 'dart:async';

/// 指针认领登记：内层控件（滑竿等）按下时认领该指针，
/// 外层原始指针手势（左边缘右滑返回）松手判定时查表，
/// 已认领则不触发——滑竿贴左边缘起拖、右移松手时不能
/// 同时调值又返回（双触发）。
///
/// 释放延迟到微任务：同一指针事件分发中内层先收到 up
/// 并释放、外层后收到 up 判定，立即删除会让外层查不到
/// 认领；微任务在本次分发结束后才执行，外层判定仍能
/// 看到认领，下一轮指针事件前已清理。
abstract final class PointerClaim {
  static final Set<int> _claimed = <int>{};

  static void claim(int pointer) => _claimed.add(pointer);

  static bool isClaimed(int pointer) => _claimed.contains(pointer);

  static void release(int pointer) {
    scheduleMicrotask(() => _claimed.remove(pointer));
  }
}
