import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';
import 'diary_service.dart';
import 'dock_preferences.dart';
import 'download_preferences.dart';
import 'drama_skip_range.dart';
import 'follow_state.dart';
import 'header_preferences.dart';
import 'local_files.dart';
import 'local_profiles.dart';
import 'local_snapshot.dart';
import 'models.dart';
import 'page_animation.dart';
import 'playback_preferences.dart';
import 'theme_color.dart';
import 'webdav_sync_data.dart';

enum SyncChange { deferred, progress, edit }

const _usersFile = LocalFiles.marker;
const _settingsFile = 'settings.json';
const _displayModes = {'auto', 'television', 'phone', 'pad', 'window'};
const _themeModes = {'light', 'dark', 'system'};
const _languages = {'system', 'zh', 'en'};
Map<String, String> get coverBlurLaunchModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
Map<String, String> get incognitoBrowseModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
const _movedFlags = {
  'followSystemColor': 'followSystemColor',
  'checkUpdates': 'checkUpdates',
  'shareUsage': 'shareUsage',
  'autoExport': 'exportAfterDownload',
  'deleteAfterAutoExport': 'deleteAfterAutoExport',
  'deleteAfterManualExport': 'deleteAfterManualExport',
  'televisionKeyboard': 'televisionKeyboard',
};
const _movedTexts = {'themeColor', 'ignoredUpdate'};
const _backupFlagDefaults = {
  'followSystemColor': true,
  'televisionKeyboard': false,
  'exploreBanner': true,
  'pureBlack': false,
  'translateContent': false,
  'blurCoversButton': true,
  'blurAllCovers': true,
  'checkUpdates': false,
  'exportAfterDownload': false,
  'deleteAfterAutoExport': false,
  'deleteAfterManualExport': false,
  'shareUsage': false,
  'youthMode': false,
  // 电视「强制清除缓存」：退出应用时清封面/目录/系统缓存，
  // 保留源、收藏、历史、下载与设置。进备份（旧备份无此键
  // 时导入保留本机当前值，新备份导入旧版时未知键被忽略）。
  'forceClearCacheOnExit': false,
};
/// 普通备份（记录+设置+模块清单）大小上限。
const backupMaxBytes = 8 * 1024 * 1024;

/// 全量备份（含模块本体 base64 包与背景图）大小上限：
/// 模块包解码后总计 ≤24 MiB、背景图 ≤8 MiB，base64 膨胀
/// 后加记录仍在此限内。局域网恢复与文件选择共用此上限。
const fullBackupMaxBytes = 48 * 1024 * 1024;
const _backupModulePackageMaxBytes = 8 * 1024 * 1024;
const _backupModulePackagesTotalBytes = 24 * 1024 * 1024;
const _backupBackgroundMaxBytes = 8 * 1024 * 1024;

/// 全量备份里直播源播放列表文本的总字节上限（全部用户
/// 合计）。单条订阅列表本机上限 32 MiB，无 cap 塞进
/// 48 MiB 包会挤掉模块本体；超限的源只带元数据并记
/// warnings，远程源恢复后刷新即可，本地源需重新导入。
const _backupLiveTextTotalBytes = 8 * 1024 * 1024;

/// 备份内背景图文件名：只允许根目录下的安全图片名，
/// 拒绝路径分隔与 `..`，恢复落盘时不会写出存储根目录。
final _backupBackgroundName = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9._-]*\.(jpg|jpeg|png|webp|gif|bmp|heic|heif|tif|tiff|avif)$',
  caseSensitive: false,
);

bool _validBackupBackgroundName(Object? name) =>
    name is String &&
    name.length <= 120 &&
    !name.contains('..') &&
    _backupBackgroundName.hasMatch(name);

String get _blocked => tr('本地用户配置损坏，已锁定访问。原始记录已保留，请重新读取或从备份恢复。');
String get _unreadable =>
    tr('读写本地记录时系统报错，已锁定访问，原有记录已保留。请稍后重新读取；反复出现时请查看日记里的报错内容。');

String _userFile(String id, String name) => 'users/$id/$name.json';

List<Object?> _list(Object? value) => value is List ? value : const [];
Map<String, Object?> _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : {};
Iterable<Map<String, dynamic>> _rows(Object? value) =>
    _list(value).whereType<Map>().map(Map<String, dynamic>.from);

bool _sameDrama(Drama a, Drama b) =>
    identical(a, b) ||
    a.id == b.id &&
        a.source == b.source &&
        a.sourceId == b.sourceId &&
        a.title == b.title &&
        a.description == b.description &&
        a.cover == b.cover &&
        a.episodes == b.episodes &&
        a.category == b.category &&
        a.vipStatus == b.vipStatus &&
        a.heat == b.heat &&
        a.views == b.views &&
        a.onlineDate == b.onlineDate &&
        a.score == b.score &&
        a.releaseStatus == b.releaseStatus &&
        a.badge == b.badge &&
        listEquals(a.tags, b.tags);

bool _sameSeriesSeasonNotice(SeriesSeasonNotice a, SeriesSeasonNotice b) =>
    identical(a, b) ||
    a.id == b.id &&
        a.title == b.title &&
        a.season == b.season &&
        a.unit == b.unit &&
        a.read == b.read;

bool _sameSeriesSeasons(
  Map<String, SeriesSeasonNotice> a,
  Map<String, SeriesSeasonNotice> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || !_sameSeriesSeasonNotice(entry.value, other)) {
      return false;
    }
  }
  return true;
}

bool _sameFollowState(FollowState a, FollowState b) =>
    identical(a, b) ||
    a.knownEpisodes == b.knownEpisodes &&
        a.readEpisodes == b.readEpisodes &&
        a.seasonsSeeded == b.seasonsSeeded &&
        a.seasonsCataloged == b.seasonsCataloged &&
        _sameSeriesSeasons(a.seriesSeasons, b.seriesSeasons) &&
        sameSeriesCatalog(a.seriesCatalog, b.seriesCatalog);

/// 书架条目（漫画/图集）：封面/标题/源随 [drama] 落盘，
/// [episode]/[page] 为阅读进度（话号 + 页码，0 表示未读），
/// 阅读器保存进度时同步更新，清空观看记录不丢书架进度。
class BookshelfEntry {
  const BookshelfEntry({
    required this.drama,
    required this.addedAt,
    required this.updatedAt,
    this.episode = 0,
    this.page = 0,
  });
  final Drama drama;
  final DateTime addedAt;

  /// 加入或最近阅读时间，书架按此倒序（刚读的在最前）。
  final DateTime updatedAt;
  final int episode;
  final int page;
  bool get started => episode > 0;

  BookshelfEntry copyWith({
    Drama? drama,
    DateTime? updatedAt,
    int? episode,
    int? page,
  }) => BookshelfEntry(
    drama: drama ?? this.drama,
    addedAt: addedAt,
    updatedAt: updatedAt ?? this.updatedAt,
    episode: episode ?? this.episode,
    page: page ?? this.page,
  );

  Map<String, dynamic> toJson() => {
    'drama': drama.toJson(),
    'addedAt': addedAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'episode': episode,
    'page': page,
  };

  factory BookshelfEntry.fromJson(Map<String, dynamic> json) {
    final updatedAt =
        DateTime.tryParse(json['updatedAt'].toString()) ?? DateTime(2000);
    return BookshelfEntry(
      drama: Drama.fromJson(Map<String, dynamic>.from(json['drama'] as Map)),
      addedAt: DateTime.tryParse(json['addedAt'].toString()) ?? updatedAt,
      updatedAt: updatedAt,
      episode: intValue(json['episode']),
      page: intValue(json['page']),
    );
  }
}

class _SignalNotifier extends ChangeNotifier {
  void emit() => notifyListeners();
}

class LocalStore extends ChangeNotifier {
  LocalStore._(this.preferences, this.files, this._pinHasher);

  static Future<LocalStore> open(
    SharedPreferences preferences,
    LocalFiles files, {
    Future<String> Function(String, String)? pinHasher,
  }) async {
    final store = LocalStore._(preferences, files, pinHasher ?? hashProfilePin);
    await store._initialize();
    return store;
  }

  final SharedPreferences preferences;
  final LocalFiles files;
  final Future<String> Function(String pin, String salt) _pinHasher;
  final _appConfig = _SignalNotifier();
  Object? _appConfigKey;
  final Map<String, WatchEntry> _history = {};
  Map<String, Drama> _favorites = {};
  Map<String, BookshelfEntry> _bookshelf = {};
  Map<String, FollowState> _followStates = {};
  Map<String, FollowCheck> _followChecks = {};
  SyncMeta _syncMeta = const SyncMeta();
  final List<void Function(SyncChange change)> _syncListeners = [];
  Map<String, Object?> _settings = {};
  Map<String, Object?> _userSettings = {};
  Future<void> _writes = Future<void>.value();
  List<LocalProfile> _profiles = [];
  String _current = 'default';
  bool? _forceLogin;
  bool _locked = false;
  bool _disposed = false;
  bool _erased = false;
  String? _configurationError;
  String? _incognitoSource;
  String? _lastNonAdultSource;
  int _epoch = 0;
  int _failures = 0;
  DateTime _retryAfter = DateTime(2000);
  List<WatchEntry>? _cachedHistory;
  List<Drama>? _cachedFavorites;
  List<BookshelfEntry>? _cachedBookshelf;
  PlaybackPreferences? _cachedPlayback;
  DownloadPreferences? _cachedDownload;
  DockPreferences? _cachedDock;
  HeaderPreferences? _cachedHeader;
  LocalProfile? _cachedProfile;
  List<SourceSite>? _cachedSources;
  List<SourceSite>? _cachedSourceValues;

  Listenable get appConfig => _appConfig;

  var _libraryRevision = 0;
  int get libraryRevision => _libraryRevision;

  void _invalidateCaches() {
    _libraryRevision++;
    _cachedHistory = null;
    _cachedFavorites = null;
    _cachedBookshelf = null;
    _cachedPlayback = null;
    _cachedDownload = null;
    _cachedDock = null;
    _cachedHeader = null;
    _cachedProfile = null;
    _cachedSources = null;
    _cachedSourceValues = null;
  }

  Object _appConfigSignature() => (
    locked,
    _epoch,
    acceptedTerms,
    language,
    displayMode,
    themeMode,
    followSystemColor,
    themeColor,
    pureBlack,
    translateContent,
    blurCoversButton,
    blurCoversLaunch,
    blurAllCovers,
    youthMode,
    incognitoBrowse,
    canBrowse,
    sideBarExpanded,
    desktopSidebar,
    pageAnimation,
    dockPreferences,
    headerPreferences,
    backgroundImage,
    backgroundOpacity,
    source,
    SourceSite.values,
  );

  Future<void> _initialize() async {
    try {
      await _load();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _invalidateCaches();
    _appConfigKey = _appConfigSignature();
  }

  /// 恢复备份时直播源暂存在存储根外（`<root>.live-<用户>`）；
  /// 中途崩溃/断电会留下孤儿暂存，下次加载时挪回原位
  /// （原位已有直播源说明恢复已完成，暂存是旧副本，删掉）。
  Future<void> _recoverLiveStashes() async {
    try {
      final rootPath = files.root.path.replaceAll(RegExp(r'[/\\]+$'), '');
      final base = rootPath.split(RegExp(r'[/\\]')).last;
      final prefix = '$base.live-';
      await for (final entity in files.root.parent.list()) {
        if (entity is! Directory) continue;
        final name = entity.path.split(RegExp(r'[/\\]')).last;
        if (!name.startsWith(prefix)) continue;
        final id = name.substring(prefix.length);
        if (!RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id)) continue;
        try {
          final dir = _liveDirectory(id);
          if (await dir.exists()) {
            await entity.delete(recursive: true);
          } else {
            await dir.parent.create(recursive: true);
            await entity.rename(dir.path);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _load() async {
    try {
      if (!await files.exists()) await _migrate();
      await _recoverLiveStashes();
    } on FileSystemException {
      rethrow;
    } catch (_) {
      _block(_blocked);
      return;
    }
    final loaded = await Future.wait<Object?>([
      _readMap(_settingsFile),
      files.read(_usersFile),
    ]);
    _settings = loaded[0] as Map<String, Object?>;
    _syncRestrictedOverrides();
    final users = loaded[1];
    SourceSite.arrange(sourceOrder);
    try {
      if (users is! Map) throw FormatException(tr('用户配置无效'));
      _profiles = _readProfiles(users['profiles']);
      _current = users['active'] is String
          ? users['active'] as String
          : 'default';
      _forceLogin = users['forceLogin'] is bool
          ? users['forceLogin'] as bool
          : null;
    } on FileSystemException {
      rethrow;
    } catch (_) {
      _block(_blocked);
      return;
    }
    if (!_profiles.any((profile) => profile.id == _current)) {
      _current = _profiles.firstWhere((profile) => profile.admin).id;
    }
    _configurationError = null;
    _locked =
        (forceLogin && profile.protected) ||
        (_forceLogin == true && _profiles.length > 1);
    await _loadUser();
  }

  Future<void> _migrate() async {
    final snapshot = LocalSnapshot(preferences);
    String? text(String key) => snapshot.getString(key);
    T decoded<T>(String? raw, T fallback) {
      try {
        final value = raw == null ? null : jsonDecode(raw);
        return value is T ? value : fallback;
      } catch (_) {
        return fallback;
      }
    }

    String key(String name, String id) =>
        id == 'default' ? name : 'profile.$id.$name';
    final rawProfiles = text('profiles');
    if (rawProfiles == null &&
        (text('activeProfile') != null ||
            snapshot.values.keys.any((key) => key.startsWith('profile.')))) {
      throw FormatException(tr('已有用户配置缺失'));
    }
    final profiles = rawProfiles == null
        ? [LocalProfile(id: 'default', name: tr('管理员'), admin: true)]
        : _readProfiles(jsonDecode(rawProfiles));
    final contents = <String, Object?>{
      _settingsFile: {
        'displayMode': ?text('displayMode'),
        'themeMode': ?text('themeMode'),
        'sourceSwitches': decoded<Map>(text('sourceSwitches'), {}),
        'exportAfterDownload': ?snapshot.getBool('autoExport'),
        for (final entry in _movedFlags.entries)
          if (preferences.get(entry.key) case final bool value)
            entry.value: value,
        for (final name in _movedTexts)
          if (preferences.get(name) case final String value) name: value,
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': text('activeProfile') ?? 'default',
        'forceLogin': ?snapshot.getBool('forceLogin'),
      },
    };
    for (final profile in profiles) {
      final id = profile.id;
      final checks = preferences.get('followChecks.$id');
      contents.addAll({
        _userFile(id, 'history'): readJsonList(text(key('history', id))),
        _userFile(id, 'favorites'): {
          'favorites': readJsonList(text(key('favorites', id))),
          'followStates': decoded<Map>(text(key('followStates', id)), {}),
        },
        _userFile(id, 'followChecks'): decoded<Map>(
          checks is String ? checks : null,
          {},
        ),
        _userFile(id, 'settings'): {
          'source': ?text(key('source', id)),
          'playback': decoded<Map>(text(key('playback', id)), {}),
          'downloadPreferences': decoded<Map>(
            text(key('downloadPreferences', id)),
            {},
          ),
          'recentSearches': decoded<List>(text(key('recentSearches', id)), []),
        },
      });
    }
    await files.replaceAll(contents);
    await _removeLegacy();
  }

  Future<void> _removeLegacy() async {
    for (final key in preferences.getKeys().toList()) {
      if (LocalSnapshot.legacy(key) ||
          _movedFlags.containsKey(key) ||
          _movedTexts.contains(key)) {
        await preferences.remove(key);
      }
    }
  }

  Future<Object?> _readFile(String name) async {
    try {
      return await files.read(name);
    } on FormatException {
      DiaryService.add('[存储] $name 内容无法解析，已改名保留，按空记录继续');
      await files.quarantine(name).catchError((Object _) {});
      return null;
    }
  }

  Future<Map<String, Object?>> _readMap(String name) async =>
      _map(await _readFile(name));

  Future<({List<Object?> favorites, Map<String, Object?> states})>
  _readFavorites(String id) async {
    final data = await _readFile(_userFile(id, 'favorites'));
    if (data is Map) {
      return (
        favorites: _list(data['favorites']),
        states: _map(data['followStates']),
      );
    }
    return (
      favorites: _list(data),
      states: await _readMap(_userFile(id, 'followStates')),
    );
  }

  Future<void> _loadUser() async {
    _history.clear();
    _favorites.clear();
    _bookshelf = {};
    _followStates.clear();
    _followChecks = {};
    _syncMeta = const SyncMeta();
    _userSettings = {};
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _invalidateCaches();
    if (_configurationError != null) return;
    final id = _current;
    final loaded = await Future.wait<Object?>([
      _readMap(_userFile(id, 'settings')),
      _readFile(_userFile(id, 'history')),
      _readFavorites(id),
      _readFile(_userFile(id, 'bookshelf')),
      _readFile(_userFile(id, 'followChecks')),
      _readFile(_userFile(id, 'syncMeta')),
    ]);
    final userSettings = loaded[0] as Map<String, Object?>;
    final rawHistory = loaded[1];
    final collection =
        loaded[2] as ({List<Object?> favorites, Map<String, Object?> states});
    final rawBookshelf = loaded[3];
    final rawChecks = loaded[4];
    final rawSyncMeta = loaded[5];
    _userSettings = userSettings;
    final savedSource = _userSettings['source'];
    if (savedSource is String &&
        allowsSource(savedSource) &&
        !SourceSite.isAdult(savedSource)) {
      _lastNonAdultSource = savedSource;
    }
    for (final row in _rows(rawHistory)) {
      try {
        final entry = WatchEntry.fromJson(row);
        _history[entry.drama.id] = entry;
      } catch (_) {}
    }
    for (final row in _rows(collection.favorites)) {
      try {
        final drama = Drama.fromJson(row);
        _favorites[drama.id] = drama;
      } catch (_) {}
    }
    for (final row in _rows(rawBookshelf)) {
      try {
        final entry = BookshelfEntry.fromJson(row);
        if (entry.drama.id.isNotEmpty) _bookshelf[entry.drama.id] = entry;
      } catch (_) {}
    }
    for (final drama in _favorites.values) {
      try {
        _followStates[drama.id] = FollowState.fromJson(
          Map<String, dynamic>.from(collection.states[drama.id] as Map),
        );
      } catch (_) {
        _followStates[drama.id] = FollowState.initial(drama);
      }
    }
    final checks = _map(rawChecks);
    for (final entry in checks.entries) {
      try {
        _followChecks[entry.key] = FollowCheck.fromJson(entry.value);
      } catch (_) {}
    }
    try {
      _syncMeta = SyncMeta.fromJson(rawSyncMeta);
    } catch (_) {
      _syncMeta = const SyncMeta();
    }
    _invalidateCaches();
  }

  static List<LocalProfile> _readProfiles(dynamic records) {
    final profiles = (records as List)
        .map(
          (row) => LocalProfile.fromJson(Map<String, dynamic>.from(row as Map)),
        )
        .toList();
    if (profiles.isEmpty ||
        profiles.length > 20 ||
        profiles.map((profile) => profile.id).toSet().length !=
            profiles.length ||
        profiles.where((profile) => profile.admin).length != 1) {
      throw FormatException(tr('用户配置无效'));
    }
    return profiles;
  }

  void _block(String message) {
    _configurationError = message;
    _locked = true;
    _profiles = [
      LocalProfile(id: 'default', name: tr('配置待恢复'), download: false),
    ];
    _current = 'default';
    _forceLogin = null;
    _history.clear();
    _favorites.clear();
    _bookshelf = {};
    _followStates.clear();
    _followChecks = {};
    _syncMeta = const SyncMeta();
    _userSettings = {};
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _epoch++;
    _invalidateCaches();
  }

  void _notify() {
    _invalidateCaches();
    if (_disposed) return;
    final nextConfig = _appConfigSignature();
    final configChanged = nextConfig != _appConfigKey;
    _appConfigKey = nextConfig;
    notifyListeners();
    if (configChanged) _appConfig.emit();
  }

  void addSyncListener(void Function(SyncChange change) listener) {
    _syncListeners.add(listener);
  }

  void removeSyncListener(void Function(SyncChange change) listener) {
    _syncListeners.remove(listener);
  }

  void _notifySync([SyncChange change = SyncChange.edit]) {
    if (_disposed) return;
    for (final listener in List.of(_syncListeners)) {
      listener(change);
    }
  }

  void sourcesChanged() {
    final savedSource = _userSettings['source'];
    if (_lastNonAdultSource == null &&
        savedSource is String &&
        allowsSource(savedSource) &&
        !SourceSite.isAdult(savedSource)) {
      _lastNonAdultSource = savedSource;
    }
    _notify();
  }

  ({Map<String, int> follows, Map<String, int> history})
  missingSourceRecords() {
    Map<String, int> count(Iterable<String> sources) {
      final counts = <String, int>{};
      for (final source in sources) {
        if (!SourceSite.isAvailable(source)) {
          counts[source] = (counts[source] ?? 0) + 1;
        }
      }
      return counts;
    }

    if (locked) return (follows: const {}, history: const {});
    return (
      follows: count(_favorites.values.map((drama) => drama.source)),
      history: count(_history.values.map((entry) => entry.drama.source)),
    );
  }

  Future<void> _write(String name, Object? value, {bool flush = true}) async {
    try {
      await (flush
          ? files.write(name, value)
          : files.writeUnflushed(name, value));
    } catch (_) {
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
  }

  void _ensureSourceCacheCurrent() {
    final current = SourceSite.values;
    if (!identical(_cachedSourceValues, current)) {
      _cachedSourceValues = current;
      _cachedSources = null;
      _cachedHistory = null;
      _cachedFavorites = null;
      _cachedBookshelf = null;
      _libraryRevision++;
    }
  }

  String? get configurationError => _configurationError;
  List<LocalProfile> get profiles => List.unmodifiable(_profiles);
  LocalProfile get profile => _cachedProfile ??= _profiles.firstWhere(
    (profile) => profile.id == _current,
  );
  bool get locked => _locked || _configurationError != null;
  int get profileEpoch => _epoch;
  bool get forceLogin {
    if (_configurationError != null) return true;
    final admin = _profiles.firstWhere((profile) => profile.admin);
    return _forceLogin ?? admin.protected;
  }

  bool get canDownload => !locked && (profile.admin || profile.download);
  bool get canBrowse => !locked && (profile.admin || profile.browse);
  bool get canManageOtherFollows =>
      !locked && profile.admin && _profiles.any((profile) => !profile.admin);
  bool get adminProtected =>
      _profiles.firstWhere((profile) => profile.admin).protected;

  Future<void> verifyAdmin(String pin) => _queue(
    () => _checkPin(_profiles.firstWhere((profile) => profile.admin), pin),
  );

  Future<List<String>> eraseAll(Future<List<String>> Function() wipe) async {
    var leftover = const <String>[];
    await _queue(() async {
      _requireAdmin();
      leftover = await wipe();
      _erased = true;
      await preferences.clear();
    });
    return leftover;
  }

  /// 青少年模式下该站源内容是否隐藏（限制级源）。
  bool youthHidden(String source) =>
      youthMode && SourceSite.isAdult(source);

  bool allowsSource(String source) =>
      !locked &&
      SourceSite.isAvailable(source) &&
      profile.allows(source) &&
      sourceEnabled(source) &&
      !youthHidden(source);
  List<SourceSite> get sources {
    _ensureSourceCacheCurrent();
    return _cachedSources ??= List.unmodifiable(
      SourceSite.values.where((site) => allowsSource(site.id)),
    );
  }

  List<SourceSite> get permittedSources => [
    for (final site in SourceSite.values)
      if (!locked && profile.allows(site.id)) site,
  ];

  bool sourceEnabled(String source) => switch (_settings['sourceSwitches']) {
    final Map switches when switches[source] is bool =>
      switches[source] as bool,
    _ => true,
  };

  Future<void> setSourceEnabled(String source, bool enabled) {
    if (!SourceSite.isAvailable(source)) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final switches = {..._map(_settings['sourceSwitches']), source: enabled};
      await _saveSettings({..._settings, 'sourceSwitches': switches});
    });
  }

  List<String> get sourceOrder =>
      _list(_settings['sourceOrder']).whereType<String>().toList();

  Future<void> setSourceOrder(List<String> order) {
    if (order.any((id) => !validSourceId(id))) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      // 顺序表随站源数走（订阅可达数百），上限与备份
      // 校验同档，不要卡在 100 把后面的源顺序丢掉。
      final merged = {...order, ...sourceOrder}.take(5000).toList();
      await _saveSettings({..._settings, 'sourceOrder': merged});
    });
  }

  List<String> _restoredModules = const [];

  List<String> takeRestoredModules() {
    final modules = _restoredModules;
    _restoredModules = const [];
    return modules;
  }

  Map<String, FollowCheck> get followChecks => Map.of(_followChecks);

  Future<void> saveFollowChecks(
    Map<String, FollowCheck> checks, {
    required int epoch,
  }) => _queue(() async {
    if (locked || epoch != _epoch) return;
    final kept = {
      for (final entry in _followChecks.entries)
        if (_favorites[entry.key] case final drama?
            when isIncognito(drama.source))
          entry.key: entry.value,
      for (final entry in checks.entries)
        if (_favorites[entry.key] case final drama?
            when !isIncognito(drama.source))
          entry.key: entry.value,
    };
    await _write(_userFile(_current, 'followChecks'), {
      for (final entry in kept.entries) entry.key: entry.value.toJson(),
    });
    _followChecks = kept;
  });

  List<WatchEntry> get history {
    _ensureSourceCacheCurrent();
    return _cachedHistory ??= List.unmodifiable(
      _history.values
          .where((entry) => allowsSource(entry.drama.source))
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)),
    );
  }

  List<Drama> get favorites {
    _ensureSourceCacheCurrent();
    return _cachedFavorites ??= List.unmodifiable(
      _favorites.values
          .where((drama) => allowsSource(drama.source))
          .toList()
          .reversed,
    );
  }

  WatchEntry? watched(String id) {
    final entry = _history[id];
    return entry != null && allowsSource(entry.drama.source) ? entry : null;
  }

  bool isFavorite(String id) =>
      _favorites[id] != null && allowsSource(_favorites[id]!.source);
  FollowState? following(String id) =>
      isFavorite(id) ? _followStates[id] : null;

  /// 书架（漫画/图集），按加入/最近阅读倒序。
  List<BookshelfEntry> get bookshelf {
    _ensureSourceCacheCurrent();
    return _cachedBookshelf ??= List.unmodifiable(
      _bookshelf.values
          .where((entry) => allowsSource(entry.drama.source))
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)),
    );
  }

  bool isOnBookshelf(String id) =>
      _bookshelf[id] != null && allowsSource(_bookshelf[id]!.drama.source);


  bool _backupFlag(String key) => switch (_settings[key]) {
    final bool value => value,
    _ => _backupFlagDefaults[key]!,
  };

  String get displayMode {
    final value = _settings['displayMode'];
    return _displayModes.contains(value) ? value as String : 'auto';
  }

  String get themeMode {
    final value = _settings['themeMode'];
    return _themeModes.contains(value) ? value as String : 'system';
  }

  String get language {
    final value = _settings['language'];
    return _languages.contains(value) ? value as String : 'zh';
  }

  bool get followSystemColor => _backupFlag('followSystemColor');
  ThemeColor get themeColor =>
      ThemeColor.byName(_settings['themeColor']) ?? ThemeColor.orange;
  bool get desktopSidebar => preferences.getBool('desktopSidebar') ?? false;
  bool get sideBarExpanded => preferences.getBool('sideBarExpanded') ?? true;
  PageAnimation get pageAnimation =>
      PageAnimation.values.asNameMap()[preferences.getString(
        'pageAnimation',
      )] ??
      PageAnimation.defaultMode;
  bool get playerWide => preferences.getBool('playerWide') ?? false;

  /// 直播频道图册（网格）视图；false 为列表。与 desktopSidebar 等
  /// 本机界面偏好一样只存 SharedPreferences，不进备份。
  bool get liveGridView => preferences.getBool('liveGridView') ?? false;
  double get playerVolume => preferences.getDouble('playerVolume') ?? 100;
  ({double left, double top, double extent})? get miniWindow {
    final values = preferences
        .getString('miniWindow')
        ?.split(',')
        .map(double.tryParse)
        .toList();
    if (values == null || values.length != 3 || values.contains(null)) {
      return null;
    }
    return (left: values[0]!, top: values[1]!, extent: values[2]!);
  }

  bool get televisionKeyboard => _backupFlag('televisionKeyboard');
  bool get exploreBanner => _backupFlag('exploreBanner');
  bool get pureBlack => _backupFlag('pureBlack');

  /// 自定义背景图（files.root 下的文件名，空 = 无）与图片不透明度。
  String get backgroundImage => switch (_settings['backgroundImage']) {
    final String name when name.isNotEmpty => name,
    _ => '',
  };
  double get backgroundOpacity => switch (_settings['backgroundOpacity']) {
    final num value => value.toDouble().clamp(0.0, 1.0),
    _ => 0.35,
  };
  String get backgroundImagePath =>
      backgroundImage.isEmpty ? '' : '${files.root.path}/$backgroundImage';
  DockPreferences get dockPreferences =>
      _cachedDock ??= DockPreferences.fromJson(_map(_settings['dock']));
  HeaderPreferences get headerPreferences =>
      _cachedHeader ??= HeaderPreferences.fromJson(_map(_settings['header']));
  bool get translateContent => _backupFlag('translateContent');
  bool get blurCoversButton => _backupFlag('blurCoversButton');
  String get blurCoversLaunch => switch (_settings['blurCoversLaunch']) {
    final String mode when coverBlurLaunchModes.containsKey(mode) => mode,
    _ => switch (_settings['blurCoversOnLaunch']) {
      true => 'all',
      false => 'off',
      _ => 'adult',
    },
  };
  bool get blurAllCovers => _backupFlag('blurAllCovers');
  bool get checkUpdates => _backupFlag('checkUpdates');
  bool get autoExport => _backupFlag('exportAfterDownload');
  bool get deleteAfterAutoExport => _backupFlag('deleteAfterAutoExport');
  bool get deleteAfterManualExport => _backupFlag('deleteAfterManualExport');
  bool get shareUsage => _backupFlag('shareUsage');
  bool get youthMode => _backupFlag('youthMode');
  bool get forceClearCacheOnExit => _backupFlag('forceClearCacheOnExit');

  /// 手动限制级标记（cms/js-py 源卡开关），与模块自带 adult
  /// 合并为有效限制级（SourceSite.isAdult）。
  Map<String, bool> get _restrictedOverrides => {
    for (final entry in _map(_settings['restrictedOverrides']).entries)
      if (entry.value == true && validSourceId(entry.key)) entry.key: true,
  };

  bool restrictedOverride(String id) => _restrictedOverrides[id] == true;

  void _syncRestrictedOverrides() {
    SourceSite.setRestrictedOverrides(_restrictedOverrides.keys);
    SourceSite.setNameOverrides(sourceNames);
  }

  /// 用户改名的模块显示名称（id -> 名称），优先于自动取名。
  Map<String, String> get sourceNames => {
    for (final entry in _map(_settings['sourceNames']).entries)
      if (validSourceId(entry.key) &&
          entry.value is String &&
          (entry.value as String).trim().isNotEmpty)
        entry.key: (entry.value as String).trim(),
  };

  Future<void> setSourceName(String id, String name) {
    if (!validSourceId(id)) {
      return Future.error(StateError(tr('站源无效')));
    }
    return _queue(() async {
      _requireAdmin();
      final names = {...sourceNames};
      if (name.trim().isEmpty) {
        names.remove(id);
      } else {
        names[id] = name.trim();
      }
      await _saveSettings({..._settings, 'sourceNames': names});
    });
  }
  int get acceptedTerms => switch (_settings['acceptedTerms']) {
    final int version => version,
    _ => 0,
  };
  String get ignoredUpdate => switch (_settings['ignoredUpdate']) {
    final String version => version,
    _ => '',
  };

  String get incognitoBrowse {
    if (locked) return 'off';
    final value = _userSettings['incognitoBrowse'];
    return value is String && incognitoBrowseModes.containsKey(value)
        ? value
        : 'off';
  }

  bool isIncognito(String source) => switch (incognitoBrowse) {
    'all' => true,
    'adult' => SourceSite.isAdult(source),
    _ => false,
  };

  String get source {
    if (locked) return '';
    final transient = _incognitoSource;
    if (transient != null && allowsSource(transient)) return transient;
    final value = _userSettings['source'];
    final saved = value is String && allowsSource(value) ? value : null;
    if (saved != null &&
        !(incognitoBrowse == 'adult' && SourceSite.isAdult(saved))) {
      return saved;
    }
    if (incognitoBrowse == 'adult') {
      final safe = sources
          .where((site) => !SourceSite.isAdult(site.id))
          .firstOrNull
          ?.id;
      if (safe != null) return safe;
    }
    return sources.firstOrNull?.id ?? '';
  }

  DownloadPreferences get downloadPreferences {
    if (locked) return const DownloadPreferences();
    if (_cachedDownload case final cached?) return cached;
    try {
      return _cachedDownload = DownloadPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['downloadPreferences'] as Map),
      );
    } catch (_) {
      return _cachedDownload = const DownloadPreferences();
    }
  }

  PlaybackPreferences get playbackPreferences {
    if (locked) return const PlaybackPreferences();
    if (_cachedPlayback case final cached?) return cached;
    try {
      return _cachedPlayback = PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['playback'] as Map),
      );
    } catch (_) {
      return _cachedPlayback = const PlaybackPreferences();
    }
  }

  List<String> get recentSearches {
    if (locked) return const [];
    return _list(
      _userSettings['recentSearches'],
    ).whereType<String>().take(webDavMaxRecentSearches).toList();
  }

  Map<String, Map<String, int>> _cleanDramaSkips(Object? raw) {
    final cleaned = <String, Map<String, int>>{};
    if (raw is! Map) return cleaned;
    for (final entry in raw.entries) {
      if (cleaned.length >= dramaSkipMaxEntries) break;
      final key = entry.key;
      final value = entry.value;
      if (key is! String || key.isEmpty || value is! Map) continue;
      final range = DramaSkipRange.fromJson(Map<String, dynamic>.from(value));
      if (!range.isEmpty) cleaned[key] = range.toJson();
    }
    return cleaned;
  }

  DramaSkipRange dramaSkip(String dramaId) {
    if (locked || dramaId.isEmpty) return DramaSkipRange.none;
    final raw = _userSettings['dramaSkips'];
    if (raw is! Map) return DramaSkipRange.none;
    final entry = raw[dramaId];
    if (entry is! Map) return DramaSkipRange.none;
    try {
      return DramaSkipRange.fromJson(Map<String, dynamic>.from(entry));
    } catch (_) {
      return DramaSkipRange.none;
    }
  }

  Future<void> setDramaSkip(
    String dramaId,
    DramaSkipRange range, {
    String source = '',
  }) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      if (dramaId.isEmpty) return;
      if (source.isNotEmpty && isIncognito(source)) return;
      final clean = range.normalized();
      final next = <String, Map<String, int>>{};
      if (!clean.isEmpty) next[dramaId] = clean.toJson();
      final existing = _cleanDramaSkips(_userSettings['dramaSkips']);
      for (final entry in existing.entries) {
        if (entry.key == dramaId) continue;
        if (next.length >= dramaSkipMaxEntries) break;
        next[entry.key] = entry.value;
      }
      final settings = {..._userSettings, 'dramaSkips': next};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> _saveSettings(Map<String, Object?> settings) async {
    await _write(_settingsFile, settings);
    _settings = settings;
    _syncRestrictedOverrides();
    SourceSite.arrange(sourceOrder);
    _notify();
  }

  Future<void> _setting(String key, Object value) =>
      _queue(() => _saveSettings({..._settings, key: value}));

  Future<void> _userSetting(String key, Object value) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, key: value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> rememberSearch(String text, {String source = ''}) {
    final query = text.trim();
    if (query.isEmpty || query.runes.length > webDavMaxSearchRunes) {
      return Future.value();
    }
    final epoch = _epoch;
    return _queue(() async {
      final incognito = source.isNotEmpty
          ? isIncognito(source)
          : incognitoBrowse == 'all';
      if (locked || incognito || epoch != _epoch) return;
      final key = recentSearchKey(query);
      final entries = [
        query,
        ...recentSearches.where((entry) => recentSearchKey(entry) != key),
      ].take(webDavMaxRecentSearches).toList();
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final maxUpdated = _syncMeta.searchUpdatedAt.values.fold(
        _syncMeta.searchClearedAt,
        (prev, value) => value > prev ? value : prev,
      );
      final updatedAt = nowMs > maxUpdated ? nowMs : maxUpdated + 1;
      final searchUpdated = Map<String, int>.of(_syncMeta.searchUpdatedAt);
      final searchDeleted = Map<String, int>.of(_syncMeta.searchDeletedAt);
      searchUpdated[key] = updatedAt;
      searchDeleted.remove(key);
      await _saveSyncMeta(
        _syncMeta.copyWith(
          searchUpdatedAt: searchUpdated,
          searchDeletedAt: searchDeleted,
        ),
      );
      _notify();
      _notifySync();
    });
  }

  Future<void> clearRecentSearches() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'recentSearches': const <String>[]};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final maxExisting = _syncMeta.searchUpdatedAt.values.fold(
        _syncMeta.searchClearedAt,
        (prev, value) => value > prev ? value : prev,
      );
      final clearedAt = nowMs > maxExisting ? nowMs : maxExisting + 1;
      await _saveSyncMeta(
        _syncMeta.copyWith(
          searchUpdatedAt: const {},
          searchDeletedAt: const {},
          searchClearedAt: clearedAt,
        ),
      );
      _notify();
      _notifySync();
    });
  }

  Future<void> forgetSearch(String query) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final current = recentSearches;
      final entries = [
        for (final entry in current)
          if (entry != query) entry,
      ];
      if (entries.length == current.length) return;
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      final trimmed = query.trim();
      if (trimmed.isNotEmpty) {
        final key = recentSearchKey(trimmed);
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final searchUpdated = Map<String, int>.of(_syncMeta.searchUpdatedAt);
        final searchDeleted = Map<String, int>.of(_syncMeta.searchDeletedAt);
        final prevAt = searchUpdated.remove(key) ?? 0;
        searchDeleted[key] = nowMs > prevAt ? nowMs : prevAt + 1;
        await _saveSyncMeta(
          _syncMeta.copyWith(
            searchUpdatedAt: searchUpdated,
            searchDeletedAt: searchDeleted,
          ),
        );
      }
      _notify();
      _notifySync();
    });
  }

  Future<void> setForceLogin(bool value) => _queue(() async {
    _requireAdmin();
    await _saveUsers(_profiles, _current, value);
    _forceLogin = value;
    _notify();
  });

  Future<void> setSource(String value) {
    if (!allowsSource(value)) {
      return Future.error(StateError(tr('当前用户没有此站源权限')));
    }
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      if (!allowsSource(value)) throw StateError(tr('当前用户没有此站源权限'));
      if (isIncognito(value)) {
        _incognitoSource = value;
        _notify();
        return;
      }
      final settings = {..._userSettings, 'source': value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _incognitoSource = null;
      if (!SourceSite.isAdult(value)) _lastNonAdultSource = value;
      _notify();
    });
  }

  Future<void> setIncognitoBrowse(String value) {
    if (!incognitoBrowseModes.containsKey(value)) return Future.value();
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'incognitoBrowse': value};
      var nextTransient = _incognitoSource;
      if (value == 'adult') {
        final saved = _userSettings['source'];
        if (saved is String && SourceSite.isAdult(saved)) {
          final fallback =
              _lastNonAdultSource != null &&
                  allowsSource(_lastNonAdultSource!) &&
                  !SourceSite.isAdult(_lastNonAdultSource!)
              ? _lastNonAdultSource
              : sources
                    .where((site) => !SourceSite.isAdult(site.id))
                    .firstOrNull
                    ?.id;
          if (fallback != null) {
            settings['source'] = fallback;
            if (nextTransient == null && allowsSource(saved)) {
              nextTransient = saved;
            }
          }
        }
      }
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _incognitoSource =
          nextTransient != null &&
              allowsSource(nextTransient) &&
              isIncognito(nextTransient)
          ? nextTransient
          : null;
      _notify();
    });
  }

  Future<void> setDisplayMode(String value) => _displayModes.contains(value)
      ? _setting('displayMode', value)
      : Future.value();
  Future<void> setThemeMode(String value) => _themeModes.contains(value)
      ? _setting('themeMode', value)
      : Future.value();
  Future<void> setLanguage(String value) =>
      _languages.contains(value) ? _setting('language', value) : Future.value();
  Future<void> setFollowSystemColor(bool value) =>
      _setting('followSystemColor', value);
  Future<void> setThemeColor(ThemeColor value, {bool usePreset = false}) =>
      _queue(
        () => _saveSettings({
          ..._settings,
          'themeColor': value.name,
          if (usePreset) 'followSystemColor': false,
        }),
      );
  Future<void> setDesktopSidebar(bool value) => _queue(() async {
    await preferences.setBool('desktopSidebar', value);
    _notify();
  });
  Future<void> setSideBarExpanded(bool value) => _queue(() async {
    await preferences.setBool('sideBarExpanded', value);
    _notify();
  });
  Future<void> setPageAnimation(PageAnimation value) => _queue(() async {
    await preferences.setString('pageAnimation', value.name);
    _notify();
  });
  Future<void> setPlayerWide(bool value) => _queue(() async {
    await preferences.setBool('playerWide', value);
    _notify();
  });
  Future<void> setLiveGridView(bool value) => _queue(() async {
    await preferences.setBool('liveGridView', value);
    _notify();
  });
  Future<void> setPlayerVolume(double value) =>
      _queue(() => preferences.setDouble('playerVolume', value));
  Future<void> setMiniWindow(
    ({double left, double top, double extent}) value,
  ) => _queue(
    () => preferences.setString(
      'miniWindow',
      '${value.left},${value.top},${value.extent}',
    ),
  );
  Future<void> setTelevisionKeyboard(bool value) =>
      _setting('televisionKeyboard', value);
  Future<void> setExploreBanner(bool value) => _setting('exploreBanner', value);
  Future<void> setPureBlack(bool value) => _setting('pureBlack', value);
  Future<void> setBackgroundImage(String name) =>
      _setting('backgroundImage', name);
  Future<void> setBackgroundOpacity(double value) =>
      _setting('backgroundOpacity', value.clamp(0.0, 1.0));
  Future<void> setDockPreferences(DockPreferences value) =>
      _setting('dock', value.toJson());
  Future<void> setHeaderPreferences(HeaderPreferences value) =>
      _setting('header', value.toJson());
  Future<void> setTranslateContent(bool value) =>
      _setting('translateContent', value);
  Future<void> setBlurCoversButton(bool value) =>
      _setting('blurCoversButton', value);
  Future<void> setBlurCoversLaunch(String value) =>
      coverBlurLaunchModes.containsKey(value)
      ? _setting('blurCoversLaunch', value)
      : Future.value();
  Future<void> setBlurAllCovers(bool value) => _setting('blurAllCovers', value);
  Future<void> setCheckUpdates(bool value) => _setting('checkUpdates', value);
  Future<void> setAutoExport(bool value) =>
      _setting('exportAfterDownload', value);
  Future<void> setDeleteAfterAutoExport(bool value) =>
      _setting('deleteAfterAutoExport', value);
  Future<void> setDeleteAfterManualExport(bool value) =>
      _setting('deleteAfterManualExport', value);
  Future<void> setShareUsage(bool value) => _setting('shareUsage', value);
  Future<void> setForceClearCacheOnExit(bool value) =>
      _setting('forceClearCacheOnExit', value);

  /// 青少年模式与手动限制级标记都是全局设置，仅管理员可改，
  /// 避免子用户自行关掉隐藏。开启青少年模式后限制级源经
  /// allowsSource 全面隐藏：点播换源/当前源（source 自动切到
  /// 非限制级源，原保存值保留，关闭后恢复）、搜索、收藏、
  /// 历史、书架均不显示；记录本身不删。
  Future<void> setYouthMode(bool value) => _queue(() async {
    _requireAdmin();
    await _saveSettings({..._settings, 'youthMode': value});
  });

  Future<void> setRestrictedOverride(String id, bool value) {
    if (!validSourceId(id)) {
      return Future.error(StateError(tr('站源无效')));
    }
    return _queue(() async {
      _requireAdmin();
      final overrides = {..._restrictedOverrides};
      if (value) {
        overrides[id] = true;
      } else {
        overrides.remove(id);
      }
      await _saveSettings({..._settings, 'restrictedOverrides': overrides});
    });
  }
  Future<void> setAcceptedTerms(int version) =>
      _setting('acceptedTerms', version);
  Future<void> setIgnoredUpdate(String version) =>
      _setting('ignoredUpdate', version);
  Future<void> setPlaybackPreferences(PlaybackPreferences value) {
    PlaybackPreferences.fromJson(value.toJson());
    return _userSetting('playback', value.toJson());
  }

  Future<void> setDownloadPreferences(DownloadPreferences value) {
    DownloadPreferences.fromJson(value.toJson());
    return _userSetting('downloadPreferences', value.toJson());
  }

  Future<void> _saveFavorites(
    Map<String, Drama> favorites,
    Map<String, FollowState> states,
  ) async {
    await _write(_userFile(_current, 'favorites'), {
      'favorites': [for (final drama in favorites.values) drama.toJson()],
      'followStates': {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      },
    });
    _favorites = favorites;
    _followStates = states;
    _cachedFavorites = null;
    _libraryRevision++;
  }

  Future<void> _saveHistory(
    Iterable<WatchEntry> entries, {
    bool flush = true,
  }) async {
    final rows = entries.toList();
    await _write(_userFile(_current, 'history'), [
      for (final entry in rows) entry.toJson(),
    ], flush: flush);
    _history
      ..clear()
      ..addEntries(rows.map((entry) => MapEntry(entry.drama.id, entry)));
    _cachedHistory = null;
    _libraryRevision++;
  }

  Future<void> _saveBookshelf(
    Map<String, BookshelfEntry> entries, {
    bool flush = true,
  }) async {
    await _write(_userFile(_current, 'bookshelf'), [
      for (final entry in entries.values) entry.toJson(),
    ], flush: flush);
    _bookshelf = entries;
    _cachedBookshelf = null;
    _libraryRevision++;
  }

  /// 加入/移出书架。加入时把已有观看进度带进书架条目。
  Future<void> toggleBookshelf(Drama drama) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(drama.source) || epoch != _epoch) return;
      final entries = Map.of(_bookshelf);
      if (entries.containsKey(drama.id)) {
        entries.remove(drama.id);
      } else {
        if (entries.length >= 20000) {
          throw StateError(tr('书架数量已达上限，请先整理书架'));
        }
        final now = DateTime.now();
        final watch = _history[drama.id];
        entries[drama.id] = BookshelfEntry(
          drama: drama,
          addedAt: now,
          updatedAt: now,
          episode: watch?.episode ?? 0,
          page: watch?.position.round() ?? 0,
        );
      }
      await _saveBookshelf(entries);
      _notify();
      _notifySync();
    });
  }

  Set<String> get _activeSearchKeys => {
    for (final entry in recentSearches)
      if (entry.trim().isNotEmpty) recentSearchKey(entry),
  };

  Future<void> _saveSyncMeta(SyncMeta meta) async {
    final pruned = meta.prune(
      activeFavoriteIds: _favorites.keys.toSet(),
      activeSearchKeys: _activeSearchKeys,
    );
    await _write(_userFile(_current, 'syncMeta'), pruned.toJson());
    _syncMeta = pruned;
  }

  Future<void> toggleFavorite(Drama drama) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(drama.source) || epoch != _epoch) return;
      final entries = Map.of(_favorites);
      final states = Map.of(_followStates);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final favUpdated = Map<String, int>.of(_syncMeta.favoriteUpdatedAt);
      final favDeleted = Map<String, int>.of(_syncMeta.favoriteDeletedAt);
      if (entries.containsKey(drama.id)) {
        entries.remove(drama.id);
        states.remove(drama.id);
        favUpdated.remove(drama.id);
        favDeleted[drama.id] = nowMs;
      } else {
        if (entries.length >= 20000) throw StateError(tr('收藏数量已达上限，请先整理收藏'));
        entries[drama.id] = drama;
        states[drama.id] = FollowState.initial(drama);
        favUpdated[drama.id] = nowMs;
        favDeleted.remove(drama.id);
        for (final entry in states.entries.toList()) {
          if (entry.key == drama.id) continue;
          final pruned = entry.value.removeSeriesSeason(drama.id);
          if (!identical(pruned, entry.value)) states[entry.key] = pruned;
        }
      }
      await _saveFavorites(entries, states);
      await _saveSyncMeta(
        _syncMeta.copyWith(
          favoriteUpdatedAt: favUpdated,
          favoriteDeletedAt: favDeleted,
        ),
      );
      _notify();
      _notifySync();
    });
  }

  Future<Set<String>> profilesFollowing(String dramaId) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final followed = <String>{};
    for (final profile in _profiles) {
      if (profile.admin) continue;
      for (final row in _rows((await _readFavorites(profile.id)).favorites)) {
        try {
          if (Drama.fromJson(row).id == dramaId) {
            followed.add(profile.id);
            break;
          }
        } catch (_) {}
      }
    }
    return followed;
  }

  Future<void> setFavoriteForProfile(
    String profileId,
    Drama drama, {
    required bool following,
  }) => _queue(() async {
    _requireAdmin();
    final target = _profiles
        .where((profile) => !profile.admin && profile.id == profileId)
        .firstOrNull;
    if (target == null) throw StateError(tr('用户不存在'));
    if (following &&
        (!SourceSite.isAvailable(drama.source) ||
            !sourceEnabled(drama.source) ||
            !target.allows(drama.source))) {
      throw StateError(tr('该用户未开放此站源'));
    }
    final collection = await _readFavorites(target.id);
    final entries = <String, Drama>{};
    for (final row in _rows(collection.favorites)) {
      try {
        final item = Drama.fromJson(row);
        entries[item.id] = item;
      } catch (_) {}
    }
    final rawStates = collection.states;
    final states = <String, FollowState>{};
    for (final item in entries.values) {
      try {
        states[item.id] = FollowState.fromJson(
          Map<String, dynamic>.from(rawStates[item.id] as Map),
        );
      } catch (_) {
        states[item.id] = FollowState.initial(item);
      }
    }
    SyncMeta meta;
    try {
      meta = SyncMeta.fromJson(
        await _readFile(_userFile(target.id, 'syncMeta')),
      );
    } catch (_) {
      meta = const SyncMeta();
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final favUpdated = Map<String, int>.of(meta.favoriteUpdatedAt);
    final favDeleted = Map<String, int>.of(meta.favoriteDeletedAt);
    if (following) {
      if (!entries.containsKey(drama.id) && entries.length >= 20000) {
        throw StateError(tr('收藏数量已达上限，请先整理收藏'));
      }
      entries[drama.id] = drama;
      states.putIfAbsent(drama.id, () => FollowState.initial(drama));
      favUpdated[drama.id] = nowMs;
      favDeleted.remove(drama.id);
      for (final entry in states.entries.toList()) {
        if (entry.key == drama.id) continue;
        final pruned = entry.value.removeSeriesSeason(drama.id);
        if (!identical(pruned, entry.value)) states[entry.key] = pruned;
      }
    } else {
      entries.remove(drama.id);
      states.remove(drama.id);
      favUpdated.remove(drama.id);
      favDeleted[drama.id] = nowMs;
    }
    final pruned = meta
        .copyWith(favoriteUpdatedAt: favUpdated, favoriteDeletedAt: favDeleted)
        .prune(activeFavoriteIds: entries.keys.toSet());
    await _write(_userFile(target.id, 'favorites'), {
      'favorites': [for (final item in entries.values) item.toJson()],
      'followStates': {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      },
    });
    await _write(_userFile(target.id, 'syncMeta'), pruned.toJson());
  });

  Future<void> removeFavorites(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_favorites[id] case final drama? when allowsSource(drama.source))
            id,
      };
      if (removed.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final favUpdated = Map<String, int>.of(_syncMeta.favoriteUpdatedAt)
        ..removeWhere((id, _) => removed.contains(id));
      final favDeleted = Map<String, int>.of(_syncMeta.favoriteDeletedAt);
      for (final id in removed) {
        favDeleted[id] = nowMs;
      }
      await _saveFavorites(
        Map.of(_favorites)..removeWhere((id, _) => removed.contains(id)),
        Map.of(_followStates)..removeWhere((id, _) => removed.contains(id)),
      );
      await _saveSyncMeta(
        _syncMeta.copyWith(
          favoriteUpdatedAt: favUpdated,
          favoriteDeletedAt: favDeleted,
        ),
      );
      _notify();
      _notifySync();
    });
  }

  Future<void> markUpdatesRead(String id) => markUpdatesReadBatch([id]);

  Future<void> markUpdatesReadBatch(Iterable<String> ids) {
    final epoch = _epoch;
    final targets = ids.toSet();
    return _queue(() async {
      if (locked || epoch != _epoch || targets.isEmpty) return;
      final states = Map.of(_followStates);
      var changed = false;
      for (final id in targets) {
        if (!isFavorite(id)) continue;
        final favorite = _favorites[id];
        final current = states[id];
        if (favorite == null ||
            current == null ||
            isIncognito(favorite.source)) {
          continue;
        }
        final marked = current.markRead();
        if (!_sameFollowState(marked, current)) {
          states[id] = marked;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveFavorites(_favorites, states);
      _notify();
      _notifySync();
    });
  }

  Future<void> observeFollowSeasons(
    String id,
    List<DramaSeason> seasons, {
    bool? baseline,
  }) => observeFollowSeasonsBatch({id: seasons}, baseline: baseline);

  Future<void> observeFollowSeasonsBatch(
    Map<String, List<DramaSeason>> batches, {
    bool? baseline,
  }) {
    final epoch = _epoch;
    final copied = Map<String, List<DramaSeason>>.of(batches);
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final expanded = Map<String, List<DramaSeason>>.of(copied);
      for (final list in copied.values) {
        if (list.length < 2) continue;
        for (final season in list) {
          final id = season.drama.id;
          if (_favorites.containsKey(id) && !expanded.containsKey(id)) {
            expanded[id] = list;
          }
        }
      }
      final states = Map.of(_followStates);
      final favoriteIds = _favorites.keys.toSet();
      final watchedIds = _history.keys.toSet();
      var changed = false;
      for (final entry in expanded.entries) {
        final favorite = _favorites[entry.key];
        final current = states[entry.key];
        if (favorite == null ||
            current == null ||
            !allowsSource(favorite.source) ||
            isIncognito(favorite.source)) {
          continue;
        }
        final updated = current.observeSeasons(
          anchorId: entry.key,
          seasons: entry.value,
          favoriteIds: favoriteIds,
          watchedIds: watchedIds,
          baseline: baseline,
        );
        if (!identical(updated, current)) {
          states[entry.key] = updated;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveFavorites(_favorites, states);
      _notify();
      _notifySync(SyncChange.deferred);
    });
  }

  Future<void> saveWatch(WatchEntry entry, {bool quiet = false}) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(entry.drama.source) ||
          isIncognito(entry.drama.source) ||
          epoch != _epoch) {
        return;
      }
      final id = entry.drama.id;
      final latest = _history.values.firstOrNull;
      final previous = _history[id]?.drama;
      final current = previous == null
          ? entry
          : WatchEntry(
              drama: previous.merge(entry.drama),
              episode: entry.episode,
              position: entry.position,
              duration: entry.duration,
              updatedAt: entry.updatedAt,
            );
      final sorted = [
        for (final other in _history.values)
          if (other.drama.id != id) other,
        current,
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      await _saveHistory(sorted.take(300), flush: !quiet);
      if (_syncMeta.historyDeletedAt.containsKey(id)) {
        final historyDeleted = Map<String, int>.of(_syncMeta.historyDeletedAt)
          ..remove(id);
        await _saveSyncMeta(
          _syncMeta.copyWith(historyDeletedAt: historyDeleted),
        );
      }
      var changed =
          !quiet ||
          latest == null ||
          latest.drama.id != id ||
          latest.episode != current.episode ||
          !_sameDrama(latest.drama, current.drama);
      var favorites = _favorites;
      var states = _followStates;
      if (states[id] case final following?) {
        final state = following.observe(current.drama);
        if (!_sameFollowState(state, following)) {
          states = Map.of(states)..[id] = state;
        }
        final favorite = _favorites[id]!;
        final merged = favorite.merge(current.drama);
        if (!_sameDrama(merged, favorite)) {
          favorites = Map.of(_favorites)..[id] = merged;
        }
      }
      for (final item in states.entries.toList()) {
        if (item.key == id) continue;
        final marked = item.value.markSeriesSeasonRead(id);
        if (!identical(marked, item.value)) {
          if (identical(states, _followStates)) states = Map.of(states);
          states[item.key] = marked;
        }
      }
      if (!identical(states, _followStates) ||
          !identical(favorites, _favorites)) {
        await _saveFavorites(favorites, states);
        changed = true;
      }
      if (_bookshelf[id] case final shelf?) {
        final updated = shelf.copyWith(
          drama: shelf.drama.merge(current.drama),
          updatedAt: current.updatedAt,
          episode: current.episode,
          page: current.position.round(),
        );
        if (updated.episode != shelf.episode ||
            updated.page != shelf.page ||
            !_sameDrama(updated.drama, shelf.drama)) {
          await _saveBookshelf(
            Map.of(_bookshelf)..[id] = updated,
            flush: !quiet,
          );
          // 页码级变化不惊动监听者（阅读中防抖保存频繁），
          // 换话才 notify；书架页从详情/阅读器返回时自刷新。
          if (updated.episode != shelf.episode) changed = true;
        }
      }
      if (changed) _notify();
      _notifySync(SyncChange.progress);
    });
  }

  Future<void> clearHistory() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final clearedAt = nowMs > _syncMeta.historyClearedAt
          ? nowMs
          : _syncMeta.historyClearedAt;
      await _saveHistory(const []);
      await _saveSyncMeta(
        _syncMeta.copyWith(
          historyClearedAt: clearedAt,
          historyDeletedAt: const {},
        ),
      );
      _notify();
      _notifySync();
    });
  }

  Future<void> removeHistory(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_history[id] case final entry?
              when allowsSource(entry.drama.source))
            id,
      };
      if (removed.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final historyDeleted = Map<String, int>.of(_syncMeta.historyDeletedAt);
      for (final id in removed) {
        historyDeleted[id] = nowMs;
      }
      await _saveHistory(
        _history.values.where((entry) => !removed.contains(entry.drama.id)),
      );
      await _saveSyncMeta(_syncMeta.copyWith(historyDeletedAt: historyDeleted));
      _notify();
      _notifySync();
    });
  }

  Future<void> refreshDrama(Drama drama) => refreshDramas([drama]);

  Future<void> refreshDramas(Iterable<Drama> dramas) {
    final epoch = _epoch;
    final updates = dramas.toList();
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      Map<String, Drama>? favorites;
      Map<String, WatchEntry>? history;
      Map<String, FollowState>? states;
      Map<String, BookshelfEntry>? shelf;
      for (final drama in updates) {
        if (!allowsSource(drama.source) || isIncognito(drama.source)) continue;
        if ((favorites?[drama.id] ?? _favorites[drama.id])
            case final favorite?) {
          final merged = favorite.merge(drama);
          if (!_sameDrama(merged, favorite)) {
            (favorites ??= Map.of(_favorites))[drama.id] = merged;
          }
          final previousState =
              states?[drama.id] ?? _followStates[drama.id]!;
          final nextState = previousState.observe(merged);
          if (!_sameFollowState(nextState, previousState)) {
            (states ??= Map.of(_followStates))[drama.id] = nextState;
          }
        }
        if ((shelf?[drama.id] ?? _bookshelf[drama.id]) case final entry?) {
          final merged = entry.drama.merge(drama);
          if (!_sameDrama(merged, entry.drama)) {
            (shelf ??= Map.of(_bookshelf))[drama.id] = entry.copyWith(
              drama: merged,
            );
          }
        }
        if ((history?[drama.id] ?? _history[drama.id]) case final watched?) {
          final merged = watched.drama.merge(drama);
          if (!_sameDrama(merged, watched.drama)) {
            (history ??= Map.of(_history))[drama.id] = WatchEntry(
              drama: merged,
              episode: watched.episode,
              position: watched.position,
              duration: watched.duration,
              updatedAt: watched.updatedAt,
            );
          }
        }
      }
      if (favorites == null &&
          history == null &&
          states == null &&
          shelf == null) {
        return;
      }
      if (shelf != null) await _saveBookshelf(shelf);
      if (favorites != null || states != null) {
        await _saveFavorites(favorites ?? _favorites, states ?? _followStates);
      }
      if (history != null) await _saveHistory(history.values);
      _notify();
      _notifySync(SyncChange.deferred);
    });
  }

  Future<void> waitForPendingWrites() => _writes.catchError((Object _) {});

  Future<SyncSnapshot> exportSyncSnapshot() async {
    await waitForPendingWrites();
    if (locked) throw StateError(tr('当前用户已锁定，无法同步'));
    final history = _history.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return SyncSnapshot(
      history: history,
      favorites: _favorites.values.toList(),
      followStates: Map<String, FollowState>.of(_followStates),
      recentSearches: recentSearches,
      meta: _syncMeta,
      updatedAt: DateTime.now(),
    );
  }

  Future<bool> applySyncSnapshot(
    SyncSnapshot snapshot, {
    required int epoch,
    bool Function()? stillCurrent,
  }) async {
    var applied = false;
    await _queue(() async {
      if (locked || epoch != _epoch || stillCurrent?.call() == false) return;
      final favorites = {
        for (final drama in snapshot.favorites) drama.id: drama,
      };
      final states = <String, FollowState>{
        for (final drama in snapshot.favorites)
          drama.id:
              snapshot.followStates[drama.id] ?? FollowState.initial(drama),
      };
      final history = snapshot.history.toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final searches = snapshot.recentSearches
          .take(webDavMaxRecentSearches)
          .toList();
      final activeSearchKeys = {
        for (final entry in searches)
          if (entry.trim().isNotEmpty) recentSearchKey(entry),
      };
      final prunedMeta = snapshot.meta.prune(
        activeFavoriteIds: favorites.keys.toSet(),
        activeSearchKeys: activeSearchKeys,
      );
      final nextUserSettings = {..._userSettings, 'recentSearches': searches};
      await _write(_userFile(_current, 'favorites'), {
        'favorites': [for (final drama in favorites.values) drama.toJson()],
        'followStates': {
          for (final entry in states.entries) entry.key: entry.value.toJson(),
        },
      });
      await _write(_userFile(_current, 'history'), [
        for (final entry in history.take(webDavMaxHistory)) entry.toJson(),
      ]);
      await _write(_userFile(_current, 'settings'), nextUserSettings);
      await _write(_userFile(_current, 'syncMeta'), prunedMeta.toJson());
      _followStates
        ..clear()
        ..addAll(states);
      _favorites
        ..clear()
        ..addAll(favorites);
      _history
        ..clear()
        ..addEntries(
          history
              .take(webDavMaxHistory)
              .map((entry) => MapEntry(entry.drama.id, entry)),
        );
      _userSettings = nextUserSettings;
      _syncMeta = prunedMeta;
      applied = true;
      _notify();
    });
    return applied;
  }

  void _requireAdmin() {
    if (locked || !profile.admin) throw StateError(tr('仅管理员可以修改此设置'));
  }

  Future<void> _checkPin(LocalProfile target, String pin) async {
    if (DateTime.now().isBefore(_retryAfter)) {
      throw StateError(tr('密码输入过于频繁，请稍后再试'));
    }
    if (!await checkProfilePin(target, pin)) {
      _failures++;
      if (_failures >= 3) {
        _retryAfter = DateTime.now().add(
          Duration(seconds: (_failures * 2).clamp(0, 30)),
        );
      }
      throw StateError(tr('密码不正确'));
    }
    _failures = 0;
  }

  Future<void> _saveUsers(
    List<LocalProfile> profiles,
    String active,
    bool? forceLogin,
  ) => _write(_usersFile, {
    'profiles': [for (final profile in profiles) profile.toJson()],
    'active': active,
    'forceLogin': ?forceLogin,
  });

  Future<void> switchProfile(String id, {String pin = ''}) => _queue(() async {
    if (_configurationError != null) throw StateError(_configurationError!);
    final target = _profiles.firstWhere((profile) => profile.id == id);
    await _checkPin(target, pin);
    await _saveUsers(_profiles, id, _forceLogin);
    _current = id;
    _locked = false;
    try {
      await _loadUser();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _epoch++;
    _notify();
  });
  void lock() {
    if (!profile.protected) return;
    _locked = true;
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _epoch++;
    _notify();
  }

  Future<void> saveProfile({
    String? id,
    required String name,
    required List<String> sources,
    required bool download,
    bool browse = true,
    String? pin,
  }) => _queue(() async {
    _requireAdmin();
    final old = _profiles.where((profile) => profile.id == id).firstOrNull;
    final targetId = old?.id ?? randomProfileToken();
    final cleanName = name.trim();
    if (cleanName.isEmpty || cleanName.length > 40) {
      throw StateError(tr('用户名需要 1 至 40 个字符'));
    }
    if (sources.any((source) => !validSourceId(source))) {
      throw StateError(tr('站源无效'));
    }
    if (old == null && _profiles.length >= 20) {
      throw StateError(tr('最多支持 20 个本地用户'));
    }
    var salt = old?.salt ?? '', hash = old?.pinHash ?? '';
    if (pin != null) {
      if (pin.isEmpty) {
        salt = '';
        hash = '';
      } else {
        if (pin.length < 6 || pin.length > 128) {
          throw StateError(tr('密码需要 6 至 128 个字符'));
        }
        salt = randomProfileToken();
        hash = await _pinHasher(pin, salt);
      }
    }
    _requireAdmin();
    final updated = LocalProfile(
      id: targetId,
      name: cleanName,
      admin: targetId == 'default',
      sources: sources.toSet().toList(),
      download: download,
      browse: targetId == 'default' ? true : browse,
      salt: salt,
      pinHash: hash,
    );
    final profiles =
        [
          for (final profile in _profiles)
            if (profile.id != targetId) profile,
          updated,
        ]..sort(
          (a, b) => a.admin
              ? -1
              : b.admin
              ? 1
              : a.name.compareTo(b.name),
        );
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    _notify();
  });
  Future<void> deleteProfile(String id) => _queue(() async {
    _requireAdmin();
    if (id == 'default') throw StateError(tr('不能删除管理员'));
    final profiles = _profiles.where((profile) => profile.id != id).toList();
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    await files.remove('users/$id').catchError((Object _) {});
    _notify();
  });

  Future<String> exportBackup({Iterable<String> modules = const []}) async =>
      (await _buildBackup(modules: modules)).content;

  /// 全量备份：在普通备份基础上带上模块本体包
  /// （[modulePackages] 为 Go 侧打包结果的 JSON 行）与
  /// 背景图文件。背景图缺失/过大时跳过并记入 warnings，
  /// 其余内容照常导出。格式仍是 schema 1 的同一 JSON：
  /// 旧版恢复时忽略新键、只恢复记录并提示从仓库装模块；
  /// 新版恢复旧备份时无模块包、走原有提示流程。
  Future<({String content, List<String> warnings})> exportFullBackup({
    Iterable<String> modules = const [],
    List<Map<String, Object?>> modulePackages = const [],
    List<Map<String, Object?>> servers = const [],
  }) => _buildBackup(
    modules: modules,
    modulePackages: modulePackages,
    servers: servers,
    full: true,
  );

  /// 全量备份带直播源本体（元数据 + 播放列表文本 +
  /// 上次频道）：直播源与模块源同属「源」，换机恢复
  /// 不能丢。文本总量受 [_backupLiveTextTotalBytes]
  /// 约束，超限/读失败的源只带元数据并记 warnings，
  /// 不中断导出。普通备份不带，恢复时保留本机现有
  /// 直播源（见 [_installBackup]），不被存储根替换吞掉。
  Future<({List<Object?> sources, Object? lastChannel, int usedBytes})>
  _exportLiveSources(
    String profileId,
    int budget,
    List<String> warnings,
  ) async {
    final sources = <Object?>[];
    Object? lastChannel;
    var used = 0;
    final dir = Directory('${files.root.path}/users/$profileId/live_sources');
    try {
      final metaFile = File('${dir.path}/sources.json');
      if (await metaFile.exists()) {
        final rows = jsonDecode(await metaFile.readAsString());
        if (rows is List) {
          final seen = <String>{};
          for (final row in rows) {
            if (row is! Map) continue;
            final id = row['id'];
            // 重复 id 只带第一条：校验侧拒重复，不能让
            // 本机元数据的小毛病毁掉整份全量备份。
            if (id is! String || !validSourceId(id) || !seen.add(id)) {
              continue;
            }
            if (sources.length >= 1000) {
              warnings.add(tr('直播源未能打包，恢复后需重新导入'));
              break;
            }
            int count(String key) => row[key] is num
                ? (row[key] as num).toInt().clamp(0, 1 << 62)
                : 0;
            String clipped(Object? value, int maxRunes) => value is String
                ? String.fromCharCodes(value.runes.take(maxRunes))
                : '';
            final name = clipped(row['name'], 200);
            final rawUrl = row['url'] is String ? row['url'] as String : '';
            // 地址不合校验口径（非 http(s)/超长）时只丢
            // 地址带元数据+文本，不能整份导出失败。
            final url =
                rawUrl.length <= 4096 &&
                    (rawUrl.isEmpty ||
                        rawUrl.startsWith('http://') ||
                        rawUrl.startsWith('https://'))
                    ? rawUrl
                    : '';
            final entry = <String, Object?>{
              'id': id,
              'name': name,
              'url': url,
              'ua': clipped(row['ua'], 512),
              'updatedAt': count('updatedAt'),
              'channelCount': count('channelCount'),
              'groupCount': count('groupCount'),
            };
            if (rawUrl.isNotEmpty && url.isEmpty) {
              warnings.add(
                tr('直播源 {0} 的订阅地址未能打包，恢复后需重新填写', [
                  name.isEmpty ? id : name,
                ]),
              );
            }
            var packed = false;
            try {
              final textFile = File('${dir.path}/$id.txt');
              if (await textFile.exists() &&
                  await textFile.length() <= budget - used) {
                final text = await textFile.readAsString();
                final bytes = utf8.encode(text).length;
                if (bytes <= budget - used) {
                  entry['text'] = text;
                  used += bytes;
                  packed = true;
                }
              }
            } catch (_) {}
            if (!packed) {
              warnings.add(
                tr('直播源 {0} 的播放列表未能打包（过大或读取失败），恢复后需刷新或重新导入', [
                  name.isEmpty ? id : name,
                ]),
              );
            }
            sources.add(entry);
          }
        }
      }
      final lastFile = File('${dir.path}/last_channel.json');
      if (await lastFile.exists()) {
        final decoded = jsonDecode(await lastFile.readAsString());
        if (decoded is Map) {
          // 只带恢复侧认的四键并截断：原样透传时非字符串
          // 值或 >4096 的签名直播地址会让 validateBackup
          // 把整份全量备份拒掉导不出。
          String clippedLast(Object? value) => value is String
              ? (value.length > 4096 ? value.substring(0, 4096) : value)
              : '';
          lastChannel = {
            for (final key in const ['sourceId', 'group', 'name', 'url'])
              key: clippedLast(decoded[key]),
          };
        }
      }
    } catch (_) {
      warnings.add(tr('直播源未能打包，恢复后需重新导入'));
    }
    return (sources: sources, lastChannel: lastChannel, usedBytes: used);
  }

  /// 全量备份模块包行清洗：name/version 按校验口径截断，
  /// id 非法/重复、包体非字符串或超过 1000 个的行跳过
  /// 单项并记 warnings，整份备份照常导出。
  List<Map<String, Object?>> _cleanModulePackages(
    List<Map<String, Object?>> modulePackages,
    List<String> warnings,
  ) {
    final seen = <String>{};
    final cleaned = <Map<String, Object?>>[];
    for (final row in modulePackages) {
      final id = row['id'];
      if (id is! String ||
          !validSourceId(id) ||
          row['package'] is! String ||
          !seen.add(id) ||
          cleaned.length >= 1000) {
        warnings.add(
          tr('模块 {0} 未能打包：{1}', [
            id is String && id.isNotEmpty ? id : tr('未知模块'),
            tr('备份校验不通过'),
          ]),
        );
        continue;
      }
      cleaned.add({
        ...row,
        if (row['name'] is String)
          'name': String.fromCharCodes(
            (row['name'] as String).runes.take(200),
          ),
        if (row['version'] is String)
          'version': String.fromCharCodes(
            (row['version'] as String).runes.take(64),
          ),
      });
    }
    return cleaned;
  }

  Future<({String content, List<String> warnings})> _buildBackup({
    Iterable<String> modules = const [],
    List<Map<String, Object?>> modulePackages = const [],
    List<Map<String, Object?>> servers = const [],
    bool full = false,
  }) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final warnings = <String>[];
    // 直播文本预算还要给模块包 base64、背景图与记录
    // 留位，避免加上直播源后整份全量备份顶过 48 MiB
    // 上限导不出；不够时直播源只带元数据并记 warnings。
    var liveBudget = _backupLiveTextTotalBytes;
    if (full) {
      final packageChars = modulePackages.fold<int>(
        0,
        (sum, row) =>
            sum + (row['package'] is String ? (row['package'] as String).length : 0),
      );
      final room = fullBackupMaxBytes - packageChars - 16 * 1024 * 1024;
      if (room < liveBudget) liveBudget = room < 0 ? 0 : room;
    }
    final libraries = <String, Object?>{};
    for (final profile in _profiles) {
      Future<Object?> read(String name) =>
          _readFile(_userFile(profile.id, name));
      final settings = _map(await read('settings'));
      final collection = await _readFavorites(profile.id);
      final favorites = collection.favorites;
      final ids = {
        for (final row in favorites)
          if (row is Map) row['id'],
      };
      List<Object?>? liveSources;
      Object? liveLastChannel;
      if (full) {
        final exported = await _exportLiveSources(
          profile.id,
          liveBudget,
          warnings,
        );
        liveSources = exported.sources;
        liveLastChannel = exported.lastChannel;
        liveBudget -= exported.usedBytes;
      }
      // 记录条数/搜索词按校验上限截断并提示：存量超限
      // （如历史 >300、超长搜索词）不能让整份备份导不出。
      List<Object?> capped(List<Object?> rows, int max) {
        if (rows.length <= max) return rows;
        final warning = tr('记录过多，备份只保留最近的一部分');
        if (!warnings.contains(warning)) warnings.add(warning);
        return rows.take(max).toList();
      }

      libraries[profile.id] = {
        'history': capped(_list(await read('history')), 300),
        'bookshelf': capped(_list(await read('bookshelf')), 20000),
        'favorites': capped(favorites, 20000),
        'followStates': Map.fromEntries(
          (collection.states
                ..removeWhere((id, _) => !ids.contains(id)))
              .entries
              .take(20000),
        ),
        'source': settings['source'] is String ? settings['source'] : '',
        if (settings['incognitoBrowse'] case final String mode
            when incognitoBrowseModes.containsKey(mode))
          'incognitoBrowse': mode,
        'playback': _map(settings['playback']),
        'downloadPreferences': _map(settings['downloadPreferences']),
        'recentSearches': [
          for (final value in _list(settings['recentSearches']))
            if (value is String)
              String.fromCharCodes(value.runes.take(webDavMaxSearchRunes)),
        ].take(webDavMaxRecentSearches).toList(),
        'dramaSkips': _cleanDramaSkips(settings['dramaSkips']),
        if (full) 'liveSources': liveSources,
        if (full && liveLastChannel != null)
          'liveLastChannel': liveLastChannel,
      };
    }
    String? backgroundName;
    String? backgroundData;
    if (full) {
      // 全量备份带背景图本体；普通备份只带不透明度，
      // 恢复时背景文件随存储根目录一并被替换掉（见
      // _installBackup 清除背景名），不留悬空引用。
      backgroundName = '';
      final name = backgroundImage;
      if (name.isNotEmpty) {
        try {
          if (!_validBackupBackgroundName(name)) {
            throw const FormatException('invalid background name');
          }
          final file = File(backgroundImagePath);
          final size = await file.length();
          if (size <= 0 || size > _backupBackgroundMaxBytes) {
            throw const FormatException('background too large');
          }
          backgroundData = base64Encode(await file.readAsBytes());
          backgroundName = name;
        } catch (_) {
          warnings.add(tr('背景图未能打包（缺失或超过 8 MiB），恢复后需重新设置'));
        }
      }
    }
    final content = jsonEncode({
      'schema': 1,
      'app': 'zhenguojian',
      'profiles': _profiles.map((profile) => profile.toJson()).toList(),
      for (final key in _backupFlagDefaults.keys) key: _backupFlag(key),
      'displayMode': displayMode,
      'themeMode': themeMode,
      'language': language,
      'themeColor': themeColor.name,
      'blurCoversLaunch': blurCoversLaunch,
      'backgroundOpacity': backgroundOpacity,
      if (full) 'backgroundImage': backgroundName,
      if (backgroundData != null) 'backgroundImageData': backgroundData,
      'dock': dockPreferences.toJson(),
      'header': headerPreferences.toJson(),
      'forceLogin': forceLogin,
      // 开关/顺序导出前清洗并封顶：历史脏键（非法 id、
      // 非 bool）或条数超校验上限，不能让 validateBackup
      // 把整份备份拒掉导不出。
      'sourceSwitches': Map.fromEntries(
        _map(_settings['sourceSwitches'])
            .entries
            .where(
              (entry) => validSourceId(entry.key) && entry.value is bool,
            )
            .take(5000),
      ),
      'restrictedOverrides': Map.fromEntries(
        _restrictedOverrides.entries.take(5000),
      ),
      'sourceNames': Map.fromEntries(sourceNames.entries.take(5000)),
      'sourceOrder': sourceOrder.where(validSourceId).toSet().take(5000).toList(),
      'modules': modules.where(validSourceId).toSet().take(5000).toList(),
      // manifest 的 name/version 无长度上限（Go 侧只限
      // manifest 总大小），超长会让 validateBackup 拒掉
      // 整份全量备份；导出前按校验口径截断（仅展示用）。
      // id 非法/重复/包体缺失的行跳过单项并提示，不整份失败。
      if (full) 'modulePackages': _cleanModulePackages(modulePackages, warnings),
      // 私有服务器完整配置（含凭据）只进全量备份，
      // 与模块本体同档；普通备份不带。
      if (full && servers.isNotEmpty) 'servers': servers.take(100).toList(),
      'libraries': libraries,
    });
    final limit = full ? fullBackupMaxBytes : backupMaxBytes;
    if (utf8.encode(content).length > limit) {
      throw StateError(
        full
            ? tr('全量备份超过 48 MiB 保存上限，请先卸载不用的模块或整理记录；尚未写出备份文件')
            : tr('备份超过 8 MiB 保存上限，请先整理记录；尚未写出备份文件'),
      );
    }
    validateBackup(content);
    return (content: content, warnings: warnings);
  }

  Map<String, dynamic> validateBackup(String content) {
    // 全量备份含模块本体与背景图，上限放宽到 48 MiB；
    // 记录条数等结构上限不变，普通备份超大仍会被拒。
    if (utf8.encode(content).length > fullBackupMaxBytes) {
      throw FormatException(tr('备份文件过大'));
    }
    final data = jsonDecode(content) as Map<String, dynamic>;
    if (data['schema'] != 1 || data['app'] != 'zhenguojian') {
      throw FormatException(tr('不支持的备份格式'));
    }
    final profiles = _readProfiles(data['profiles']);
    if (data.containsKey('themeMode') &&
        !_themeModes.contains(data['themeMode'])) {
      throw FormatException(tr('备份主题设置无效'));
    }
    if (data.containsKey('language') &&
        !_languages.contains(data['language'])) {
      throw FormatException(tr('备份语言设置无效'));
    }
    if (data.containsKey('followSystemColor') &&
            data['followSystemColor'] is! bool ||
        data.containsKey('themeColor') &&
            ThemeColor.byName(data['themeColor']) == null) {
      throw FormatException(tr('备份主题色设置无效'));
    }
    if (data.containsKey('blurCoversLaunch') &&
        !coverBlurLaunchModes.containsKey(data['blurCoversLaunch'])) {
      throw FormatException(tr('备份封面模糊设置无效'));
    }
    if (data.containsKey('dock') &&
        !DockPreferences.isValidBackupJson(data['dock'])) {
      throw FormatException(tr('备份底栏设置无效'));
    }
    if (data.containsKey('header') &&
        !HeaderPreferences.isValidBackupJson(data['header'])) {
      throw FormatException(tr('备份顶栏设置无效'));
    }
    if (data.containsKey('forceLogin') && data['forceLogin'] is! bool) {
      throw FormatException(tr('备份登录设置无效'));
    }
    if ({
      ..._backupFlagDefaults.keys,
      'blurCoversOnLaunch',
    }.any((key) => data.containsKey(key) && data[key] is! bool)) {
      throw FormatException(tr('备份设置无效'));
    }
    if (data['sourceSwitches'] case final Object switches) {
      // 开关数随站源数走（CMS 订阅可达数百），上限与
      // restrictedOverrides 同档，不要卡在 100 让整份
      // 备份导不出。
      if (switches is! Map ||
          switches.length > 5000 ||
          switches.entries.any(
            (entry) =>
                entry.key is! String ||
                !validSourceId(entry.key as String) ||
                entry.value is! bool,
          )) {
        throw FormatException(tr('备份站源设置无效'));
      }
    }
    if (data['restrictedOverrides'] case final Object overrides) {
      if (overrides is! Map ||
          overrides.length > 5000 ||
          overrides.entries.any(
            (entry) =>
                entry.key is! String ||
                !validSourceId(entry.key as String) ||
                entry.value is! bool,
          )) {
        throw FormatException(tr('备份站源设置无效'));
      }
    }
    if (data['sourceNames'] case final Object names) {
      if (names is! Map ||
          names.length > 5000 ||
          names.entries.any(
            (entry) =>
                entry.key is! String ||
                !validSourceId(entry.key as String) ||
                entry.value is! String ||
                (entry.value as String).length > 200,
          )) {
        throw FormatException(tr('备份站源设置无效'));
      }
    }
    if (data['sourceOrder'] case final Object order) {
      if (order is! List ||
          order.length > 5000 ||
          order.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份站源顺序无效'));
      }
    }
    if (data['modules'] case final Object modules) {
      if (modules is! List ||
          modules.length > 5000 ||
          modules.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份模块列表无效'));
      }
    }
    if (data.containsKey('backgroundOpacity')) {
      final opacity = data['backgroundOpacity'];
      if (opacity is! num || !opacity.isFinite || opacity < 0 || opacity > 1) {
        throw FormatException(tr('备份背景设置无效'));
      }
    }
    // 全量备份的背景图：文件名必须是根目录安全图片名
    // （防路径穿越），数据为 ≤8 MiB 的 base64；两者同有
    // 同无，空名表示备份时无背景图。
    final backgroundName = data['backgroundImage'];
    final backgroundData = data['backgroundImageData'];
    if (backgroundName != null || backgroundData != null) {
      if (backgroundName is! String ||
          (backgroundName.isEmpty) != (backgroundData == null) ||
          (backgroundName.isNotEmpty &&
              !_validBackupBackgroundName(backgroundName))) {
        throw FormatException(tr('备份背景设置无效'));
      }
      if (backgroundData != null) {
        if (backgroundData is! String ||
            backgroundData.length >
                ((_backupBackgroundMaxBytes + 2) ~/ 3) * 4) {
          throw FormatException(tr('备份背景设置无效'));
        }
        final List<int> bytes;
        try {
          bytes = base64Decode(backgroundData);
        } on FormatException {
          throw FormatException(tr('备份背景设置无效'));
        }
        if (bytes.isEmpty || bytes.length > _backupBackgroundMaxBytes) {
          throw FormatException(tr('备份背景设置无效'));
        }
      }
    }
    // 全量备份的模块本体包：逐个校验 id、base64、zip 魔数
    // 与大小（单个 ≤8 MiB、总计 ≤24 MiB，与 Go 侧导出
    // 上限一致），重复 id 拒绝。包内容本身的 manifest/
    // 代码校验在 Go 侧安装时做，失败逐项报告不中断恢复。
    if (data['modulePackages'] case final Object packages) {
      if (packages is! List || packages.length > 1000) {
        throw FormatException(tr('备份模块包无效'));
      }
      final seen = <String>{};
      var total = 0;
      for (final row in packages) {
        if (row is! Map) throw FormatException(tr('备份模块包无效'));
        final id = row['id'];
        final name = row['name'];
        final version = row['version'];
        final package = row['package'];
        if (id is! String ||
            !validSourceId(id) ||
            !seen.add(id) ||
            (name != null && (name is! String || name.runes.length > 200)) ||
            (version != null &&
                (version is! String || version.runes.length > 64)) ||
            package is! String ||
            package.length >
                ((_backupModulePackageMaxBytes + 2) ~/ 3) * 4) {
          throw FormatException(tr('备份模块包无效'));
        }
        final List<int> bytes;
        try {
          bytes = base64Decode(package);
        } on FormatException {
          throw FormatException(tr('备份模块包无效'));
        }
        total += bytes.length;
        if (bytes.length < 4 ||
            bytes.length > _backupModulePackageMaxBytes ||
            total > _backupModulePackagesTotalBytes ||
            bytes[0] != 0x50 ||
            bytes[1] != 0x4B ||
            bytes[2] != 0x03 ||
            bytes[3] != 0x04) {
          throw FormatException(tr('备份模块包无效'));
        }
      }
    }
    // 全量备份的私有服务器配置（含凭据）：结构校验，
    // 具体地址/类型由 Go 侧导入时再归一，坏行跳过。
    if (data['servers'] case final Object servers) {
      if (servers is! List || servers.length > 100) {
        throw FormatException(tr('备份服务器配置无效'));
      }
      for (final row in servers) {
        if (row is! Map ||
            row['kind'] is! String ||
            row['address'] is! String ||
            (row['address'] as String).length > 2048 ||
            row['username'] is! String ||
            (row['username'] as String).length > 512 ||
            (row['password'] != null &&
                (row['password'] is! String ||
                    (row['password'] as String).length > 4096))) {
          throw FormatException(tr('备份服务器配置无效'));
        }
      }
    }
    final libraries = data['libraries'];
    if (libraries is! Map) {
      throw FormatException(tr('不支持的备份格式'));
    }
    var liveTextTotal = 0;
    for (final profile in profiles) {
      final library = libraries[profile.id];
      if (library is! Map) {
        throw FormatException(tr('不支持的备份格式'));
      }
      final history = library['history'];
      final favorites = library['favorites'];
      final bookshelf = library['bookshelf'] ?? const [];
      if (history is! List || favorites is! List || bookshelf is! List) {
        throw FormatException(tr('不支持的备份格式'));
      }
      if (history.length > 300 ||
          favorites.length > 20000 ||
          bookshelf.length > 20000) {
        throw FormatException(tr('备份记录过多'));
      }
      for (final row in bookshelf) {
        BookshelfEntry.fromJson(Map<String, dynamic>.from(row as Map));
      }
      for (final row in history) {
        WatchEntry.fromJson(Map<String, dynamic>.from(row as Map));
      }
      for (final row in favorites) {
        Drama.fromJson(Map<String, dynamic>.from(row as Map));
      }
      final states = library['followStates'] as Map? ?? {};
      final favoriteIds = favorites.map((row) => (row as Map)['id']).toSet();
      if (states.length > 20000 ||
          states.keys.any((id) => id is! String || !favoriteIds.contains(id))) {
        throw FormatException(tr('备份收藏状态无效'));
      }
      for (final row in states.values) {
        FollowState.fromJson(Map<String, dynamic>.from(row as Map));
      }
      if (library['source'] is! String) {
        throw FormatException(tr('备份设置无效'));
      }
      if (library.containsKey('incognitoBrowse') &&
          !incognitoBrowseModes.containsKey(library['incognitoBrowse'])) {
        throw FormatException(tr('备份无痕浏览设置无效'));
      }
      PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(library['playback'] as Map? ?? {}),
      );
      DownloadPreferences.fromJson(
        Map<String, dynamic>.from(library['downloadPreferences'] as Map? ?? {}),
      );
      final searches = library['recentSearches'] as List? ?? [];
      if (searches.length > webDavMaxRecentSearches ||
          searches.any(
            (value) =>
                value is! String || value.runes.length > webDavMaxSearchRunes,
          )) {
        throw FormatException(tr('备份搜索记录无效'));
      }
      if (library.containsKey('dramaSkips')) {
        final skips = library['dramaSkips'];
        if (skips is! Map || skips.length > dramaSkipMaxEntries) {
          throw FormatException(tr('备份跳过片头片尾设置无效'));
        }
        for (final entry in skips.entries) {
          if (entry.key is! String ||
              (entry.key as String).isEmpty ||
              entry.value is! Map) {
            throw FormatException(tr('备份跳过片头片尾设置无效'));
          }
          final item = entry.value as Map;
          for (final field in const ['intro', 'outro']) {
            if (!item.containsKey(field)) continue;
            final value = item[field];
            if (value is! num ||
                !value.isFinite ||
                value < 0 ||
                value > dramaSkipMaxSeconds) {
              throw FormatException(tr('备份跳过片头片尾设置无效'));
            }
          }
        }
      }
      // 全量备份的直播源：id 必须是安全文件名（恢复时
      // 拼 <id>.txt 落盘，防 ../ 穿越），订阅地址只收
      // http(s)，列表文本总量与导出上限一致。恢复只
      // 落盘、绝不自动抓取订阅地址。
      if (library.containsKey('liveSources')) {
        final rows = library['liveSources'];
        if (rows is! List || rows.length > 1000) {
          throw FormatException(tr('备份直播源无效'));
        }
        final seenLive = <String>{};
        for (final row in rows) {
          if (row is! Map) {
            throw FormatException(tr('备份直播源无效'));
          }
          final id = row['id'];
          final name = row['name'];
          final url = row['url'];
          final ua = row['ua'];
          final text = row['text'];
          if (id is! String ||
              !validSourceId(id) ||
              !seenLive.add(id) ||
              (name != null &&
                  (name is! String || name.runes.length > 200)) ||
              (url != null &&
                  (url is! String ||
                      url.length > 4096 ||
                      (url.isNotEmpty &&
                          !url.startsWith('http://') &&
                          !url.startsWith('https://')))) ||
              (ua != null && (ua is! String || ua.runes.length > 512)) ||
              (text != null && text is! String) ||
              const ['updatedAt', 'channelCount', 'groupCount'].any(
                (key) =>
                    row[key] != null &&
                    (row[key] is! num ||
                        !(row[key] as num).isFinite ||
                        (row[key] as num) < 0),
              )) {
            throw FormatException(tr('备份直播源无效'));
          }
          if (text is String) {
            liveTextTotal += utf8.encode(text).length;
            if (liveTextTotal > _backupLiveTextTotalBytes) {
              throw FormatException(tr('备份直播源无效'));
            }
          }
        }
      }
      if (library['liveLastChannel'] case final Object last) {
        if (last is! Map ||
            last.values.any(
              (value) => value is! String || value.length > 4096,
            )) {
          throw FormatException(tr('备份直播源无效'));
        }
      }
    }
    return data;
  }

  Directory _liveDirectory(String profileId) =>
      Directory('${files.root.path}/users/$profileId/live_sources');

  /// 全量恢复写回备份里的直播源（元数据 + 列表文本 +
  /// 上次频道；空清单表示备份时无直播源，写回空集）。
  /// 只落盘不抓取订阅地址；写失败记日记，不回滚已
  /// 恢复的记录。
  Future<void> _writeRestoredLiveSources(
    String profileId,
    Map<dynamic, dynamic> library,
  ) async {
    final rows = library['liveSources'];
    if (rows is! List) return;
    try {
      final dir = _liveDirectory(profileId);
      await dir.create(recursive: true);
      int count(Map<dynamic, dynamic> row, String key) =>
          row[key] is num ? (row[key] as num).toInt() : 0;
      final meta = <Object?>[];
      for (final row in rows) {
        if (row is! Map) continue;
        final id = row['id'];
        if (id is! String || !validSourceId(id)) continue;
        final ua = row['ua'];
        meta.add({
          'id': id,
          'name': row['name'] is String ? row['name'] : '',
          'url': row['url'] is String ? row['url'] : '',
          'updatedAt': count(row, 'updatedAt'),
          'channelCount': count(row, 'channelCount'),
          'groupCount': count(row, 'groupCount'),
          if (ua is String && ua.isNotEmpty) 'ua': ua,
        });
        final text = row['text'];
        if (text is String) {
          await File('${dir.path}/$id.txt').writeAsString(text, flush: true);
        }
      }
      await File(
        '${dir.path}/sources.json',
      ).writeAsString(jsonEncode(meta), flush: true);
      final last = library['liveLastChannel'];
      if (last is Map) {
        await File('${dir.path}/last_channel.json').writeAsString(
          jsonEncode({
            for (final key in const ['sourceId', 'group', 'name', 'url'])
              key: last[key] is String ? last[key] : '',
          }),
          flush: true,
        );
      }
    } catch (error) {
      DiaryService.add('[备份] 直播源写回失败：$error');
    }
  }

  Future<void> _installBackup(
    Map<String, dynamic> data, {
    Set<String> installedModuleIds = const {},
  }) async {
    final profiles = _readProfiles(data['profiles']);
    final libraries = data['libraries'] as Map;
    final contents = <String, Object?>{
      _settingsFile: {
        ..._settings,
        'displayMode': _displayModes.contains(data['displayMode'])
            ? data['displayMode']
            : 'auto',
        if (data['themeMode'] case final String mode) 'themeMode': mode,
        if (data['language'] case final String language) 'language': language,
        if (ThemeColor.byName(data['themeColor']) case final color?)
          'themeColor': color.name,
        for (final key in _backupFlagDefaults.keys)
          if (data[key] case final bool value) key: value,
        if (data['sourceSwitches'] case final Map switches)
          'sourceSwitches': switches,
        if (data['restrictedOverrides'] case final Map overrides)
          'restrictedOverrides': {
            for (final entry in overrides.entries)
              if (entry.value == true) entry.key: true,
          },
        if (data['sourceNames'] case final Map names)
          'sourceNames': {
            for (final entry in names.entries)
              if (entry.value is String &&
                  (entry.value as String).trim().isNotEmpty)
                entry.key: (entry.value as String).trim(),
          },
        if (data['sourceOrder'] case final List order) 'sourceOrder': order,
        if (data['blurCoversLaunch'] case final String mode)
          'blurCoversLaunch': mode
        else if (data['blurCoversOnLaunch'] case final bool launch)
          'blurCoversLaunch': launch ? 'all' : 'off',
        if (data['backgroundOpacity'] case final num opacity)
          'backgroundOpacity': opacity.toDouble().clamp(0.0, 1.0),
        // replaceAll 会换掉整个存储根目录，旧背景文件随之
        // 消失：备份带了背景图才指向新文件，否则清掉背景
        // 名，不留指向不存在文件的悬空引用。
        'backgroundImage':
            data['backgroundImageData'] is String &&
                _validBackupBackgroundName(data['backgroundImage'])
            ? data['backgroundImage']
            : '',
        if (data['dock'] case final Map dock)
          'dock': DockPreferences.fromJson(
            Map<String, dynamic>.from(dock),
          ).toJson(),
        if (data['header'] case final Map header)
          'header': HeaderPreferences.fromJson(
            Map<String, dynamic>.from(header),
          ).toJson(),
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': profiles.firstWhere((profile) => profile.admin).id,
        if (data['forceLogin'] case final bool force) 'forceLogin': force,
      },
    };
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      contents.addAll({
        _userFile(profile.id, 'history'): library['history'],
        _userFile(profile.id, 'bookshelf'): library['bookshelf'] ?? const [],
        _userFile(profile.id, 'favorites'): {
          'favorites': library['favorites'],
          'followStates': library['followStates'] ?? {},
        },
        _userFile(profile.id, 'followChecks'): const {},
        _userFile(profile.id, 'settings'): {
          'source': library['source'],
          if (library['incognitoBrowse'] case final String mode
              when incognitoBrowseModes.containsKey(mode))
            'incognitoBrowse': mode,
          'playback': library['playback'] ?? {},
          'downloadPreferences': library['downloadPreferences'] ?? {},
          'recentSearches': library['recentSearches'] ?? [],
          'dramaSkips': _cleanDramaSkips(library['dramaSkips']),
        },
      });
    }
    // replaceAll 换整个存储根：备份没带直播源（普通/
    // 旧备份）时，先把本机现有 live_sources 挪到根外
    // 暂存，替换成功后挪回，避免恢复记录顺带删掉直播
    // 源；备份带了直播源（全量）则以备份为准写回。
    // 本机独有用户（不在备份 profiles 里）同样保留，
    // 不能只遍历备份用户把他们的直播源吞掉。
    final coveredLive = {
      for (final profile in profiles)
        if ((libraries[profile.id] as Map).containsKey('liveSources'))
          profile.id,
    };
    final localProfileIds = <String>{
      for (final profile in profiles) profile.id,
    };
    try {
      await for (final entity in Directory(
        '${files.root.path}/users',
      ).list()) {
        if (entity is! Directory) continue;
        final id = entity.path.split(RegExp(r'[/\\]')).last;
        if (RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id)) {
          localProfileIds.add(id);
        }
      }
    } catch (_) {}
    final preservedLive = <String, Directory>{};
    for (final id in localProfileIds) {
      if (coveredLive.contains(id)) continue;
      final dir = _liveDirectory(id);
      final stash = Directory('${files.root.path}.live-$id');
      try {
        if (await stash.exists()) await stash.delete(recursive: true);
        if (await dir.exists()) {
          await dir.rename(stash.path);
          preservedLive[id] = stash;
        }
      } catch (_) {}
    }
    try {
      await files.replaceAll(contents);
    } catch (_) {
      // 替换失败旧根保留：暂存的直播源挪回原位。
      for (final entry in preservedLive.entries) {
        try {
          final dir = _liveDirectory(entry.key);
          await dir.parent.create(recursive: true);
          await entry.value.rename(dir.path);
        } catch (_) {}
      }
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      if (library.containsKey('liveSources')) {
        await _writeRestoredLiveSources(profile.id, library);
      }
    }
    for (final entry in preservedLive.entries) {
      try {
        final dir = _liveDirectory(entry.key);
        await dir.parent.create(recursive: true);
        if (await dir.exists()) await dir.delete(recursive: true);
        await entry.value.rename(dir.path);
      } catch (error) {
        DiaryService.add('[备份] 直播源保留写回失败：$error');
      }
    }
    // 背景图文件在根目录替换后写回（文件名已在校验时
    // 确认为安全图片名）；写失败只清背景设置，不回滚
    // 已恢复的记录。
    var backgroundFailed = false;
    if (data['backgroundImageData'] case final String encoded
        when _validBackupBackgroundName(data['backgroundImage'])) {
      try {
        await File(
          '${files.root.path}/${data['backgroundImage']}',
        ).writeAsBytes(base64Decode(encoded), flush: true);
      } catch (_) {
        backgroundFailed = true;
      }
    }
    await _removeLegacy();
    await _initialize();
    if (backgroundFailed) {
      try {
        await _saveSettings({..._settings, 'backgroundImage': ''});
      } catch (_) {}
    }
    // 全量恢复已装好的模块不再走仓库安装提示；清单里
    // 其余模块（如内置红果、安装失败的）仍按原流程提示。
    _restoredModules = [
      if (data['modules'] case final List modules)
        for (final id in modules.cast<String>())
          if (!installedModuleIds.contains(id)) id,
    ];
    _epoch++;
    _notify();
  }

  Future<void> importBackup(
    String content, {
    Set<String> installedModuleIds = const {},
  }) => _queue(() async {
    _requireAdmin();
    await _installBackup(
      validateBackup(content),
      installedModuleIds: installedModuleIds,
    );
  });

  Future<LocalProfile?> _originalAdmin() async {
    Object? records;
    try {
      final users = await files.read(_usersFile);
      if (users is Map) records = users['profiles'];
    } catch (_) {}
    if (records == null) {
      try {
        final raw = preferences.getString(LocalSnapshot.storageKey);
        final values = raw == null
            ? null
            : (jsonDecode(raw) as Map)['values'] as Map;
        records = jsonDecode(
          (values?['profiles'] as String?) ??
              preferences.getString('profiles') ??
              '[]',
        );
      } catch (_) {}
    }
    for (final row in _list(records)) {
      if (row is Map && row['admin'] == true) {
        try {
          return LocalProfile.fromJson(Map<String, dynamic>.from(row));
        } catch (_) {}
      }
    }
    return null;
  }

  Future<void> recoverBackup(String content, {required String pin}) =>
      _queue(() async {
        if (_configurationError == null) throw StateError(tr('请从设置中恢复备份'));
        final data = validateBackup(content);
        final originalAdmin = await _originalAdmin();
        final backupAdmin = _readProfiles(
          data['profiles'],
        ).firstWhere((profile) => profile.admin);
        final verifier = originalAdmin?.protected == true
            ? originalAdmin!
            : backupAdmin;
        if (!verifier.protected) {
          throw StateError(tr('无法验证管理员身份，请使用包含管理员密码的备份恢复'));
        }
        await _checkPin(verifier, pin);
        await _installBackup(data);
      });

  Future<String> exportRecoveryData() async {
    if (_configurationError == null) throw StateError(tr('请从设置中导出备份'));
    return jsonEncode({
      'app': 'zhenguojian',
      'recovery': true,
      'values': {
        for (final key in preferences.getKeys())
          if (LocalSnapshot.legacy(key)) key: preferences.get(key),
      },
      'files': await files.dump(),
    });
  }

  Future<void> reload() => _queue(() async {
    final previousProfiles = _configurationError == null
        ? jsonEncode(_profiles)
        : null;
    final previousId = _current;
    final previousLocked = locked;
    await preferences.reload();
    await _initialize();
    if (_configurationError == null &&
        previousProfiles == jsonEncode(_profiles) &&
        previousId == _current) {
      _locked = previousLocked;
    } else {
      _epoch++;
    }
    _notify();
  });

  Future<void> _queue(Future<void> Function() action) {
    _writes = _writes
        .catchError((Object _) {})
        .then((_) => _erased ? null : action());
    return _writes;
  }

  @override
  void dispose() {
    _disposed = true;
    _syncListeners.clear();
    _appConfig.dispose();
    super.dispose();
  }
}
