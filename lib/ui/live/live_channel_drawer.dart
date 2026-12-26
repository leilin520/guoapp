import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../live_sources.dart';

/// 直播播放页的切台上下文：当前播放列表、正在播的频道，以及切台回调。
///
/// [onSwitch] 由直播页提供，负责用新频道建新的 PlaybackHandle 并
/// pushReplacement 新的 PlaybackPage（带更新后的切台上下文）。
class LiveChannelSwitch {
  const LiveChannelSwitch({
    required this.playlist,
    required this.channel,
    required this.onSwitch,
  });

  final LivePlaylist playlist;

  /// 正在播放的频道。
  final LiveChannel channel;
  final void Function(BuildContext context, LiveChannel channel) onSwitch;

  bool isCurrent(LiveChannel other) =>
      identical(channel, other) ||
      (channel.group == other.group &&
          channel.name == other.name &&
          channel.urls.isNotEmpty &&
          other.urls.isNotEmpty &&
          channel.urls.first == other.urls.first);
}

/// 直播频道抽屉：分类 / 频道 / 节目单三栏。
///
/// 触摸点选分类与频道；电视遥控器方向键在分类、频道两栏间移动，
/// 确认键切台（按键由 PlaybackPage 统一拦截后转发到 [handleKey]）。
/// 节目单暂无数据来源，固定显示「暂无节目单」。
class LiveChannelDrawer extends StatefulWidget {
  const LiveChannelDrawer({
    super.key,
    required this.liveSwitch,
    required this.onSelect,
    required this.onClose,
  });

  final LiveChannelSwitch liveSwitch;

  /// 选中频道（触摸或确认键）。选中的就是当前频道时由调用方只关抽屉。
  final ValueChanged<LiveChannel> onSelect;

  /// 分类栏再按左键时请求关闭抽屉。
  final VoidCallback onClose;

  @override
  State<LiveChannelDrawer> createState() => LiveChannelDrawerState();
}

class LiveChannelDrawerState extends State<LiveChannelDrawer> {
  static const _categoryExtent = 52.0;
  static const _channelExtent = 56.0;

  final _categoryScroll = ScrollController();
  final _channelScroll = ScrollController();

  /// 0 = 全部，1 起为 playlist.groups 的下标 + 1。
  var _groupIndex = 0;
  var _channelIndex = 0;

  /// 遥控器焦点所在栏：true 频道栏，false 分类栏。
  var _channelColumn = true;

  LivePlaylist get _playlist => widget.liveSwitch.playlist;

  List<LiveChannel> get _channels => _groupIndex == 0
      ? _playlist.channels
      : _playlist.groups[_groupIndex - 1].channels;

  @override
  void initState() {
    super.initState();
    _resetToCurrent();
  }

  @override
  void didUpdateWidget(covariant LiveChannelDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.liveSwitch.channel, widget.liveSwitch.channel) ||
        !identical(
          oldWidget.liveSwitch.playlist,
          widget.liveSwitch.playlist,
        )) {
      _resetToCurrent();
    }
  }

  @override
  void dispose() {
    _categoryScroll.dispose();
    _channelScroll.dispose();
    super.dispose();
  }

  /// 打开抽屉前调用：定位到当前频道所在分组与行，焦点落在频道栏。
  void prepareOpen() {
    setState(_resetToCurrent);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _centerOn(_categoryScroll, _groupIndex, _categoryExtent);
      _centerOn(_channelScroll, _channelIndex, _channelExtent);
    });
  }

  void _resetToCurrent() {
    final groups = _playlist.groups;
    final groupIndex = groups.indexWhere(
      (group) => group.channels.any(widget.liveSwitch.isCurrent),
    );
    if (groupIndex >= 0) {
      _groupIndex = groupIndex + 1;
      _channelIndex = groups[groupIndex].channels.indexWhere(
        widget.liveSwitch.isCurrent,
      );
    } else {
      _groupIndex = 0;
      _channelIndex = _playlist.channels.indexWhere(
        widget.liveSwitch.isCurrent,
      );
    }
    if (_channelIndex < 0) _channelIndex = 0;
    _channelColumn = true;
  }

  /// 遥控器按键（方向键 / 确认键）。返回是否已处理。
  bool handleKey(LogicalKeyboardKey key) {
    switch (key) {
      case LogicalKeyboardKey.arrowUp:
        _move(-1);
      case LogicalKeyboardKey.arrowDown:
        _move(1);
      case LogicalKeyboardKey.arrowLeft:
        if (_channelColumn) {
          setState(() => _channelColumn = false);
          _ensureVisible(_categoryScroll, _groupIndex, _categoryExtent);
        } else {
          widget.onClose();
        }
      case LogicalKeyboardKey.arrowRight:
        if (!_channelColumn) {
          setState(() => _channelColumn = true);
          _ensureVisible(_channelScroll, _channelIndex, _channelExtent);
        }
      case LogicalKeyboardKey.enter ||
          LogicalKeyboardKey.numpadEnter ||
          LogicalKeyboardKey.select ||
          LogicalKeyboardKey.gameButtonA:
        if (!_channelColumn) {
          setState(() => _channelColumn = true);
          _ensureVisible(_channelScroll, _channelIndex, _channelExtent);
        } else if (_channels.isNotEmpty) {
          widget.onSelect(
            _channels[_channelIndex.clamp(0, _channels.length - 1)],
          );
        }
      default:
        return false;
    }
    return true;
  }

  void _move(int delta) {
    if (_channelColumn) {
      final count = _channels.length;
      if (count == 0) return;
      final next = (_channelIndex + delta).clamp(0, count - 1);
      if (next == _channelIndex) return;
      setState(() => _channelIndex = next);
      _ensureVisible(_channelScroll, next, _channelExtent);
    } else {
      final next = (_groupIndex + delta).clamp(0, _playlist.groups.length);
      if (next == _groupIndex) return;
      _selectGroup(next);
      _ensureVisible(_categoryScroll, next, _categoryExtent);
    }
  }

  void _selectGroup(int index) {
    setState(() {
      _groupIndex = index;
      final current = _channels.indexWhere(widget.liveSwitch.isCurrent);
      _channelIndex = current < 0 ? 0 : current;
    });
    // 频道列表已换内容，等一帧拿到新的滚动范围再定位。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_channelIndex == 0) {
        if (_channelScroll.hasClients) _channelScroll.jumpTo(0);
      } else {
        _centerOn(_channelScroll, _channelIndex, _channelExtent);
      }
    });
  }

  void _centerOn(ScrollController controller, int index, double extent) {
    if (!controller.hasClients) return;
    final position = controller.position;
    final target = (index * extent - (position.viewportDimension - extent) / 2)
        .clamp(0.0, position.maxScrollExtent);
    controller.jumpTo(target);
  }

  void _ensureVisible(ScrollController controller, int index, double extent) {
    if (!controller.hasClients) return;
    final position = controller.position;
    final top = index * extent;
    final bottom = top + extent;
    final offset = position.pixels;
    final double? target = top < offset
        ? top
        : bottom > offset + position.viewportDimension
        ? bottom - position.viewportDimension
        : null;
    if (target == null) return;
    controller.animateTo(
      target.clamp(0.0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final width = math.min(screen.width * 0.94, 880.0);
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: width,
      height: screen.height,
      decoration: const BoxDecoration(
        color: Color(0xF20E1116),
        border: Border(right: BorderSide(color: Color(0x33FFFFFF))),
      ),
      child: SafeArea(
        right: false,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: 22, child: _categoryColumn(colors)),
            const VerticalDivider(width: 1, color: Color(0x1FFFFFFF)),
            Expanded(flex: 38, child: _channelColumnView(colors)),
            const VerticalDivider(width: 1, color: Color(0x1FFFFFFF)),
            Expanded(flex: 40, child: _programColumn()),
          ],
        ),
      ),
    );
  }

  Widget _columnHeader(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 12, 10),
    child: Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 17,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  Widget _categoryColumn(ColorScheme colors) {
    final groups = _playlist.groups;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _columnHeader(tr('分类')),
        Expanded(
          child: ListView.builder(
            controller: _categoryScroll,
            itemExtent: _categoryExtent,
            itemCount: groups.length + 1,
            itemBuilder: (context, index) {
              final group = index == 0 ? null : groups[index - 1];
              final name = switch (group) {
                null => tr('全部'),
                LiveGroup(name: '') => tr('未分组'),
                final value => value.name,
              };
              final count =
                  group?.channels.length ?? _playlist.channelCount;
              final selected = index == _groupIndex;
              final cursor = selected && !_channelColumn;
              return _row(
                colors: colors,
                selected: selected,
                cursor: cursor,
                onTap: () {
                  setState(() => _channelColumn = false);
                  if (index != _groupIndex) _selectGroup(index);
                },
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected ? Colors.white : Colors.white70,
                          fontSize: 15,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    Text(
                      '$count',
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _channelColumnView(ColorScheme colors) {
    final channels = _channels;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _columnHeader(tr('频道')),
        Expanded(
          child: ListView.builder(
            controller: _channelScroll,
            itemExtent: _channelExtent,
            itemCount: channels.length,
            itemBuilder: (context, index) {
              final channel = channels[index];
              final current = widget.liveSwitch.isCurrent(channel);
              final cursor = index == _channelIndex && _channelColumn;
              return _row(
                colors: colors,
                selected: current,
                cursor: cursor,
                onTap: () => widget.onSelect(channel),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 36,
                      child: channel.logo.isEmpty
                          ? const Icon(
                              Icons.live_tv_outlined,
                              color: Colors.white38,
                              size: 22,
                            )
                          : ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: Image.network(
                                channel.logo,
                                fit: BoxFit.contain,
                                cacheWidth: 72,
                                errorBuilder: (_, _, _) => const Icon(
                                  Icons.live_tv_outlined,
                                  color: Colors.white38,
                                  size: 22,
                                ),
                              ),
                            ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        channel.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: current ? colors.primary : Colors.white,
                          fontSize: 15,
                          fontWeight: current
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    if (current)
                      Text(
                        tr('正在播放'),
                        style: TextStyle(color: colors.primary, fontSize: 12),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _programColumn() {
    final channels = _channels;
    final channel = channels.isEmpty
        ? widget.liveSwitch.channel
        : channels[_channelIndex.clamp(0, channels.length - 1)];
    final now = DateTime.now();
    final weekday = tr(
      const [
        '星期一',
        '星期二',
        '星期三',
        '星期四',
        '星期五',
        '星期六',
        '星期日',
      ][now.weekday - 1],
    );
    String two(int value) => value.toString().padLeft(2, '0');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _columnHeader(tr('节目单')),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  channel.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (channel.group.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    channel.group,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 13,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  '${now.year}-${two(now.month)}-${two(now.day)} $weekday',
                  style: const TextStyle(color: Colors.white70, fontSize: 14),
                ),
                const SizedBox(height: 20),
                Text(
                  tr('暂无节目单'),
                  style: const TextStyle(color: Colors.white38, fontSize: 14),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _row({
    required ColorScheme colors,
    required bool selected,
    required bool cursor,
    required VoidCallback onTap,
    required Widget child,
  }) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    child: Material(
      color: selected
          ? colors.primary.withValues(alpha: 0.22)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: cursor
                ? Border.all(color: colors.primary, width: 1.6)
                : null,
          ),
          child: child,
        ),
      ),
    ),
  );
}
