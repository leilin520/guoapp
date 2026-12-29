import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

import '../../app_language.dart';
import '../../header_preferences.dart';
import '../../lan_module_server.dart';
import '../../live_sources.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../theme/motion.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/frosted_header.dart';
import '../widgets/group_card.dart';
import '../widgets/notice_bar.dart';
import '../widgets/page_header.dart';
import '../widgets/search_field.dart';
import '../modules/lan_transfer_dialog.dart';
import '../widgets/local_file_browser.dart';
import '../widgets/status_view.dart';
import 'live_channel_drawer.dart';
import 'live_player_page.dart';

/// IPTV 页（我的 → 模块 → IPTV）：导入 m3u/txt 直播源
/// （本地文件多选或订阅地址），图册/列表浏览、搜索频道，
/// 添加/刷新/删除直播源都在这里；点频道进横屏直播播放器。
/// 底栏直播按钮不再进本页，直接续播上次频道（见
/// [openLivePlayer]），无直播源时引导来这里添加。
class LivePage extends StatefulWidget {
  const LivePage({super.key, required this.store, this.embedded = false});
  final LocalStore store;

  /// 嵌在模块页 IPTV 标签内：不带自己的标题栏，搜索框与
  /// 图册/添加/管理按钮同一行排在内容顶部（搜索框占剩余宽度）。
  final bool embedded;

  @override
  State<LivePage> createState() => _LivePageState();
}

PlaybackHandle _liveHandleFor(
  BuildContext context,
  LocalStore store,
  LiveSource source,
  LiveChannel channel,
) {
  final scope = AppScope.of(context);
  return PlaybackHandle(
    repository: scope.repository,
    store: store,
    detail: liveChannelDetail(source: source, channel: channel),
    index: 0,
    preopen: false,
    television: scope.television,
  );
}

/// 全部订阅源的解析缓存：抽屉左栏要列多条源，进播放器时
/// 不预解析（大列表挡入场），抽屉首次打开才懒加载，
/// 之后切台共用同一份。
class _LiveCatalog {
  Future<List<LiveSwitchSource>>? future;
}

Future<List<LiveSwitchSource>> _loadLiveCatalog(
  LocalStore store,
  LiveSwitchSource known,
) async {
  final liveStore = LiveSourceStore(store.files.root, store.profile.id);
  final sources = await liveStore.load();
  final entries = <LiveSwitchSource>[];
  for (final source in sources) {
    if (source.id == known.source.id) {
      entries.add(known);
      continue;
    }
    final text = await liveStore.readText(source.id);
    if (text == null) continue;
    final playlist = await compute(parseLivePlaylistEntry, (text, source.url));
    if (playlist.isEmpty) continue;
    entries.add(LiveSwitchSource(source: source, playlist: playlist));
  }
  if (!entries.any((entry) => entry.source.id == known.source.id)) {
    entries.insert(0, known);
  }
  return entries;
}

/// 播放页频道抽屉的切台上下文：切台时以新 handle pushReplacement
/// 新的横屏直播播放器，并带上更新后的上下文（可连续切台，
/// 可跨订阅源切台）。
LiveChannelSwitch _liveSwitchFor(
  LocalStore store,
  LiveSwitchSource entry,
  LiveChannel channel,
  _LiveCatalog catalog,
) => LiveChannelSwitch(
  sources: [entry],
  currentSourceId: entry.source.id,
  channel: channel,
  loadSources: () =>
      catalog.future ??= _loadLiveCatalog(store, entry),
  onSwitch: (context, nextEntry, next) {
    AppScope.of(context).backgroundPlayback?.stop();
    // handle 在 builder 外建好：路由重建时不能重复创建播放会话。
    final handle = _liveHandleFor(context, store, nextEntry.source, next);
    final liveSwitch = _liveSwitchFor(store, nextEntry, next, catalog);
    unawaited(
      LiveSourceStore(store.files.root, store.profile.id).saveLastChannel(
        LiveLastChannel(
          sourceId: nextEntry.source.id,
          group: next.group,
          name: next.name,
          url: next.urls.first,
        ),
      ),
    );
    Navigator.of(context, rootNavigator: true).pushReplacement(
      LivePlaybackRoute(
        builder: (_) =>
            LivePlayerPage(store: store, handle: handle, liveSwitch: liveSwitch),
      ),
    );
  },
);

/// 进横屏直播播放器播 [channel]（左滑三栏选台抽屉保留）。
void playLiveChannel(
  BuildContext context, {
  required LocalStore store,
  required LiveSource source,
  required LivePlaylist playlist,
  required LiveChannel channel,
}) {
  if (channel.urls.isEmpty) return;
  AppScope.of(context).backgroundPlayback?.stop();
  final handle = _liveHandleFor(context, store, source, channel);
  final liveSwitch = _liveSwitchFor(
    store,
    LiveSwitchSource(source: source, playlist: playlist),
    channel,
    _LiveCatalog(),
  );
  unawaited(
    LiveSourceStore(store.files.root, store.profile.id).saveLastChannel(
      LiveLastChannel(
        sourceId: source.id,
        group: channel.group,
        name: channel.name,
        url: channel.urls.first,
      ),
    ),
  );
  Navigator.of(context, rootNavigator: true).push(
    LivePlaybackRoute(
      builder: (_) =>
          LivePlayerPage(store: store, handle: handle, liveSwitch: liveSwitch),
    ),
  );
}

/// 底栏直播按钮：直接进横屏直播播放器续播上次频道（没有
/// 记录或频道已不在列表时播第一个源的第一个频道）；无直播
/// 源/无可用频道时弹引导，去「我的 → 模块 → IPTV」添加。
Future<void> openLivePlayer(
  BuildContext context, {
  required LocalStore store,
  required VoidCallback onAddSource,
}) async {
  final liveStore = LiveSourceStore(store.files.root, store.profile.id);
  final sources = await liveStore.load();
  if (!context.mounted) return;
  if (sources.isNotEmpty) {
    final last = await liveStore.loadLastChannel();
    if (!context.mounted) return;
    final ordered = [
      for (final source in sources)
        if (source.id == last?.sourceId) source,
      for (final source in sources)
        if (source.id != last?.sourceId) source,
    ];
    for (final source in ordered) {
      final text = await liveStore.readText(source.id);
      if (!context.mounted) return;
      if (text == null) continue;
      // 大列表解析放后台 isolate，避免点底栏卡界面。
      final playlist = await compute(parseLivePlaylistEntry, (text, source.url));
      if (!context.mounted) return;
      if (playlist.isEmpty) continue;
      var channel = playlist.channels.first;
      if (last != null && source.id == last.sourceId) {
        for (final candidate in playlist.channels) {
          if (candidate.name == last.name &&
              candidate.urls.isNotEmpty &&
              candidate.urls.first == last.url) {
            channel = candidate;
            break;
          }
        }
      }
      playLiveChannel(
        context,
        store: store,
        source: source,
        playlist: playlist,
        channel: channel,
      );
      return;
    }
  }
  if (!context.mounted) return;
  final goAdd = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(tr('还没有直播源')),
      content: Text(
        tr('在「我的 → 模块 → IPTV」里导入 m3u / txt 直播源文件，或输入订阅地址，即可在这里看直播。'),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr('去添加')),
          ),
        ),
      ],
    ),
  );
  if (goAdd == true && context.mounted) onAddSource();
}

class _LivePageState extends State<LivePage> {
  final _query = TextEditingController();
  Timer? _debounce;
  List<LiveSource> _sources = const [];
  String _selectedId = '';
  LivePlaylist? _playlist;
  String? _group;
  var _appliedQuery = '';
  var _loading = true;
  var _busy = false;
  var _ticket = 0;
  String _profileId = '';

  /// 频道图册（网格）/ 列表视图，持久化在 LocalStore.liveGridView。
  var _gridView = false;

  // 频道过滤缓存：3 万级列表不在每次 build 时重扫。
  LivePlaylist? _filterPlaylist;
  String? _filterGroup;
  var _filterQuery = '';
  List<LiveChannel> _filtered = const [];

  LocalStore get _store => widget.store;

  LiveSourceStore get _liveStore =>
      LiveSourceStore(_store.files.root, _store.profile.id);

  LiveSource? get _selected {
    for (final source in _sources) {
      if (source.id == _selectedId) return source;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _gridView = _store.liveGridView;
    _profileId = _store.profile.id;
    _store.addListener(_storeChanged);
    unawaited(_reload());
  }

  @override
  void dispose() {
    _store.removeListener(_storeChanged);
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _storeChanged() {
    // 切换用户后直播源按用户隔离，重新读取。
    if (_store.profile.id == _profileId) return;
    _profileId = _store.profile.id;
    _selectedId = '';
    _group = null;
    unawaited(_reload());
  }

  Future<void> _reload({String? selectId, LivePlaylist? playlist}) async {
    final ticket = ++_ticket;
    if (!_loading) setState(() => _loading = true);
    final sources = await _liveStore.load();
    if (!mounted || ticket != _ticket) return;
    var selected = selectId ?? _selectedId;
    if (!sources.any((source) => source.id == selected)) {
      selected = sources.isEmpty ? '' : sources.first.id;
    }
    setState(() {
      _sources = sources;
      _selectedId = selected;
      if (selectId != null) _group = null;
    });
    if (playlist != null && selected == selectId) {
      // 导入/刷新刚解析过，不重复读文件解析大列表。
      setState(() {
        _playlist = playlist;
        _loading = false;
      });
      return;
    }
    await _loadPlaylist(ticket);
  }

  Future<void> _loadPlaylist(int ticket) async {
    final source = _selected;
    if (source == null) {
      if (mounted && ticket == _ticket) {
        setState(() {
          _playlist = null;
          _loading = false;
        });
      }
      return;
    }
    final text = await _liveStore.readText(source.id);
    if (!mounted || ticket != _ticket) return;
    if (text == null) {
      setState(() {
        _playlist = LivePlaylist(const []);
        _loading = false;
      });
      return;
    }
    // 大列表（数万频道）解析放后台 isolate，避免卡界面。
    final playlist = await compute(parseLivePlaylistEntry, (text, source.url));
    if (!mounted || ticket != _ticket) return;
    setState(() {
      _playlist = playlist;
      _loading = false;
      if (_group != null &&
          !playlist.groups.any((group) => group.name == _group)) {
        _group = null;
      }
    });
  }

  void _selectSource(String id) {
    if (id == _selectedId) return;
    setState(() {
      _selectedId = id;
      _group = null;
      _loading = true;
    });
    unawaited(_loadPlaylist(++_ticket));
  }

  List<LiveChannel> _visibleChannels() {
    final playlist = _playlist;
    if (playlist == null) return const [];
    if (identical(_filterPlaylist, playlist) &&
        _filterGroup == _group &&
        _filterQuery == _appliedQuery) {
      return _filtered;
    }
    final base = _group == null
        ? playlist.channels
        : playlist.groups
              .where((group) => group.name == _group)
              .expand((group) => group.channels)
              .toList();
    final query = _appliedQuery;
    _filtered = query.isEmpty
        ? base
        : [
            for (final channel in base)
              if (channel.searchText.contains(query)) channel,
          ];
    _filterPlaylist = playlist;
    _filterGroup = _group;
    _filterQuery = query;
    return _filtered;
  }

  void _notice(String message, {NoticeKind kind = NoticeKind.info}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(noticeBar(message, kind: kind));
  }

  void _toggleGridView() {
    setState(() => _gridView = !_gridView);
    unawaited(_store.setLiveGridView(_gridView));
  }

  void _play(LiveChannel channel) {
    final source = _selected;
    final playlist = _playlist;
    if (source == null || playlist == null) return;
    playLiveChannel(
      context,
      store: _store,
      source: source,
      playlist: playlist,
      channel: channel,
    );
  }

  Future<void> _showAddMenu() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      sheetAnimationStyle: Motion.of(context, Motion.short) == Duration.zero
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: Motion.short,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic,
            ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              autofocus: true,
              leading: const Icon(Icons.folder_open_rounded),
              title: Text(tr('从本地文件导入')),
              subtitle: Text(tr('可多选 m3u / txt 直播源文件（电视用内置文件浏览）')),
              onTap: () => Navigator.pop(context, 'file'),
            ),
            ListTile(
              leading: const Icon(Icons.wifi_rounded),
              title: Text(tr('局域网上传')),
              subtitle: Text(tr('电视没有文件管理器时，用手机/电脑扫码上传 m3u / txt 或发送订阅地址')),
              onTap: () => Navigator.pop(context, 'lan'),
            ),
            ListTile(
              leading: const Icon(Icons.link_rounded),
              title: Text(tr('输入订阅地址')),
              subtitle: Text(tr('m3u / txt 直播源的 http(s) 地址')),
              onTap: () => Navigator.pop(context, 'url'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'file') await _importFiles();
    if (choice == 'lan') await _importLan();
    if (choice == 'url') await _importUrl();
  }

  /// 写入一条源（同名本地文件 / 同地址订阅视为更新），返回保存后的源。
  Future<LiveSource> _saveSource({
    required String name,
    required String url,
    required String text,
    required LivePlaylist playlist,
  }) async {
    final existing = _sources.where(
      (source) =>
          url.isNotEmpty
              ? source.url == url
              : !source.remote && source.name == name,
    );
    final base = existing.isEmpty
        ? LiveSource(id: newLiveSourceId(), name: name, url: url)
        : existing.first;
    final saved = base.copyWith(
      name: name.isEmpty ? base.name : name,
      url: url,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      channelCount: playlist.channelCount,
      groupCount: playlist.groups.length,
    );
    await _liveStore.writeText(saved.id, text);
    final sources = [
      for (final source in _sources)
        if (source.id == saved.id) saved else source,
      if (!_sources.any((source) => source.id == saved.id)) saved,
    ];
    await _liveStore.saveAll(sources);
    if (mounted) setState(() => _sources = sources);
    return saved;
  }

  /// 本地文件导入：电视没有系统文件管理器，直接用内置文件
  /// 浏览（遥控可操作）；手机/平板走系统选择器，设备没有
  /// 文件管理器时也回落到内置浏览，不再只报错。
  Future<void> _importFiles() async {
    if (_busy) return;
    final television =
        AppScope.formFactorOf(context) == FormFactor.television;
    List<({String name, String? path, Future<List<int>> Function() read})>
    files;
    if (television) {
      final picked = await showLocalFileBrowser(
        context,
        title: tr('选择直播源文件'),
        extensions: const ['txt', 'm3u', 'm3u8'],
      );
      if (picked == null || picked.isEmpty || !mounted) return;
      files = [
        for (final pickedPath in picked)
          (
            name: path.basename(pickedPath),
            path: pickedPath,
            read: () => File(pickedPath).readAsBytes(),
          ),
      ];
    } else {
      final List<PlatformFile> picked;
      try {
        picked = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['txt', 'm3u', 'm3u8'],
        );
      } on PlatformException catch (error) {
        if (error.code != 'explorer_not_found') rethrow;
        if (!mounted) return;
        final browsed = await showLocalFileBrowser(
          context,
          title: tr('选择直播源文件'),
          extensions: const ['txt', 'm3u', 'm3u8'],
        );
        if (browsed == null || browsed.isEmpty || !mounted) return;
        await _importLocalPaths(browsed);
        return;
      }
      if (picked.isEmpty || !mounted) return;
      files = [
        for (final file in picked)
          (
            name: file.name,
            path: file.path,
            read: () => file.path != null
                ? File(file.path!).readAsBytes()
                : file.readAsBytes(),
          ),
      ];
    }
    await _importLocalFiles(files);
  }

  Future<void> _importLocalPaths(List<String> paths) => _importLocalFiles([
    for (final pickedPath in paths)
      (
        name: path.basename(pickedPath),
        path: pickedPath,
        read: () => File(pickedPath).readAsBytes(),
      ),
  ]);

  Future<void> _importLocalFiles(
    List<({String name, String? path, Future<List<int>> Function() read})>
    files,
  ) async {
    if (_busy || files.isEmpty) return;
    setState(() => _busy = true);
    var imported = 0;
    var channels = 0;
    String? lastId;
    LivePlaylist? lastPlaylist;
    final failures = <String>[];
    try {
      for (final file in files) {
        try {
          final bytes = await file.read();
          if (bytes.length > livePlaylistMaxBytes) {
            throw LiveSourceException(tr('直播源文件过大，未能导入'));
          }
          final text = decodeLivePlaylistBytes(bytes);
          final playlist = await compute(parseLivePlaylistEntry, (text, ''));
          if (playlist.isEmpty) {
            throw LiveSourceException(tr('没有解析到频道'));
          }
          final name = path.basenameWithoutExtension(file.name).trim();
          final saved = await _saveSource(
            name: name.isEmpty ? tr('直播源') : name,
            url: '',
            text: text,
            playlist: playlist,
          );
          imported++;
          channels += playlist.channelCount;
          lastId = saved.id;
          lastPlaylist = playlist;
        } catch (error) {
          failures.add('${file.name}：$error');
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    if (imported > 0) {
      await _reload(selectId: lastId, playlist: lastPlaylist);
      _notice(
        tr('已导入 {0} 个直播源，共 {1} 个频道', [imported, channels]),
        kind: NoticeKind.success,
      );
      if (lastPlaylist?.truncated == true) {
        _notice(tr('频道过多，仅保留前 {0} 个', [livePlaylistMaxChannels]));
      }
    }
    if (failures.isNotEmpty) {
      _notice(
        tr('{0} 个文件导入失败：{1}', [failures.length, failures.join(tr('；'))]),
        kind: NoticeKind.error,
      );
    }
  }

  /// 局域网上传直播源：扫码后手机/电脑上传 m3u/txt 文件，
  /// 或发送订阅地址（与「输入订阅地址」同一条导入路径）。
  Future<void> _importLan() async {
    if (_busy) return;
    final payload = await showLanTransferDialog(
      context,
      config: const LanTransferConfig(
        extensions: ['txt', 'm3u', 'm3u8'],
        maxBytes: livePlaylistMaxBytes,
        title: '局域网上传直播源',
        hint: '上传 m3u / txt 直播源文件，或发送订阅地址，提交后请在目标设备确认。',
        urlPlaceholder: 'https://…/live.m3u',
      ),
      guide: '用同一局域网下的手机或电脑扫码，或在浏览器打开下方地址，即可上传 m3u / txt 直播源文件或发送订阅地址。',
    );
    if (payload == null || !mounted) return;
    switch (payload) {
      case LanModuleUrl(:final url):
        await _importUrlText(url, '');
      case LanModuleFile(:final path, :final name):
        try {
          await _importLocalFiles([
            (
              name: name.isEmpty ? tr('直播源') : name,
              path: path,
              read: () => File(path).readAsBytes(),
            ),
          ]);
        } finally {
          try {
            await File(path).delete();
          } catch (_) {}
        }
    }
  }

  Future<void> _importUrl() async {
    if (_busy) return;
    final input = await showDialog<({String name, String url})>(
      context: context,
      builder: (_) => const _LiveUrlDialog(),
    );
    if (input == null || input.url.isEmpty || !mounted) return;
    await _importUrlText(input.url, input.name);
  }

  Future<void> _importUrlText(String url, String name) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final text = await fetchLivePlaylist(url);
      final playlist = await compute(parseLivePlaylistEntry, (text, url));
      if (playlist.isEmpty) {
        throw LiveSourceException(tr('没有解析到频道'));
      }
      final saved = await _saveSource(
        name: name.isEmpty ? _nameFromUrl(url) : name,
        url: url,
        text: text,
        playlist: playlist,
      );
      if (!mounted) return;
      await _reload(selectId: saved.id, playlist: playlist);
      _notice(
        tr('已导入「{0}」，共 {1} 个频道', [saved.name, playlist.channelCount]),
        kind: NoticeKind.success,
      );
    } catch (error) {
      _notice('$error', kind: NoticeKind.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _nameFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return tr('直播源');
    final segments = uri.pathSegments.where((part) => part.isNotEmpty);
    if (segments.isNotEmpty) {
      final name = path.basenameWithoutExtension(
        Uri.decodeComponent(segments.last),
      );
      if (name.isNotEmpty) return name;
    }
    return uri.host.isEmpty ? tr('直播源') : uri.host;
  }

  Future<void> _refreshSource(LiveSource source) async {
    if (_busy || !source.remote) return;
    setState(() => _busy = true);
    try {
      final text = await fetchLivePlaylist(source.url, ua: source.ua);
      final playlist = await compute(
        parseLivePlaylistEntry,
        (text, source.url),
      );
      if (playlist.isEmpty) {
        throw LiveSourceException(tr('没有解析到频道'));
      }
      await _saveSource(
        name: source.name,
        url: source.url,
        text: text,
        playlist: playlist,
      );
      if (!mounted) return;
      if (source.id == _selectedId) {
        await _reload(selectId: source.id, playlist: playlist);
      }
      _notice(
        tr('「{0}」已刷新，共 {1} 个频道', [source.name, playlist.channelCount]),
        kind: NoticeKind.success,
      );
    } catch (error) {
      _notice(tr('刷新失败，保留原有频道：{0}', [error]), kind: NoticeKind.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteSource(LiveSource source) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('删除直播源「{0}」？', [source.name])),
        content: Text(tr('该源的 {0} 个频道将一并删除。', [source.channelCount])),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
                foregroundColor: Theme.of(context).colorScheme.onError,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('删除')),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final sources = [
      for (final item in _sources)
        if (item.id != source.id) item,
    ];
    await _liveStore.saveAll(sources);
    await _liveStore.deleteText(source.id);
    if (!mounted) return;
    setState(() => _sources = sources);
    if (source.id == _selectedId) {
      await _reload(
        selectId: sources.isEmpty ? '' : sources.first.id,
      );
    }
    _notice(tr('已删除「{0}」', [source.name]));
  }

  Future<void> _manageSources() async {
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) {
          Future<void> run(Future<void> Function() action) async {
            await action();
            if (context.mounted) setSheetState(() {});
          }

          return AlertDialog(
            title: Text(tr('管理直播源')),
            content: SizedBox(
              width: 520,
              child: _sources.isEmpty
                  ? Text(tr('还没有直播源，先添加一个吧。'))
                  : ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 420),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: _sources.length,
                        itemBuilder: (context, index) {
                          final source = _sources[index];
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(
                              source.remote
                                  ? Icons.link_rounded
                                  : Icons.folder_open_rounded,
                            ),
                            title: Text(
                              source.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              [
                                if (source.remote) source.url else tr('本地文件'),
                                tr('{0} 个频道', [source.channelCount]),
                                if (source.updatedAt > 0)
                                  tr('更新于 {0}', [
                                    _formatTime(source.updatedAt),
                                  ]),
                              ].join(' · '),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (source.remote)
                                  IconButton(
                                    tooltip: tr('刷新'),
                                    icon: const Icon(Icons.refresh_rounded),
                                    onPressed: _busy
                                        ? null
                                        : () => run(
                                            () => _refreshSource(source),
                                          ),
                                  ),
                                IconButton(
                                  tooltip: tr('删除'),
                                  icon: const Icon(
                                    Icons.delete_outline_rounded,
                                  ),
                                  onPressed: _busy
                                      ? null
                                      : () =>
                                            run(() => _deleteSource(source)),
                                ),
                              ],
                            ),
                            onTap: () {
                              _selectSource(source.id);
                              Navigator.pop(context);
                            },
                          );
                        },
                      ),
                    ),
            ),
            actions: [
              FocusRing(
                radius: 20,
                child: TextButton(
                  onPressed: () async {
                    Navigator.pop(context);
                    await _importFiles();
                  },
                  child: Text(tr('本地文件')),
                ),
              ),
              FocusRing(
                radius: 20,
                child: TextButton(
                  onPressed: () async {
                    Navigator.pop(context);
                    await _importLan();
                  },
                  child: Text(tr('局域网上传')),
                ),
              ),
              FocusRing(
                radius: 20,
                child: TextButton(
                  onPressed: () async {
                    Navigator.pop(context);
                    await _importUrl();
                  },
                  child: Text(tr('输入地址')),
                ),
              ),
              FocusRing(
                radius: 20,
                child: FilledButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(tr('完成')),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  String _formatTime(int milliseconds) {
    final time = DateTime.fromMillisecondsSinceEpoch(milliseconds);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.month}-${time.day} ${two(time.hour)}:${two(time.minute)}';
  }

  /// 频道搜索框：模块 IPTV 标签内与图册/添加/管理等按钮同一行
  /// （占剩余宽度），独立直播页排在标题栏下方整行。
  Widget _searchField() => SearchField(
    hint: tr('搜索频道'),
    controller: _query,
    height: 40,
    // 电视 IPTV 胶囊气泡：搜索框全胶囊；手机/平板不变。
    capsule: AppScope.of(context).television,
    letterKeyboard: _store.televisionKeyboard,
    onChanged: (value) {
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 250), () {
        if (mounted) {
          setState(() => _appliedQuery = value.trim().toLowerCase());
        }
      });
    },
    onSubmitted: (value) {
      _debounce?.cancel();
      setState(() => _appliedQuery = value.trim().toLowerCase());
    },
  );

  bool get _television => AppScope.of(context).television;

  /// 电视 IPTV 胶囊气泡芯片形；手机/平板保持原芯片形。
  OutlinedBorder? get _chipShape => _television
      ? StadiumBorder(
          side: BorderSide(
            color: Theme.of(
              context,
            ).colorScheme.outlineVariant.withValues(alpha: 0.55),
          ),
        )
      : null;

  @override
  Widget build(BuildContext context) {
    if (_store.locked || !_store.canBrowse) {
      return const SizedBox.shrink();
    }
    final form = AppScope.formFactorOf(context);
    final inset = switch (form) {
      FormFactor.phone => 16.0,
      FormFactor.television => televisionInset,
      FormFactor.pad || FormFactor.window => 32.0,
    };
    final selected = _selected;
    // 图册/列表切换、添加直播源、源管理（刷新/删除）：
    // IPTV 标签内排在内容顶部工具行，独立页排在标题栏。
    final actions = <Widget>[
      if (selected != null && selected.remote)
        BarButton(
          icon: Icons.refresh_rounded,
          tooltip: tr('刷新直播源'),
          onPressed: _busy ? null : () => _refreshSource(selected),
        ),
      BarButton(
        key: const ValueKey('live-view-toggle'),
        icon: _gridView
            ? Icons.view_list_rounded
            : Icons.grid_view_rounded,
        tooltip: _gridView ? tr('列表') : tr('图册'),
        onPressed: _toggleGridView,
      ),
      BarButton(
        key: const ValueKey('live-add'),
        icon: Icons.add_rounded,
        tooltip: tr('添加直播源'),
        onPressed: _busy ? null : _showAddMenu,
      ),
      BarButton(
        key: const ValueKey('live-manage'),
        icon: Icons.playlist_play_rounded,
        tooltip: tr('管理直播源'),
        onPressed: _busy ? null : _manageSources,
      ),
    ];
    final progress = _busy || _loading
        ? const LinearProgressIndicator(minHeight: 2)
        : const SizedBox(height: 2);
    if (widget.embedded) {
      // 模块 IPTV 页：搜索框与图册/添加/管理（及刷新）按钮同一行，
      // 搜索框 Expanded 占剩余宽度；无直播源时不显示搜索框
      // （同此前），按钮仍靠右。
      return Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 8, inset, 8),
            child: Row(
              children: [
                if (_sources.isNotEmpty) ...[
                  Expanded(child: _searchField()),
                  const SizedBox(width: 8),
                ] else
                  const Spacer(),
                ...actions,
              ],
            ),
          ),
          progress,
          Expanded(child: _body(context, inset)),
        ],
      );
    }
    final header = PageHeader(
      height: form == FormFactor.phone ? 52 : null,
      title: tr('直播'),
      actions: actions,
    );
    final headerPrefs = _store.headerPreferences;
    final frosted =
        form == FormFactor.phone &&
        headerPrefs.style == HeaderStyle.frostedGradient;
    return Scaffold(
      body: SafeArea(
        top: !frosted,
        bottom: false,
        child: Column(
          children: [
            if (frosted)
              FrostedPageHeader(
                topInset: MediaQuery.paddingOf(context).top,
                opacity: headerPrefs.opacity,
                child: header,
              )
            else
              header,
            progress,
            Expanded(child: _body(context, inset)),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context, double inset) {
    if (_sources.isEmpty) {
      if (_loading) {
        return StatusView.loading(title: tr('正在加载直播源'));
      }
      return StatusView(
        icon: Icons.live_tv_outlined,
        title: tr('还没有直播源'),
        message: tr('导入 m3u / txt 直播源文件，或输入订阅地址，即可在这里看直播。'),
        action: tr('添加直播源'),
        onAction: _busy ? null : _showAddMenu,
      );
    }
    final playlist = _playlist;
    final channels = _visibleChannels();
    return Column(
      children: [
        // 嵌入模块 IPTV 标签时搜索框已在顶部按钮行，这里不重复；
        // 独立直播页仍在标题栏下方整行。
        if (!widget.embedded)
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 4, inset, 8),
            child: _searchField(),
          ),
        if (_sources.length > 1) _sourceChips(inset),
        if (playlist != null && playlist.groups.length > 1)
          _groupChips(inset, playlist),
        Expanded(
          child: switch ((playlist, channels.isEmpty)) {
            (null, _) => StatusView.loading(title: tr('正在加载频道')),
            (_, true) when playlist!.isEmpty => StatusView(
              icon: Icons.live_tv_outlined,
              title: tr('该直播源没有频道'),
              message: tr('可以刷新订阅地址，或删除后重新导入。'),
              action: _selected?.remote == true ? tr('刷新') : null,
              onAction: _selected?.remote == true && !_busy
                  ? () => _refreshSource(_selected!)
                  : null,
            ),
            (_, true) => StatusView(
              icon: Icons.search_off_rounded,
              title: tr('没有找到频道'),
              message: tr('换个关键词，或切换到其他分组看看。'),
            ),
            _ when _gridView => GridView.builder(
              // 图册同样只构建可见卡片，固定卡高避免滚动时测高。
              padding: EdgeInsets.fromLTRB(
                inset,
                4,
                inset,
                MediaQuery.paddingOf(context).bottom + 16,
              ),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 180,
                mainAxisExtent: 140,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
              ),
              itemCount: channels.length,
              itemBuilder: (context, index) =>
                  _channelCard(context, channels[index]),
            ),
            _ => ListView.builder(
              // 大列表只构建可见行，固定行高避免滚动时测高。
              itemExtent: 60,
              padding: EdgeInsets.only(
                bottom: MediaQuery.paddingOf(context).bottom + 16,
              ),
              itemCount: channels.length,
              itemBuilder: (context, index) =>
                  _channelTile(context, channels[index], inset),
            ),
          },
        ),
      ],
    );
  }

  Widget _sourceChips(double inset) => SizedBox(
    height: 44,
    child: ListView.builder(
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
      itemCount: _sources.length,
      itemBuilder: (context, index) {
        final source = _sources[index];
        return Padding(
          padding: const EdgeInsets.only(right: 8),
          child: FocusRing(
            radius: _television ? 999 : 8,
            child: ChoiceChip(
              shape: _chipShape,
              key: ValueKey('live-source-${source.id}'),
              label: Text(source.name),
              showCheckmark: false,
              selected: source.id == _selectedId,
              onSelected: (_) => _selectSource(source.id),
            ),
          ),
        );
      },
    ),
  );

  Widget _groupChips(double inset, LivePlaylist playlist) => SizedBox(
    height: 44,
    child: ListView.builder(
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
      itemCount: playlist.groups.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FocusRing(
              radius: _television ? 999 : 8,
              child: ChoiceChip(
                shape: _chipShape,
                key: const ValueKey('live-group-all'),
                label: Text(tr('全部 {0}', [playlist.channelCount])),
                showCheckmark: false,
                selected: _group == null,
                onSelected: (_) => setState(() => _group = null),
              ),
            ),
          );
        }
        final group = playlist.groups[index - 1];
        final label = group.name.isEmpty ? tr('未分组') : group.name;
        return Padding(
          padding: const EdgeInsets.only(right: 8),
          child: FocusRing(
            radius: _television ? 999 : 8,
            child: ChoiceChip(
              shape: _chipShape,
              // key 用原始分组名：未分组（空名）与真名为「未分组」的
              // 分组显示相同，用 label 会撞 key。
              key: ValueKey('live-group-${group.name}'),
              label: Text('$label ${group.channels.length}'),
              showCheckmark: false,
              selected: _group == group.name,
              onSelected: (_) => setState(() => _group = group.name),
            ),
          ),
        );
      },
    ),
  );

  Widget _channelTile(BuildContext context, LiveChannel channel, double inset) {
    final colors = Theme.of(context).colorScheme;
    final group = channel.group.isEmpty ? tr('未分组') : channel.group;
    final television = _television;
    final tile = ListTile(
      dense: television,
      minVerticalPadding: television ? 2 : null,
      // 电视 IPTV 胶囊气泡行；手机/平板原整行列表不变。
      shape: television
          ? StadiumBorder(
              side: BorderSide(
                color: colors.outlineVariant.withValues(alpha: 0.55),
              ),
            )
          : null,
      tileColor: television
          ? glassSurface(
              context,
              colors.surfaceContainer.withValues(alpha: 0.72),
              alpha: 0.62,
            )
          : null,
      contentPadding: EdgeInsets.symmetric(
        horizontal: television ? 20 : inset,
      ),
      leading: SizedBox.square(
        dimension: 40,
        child: channel.logo.isEmpty
            ? Icon(Icons.live_tv_outlined, color: colors.onSurfaceVariant)
            : ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.network(
                  channel.logo,
                  fit: BoxFit.contain,
                  cacheWidth: 80,
                  errorBuilder: (_, _, _) => Icon(
                    Icons.live_tv_outlined,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
      ),
      title: Text(channel.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        channel.urls.length > 1
            ? tr('{0} · {1} 条线路', [group, channel.urls.length])
            : group,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Icon(
        Icons.play_circle_outline_rounded,
        color: colors.onSurfaceVariant,
      ),
      onTap: () => _play(channel),
    );
    if (!television) return tile;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: inset, vertical: 3),
      child: tile,
    );
  }

  Widget _channelCard(BuildContext context, LiveChannel channel) {
    final colors = Theme.of(context).colorScheme;
    final group = channel.group.isEmpty ? tr('未分组') : channel.group;
    final placeholder = Icon(
      Icons.live_tv_outlined,
      color: colors.onSurfaceVariant,
      size: 36,
    );
    final television = _television;
    final radius = television ? 28.0 : 14.0;
    return FocusRing(
      radius: radius,
      child: Material(
        color: television
            ? glassSurface(
                context,
                colors.surfaceContainer.withValues(alpha: 0.72),
                alpha: 0.62,
              )
            : colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: television
              ? BorderSide(
                  color: colors.outlineVariant.withValues(alpha: 0.55),
                )
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _play(channel),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Center(
                    child: channel.logo.isEmpty
                        ? placeholder
                        : Image.network(
                            channel.logo,
                            fit: BoxFit.contain,
                            cacheWidth: 160,
                            errorBuilder: (_, _, _) => placeholder,
                          ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  channel.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  channel.urls.length > 1
                      ? tr('{0} · {1} 条线路', [group, channel.urls.length])
                      : group,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LiveUrlDialog extends StatefulWidget {
  const _LiveUrlDialog();

  @override
  State<_LiveUrlDialog> createState() => _LiveUrlDialogState();
}

class _LiveUrlDialogState extends State<_LiveUrlDialog> {
  final _name = TextEditingController();
  final _url = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _url.text.trim();
    if (url.isEmpty) return;
    Navigator.pop(context, (name: _name.text.trim(), url: url));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('输入订阅地址')),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        FormTextField(
          controller: _name,
          decoration: InputDecoration(
            labelText: tr('名称（可选）'),
            hintText: tr('不填则按地址生成'),
          ),
        ),
        FormTextField(
          controller: _url,
          autofocus: true,
          url: true,
          decoration: const InputDecoration(
            hintText: 'https://…/live.m3u',
          ),
          onSubmitted: (_) => _submit(),
        ),
      ],
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('导入'))),
      ),
    ],
  );
}
