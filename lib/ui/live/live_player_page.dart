import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_device.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import 'live_channel_drawer.dart';

/// 横屏直播播放器：底栏点直播 / iptv 页点频道都进这里，
/// 全屏横屏播放，确认键/左边缘右滑三栏选台抽屉由 PlaybackPage
/// 的 liveSwitch 机制提供（订阅源/分类/频道），左下频道
/// 信息节目单与右上网速由直播信息层提供。
///
/// 入场强制横屏：进页先锁横屏；宽视频横屏页挂载时会把方向
/// 重置为跟随传感器，竖握手机可能被转回竖屏，所以入场后
/// 短窗口内若转回竖屏再申一次横屏。窗口过后不再干预，
/// 用户点退出全屏/返回转竖屏退出不受影响（不会困在横屏）。
/// 切台 pushReplacement 新页时旧页不释放方向，避免闪转。
class LivePlayerPage extends StatefulWidget {
  const LivePlayerPage({
    super.key,
    required this.store,
    required this.handle,
    required this.liveSwitch,
  });

  final LocalStore store;
  final PlaybackHandle handle;
  final LiveChannelSwitch liveSwitch;

  @override
  State<LivePlayerPage> createState() => _LivePlayerPageState();
}

class _LivePlayerPageState extends State<LivePlayerPage> {
  /// 同时存活的直播播放页数（切台转场期间新旧并存）。
  static var _active = 0;

  static const _entryWindow = Duration(seconds: 5);

  var _forceLandscape = false;
  var _reasserts = 0;
  var _reassertScheduled = false;
  late final _deadline = DateTime.now().add(_entryWindow);

  @override
  void initState() {
    super.initState();
    _active++;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_forceLandscape) return;
    // 电视/桌面本身横屏，不动方向；手机/平板入场锁横屏。
    _forceLandscape =
        mobilePlatform &&
        AppScope.formFactorOf(context) != FormFactor.television;
    if (_forceLandscape) {
      unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.landscape));
    }
  }

  @override
  void dispose() {
    _active--;
    if (_forceLandscape && _active <= 0) {
      unawaited(AppDevice.releaseOrientation());
    }
    super.dispose();
  }

  void _maybeReassertLandscape(Orientation orientation) {
    if (!_forceLandscape ||
        orientation != Orientation.portrait ||
        _reassertScheduled ||
        _reasserts >= 6 ||
        DateTime.now().isAfter(_deadline)) {
      return;
    }
    _reassertScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reassertScheduled = false;
      if (!mounted || DateTime.now().isAfter(_deadline)) return;
      _reasserts++;
      unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.landscape));
    });
  }

  @override
  Widget build(BuildContext context) {
    _maybeReassertLandscape(MediaQuery.orientationOf(context));
    return PlaybackPage(
      store: widget.store,
      handle: widget.handle,
      liveSwitch: widget.liveSwitch,
    );
  }
}
