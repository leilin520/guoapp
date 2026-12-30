import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../background_playback.dart';
import '../../diary_service.dart';
import '../../live_sources.dart';
import '../../local_store.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../../wide_window.dart';
import '../app_scope.dart';
import '../live/live_channel_drawer.dart';
import '../live/live_playback_overlay.dart';
import '../theme/motion.dart';
import 'audio_player_page.dart';
import 'landscape_player_page.dart';
import 'mini_player.dart';
import 'playback_handle.dart';
import 'player_page.dart';
import 'portrait_player_page.dart';
import 'television_player_page.dart';
import 'window_fullscreen.dart';

/// 直播播放页路由：频道抽屉打开时返回键只关抽屉。
///
/// 不走子播放器（电视/横屏等）各自的 PopScope，避免关抽屉的同时
/// 又触发它们的返回动作（隐藏控制栏、转回竖屏等）。
class LivePlaybackRoute extends MaterialPageRoute<Object?> {
  LivePlaybackRoute({required super.builder})
      : super(settings: const RouteSettings(name: livePlaybackRouteName));

  bool Function()? isDrawerOpen;
  VoidCallback? closeDrawer;

  bool get _drawerOpen => isDrawerOpen?.call() ?? false;

  @override
  RoutePopDisposition get popDisposition => _drawerOpen
      ? RoutePopDisposition.doNotPop
      : super.popDisposition;

  @override
  bool get willHandlePopInternally =>
      _drawerOpen || super.willHandlePopInternally;

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (!didPop && _drawerOpen) {
      closeDrawer?.call();
      return;
    }
    super.onPopInvokedWithResult(didPop, result);
  }
}

class PlaybackPage extends StatefulWidget {
  const PlaybackPage({
    super.key,
    required this.store,
    required this.handle,
    this.liveSwitch,
  });
  final LocalStore store;
  final PlaybackHandle handle;

  /// 非空表示直播播放：左边缘右滑 / 电视确认键呼出频道抽屉切台。
  final LiveChannelSwitch? liveSwitch;

  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage> {
  final _padFullscreen = ValueNotifier(false);
  bool _windowFullscreen = false;
  final _pageScope = FocusScopeNode(debugLabel: 'playbackPage');
  final _pip = PictureInPicture.instance;
  late bool _wideVideo = _measure();
  late bool _audio = _session.audio;
  MediaQueryData? _media;
  Widget? _pageBeforeMini;
  bool _shown = false;
  bool _locked = false;
  bool _forceDispose = false;
  bool _televisionCached = false;
  bool _depsReady = false;

  /// 手机/平板自适应全屏当前申的方向；为空表示未申
  /// （桌面/电视/直播/音频不归这里管）。
  PlayerOrientation? _adaptiveOrientation;
  BackgroundPlaybackController? _backgroundPlayback;
  Player? _bound;
  final _playbackStreams = <StreamSubscription<Object>>[];
  final _drawerKey = GlobalKey<LiveChannelDrawerState>();
  bool _drawerOpen = false;
  bool _drawerBuilt = false;
  double _edgeDragStart = 0;
  double _drawerDragStart = 0;
  LivePlaybackRoute? _liveRoute;

  PlaybackSession get _session => widget.handle.session;

  bool _measure() =>
      _session.aspectKnown && _session.aspectRatio >= 1 && !_session.audio;

  bool get _television =>
      AppScope.formFactorOf(context) == FormFactor.television;

  @override
  void initState() {
    super.initState();
    _session.setDocked(false);
    _session.setForeground(
      playerVisible(WidgetsBinding.instance.lifecycleState),
    );
    _session.addListener(_changed);
    widget.store.addListener(_sync);
    _padFullscreen.addListener(_padFullscreenChanged);
    _pip.addListener(_pipChanged);
    _pip.onAction = _action;
    _pip.onDiagnostic = _recordPiPDiagnostic;
    if (Platform.isIOS) _pip.onSeek = _seekInPictureInPicture;
    if (widget.liveSwitch != null) {
      HardwareKeyboard.instance.addHandler(_liveKey);
    }
    _bind();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _backgroundPlayback = AppScope.of(context).backgroundPlayback;
    _televisionCached = _television;
    _depsReady = true;
    _syncAdaptiveOrientation();
    final route = ModalRoute.of(context);
    if (route is LivePlaybackRoute) {
      _liveRoute = route;
      route.isDrawerOpen = () => _drawerOpen;
      route.closeDrawer = _closeDrawer;
    }
  }

  @override
  void didUpdateWidget(covariant PlaybackPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_sync);
      widget.store.addListener(_sync);
      _sync();
    }
    if ((oldWidget.liveSwitch == null) != (widget.liveSwitch == null)) {
      if (widget.liveSwitch != null) {
        HardwareKeyboard.instance.addHandler(_liveKey);
      } else {
        HardwareKeyboard.instance.removeHandler(_liveKey);
        _drawerOpen = false;
      }
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_liveKey);
    if (_liveRoute?.closeDrawer == _closeDrawer) {
      _liveRoute?.isDrawerOpen = null;
      _liveRoute?.closeDrawer = null;
    }
    _session.removeListener(_changed);
    widget.store.removeListener(_sync);
    _pip.removeListener(_pipChanged);
    if (_pip.onAction == _action) _pip.onAction = null;
    if (_pip.onDiagnostic == _recordPiPDiagnostic) _pip.onDiagnostic = null;
    if (_pip.onSeek == _seekInPictureInPicture) _pip.onSeek = null;
    _pip.clear();
    if (_pip.window) {
      unawaited(_restore());
      if (_windowFullscreen) {
        unawaited(
          WideWindow.instance.transition(
            () => setWindowFullScreen(false, waitForTransition: true),
          ),
        );
      }
      unawaited(WideWindow.instance.restore());
    }
    _unbind();
    _pageScope.dispose();
    if (_adaptiveOrientation != null) {
      // 退出播放（含进后台小窗续播）恢复进入前的方向：
      // 手机模式锁竖屏、平板自由旋转（releaseOrientation）。
      _adaptiveOrientation = null;
      unawaited(AppDevice.releaseOrientation());
      // 子页 dispose 对 adaptive 豁免恢复系统栏（防横竖页
      // 切换时旧页把栏顶回来多一次 resize），退出播放时
      // 由这里统一恢复。
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.edgeToEdge,
        ).catchError((Object _) {}),
      );
    }
    if (_padFullscreen.value) _applyPadFullscreen(false);
    _padFullscreen.dispose();
    unawaited(AppDevice.resetBrightness());
    final canDock =
        !_forceDispose &&
        !_televisionCached &&
        widget.store.playbackPreferences.keepPlayingOnExit &&
        _session.usable &&
        !widget.store.locked &&
        !_session.paused &&
        _session.error == null &&
        _backgroundPlayback != null;
    if (canDock) {
      _backgroundPlayback!.dock(widget.handle, deferNotify: true);
    } else {
      widget.handle.dispose();
    }
    super.dispose();
  }

  void _changed() {
    _bind();
    _sync();
    final wide = _measure();
    final audio = _session.audio;
    if (wide != _wideVideo || audio != _audio) {
      setState(() {
        _wideVideo = wide;
        _audio = audio;
      });
      // 尺寸到达/切集/换源后方向翻转、或检出纯音频时，
      // 跟着改锁/释放（子播放器页切换在同一帧重建）。
      _syncAdaptiveOrientation();
    }
    if (_session.locked != _locked) {
      _locked = _session.locked;
      _holdOrientation(_locked);
    }
  }

  /// 手机/平板点播自适应全屏的方向锁定：宽视频锁横屏、
  /// 竖视频（含尺寸未到）锁竖屏，点播放即按视频方向
  /// 全屏，不再停在上方视频+下方简介选集的形态，也不
  /// 跟随传感器转回。桌面（含 Mac 平板模式）、电视、
  /// 直播、音频不申方向，保持各自原有行为；检出音频/
  /// 退出时释放回进入前方向。
  ///
  /// 集中在这里申/放而不是子播放器页各自申/放：横竖页
  /// 切换时旧页 dispose 在新页 initState 之后执行，
  /// 各自释放会覆盖刚申的新方向。
  void _syncAdaptiveOrientation() {
    if (!_depsReady || desktopPlatform || widget.liveSwitch != null) return;
    // 尺寸未知时不申方向：先锁竖、尺寸到达再翻横会双旋转
    // 双 resize，与入场隐栏/换页叠加易触发窗口表面同步
    // ANR。等 aspectKnown 后一次申对。
    final desired = _televisionCached || _audio || !_session.aspectKnown
        ? null
        : _wideVideo
        ? PlayerOrientation.lockedLandscape
        : PlayerOrientation.lockedPortrait;
    if (desired == _adaptiveOrientation) return;
    _adaptiveOrientation = desired;
    // 播放器锁定时切集导致方向翻转也照申：锁的是控件，
    // 画面方向必须跟视频走；setPlayerOrientation 会清掉
    // hold 记录，解锁时 releaseHeldOrientation 无操作，
    // 不会把方向拽回旧的。
    unawaited(
      desired == null
          ? AppDevice.releaseOrientation()
          : AppDevice.setPlayerOrientation(desired),
    );
  }

  void _holdOrientation(bool locked) {
    if (desktopPlatform) return;
    if (!locked) {
      unawaited(AppDevice.releaseHeldOrientation());
      return;
    }
    final landscape =
        (_media ?? MediaQuery.of(context)).orientation == Orientation.landscape;
    unawaited(AppDevice.holdOrientation(landscape: landscape));
  }

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) return;
    _unbind();
    _bound = player;
    final stream = player.stream;
    for (final changes in <Stream<Object>>[
      stream.playing,
      if (Platform.isIOS) ...[
        stream.position,
        stream.duration,
        stream.buffering,
        stream.rate,
        stream.completed,
      ],
    ]) {
      _playbackStreams.add(changes.listen((_) => _sync()));
    }
  }

  void _unbind() {
    for (final subscription in _playbackStreams) {
      unawaited(subscription.cancel());
    }
    _playbackStreams.clear();
  }

  void _sync() {
    if (!mounted) return;
    final session = _session;
    final state = session.player.state;
    final playing = !session.paused && session.error == null;
    final autoEnter =
        playing &&
        state.playing &&
        !_television &&
        !session.audio &&
        widget.store.playbackPreferences.autoPictureInPicture;
    if (Platform.isIOS) {
      final opened = session.videoOpened;
      final hasVideo =
          !session.audio && (opened && session.aspectKnown || _pip.active);
      _pip.updateIOS(
        hasVideo
            ? (
                player: session.player,
                generation: session.videoGeneration,
                acceptingFrames: opened || session.openingVideo,
                opened: opened,
                failed: session.error != null,
                playing: playing,
                autoEnter: opened && autoEnter,
                continues:
                    !session.sleepAtEpisodeEnd &&
                    (session.hasNext || session.detail.nextSeason != null),
                position: opened ? state.position : Duration.zero,
                duration: opened ? state.duration : Duration.zero,
                rate:
                    opened &&
                        playing &&
                        state.playing &&
                        !state.buffering &&
                        !state.completed
                    ? state.rate
                    : 0.0,
              )
            : null,
      );
    } else {
      _pip.update(
        aspectRatio: session.aspectRatio,
        playing: state.playing,
        hasPrevious: session.hasPrevious,
        hasNext: session.hasNext,
        autoEnter: autoEnter,
      );
    }
    _pip.resize(session.aspectRatio);
  }

  void _recordPiPDiagnostic(String message) {
    if (_session.incognito) return;
    DiaryService.add('[PiP] $message');
    unawaited(
      _session.repository
          .recordVideoDiagnostic(
            'PiP $message',
            source: _session.detail.drama.source,
          )
          .catchError((Object _) {}),
    );
  }

  Future<Duration?> _seekInPictureInPicture(
    int generation,
    Duration offset,
  ) async {
    final session = _session;
    bool current() =>
        mounted &&
        _pip.systemWindowActive &&
        generation == session.videoGeneration &&
        session.videoOpened;

    if (!current()) return null;
    final player = session.player;
    final state = player.state;
    if (state.duration <= Duration.zero) return null;
    final target = Duration(
      microseconds: (state.position + offset).inMicroseconds.clamp(
        0,
        state.duration.inMicroseconds,
      ),
    );
    const tolerance = Duration(milliseconds: 600);
    bool reached(Duration position) => (position - target).abs() <= tolerance;

    if (target == state.position) return state.position;
    if (!await session.seekTo(target) || !current()) return null;
    if (!reached(player.state.position)) {
      final reachedTarget = Completer<void>();
      final subscription = player.stream.position.listen((position) {
        if (!reachedTarget.isCompleted && (!current() || reached(position))) {
          reachedTarget.complete();
        }
      });
      try {
        await reachedTarget.future.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        return null;
      } finally {
        await subscription.cancel();
      }
    }
    return current() ? player.state.position : null;
  }

  void _pipChanged() {
    if (!mounted) return;
    final shown = _pip.shown;
    if (shown && !_shown) _closeRoutesAbove();
    if (!shown && _shown) _pageScope.requestFocus();
    _shown = shown;
    if (!_television) {
      _session.setForeground(
        playerVisible(WidgetsBinding.instance.lifecycleState),
      );
    }
    _sync();
    setState(() {});
  }

  void _closeRoutesAbove() {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) return;
    Navigator.of(context).popUntil((other) => other == route);
  }

  void _action(String action) {
    switch (action) {
      case 'play':
        if (_session.paused || !_session.player.state.playing) {
          _session.setPlaying(true);
        }
      case 'pause':
        if (!_session.paused || _session.player.state.playing) {
          _session.setPlaying(false);
        }
      case 'toggle':
        _session.togglePlayback();
      case 'previous':
        unawaited(_session.previous());
      case 'next':
        unawaited(_session.next());
      case 'exitMini':
        unawaited(_restore());
    }
  }

  Future<void> _enterMini() async {
    _closeRoutesAbove();
    _session.setLocked(false);
    Future<void> enter() async {
      if (!mounted) return;
      await _pip.enter(_session.aspectRatio, frame: widget.store.miniWindow);
    }

    if (desktopPlatform) {
      await WideWindow.instance.transition(enter);
    } else {
      await enter();
    }
  }

  Future<void> _restore() async {
    if (!_pip.window) return;
    final store = widget.store;
    await WideWindow.instance.transition(() async {
      final frame = await _pip.exit();
      if (frame != null) {
        unawaited(store.setMiniWindow(frame).catchError((Object _) {}));
      }
    });
  }

  Future<void> _close() async {
    _forceDispose = true;
    await _restore();
    if (mounted) Navigator.pop(context);
  }

  void _padFullscreenChanged() {
    _applyPadFullscreen(_padFullscreen.value);
    setState(() {});
  }

  void _applyPadFullscreen(bool full) {
    if (desktopPlatform) {
      unawaited(setWindowFullScreen(full));
      return;
    }
    unawaited(
      AppDevice.setPlayerOrientation(
        full ? PlayerOrientation.lockedLandscape : PlayerOrientation.auto,
      ),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        full ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  static final _liveConfirmKeys = {
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.gameButtonA,
  };
  static final _liveArrowKeys = {
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
  };
  static final _liveBackKeys = {
    LogicalKeyboardKey.escape,
    LogicalKeyboardKey.goBack,
    LogicalKeyboardKey.browserBack,
    LogicalKeyboardKey.gameButtonB,
  };

  /// 直播频道抽屉的按键拦截（HardwareKeyboard 前置于焦点分发，
  /// 才能在电视播放器自己的确认键处理之前截获）。
  ///
  /// 抽屉开：方向键移动、确认切台、返回关闭，其余按键放行。
  /// 抽屉关：仅电视模式的确认键呼出抽屉（直播时确认键不再激活
  /// 控制栏按钮；播放出错时放行，保留重试按钮的确认键）。
  /// 非直播（liveSwitch 为空）不注册此 handler，行为不变。
  bool _liveKey(KeyEvent event) {
    if (!mounted || widget.liveSwitch == null || _pip.shown) return false;
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    final key = event.logicalKey;
    if (_drawerOpen) {
      if (_liveBackKeys.contains(key)) {
        if (event is KeyDownEvent) _closeDrawer();
        return true;
      }
      if (_liveArrowKeys.contains(key)) {
        if (event is KeyDownEvent || event is KeyRepeatEvent) {
          _drawerKey.currentState?.handleKey(key);
        }
        return true;
      }
      if (_liveConfirmKeys.contains(key)) {
        // 长按确认键的 repeat 不切台，避免呼出后立刻误切/误关。
        if (event is KeyDownEvent) {
          _drawerKey.currentState?.handleKey(key);
        }
        return true;
      }
      return false;
    }
    if (!_televisionCached || _session.locked || _session.error != null) {
      return false;
    }
    if (!_liveConfirmKeys.contains(key)) return false;
    if (event is KeyDownEvent) _openDrawer();
    return true;
  }

  void _openDrawer() {
    if (widget.liveSwitch == null || _drawerOpen || _session.locked) return;
    setState(() {
      _drawerBuilt = true;
      _drawerOpen = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _drawerOpen) _drawerKey.currentState?.prepareOpen();
    });
  }

  void _closeDrawer() {
    if (!mounted || !_drawerOpen) return;
    setState(() => _drawerOpen = false);
  }

  void _selectLiveChannel(LiveSwitchSource source, LiveChannel channel) {
    final liveSwitch = widget.liveSwitch;
    if (liveSwitch == null) return;
    if (liveSwitch.isCurrent(source, channel)) {
      _closeDrawer();
      return;
    }
    // 切台换新 PlaybackPage：旧 handle 直接释放，不进后台小窗续播；
    // 先暂停旧流，避免转场期间新旧频道重叠出声。
    _forceDispose = true;
    _session.setPlaying(false);
    liveSwitch.onSwitch(context, source, channel);
  }

  @override
  Widget build(BuildContext context) {
    final live = MediaQuery.of(context);
    final ios = Platform.isIOS;
    final shown = ios
        ? _pip.systemWindowActive
        : _pip.shown || _pip.leaving && live.size != _media?.size;
    if (!shown || _media == null) _media = live;
    final liveSwitch = widget.liveSwitch;
    return PopScope(
      // 直播抽屉打开时返回只关抽屉；LivePlaybackRoute 会先拦截，
      // 这里是普通路由进入时的兜底。抽屉关时不影响子播放器返回。
      canPop: !_drawerOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _drawerOpen) _closeDrawer();
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          FocusScope(
            node: _pageScope,
            autofocus: true,
            descendantsAreFocusable: !ios || !shown,
            child: Offstage(
              offstage: shown,
              child: MediaQuery(
                data: _media!,
                child: Builder(
                  builder: (context) {
                    if (!desktopPlatform) return _page(context);
                    if (!_pip.window) _pageBeforeMini = _page(context);
                    return _pageBeforeMini ??= _page(context);
                  },
                ),
              ),
            ),
          ),
          // 直播信息层：右上网速常驻、左下频道信息/节目单进台
          // 显示几秒；抽屉打开时让位给三栏。
          if (liveSwitch != null && !_drawerOpen && !shown)
            LivePlaybackOverlay(
              liveSwitch: liveSwitch,
              session: _session,
              television: _television,
            ),
          // 直播频道抽屉呼出区：仅左边缘 24px 内起滑右拖才触发，
          // 不占用播放器其余区域的手势；点按仍透传给下层控件。
          if (liveSwitch != null && !_drawerOpen && !shown)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 24,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (details) =>
                    _edgeDragStart = details.globalPosition.dx,
                onHorizontalDragUpdate: (details) {
                  if (details.globalPosition.dx - _edgeDragStart > 48) {
                    _openDrawer();
                  }
                },
                child: const SizedBox.expand(),
              ),
            ),
          if (liveSwitch != null && _drawerBuilt)
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_drawerOpen || shown,
                child: ExcludeFocus(
                  excluding: !_drawerOpen,
                  child: ExcludeSemantics(
                    excluding: !_drawerOpen,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Positioned.fill(
                          child: GestureDetector(
                            onTap: _closeDrawer,
                            child: AnimatedOpacity(
                              opacity: _drawerOpen ? 1 : 0,
                              duration: const Duration(milliseconds: 240),
                              child: const ColoredBox(color: Colors.black54),
                            ),
                          ),
                        ),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: AnimatedSlide(
                            offset: _drawerOpen
                                ? Offset.zero
                                : const Offset(-1.05, 0),
                            duration: const Duration(milliseconds: 240),
                            curve: Curves.easeOutCubic,
                            child: GestureDetector(
                              behavior: HitTestBehavior.translucent,
                              onHorizontalDragStart: (details) =>
                                  _drawerDragStart = details.globalPosition.dx,
                              onHorizontalDragUpdate: (details) {
                                if (details.globalPosition.dx -
                                        _drawerDragStart <
                                    -48) {
                                  _closeDrawer();
                                }
                              },
                              child: LiveChannelDrawer(
                                key: _drawerKey,
                                liveSwitch: liveSwitch,
                                onSelect: _selectLiveChannel,
                                onClose: _closeDrawer,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (ios && shown)
            Scaffold(
              body: Center(
                child: OutlinedButton(
                  onPressed: () => unawaited(_enterMini()),
                  child: Text(tr('返回播放器')),
                ),
              ),
            )
          else if (shown)
            _pip.window
                ? MiniWindowView(
                    handle: widget.handle,
                    onRestore: () => unawaited(_restore()),
                    onClose: () => unawaited(_close()),
                  )
                : PictureInPictureView(handle: widget.handle),
        ],
      ),
    );
  }

  Widget _page(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final mini = _pip.available && (!Platform.isIOS || !_audio)
        ? () => unawaited(_enterMini())
        : null;
    // IPTV 直播与点播分离：只要横版全屏，不进竖版页（上播放器
    // 下简介/选集）、平板侧栏页与音频页——竖版流、纯音频频道、
    // 「宽视频竖版样式」偏好、平板竖握都不例外。电视走电视
    // 播放器（确认键呼出三栏抽屉）。左边缘右滑抽屉在 build 的
    // Stack 层，与这里选哪种播放器无关，照常保留。
    if (widget.liveSwitch != null) {
      if (form == FormFactor.television) {
        return TelevisionPlayerPage(handle: widget.handle, live: true);
      }
      return LandscapePlayerPage(
        store: widget.store,
        handle: widget.handle,
        live: true,
        followSensor: false,
        onMiniWindow: mini,
      );
    }
    if (_audio && form != FormFactor.television) {
      return AudioPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onMiniWindow: mini,
      );
    }
    if (desktopPlatform) {
      final size = MediaQuery.sizeOf(context);
      return switch (form) {
        FormFactor.phone when _padFullscreen.value => _padPage(context, mini),
        FormFactor.phone
            when _wideVideo &&
                !widget.store.playbackPreferences.portraitStyleForWide =>
          LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
          ),
        FormFactor.phone => PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
          onShortcutFullscreen: () => _padFullscreen.value = true,
          onMiniWindow: mini,
        ),
        // macOS 平板模式 UI，但播放器保留桌面窗口全屏/宽屏
        // 行为（与窗口模式同一路径），不走触摸平板播放器。
        FormFactor.pad when !macLayoutPlatform => _padPage(context, mini),
        FormFactor.pad || FormFactor.window
            when !_windowFullscreen &&
                (_padFullscreen.value || size.width <= size.height) =>
          _padPage(context, mini),
        FormFactor.pad || FormFactor.window => PlayerPage(
          store: widget.store,
          handle: widget.handle,
          onWindowFullscreen: (value) => _windowFullscreen = value,
          onMiniWindow: mini,
        ),
        FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
      };
    }
    // 手机/平板点播自适应全屏：宽视频横屏全屏、竖视频
    // 竖屏全屏，方向由 _syncAdaptiveOrientation 锁定；
    // 简介/选集/换源等都在播放器内面板。平板不再进
    // 侧栏页、横屏视频不再有上方视频+下方简介选集形态，
    // 「横屏视频竖屏看」偏好在移动端不再生效（桌面保留）。
    // window 形态移动端不可达（displayMode 已映射平板），
    // 与平板同路兜底。
    return switch (form) {
      FormFactor.phone || FormFactor.pad || FormFactor.window
          when _wideVideo =>
        LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          adaptiveFullscreen: true,
          onMiniWindow: mini,
        ),
      FormFactor.phone || FormFactor.pad || FormFactor.window =>
        PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
          adaptiveFullscreen: true,
          onMiniWindow: mini,
        ),
      FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
    };
  }

  /// 桌面平板/窗口模式的播放页（侧栏选集/窗口全屏）。
  /// 移动端平板已改自适应全屏，不再走这里。
  Widget _padPage(BuildContext context, VoidCallback? mini) {
    final size = MediaQuery.sizeOf(context);
    if (_padFullscreen.value || size.width > size.height) {
      return PlayerPage(
        store: widget.store,
        handle: widget.handle,
        padFullscreen: _padFullscreen,
        onMiniWindow: mini,
      );
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return _wideVideo && !portraitStyle
        ? LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
          )
        : PortraitPlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: _wideVideo ? () => _padFullscreen.value = true : null,
            onShortcutFullscreen: desktopPlatform
                ? () => _padFullscreen.value = true
                : null,
            onMiniWindow: mini,
          );
  }
}
