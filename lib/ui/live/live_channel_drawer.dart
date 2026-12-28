import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../live_sources.dart';

/// 抽屉左栏的一条订阅源及其已解析频道列表。
class LiveSwitchSource {
  const LiveSwitchSource({required this.source, required this.playlist});

  final LiveSource source;
  final LivePlaylist playlist;
}

/// 直播播放页的切台上下文：全部订阅源、正在播的源与频道，
/// 以及切台回调。
///
/// [sources] 至少含当前源；[loadSources] 在抽屉第一次打开时
/// 懒加载其余订阅源（解析大列表不挡进播放器），结果在多次
/// 切台间共用同一份缓存。 [onSwitch] 由直播页提供，负责用
/// 新频道建新的 PlaybackHandle 并 pushReplacement 新播放页。
class LiveChannelSwitch {
  const LiveChannelSwitch({
    required this.sources,
    required this.currentSourceId,
    required this.channel,
    required this.onSwitch,
    this.loadSources,
  });

  final List<LiveSwitchSource> sources;
  final String currentSourceId;

  /// 正在播放的频道。
  final LiveChannel channel;
  final void Function(
    BuildContext context,
    LiveSwitchSource source,
    LiveChannel channel,
  )
  onSwitch;
  final Future<List<LiveSwitchSource>> Function()? loadSources;

  LiveSwitchSource get current => sources.firstWhere(
    (entry) => entry.source.id == currentSourceId,
    orElse: () => sources.first,
  );

  LivePlaylist get playlist => current.playlist;

  bool isCurrentSource(LiveSwitchSource entry) =>
      entry.source.id == currentSourceId;

  bool isCurrent(LiveSwitchSource entry, LiveChannel other) =>
      isCurrentSource(entry) &&
      (identical(channel, other) ||
          (channel.group == other.group &&
              channel.name == other.name &&
              channel.urls.isNotEmpty &&
              other.urls.isNotEmpty &&
              channel.urls.first == other.urls.first));
}

/// 直播换台三栏：左订阅源（多条源上下排）/ 中频道分类 /
/// 右具体频道。电视确认键呼出（见 PlaybackPage），手机左边缘
/// 右滑呼出；触摸点选与遥控方向键都可操作：
/// 上下在栏内移动（左/中栏移动即预览切换），左右换栏，
/// 确认键在左/中栏进入下一栏、在频道栏切台，
/// 左栏再按左键或返回键关闭。
class LiveChannelDrawer extends StatefulWidget {
  const LiveChannelDrawer({
    super.key,
    required this.liveSwitch,
    required this.onSelect,
    required this.onClose,
  });

  final LiveChannelSwitch liveSwitch;

  /// 选中频道（触摸或确认键）。选中的就是当前频道时由调用方只关抽屉。
  final void Function(LiveSwitchSource source, LiveChannel channel) onSelect;

  /// 左栏再按左键时请求关闭抽屉。
  final VoidCallback onClose;

  @override
  State<LiveChannelDrawer> createState() => LiveChannelDrawerState();
}

class LiveChannelDrawerState extends State<LiveChannelDrawer> {
  static const _sourceExtent = 56.0;
  static const _categoryExtent = 52.0;
  static const _channelExtent = 56.0;

  final _sourceScroll = ScrollController();
  final _categoryScroll = ScrollController();
  final _channelScroll = ScrollController();

  late List<LiveSwitchSource> _sources;
  var _loadingSources = false;

  var _sourceIndex = 0;

  /// 0 = 全部，1 起为当前源 groups 的下标 + 1。
  var _groupIndex = 0;
  var _channelIndex = 0;

  /// 遥控焦点所在栏：0 订阅源，1 分类，2 频道。
  var _column = 2;

  LiveSwitchSource get _entry =>
      _sources[_sourceIndex.clamp(0, _sources.length - 1)];

  LivePlaylist get _playlist => _entry.playlist;

  List<LiveChannel> get _channels => _groupIndex == 0
      ? _playlist.channels
      : _playlist.groups[_groupIndex - 1].channels;

  @override
  void initState() {
    super.initState();
    _sources = widget.liveSwitch.sources;
    _resetToCurrent();
    _loadAllSources();
  }

  @override
  void didUpdateWidget(covariant LiveChannelDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.liveSwitch, widget.liveSwitch)) {
      _sources = widget.liveSwitch.sources;
      _resetToCurrent();
      _loadAllSources();
    }
  }

  @override
  void dispose() {
    _sourceScroll.dispose();
    _categoryScroll.dispose();
    _channelScroll.dispose();
    super.dispose();
  }

  void _loadAllSources() {
    final loader = widget.liveSwitch.loadSources;
    if (loader == null) return;
    _loadingSources = true;
    unawaited(
      loader().then((all) {
        if (!mounted || all.isEmpty) return;
        final browsingId = _entry.source.id;
        setState(() {
          _sources = all;
          _loadingSources = false;
          final index = all.indexWhere(
            (entry) => entry.source.id == browsingId,
          );
          if (index >= 0) {
            _sourceIndex = index;
          } else {
            _resetToCurrent();
          }
          _clampIndices();
        });
      }).catchError((Object _) {
        if (mounted) setState(() => _loadingSources = false);
      }),
    );
  }

  void _clampIndices() {
    _sourceIndex = _sourceIndex.clamp(0, _sources.length - 1);
    _groupIndex = _groupIndex.clamp(0, _playlist.groups.length);
    final count = _channels.length;
    _channelIndex = count == 0 ? 0 : _channelIndex.clamp(0, count - 1);
  }

  /// 打开抽屉前调用：定位到当前源/分组/频道，焦点落在频道栏。
  void prepareOpen() {
    setState(_resetToCurrent);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _centerOn(_sourceScroll, _sourceIndex, _sourceExtent);
      _centerOn(_categoryScroll, _groupIndex, _categoryExtent);
      _centerOn(_channelScroll, _channelIndex, _channelExtent);
    });
  }

  void _resetToCurrent() {
    final index = _sources.indexWhere(widget.liveSwitch.isCurrentSource);
    _sourceIndex = index < 0 ? 0 : index;
    _locateCurrentChannel();
    _column = 2;
  }

  /// 在当前浏览的源里定位正在播的频道（不是当前源时回到全部/首个）。
  void _locateCurrentChannel() {
    final entry = _entry;
    if (widget.liveSwitch.isCurrentSource(entry)) {
      final groups = entry.playlist.groups;
      final groupIndex = groups.indexWhere(
        (group) => group.channels.any(
          (channel) => widget.liveSwitch.isCurrent(entry, channel),
        ),
      );
      if (groupIndex >= 0) {
        _groupIndex = groupIndex + 1;
        _channelIndex = groups[groupIndex].channels.indexWhere(
          (channel) => widget.liveSwitch.isCurrent(entry, channel),
        );
      } else {
        _groupIndex = 0;
        _channelIndex = entry.playlist.channels.indexWhere(
          (channel) => widget.liveSwitch.isCurrent(entry, channel),
        );
      }
    } else {
      _groupIndex = 0;
      _channelIndex = 0;
    }
    if (_channelIndex < 0) _channelIndex = 0;
  }

  /// 遥控器按键（方向键 / 确认键）。返回是否已处理。
  bool handleKey(LogicalKeyboardKey key) {
    switch (key) {
      case LogicalKeyboardKey.arrowUp:
        _move(-1);
      case LogicalKeyboardKey.arrowDown:
        _move(1);
      case LogicalKeyboardKey.arrowLeft:
        if (_column == 0) {
          widget.onClose();
        } else {
          setState(() => _column--);
          _ensureColumnVisible();
        }
      case LogicalKeyboardKey.arrowRight:
        if (_column < 2) {
          setState(() => _column++);
          _ensureColumnVisible();
        }
      case LogicalKeyboardKey.enter ||
          LogicalKeyboardKey.numpadEnter ||
          LogicalKeyboardKey.select ||
          LogicalKeyboardKey.gameButtonA:
        if (_column < 2) {
          setState(() => _column++);
          _ensureColumnVisible();
        } else if (_channels.isNotEmpty) {
          widget.onSelect(
            _entry,
            _channels[_channelIndex.clamp(0, _channels.length - 1)],
          );
        }
      default:
        return false;
    }
    return true;
  }

  void _ensureColumnVisible() {
    switch (_column) {
      case 0:
        _ensureVisible(_sourceScroll, _sourceIndex, _sourceExtent);
      case 1:
        _ensureVisible(_categoryScroll, _groupIndex, _categoryExtent);
      default:
        _ensureVisible(_channelScroll, _channelIndex, _channelExtent);
    }
  }

  void _move(int delta) {
    switch (_column) {
      case 0:
        final next = (_sourceIndex + delta).clamp(0, _sources.length - 1);
        if (next == _sourceIndex) return;
        _selectSource(next);
        _ensureVisible(_sourceScroll, next, _sourceExtent);
      case 1:
        final next = (_groupIndex + delta).clamp(0, _playlist.groups.length);
        if (next == _groupIndex) return;
        _selectGroup(next);
        _ensureVisible(_categoryScroll, next, _categoryExtent);
      default:
        final count = _channels.length;
        if (count == 0) return;
        final next = (_channelIndex + delta).clamp(0, count - 1);
        if (next == _channelIndex) return;
        setState(() => _channelIndex = next);
        _ensureVisible(_channelScroll, next, _channelExtent);
    }
  }

  void _selectSource(int index) {
    setState(() {
      _sourceIndex = index;
      _locateCurrentChannel();
    });
    _scrollListsToCursor();
  }

  void _selectGroup(int index) {
    setState(() {
      _groupIndex = index;
      final entry = _entry;
      final current = _channels.indexWhere(
        (channel) => widget.liveSwitch.isCurrent(entry, channel),
      );
      _channelIndex = current < 0 ? 0 : current;
    });
    _scrollListsToCursor();
  }

  /// 源/分类切换后频道列表换了内容，等一帧再定位光标行。
  void _scrollListsToCursor() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _centerOn(_categoryScroll, _groupIndex, _categoryExtent);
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
    final width = math.min(screen.width * 0.96, 980.0);
    final colors = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('live-channel-drawer'),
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
            Expanded(flex: 24, child: _sourceColumn(colors)),
            const VerticalDivider(width: 1, color: Color(0x1FFFFFFF)),
            Expanded(flex: 24, child: _categoryColumn(colors)),
            const VerticalDivider(width: 1, color: Color(0x1FFFFFFF)),
            Expanded(flex: 52, child: _channelColumn(colors)),
          ],
        ),
      ),
    );
  }

  Widget _columnHeader(String title, {bool loading = false}) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 12, 10),
    child: Row(
      children: [
        Expanded(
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
        ),
        if (loading)
          const SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.white54,
            ),
          ),
      ],
    ),
  );

  Widget _sourceColumn(ColorScheme colors) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _columnHeader(tr('订阅源'), loading: _loadingSources),
        Expanded(
          child: ListView.builder(
            controller: _sourceScroll,
            itemExtent: _sourceExtent,
            itemCount: _sources.length,
            itemBuilder: (context, index) {
              final entry = _sources[index];
              final selected = index == _sourceIndex;
              final playing = widget.liveSwitch.isCurrentSource(entry);
              return _row(
                colors: colors,
                selected: selected,
                cursor: selected && _column == 0,
                onTap: () {
                  setState(() => _column = 0);
                  if (index != _sourceIndex) _selectSource(index);
                },
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.source.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: playing
                            ? colors.primary
                            : selected
                            ? Colors.white
                            : Colors.white70,
                        fontSize: 15,
                        fontWeight: selected || playing
                            ? FontWeight.w700
                            : FontWeight.w400,
                      ),
                    ),
                    Text(
                      playing
                          ? tr('正在播放 · {0} 个频道', [
                              entry.playlist.channelCount,
                            ])
                          : tr('{0} 个频道', [entry.playlist.channelCount]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 12,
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
              final count = group?.channels.length ?? _playlist.channelCount;
              final selected = index == _groupIndex;
              return _row(
                colors: colors,
                selected: selected,
                cursor: selected && _column == 1,
                onTap: () {
                  setState(() => _column = 1);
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

  Widget _channelColumn(ColorScheme colors) {
    final channels = _channels;
    final entry = _entry;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _columnHeader(tr('频道')),
        Expanded(
          child: channels.isEmpty
              ? Center(
                  child: Text(
                    tr('该直播源没有频道'),
                    style: const TextStyle(color: Colors.white38),
                  ),
                )
              : ListView.builder(
                  controller: _channelScroll,
                  itemExtent: _channelExtent,
                  itemCount: channels.length,
                  itemBuilder: (context, index) {
                    final channel = channels[index];
                    final current = widget.liveSwitch.isCurrent(
                      entry,
                      channel,
                    );
                    final cursor = index == _channelIndex && _column == 2;
                    return _row(
                      colors: colors,
                      selected: current,
                      cursor: cursor,
                      onTap: () => widget.onSelect(entry, channel),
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
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  channel.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: current
                                        ? colors.primary
                                        : Colors.white,
                                    fontSize: 15,
                                    fontWeight: current
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                  ),
                                ),
                                if (channel.group.isNotEmpty)
                                  Text(
                                    channel.group,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white38,
                                      fontSize: 12,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (current)
                            Text(
                              tr('正在播放'),
                              style: TextStyle(
                                color: colors.primary,
                                fontSize: 12,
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
