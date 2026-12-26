import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 桌面图标：1 胶片齿孔（默认）、2 银幕弧光、4 笔触几何、
/// 5 霓虹影院、6 国风金线。
/// iOS 走 alternate icons，Android 走 activity-alias，
/// macOS 运行时换 Dock 图标（Finder 图标固定为默认款）。
class DesktopIcon {
  const DesktopIcon(this.id, this.label);

  final int id;
  final String label;

  String get asset => 'assets/icons/icon-$id.png';
}

const desktopIcons = [
  DesktopIcon(1, '胶片齿孔'),
  DesktopIcon(2, '银幕弧光'),
  DesktopIcon(4, '笔触几何'),
  DesktopIcon(5, '霓虹影院'),
  DesktopIcon(6, '国风金线'),
];

const defaultDesktopIconId = 1;

bool get desktopIconSupported => switch (defaultTargetPlatform) {
  TargetPlatform.iOS ||
  TargetPlatform.android ||
  TargetPlatform.macOS => true,
  _ => false,
};

const _channel = MethodChannel('duanju/device');

/// 当前桌面图标 id；取不到时按默认 1 号。
Future<int> currentDesktopIconId() async {
  try {
    final id = await _channel.invokeMethod<int>('getDesktopIcon');
    if (desktopIcons.any((icon) => icon.id == id)) return id!;
  } on PlatformException {
    // 旧包没有这个方法时按默认款显示。
  } on MissingPluginException {
    // 同上。
  }
  return defaultDesktopIconId;
}

/// 切换桌面图标。macOS 需要预览图字节换 Dock 图标，其余平台只传 id。
Future<void> setDesktopIconId(int id) async {
  Uint8List? bytes;
  if (defaultTargetPlatform == TargetPlatform.macOS) {
    final data = await rootBundle.load('assets/icons/icon-$id.png');
    bytes = data.buffer.asUint8List();
  }
  await _channel.invokeMethod<void>('setDesktopIcon', {
    'id': id,
    if (bytes != null) 'bytes': bytes,
  });
}
