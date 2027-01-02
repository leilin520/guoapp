import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as path;

import '../../android_exo_player.dart';
import '../../app_device.dart';
import '../../core_bridge.dart';
import '../../ios_mpv_queue_player.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';

bool _mediaKitInitialized = false;

String? _bundledLinuxLibmpv() {
  final libDir = path.join(path.dirname(Platform.resolvedExecutable), 'lib');
  for (final name in const ['libmpv.so', 'libmpv.so.2', 'libmpv.so.1']) {
    final candidate = path.join(libDir, name);
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

void ensureMediaKitInitialized() {
  if (_mediaKitInitialized) return;
  _mediaKitInitialized = true;
  MediaKit.ensureInitialized(
    libmpv: Platform.isLinux ? _bundledLinuxLibmpv() : null,
  );
}

Player _mpvPlayer() {
  ensureMediaKitInitialized();
  final configuration = PlayerConfiguration(
    bufferSize: 32 * 1024 * 1024,
    logLevel: Platform.isIOS && !kReleaseMode
        ? MPVLogLevel.v
        : MPVLogLevel.error,
  );
  return Player(
    configuration: configuration,
    platformPlayer: Platform.isIOS
        ? IOSMpvQueuePlayer(configuration: configuration)
        : null,
  );
}

Player _exoPlayer({
  required bool software,
  required bool lowMemory,
  required AndroidVideoOutput videoOutput,
}) {
  final configuration = const PlayerConfiguration();
  return Player(
    configuration: configuration,
    platformPlayer: AndroidExoPlayer(
      configuration: configuration,
      software: software,
      lowMemory: lowMemory,
      // 原样传枚举名：auto 时原生按机型兜底判定。
      androidVideoOutput: videoOutput.name,
    ),
  );
}

class PlaybackHandle {
  PlaybackHandle({
    required AppRepository repository,
    required LocalStore store,
    required DramaDetail detail,
    required int index,
    double position = 0,
    bool autoplay = true,
    bool preopen = true,
    bool television = false,
  }) {
    final preferences = store.playbackPreferences;
    final decoder = preferences.televisionDecoder;
    // 视频输出方式会话内固定：创建时读一次偏好与机型判定，
    // 中途改设置下次播放才生效。deviceInfo 读不到时 Exo 传
    // auto 由原生兜底，mpv 默认标准输出并异步补读判定。
    final videoOutput = preferences.androidVideoOutput;
    final hint = AppDevice.compatibleVideoOutputHint;
    if (Platform.isAndroid &&
        videoOutput == AndroidVideoOutput.auto &&
        hint == null) {
      unawaited(AppDevice.refreshCompatibleVideoOutputHint());
    }
    final useSurfaceTexture = switch (videoOutput) {
      AndroidVideoOutput.compatible => true,
      AndroidVideoOutput.standard => false,
      AndroidVideoOutput.auto => hint ?? false,
    };
    // 直播流（含 FLV）ExoPlayer 不支持，强制 mpv。
    final useExoPlayer =
        Platform.isAndroid &&
        detail.drama.source != liveSourceId &&
        preferences.androidEngine == AndroidPlayerEngine.exoplayer;
    final Player main;
    final Player? standby;
    if (useExoPlayer) {
      main = _exoPlayer(
        software: decoder == TelevisionDecoder.software,
        lowMemory: television,
        videoOutput: videoOutput,
      );
      standby = null;
    } else {
      main = _mpv(decoder, useSurfaceTexture: useSurfaceTexture);
      standby = preopen && !Platform.isIOS
          ? _mpv(decoder, useSurfaceTexture: useSurfaceTexture)
          : null;
    }
    session = PlaybackSession(
      repository: repository,
      store: store,
      detail: detail,
      player: main,
      standby: standby,
      hasVideoTexture: (player) => _videos[player]?.id.value != null,
      nativeFallback: useExoPlayer
          ? () => _mpv(decoder, useSurfaceTexture: useSurfaceTexture)
          : null,
      index: index,
      position: position,
      autoplay: autoplay,
    );
  }

  PlaybackHandle.forSession(this.session);

  late final PlaybackSession session;
  final _videos = <Player, VideoController>{};

  VideoController? video(Player player) => _videos[player];

  Player _mpv(TelevisionDecoder decoder, {required bool useSurfaceTexture}) {
    final player = _mpvPlayer();
    final configuration =
        Platform.isAndroid && decoder == TelevisionDecoder.hardwareDirect
        ? VideoControllerConfiguration(
            vo: 'mediacodec_embed',
            hwdec: 'mediacodec',
            androidUseSurfaceTexture: useSurfaceTexture,
          )
        : VideoControllerConfiguration(
            enableHardwareAcceleration:
                !Platform.isIOS ||
                decoder == TelevisionDecoder.optimized ||
                decoder == TelevisionDecoder.hardwareDirect,
            // 非直通解码同样要吃视频输出设置，否则 compatible/
            // auto 判定在默认解码方式下不生效（绿边机型仍走
            // SurfaceProducer）。
            androidUseSurfaceTexture: Platform.isAndroid && useSurfaceTexture,
          );
    _videos[player] = VideoController(player, configuration: configuration);
    return player;
  }

  void dispose() => session.dispose();
}
