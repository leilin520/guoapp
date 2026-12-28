import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../live_epg.dart';
import '../../playback_session.dart';
import '../player/player_status.dart';
import 'live_channel_drawer.dart';

/// 直播播放时的信息层（不抢焦点、不挡手势）：
/// 右上网速（+时钟）常驻；左下频道信息卡进台/切台时显示
/// 几秒，含源名、分类与节目单（源声明了 XMLTV 节目单时
/// 显示当前/接下来节目，没有则「暂无节目单」），
/// 加载/卡顿时也显示。
class LivePlaybackOverlay extends StatefulWidget {
  const LivePlaybackOverlay({
    super.key,
    required this.liveSwitch,
    required this.session,
    this.television = false,
  });

  final LiveChannelSwitch liveSwitch;
  final PlaybackSession session;

  /// 电视模式右上常驻网速；手机/平板网速在控制栏里，
  /// 再叠一份会压住右上按钮。
  final bool television;

  @override
  State<LivePlaybackOverlay> createState() => _LivePlaybackOverlayState();
}

class _LivePlaybackOverlayState extends State<LivePlaybackOverlay> {
  Timer? _hideTimer;
  var _shown = true;
  LiveEpg? _epg;

  @override
  void initState() {
    super.initState();
    _scheduleHide();
    _loadEpg();
  }

  @override
  void didUpdateWidget(covariant LivePlaybackOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.liveSwitch.channel, widget.liveSwitch.channel) ||
        oldWidget.liveSwitch.currentSourceId !=
            widget.liveSwitch.currentSourceId) {
      _shown = true;
      _epg = null;
      _scheduleHide();
      _loadEpg();
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _shown = false);
    });
  }

  void _loadEpg() {
    final url = widget.liveSwitch.playlist.epgUrl;
    if (url.isEmpty) return;
    unawaited(
      loadLiveEpg(url).then((epg) {
        if (mounted && epg != null && !epg.isEmpty) {
          setState(() => _epg = epg);
        }
      }),
    );
  }

  String _clock(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final liveSwitch = widget.liveSwitch;
    final channel = liveSwitch.channel;
    final entry = liveSwitch.current;
    final number = entry.playlist.channels.indexWhere(
      (candidate) => liveSwitch.isCurrent(entry, candidate),
    );
    final now = DateTime.now();
    final programs = _epg?.upcoming(channel, now, 3) ?? const <LiveProgram>[];
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 右上：网速常驻（电视直播时控制栏里那份已抑制）。
          if (widget.television)
            Positioned(
            top: 18,
            right: 20,
            child: _pill(
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: [
                  const Icon(
                    Icons.network_check_rounded,
                    color: Colors.white70,
                    size: 16,
                  ),
                  NetworkSpeedText(
                    session: widget.session,
                    style: _statusStyle,
                  ),
                  const ClockText(style: _statusStyle),
                ],
              ),
            ),
          ),
          // 左下：频道信息 + 节目单。
          Positioned(
            left: 20,
            // 抬到播放控制栏上方，避免压住进度条/按钮行。
            bottom: 118,
            child: ListenableBuilder(
              listenable: widget.session,
              builder: (context, child) {
                final visible =
                    _shown ||
                    widget.session.loading ||
                    widget.session.stalled;
                return AnimatedOpacity(
                  opacity: visible ? 1 : 0,
                  duration: const Duration(milliseconds: 240),
                  child: child,
                );
              },
              child: Container(
                key: const ValueKey('live-channel-info'),
                constraints: const BoxConstraints(maxWidth: 460),
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                decoration: BoxDecoration(
                  color: const Color(0xD90E1116),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0x33FFFFFF)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (channel.logo.isNotEmpty) ...[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: Image.network(
                              channel.logo,
                              width: 44,
                              height: 44,
                              fit: BoxFit.contain,
                              cacheWidth: 88,
                              errorBuilder: (_, _, _) =>
                                  const SizedBox.shrink(),
                            ),
                          ),
                          const SizedBox(width: 12),
                        ],
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                number >= 0
                                    ? '${number + 1}  ${channel.name}'
                                    : channel.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                [
                                  entry.source.name,
                                  if (channel.group.isNotEmpty) channel.group,
                                  if (channel.urls.length > 1)
                                    tr('{0} 条线路', [channel.urls.length]),
                                ].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white60,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (programs.isEmpty)
                      Text(
                        tr('暂无节目单'),
                        style: const TextStyle(
                          color: Colors.white38,
                          fontSize: 13,
                        ),
                      )
                    else
                      for (final (index, program) in programs.indexed) ...[
                        if (index > 0) const SizedBox(height: 4),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${_clock(program.start)}-${_clock(program.stop)}',
                              style: TextStyle(
                                color: index == 0
                                    ? Colors.white
                                    : Colors.white54,
                                fontSize: 13,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                program.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: index == 0
                                      ? Colors.white
                                      : Colors.white70,
                                  fontSize: 14,
                                  fontWeight: index == 0
                                      ? FontWeight.w700
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                            if (index == 0 && program.isOnAt(now)) ...[
                              const SizedBox(width: 8),
                              Text(
                                tr('正在播'),
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.primary,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (index == 0 && program.isOnAt(now)) ...[
                          const SizedBox(height: 6),
                          SizedBox(
                            width: 320,
                            child: LinearProgressIndicator(
                              value:
                                  (now.difference(program.start).inSeconds /
                                          program.stop
                                              .difference(program.start)
                                              .inSeconds)
                                      .clamp(0.0, 1.0),
                              minHeight: 3,
                              backgroundColor: const Color(0x33FFFFFF),
                            ),
                          ),
                        ],
                      ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  static const _statusStyle = TextStyle(
    color: Colors.white,
    fontSize: 14,
    fontWeight: FontWeight.w600,
    fontFeatures: [FontFeature.tabularFigures()],
    shadows: [Shadow(color: Color(0x66000000), blurRadius: 3)],
  );

  Widget _pill(Widget child) => Container(
    key: const ValueKey('live-network-speed'),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
    decoration: BoxDecoration(
      color: const Color(0x990E1116),
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: const Color(0x2BFFFFFF)),
    ),
    child: child,
  );
}
