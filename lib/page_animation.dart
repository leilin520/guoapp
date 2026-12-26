import 'app_language.dart';

enum PageAnimation {
  nonlinear('非线性滑动'),
  fadeSlide('左右滑动'),
  // 枚举名 fade 为已存设置兼容保留；实际已改不透明轻移入场
  // （淡入会透出下层、结束闪消，见 page_transition.dart）。
  fade('轻微滑动'),
  none('关闭');

  const PageAnimation(this._label);
  static const defaultMode = fadeSlide;

  final String _label;
  String get label => tr(_label);
}
