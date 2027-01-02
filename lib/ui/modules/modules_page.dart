import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../lan_module_server.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_account.dart';
import '../../source_modules.dart';
import '../../tvbox_import.dart';
import '../app_scope.dart';
import '../live/live_page.dart';
import '../settings/settings_rows.dart';
import 'lan_transfer_dialog.dart';
import 'module_install.dart';
import 'server_tab.dart';
import '../settings/source_account_view.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/local_file_browser.dart';
import '../widgets/notice_bar.dart';

class ModulesPage extends StatefulWidget {
  const ModulesPage({super.key, required this.store, this.initialTab = 0});
  final LocalStore store;

  /// 打开时落在哪个标签（底栏直播无源引导直达 IPTV 标签）。
  final int initialTab;

  /// IPTV 标签下标：已安装/在线仓库/内置/手动/TVBOX/服务器/IPTV。
  static const iptvTabIndex = 6;

  @override
  State<ModulesPage> createState() => _ModulesPageState();
}

ModuleIndexEntry? _updateFor(SourceModule module, ModuleIndexEntry? entry) =>
    entry != null &&
        module.error.isEmpty &&
        isNewerModuleVersion(entry.version, module.version)
    ? entry
    : null;

Map<String, String> _missingSources(
  LocalStore store,
  AppRepository repository,
) {
  final records = store.missingSourceRecords();
  final downloads = repository.missingSourceDownloads();
  final sources = {
    ...records.follows.keys,
    ...records.history.keys,
    ...downloads.keys,
  }.toList()..sort();
  String describe(String source) => [
    if (records.follows[source] case final count?) tr('收藏 {0} 部', [count]),
    if (records.history[source] case final count?) tr('观看记录 {0} 条', [count]),
    if (downloads[source] case final count?) tr('下载 {0} 集', [count]),
  ].join(tr('，'));
  return {for (final source in sources) source: describe(source)};
}

List<SourceModule> _arranged(List<SourceModule> modules, List<String> order) {
  final byId = {for (final module in modules) module.id: module};
  return [for (final id in order) ?byId.remove(id), ...byId.values];
}

List<String> get _tabLabels => [
  tr('已安装'),
  tr('在线仓库'),
  tr('内置'),
  tr('手动'),
  'TVBOX',
  tr('服务器'),
  'IPTV',
];

/// 已安装分类：SourceModule 没有类型/origin 字段，只能按模块 id
/// 前缀判（CMS cms-、JS js-、DRpy rule-、PY py+12 位哈希，
/// 其余 guo 模块与内置红果算 guo，js/py 合并为 js-py 一类）。
/// 与 explore/source_actions.dart 的 sourceGroupOf 同规则——那边
/// import 本页，无法反向引用，只能复刻；改判定规则两处一起改。
String _moduleGroupOf(SourceModule module) {
  final id = module.id;
  // Go 侧 manifest 写小写 'tvbox'（source_convert.go）；
  // 判定不分大小写，兼容旧版写大写的存量数据。
  if (module.convertedFrom.toLowerCase() == 'tvbox' ||
      RegExp(r'^jar[0-9a-f]{12}$').hasMatch(id)) {
    return 'TVBOX';
  }
  if (id.startsWith('cms-')) return 'cms';
  if (id.startsWith('js-') ||
      id.startsWith('rule-') ||
      RegExp(r'^py[0-9a-f]{12}$').hasMatch(id)) {
    return 'js-py';
  }
  return 'guo';
}

/// 已安装分类行：null 为全部。
const _installedCategories = <String?>[null, 'guo', 'cms', 'js-py', 'TVBOX'];

class _ModulesPageState extends State<ModulesPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(
    length: _tabLabels.length,
    initialIndex: widget.initialTab.clamp(0, _tabLabels.length - 1),
    vsync: this,
  )..addListener(_tabChanged);
  // 上次进入模块页的数据缓存：再次进入首帧直接出列表，
  // 不先闪加载圈再被刷新结果替换（lei 反馈进模块闪一下）。
  // 缓存带身份键：切用户/锁定后刷新会因权限失败，旧身份
  // 的模块列表（含限制级源名）不能继续冒充当前数据。
  static List<SourceModule>? _cachedModules;
  static ModuleStore? _cachedIndex;
  static bool? _cachedGridView;
  static String? _cachedOwner;

  String get _cacheOwner => '${_store.profile.id}|${_store.locked}';

  late List<SourceModule>? _modules =
      _cachedOwner == _cacheOwner ? _cachedModules : null;
  List<String>? _moving;
  String? _error;
  late ModuleStore? _index =
      _cachedOwner == _cacheOwner ? _cachedIndex : null;
  // 刷新代次：并发刷新时旧结果不能盖新结果。
  var _refreshGeneration = 0;
  var _indexGeneration = 0;
  String? _indexError;
  bool _busy = false;
  var _revision = 0;
  String? _storeCategory;
  String? _installedCategory;
  var _gridView = _cachedGridView ?? false;
  var _selecting = false;
  var _searching = false;
  final _searchController = TextEditingController();
  String get _query => _searchController.text.trim().toLowerCase();
  bool _matches(String text) =>
      _query.isEmpty || text.toLowerCase().contains(_query);
  final _checked = <String>{};
  final _groupsScope = FocusScopeNode(
    debugLabel: 'modules-groups',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _detailScope = FocusScopeNode(
    debugLabel: 'modules-detail',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _groupFocus = [for (final _ in _tabLabels) FocusNode()];
  var _detailFocused = false;

  LocalStore get _store => widget.store;

  AppRepository get _repository => AppScope.of(context).repository;

  bool get _canInstall => _store.profile.admin && !_store.locked && !_busy;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refresh();
      _loadIndex();
      _loadGridView();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _tabs.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    super.dispose();
  }

  void _tabChanged() {
    if (!_tabs.indexIsChanging) setState(() {});
  }

  static String _modulesSignature(List<SourceModule>? modules) => [
    for (final module in modules ?? const <SourceModule>[])
      '${module.id}|${module.name}|${module.version}|${module.error}|'
          '${module.adult}|${module.convertedFrom}|${module.description}',
  ].join('\n');

  Future<void> _refresh() async {
    final generation = ++_refreshGeneration;
    // 发起时捕获身份（owner 即 epoch）：请求期间切用户/锁定，
    // 旧身份结果不能写进缓存冒充新身份数据。
    final owner = _cacheOwner;
    try {
      final modules = await _repository.modules();
      if (generation != _refreshGeneration || owner != _cacheOwner) return;
      _cachedModules = modules;
      _cachedOwner = owner;
      if (!mounted) return;
      // 数据与首帧缓存一致时不 setState：进页面瞬间刷新
      // 替换整页正是闪一下的来源。
      if (_error == null &&
          _modulesSignature(_modules) == _modulesSignature(modules)) {
        _modules = modules;
        return;
      }
      setState(() {
        _modules = modules;
        _error = null;
        _revision++;
      });
    } catch (failure) {
      if (mounted && _modules == null) {
        setState(() => _error = '$failure');
      }
    }
  }

  Future<void> _loadIndex({bool manual = false}) async {
    // 有缓存时静默刷新，不先清空成加载圈再填回（闪一下）；
    // 无缓存（首次进/手动刷新失败后）才显示加载状态。
    if (_index == null && _indexError != null) {
      setState(() => _indexError = null);
    }
    final generation = ++_indexGeneration;
    // 同 _refresh：发起捕获 owner，完成时身份不变才写缓存。
    final owner = _cacheOwner;
    try {
      final index = await _repository.moduleIndex();
      if (generation != _indexGeneration || owner != _cacheOwner) return;
      _cachedIndex = index;
      _cachedOwner = owner;
      if (!mounted) return;
      String signatureOf(ModuleStore store) => [
        store.warning,
        for (final entry in store.entries)
          '${entry.id}|${entry.version}|${entry.name}|'
              '${entry.description}|${entry.adult}|${entry.category}|'
              '${entry.unsupported}',
      ].join('\n');
      final signature = signatureOf(index);
      final current = _index;
      final currentSignature = current == null
          ? null
          : signatureOf(current);
      if (_indexError == null && signature == currentSignature) {
        _index = index;
        return;
      }
      setState(() {
        _index = index;
        _indexError = null;
      });
    } catch (failure) {
      // 有缓存时静默刷新失败保留旧数据，不闪错误提示；
      // 手动刷新失败必须有反馈，否则以为已是最新。
      if (!mounted) return;
      if (_index == null) {
        setState(() => _indexError = '$failure');
      } else if (manual) {
        _show('$failure', kind: NoticeKind.error);
      }
    }
  }

  void _show(String message, {NoticeKind kind = NoticeKind.info}) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(noticeBar(message, kind: kind));
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } catch (failure) {
      _show('$failure', kind: NoticeKind.error);
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<void> _installIndexed(ModuleIndexEntry entry) => _run(
    () async => _install(
      await _repository.prepareModule(
        indexed: entry.id,
        bundled: entry.bundled,
      ),
    ),
  );

  /// 确认并安装一个已准备好的模块。TVBOX 多仓配置先弹窗选仓
  /// 再按所选地址重新准备；配置随附的 lives 直播源在站源安装
  /// 后一并导入 IPTV；最后汇总提示（安装数/直播数/跳过数）。
  Future<void> _install(SourceModule module) async {
    if (!mounted) return;
    final hasSites = module.token.isNotEmpty || module.batch.isNotEmpty;
    if (!hasSites &&
        module.batchLives.isEmpty &&
        module.batchWarehouses.isNotEmpty) {
      final chosen = await showDialog<TvBoxWarehouse>(
        context: context,
        builder: (_) => _WarehouseDialog(warehouses: module.batchWarehouses),
      );
      if (chosen == null || !mounted) return;
      await _install(await _repository.prepareModule(url: chosen.url));
      return;
    }
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => _ModuleDialog(module: module, install: true),
    );
    if (accepted != true || !mounted) return;
    final parts = <String>[];
    var kind = NoticeKind.success;
    if (hasSites) {
      final result = await _applyInstall(module);
      parts.add(result.warning ?? tr('{0} 已安装', [module.name]));
      if (result.warning != null) kind = NoticeKind.info;
    }
    if (module.batchLives.isNotEmpty) {
      final lives = await importTvBoxLives(
        root: _store.files.root,
        profileId: _store.profile.id,
        lives: module.batchLives,
      );
      if (lives.imported > 0) {
        parts.add(
          tr('直播源已导入 {0} 个（{1} 个频道），在 IPTV 里看', [
            lives.imported,
            lives.channels,
          ]),
        );
      }
      if (lives.failures.isNotEmpty) {
        kind = NoticeKind.info;
        parts.add(
          tr('{0} 个直播源导入失败：{1}', [
            lives.failures.length,
            lives.failures.join(tr('；')),
          ]),
        );
      }
    }
    if (module.batchSkipped.isNotEmpty) {
      kind = NoticeKind.info;
      parts.add(
        tr('{0} 项无法转换或未导入，已跳过（原因见确认页）', [
          module.batchSkipped.length,
        ]),
      );
    }
    if (parts.isEmpty) {
      kind = NoticeKind.info;
      parts.add(tr('没有可安装的站源'));
    }
    _show(parts.join(tr('；')), kind: kind);
  }

  Future<({int installed, String? warning})> _applyInstall(
    SourceModule module,
  ) => applyModuleInstall(_repository, _store, module);

  Future<void> _installAll(List<ModuleIndexEntry> entries) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: tr('安装 {0} 个站源？', [entries.length]),
        message: tr('这些站源会逐个安装并启用。'),
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          entries,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  /// 本地添加源：可多选，一次选多个源一起添加。电视没有系统
  /// 文件管理器，用内置文件浏览（遥控可操作）；手机/平板走
  /// 系统选择器，设备没有文件管理器时回落内置浏览。
  /// 单个文件走原来的确认弹窗；多个文件逐个转换安装，
  /// 失败的跳过并汇总提示。
  Future<void> _installFile() async {
    final television =
        AppScope.formFactorOf(context) == FormFactor.television;
    if (television) {
      final picked = await showLocalFileBrowser(
        context,
        title: tr('选择本地源文件'),
        extensions: const ['zip', 'js', 'py', 'json', 'txt'],
      );
      if (picked == null || picked.isEmpty || !mounted) return;
      await _run(() => _installPaths(picked));
      return;
    }
    await _run(() async {
      final List<PlatformFile> files;
      try {
        files = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['zip', 'js', 'py', 'json', 'txt'],
        );
      } on PlatformException catch (error) {
        if (error.code != 'explorer_not_found') rethrow;
        if (!mounted) return;
        final picked = await showLocalFileBrowser(
          context,
          title: tr('选择本地源文件'),
          extensions: const ['zip', 'js', 'py', 'json', 'txt'],
        );
        if (picked == null || picked.isEmpty) return;
        await _installPaths(picked);
        return;
      }
      if (files.isEmpty) return;
      Future<String> locate(PlatformFile file, int index) async {
        final location = file.path;
        if (location != null) return location;
        final size = await file.length();
        if (size == null || size > 8 * 1024 * 1024) {
          throw AppFailure(tr('安装包过大或无法读取'));
        }
        final target = path.join(
          (await getApplicationCacheDirectory()).path,
          'module-picked-$index${path.extension(file.name)}',
        );
        await File(target).writeAsBytes(await file.readAsBytes());
        return target;
      }

      final paths = <String>[];
      for (final (index, file) in files.indexed) {
        paths.add(await locate(file, index));
      }
      await _installPaths(paths);
    });
  }

  Future<void> _installPaths(List<String> paths) async {
    if (paths.length == 1) {
      await _install(await _repository.prepareModule(file: paths.single));
      return;
    }
    final epoch = _store.profileEpoch;
    var succeeded = 0;
    final failures = <String>[];
    final notices = <String>[];
    for (final pickedPath in paths) {
      if (!_store.profile.admin ||
          _store.locked ||
          _store.profileEpoch != epoch) {
        break;
      }
      try {
        final prepared = await _repository.prepareModule(file: pickedPath);
        if (prepared.batchLives.isNotEmpty ||
            prepared.batchWarehouses.isNotEmpty ||
            (prepared.token.isEmpty && prepared.batch.isEmpty)) {
          // TVBOX 配置要走确认弹窗（选仓/导入直播/看跳过原因），
          // 不能像普通源文件那样直接批量安装。
          await _install(prepared);
          succeeded++;
          continue;
        }
        final result = await _applyInstall(prepared);
        succeeded += result.installed;
        if (result.warning != null) notices.add(result.warning!);
      } catch (failure) {
        failures.add(
          tr('{0}：{1}', [path.basename(pickedPath), failure]),
        );
      }
    }
    _show(
      [
        tr('已{0} {1} 个站源', [tr('安装'), succeeded]),
        if (failures.isNotEmpty)
          tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
        ...notices,
      ].join(tr('，')),
      kind: failures.isEmpty ? NoticeKind.success : NoticeKind.info,
    );
  }

  Future<void> _installAddress() async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => const _AddressDialog(),
    );
    if (address == null || address.isEmpty) return;
    await _run(
      () async => _install(await _repository.prepareModule(url: address)),
    );
  }

  Future<void> _installManualCMS() async {
    final input = await showDialog<({String name, String api})>(
      context: context,
      builder: (_) => const _ManualCMSDialog(),
    );
    if (input == null || input.api.isEmpty) return;
    await _run(
      () async => _install(
        await _repository.prepareModule(url: input.api, name: input.name),
      ),
    );
  }

  /// TVBOX 配置链接导入：粘贴配置地址，Go 侧解析 sites 批量
  /// 转换安装（CMS/JS/PY），jar 等不支持的逐项标注，lives
  /// 直播源一并导入 IPTV，多仓地址先选仓。
  Future<void> _installTvBox() async {
    final input = await showDialog<String>(
      context: context,
      builder: (_) => const _TvBoxAddressDialog(),
    );
    if (input == null || input.isEmpty) return;
    final String address;
    try {
      address = normalizeTvBoxAddress(input);
    } on FormatException catch (failure) {
      _show(failure.message, kind: NoticeKind.error);
      return;
    }
    await _run(
      () async => _install(await _repository.prepareModule(url: address)),
    );
  }

  Future<void> _installLan() async {
    final payload = await showLanTransferDialog(
      context,
      config: const LanTransferConfig(
        title: '局域网传输安装',
        hint: '提交模块下载地址，或上传 .zip 模块包 / .js / .py / .json / .txt 源文件，提交后请在目标设备确认安装。',
        urlPlaceholder: 'https://…/module.zip',
      ),
      guide: '用同一局域网下的手机或电脑扫码，或在浏览器打开下方地址，即可发送下载地址或上传本地源文件。',
    );
    if (payload == null || !mounted) return;
    await _run(() async {
      switch (payload) {
        case LanModuleUrl(:final url):
          await _install(await _repository.prepareModule(url: url));
        case LanModuleFile(:final path):
          try {
            await _install(await _repository.prepareModule(file: path));
          } finally {
            try {
              await File(path).delete();
            } catch (_) {}
          }
      }
    });
  }

  Future<void> _uninstall(SourceModule module) async {
    if (await _confirmUninstall(module)) await _remove(module);
  }

  Future<bool> _confirmUninstall(SourceModule module) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('卸载 {0}？', [module.name])),
        content: Text(tr('该站源的收藏、观看记录和已下载视频会保留，但在重新安装前不再显示，正在下载的集会暂停。')),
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
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('卸载')),
            ),
          ),
        ],
      ),
    );
    return accepted == true;
  }

  Future<void> _remove(SourceModule module) => _run(() async {
    if (_repository.supportsDownloads && SourceSite.isAvailable(module.id)) {
      await _repository.controlDownloads('pauseSource', id: module.id);
    }
    await _repository.uninstallModule(module.id);
    _show(tr('{0} 已卸载', [module.name]), kind: NoticeKind.success);
  });

  Future<void> _toggle(SourceModule module, bool value) {
    final repository = _repository;
    return saveSetting(context, () async {
      await _store.setSourceEnabled(module.id, value);
      if (!value && repository.supportsDownloads) {
        await repository.controlDownloads('pauseSource', id: module.id);
      }
    });
  }

  ValueChanged<bool>? _toggleFor(SourceModule module) =>
      _store.profile.admin &&
          module.error.isEmpty &&
          SourceSite.isAvailable(module.id)
      ? (value) => _toggle(module, value)
      : null;

  /// 限制级手动标记只给 cms/js-py 源，guo/内置不加。开关状态为
  /// 有效限制级（模块自带 adult 或手动标记）；自带 adult 的锁定
  /// 不可关（禁用 + tooltip 说明）。
  bool _showRestricted(SourceModule module) =>
      _moduleGroupOf(module) != 'guo';

  bool _restrictedOf(SourceModule module) =>
      module.adult || SourceSite.isAdult(module.id);

  bool _restrictedLocked(SourceModule module) =>
      module.adult ||
      (SourceSite.isAdult(module.id) &&
          !_store.restrictedOverride(module.id));

  ValueChanged<bool>? _restrictedToggleFor(SourceModule module) =>
      _showRestricted(module) &&
          _store.profile.admin &&
          !_restrictedLocked(module)
      ? (value) => saveSetting(
          context,
          () => _store.setRestrictedOverride(module.id, value),
        )
      : null;

  /// 图册/列表选择只存本机 SharedPreferences（同 liveGridView 的
  /// 界面偏好定位），不进备份；LocalStore 不在本组改动范围，
  /// 故在此直存直读。
  Future<void> _loadGridView() async {
    final preferences = await SharedPreferences.getInstance();
    final value = preferences.getBool('modulesGridView') ?? false;
    _cachedGridView = value;
    if (mounted && value != _gridView) {
      setState(() => _gridView = value);
    }
  }

  void _toggleGridView() {
    final value = !_gridView;
    _cachedGridView = value;
    setState(() => _gridView = value);
    unawaited(
      SharedPreferences.getInstance().then(
        (preferences) => preferences.setBool('modulesGridView', value),
      ),
    );
  }

  bool _toggleable(SourceModule module) =>
      module.error.isEmpty && SourceSite.isAvailable(module.id);

  /// 批量启用/停用：targets 已按当前分类（或勾选）圈定；
  /// 出错/不可用的源跳过（同单个开关的禁用条件），逐个执行，
  /// 失败的不中断其余，最后汇总。
  Future<void> _batchToggle(List<SourceModule> targets, bool value) async {
    final usable = [
      for (final module in targets)
        if (_toggleable(module)) module,
    ];
    if (usable.isEmpty) {
      _show(value ? tr('没有可启用的站源') : tr('没有可停用的站源'));
      return;
    }
    await _run(() async {
      var done = 0;
      var failed = 0;
      for (final (index, module) in usable.indexed) {
        if (!_store.profile.admin || _store.locked) {
          failed += usable.length - index;
          break;
        }
        try {
          await _store.setSourceEnabled(module.id, value);
          done++;
          // 暂停下载失败不影响已写入的启停状态，不计失败。
          if (!value && _repository.supportsDownloads) {
            try {
              await _repository.controlDownloads('pauseSource', id: module.id);
            } catch (_) {}
          }
        } catch (_) {
          failed++;
        }
      }
      final skipped = targets.length - usable.length;
      _show(
        [
          tr('已{0} {1} 个站源', [value ? tr('启用') : tr('停用'), done]),
          if (skipped > 0) tr('跳过 {0} 个', [skipped]),
          if (failed > 0) tr('{0} 个失败', [failed]),
        ].join(tr('，')),
        kind: failed == 0 ? NoticeKind.success : NoticeKind.info,
      );
    });
  }

  /// 批量删除（一键删除与勾选删除共用）：先确认，再逐个卸载，
  /// 失败跳过汇总；删掉的从勾选里清掉。
  Future<void> _batchDelete(
    List<SourceModule> targets, {
    required bool allInCategory,
  }) async {
    if (targets.isEmpty) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        // 标明范围：一键删当前分类全部 vs 只删勾选，防误确认。
        title: Text(
          allInCategory
              ? tr('删除当前分类全部 {0} 个站源？', [targets.length])
              : tr('删除已选 {0} 个站源？', [targets.length]),
        ),
        content: Text(tr('该站源的收藏、观看记录和已下载视频会保留，但在重新安装前不再显示，正在下载的集会暂停。')),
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
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('删除')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await _run(() async {
      var done = 0;
      var failed = 0;
      final succeeded = <String>[];
      for (final (index, module) in targets.indexed) {
        if (!_store.profile.admin || _store.locked) {
          failed += targets.length - index;
          break;
        }
        try {
          // 暂停下载失败不挡卸载本身。
          if (_repository.supportsDownloads &&
              SourceSite.isAvailable(module.id)) {
            try {
              await _repository.controlDownloads('pauseSource', id: module.id);
            } catch (_) {}
          }
          await _repository.uninstallModule(module.id);
          done++;
          succeeded.add(module.id);
        } catch (_) {
          failed++;
        }
      }
      // 只清删掉的勾选，失败的留着方便直接重试。
      if (mounted) {
        setState(() => _checked.removeAll(succeeded));
      }
      _show(
        [
          tr('已{0} {1} 个站源', [tr('删除'), done]),
          if (failed > 0) tr('{0} 个失败', [failed]),
        ].join(tr('，')),
        kind: failed == 0 ? NoticeKind.success : NoticeKind.info,
      );
    });
  }

  /// 已安装分类行：全部/guo/cms/js-py 在左（可横滑），右边
  /// 图册/列表切换与选择按钮。切分类清勾选，避免勾选跨分类。
  Widget _categoryRow(List<SourceModule> modules) => Row(
    children: [
      Expanded(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            spacing: 8,
            children: [
              for (final category in _installedCategories)
                ChoiceChip(
                  label: Text(
                    category == null
                        ? tr('全部 {0}', [modules.length])
                        : '$category ${modules.where((module) => _moduleGroupOf(module) == category).length}',
                  ),
                  selected: _installedCategory == category,
                  onSelected: (_) {
                    // 重按当前分类不算切换，别清掉已勾选。
                    if (category == _installedCategory) return;
                    setState(() {
                      _installedCategory = category;
                      _checked.clear();
                    });
                  },
                ),
            ],
          ),
        ),
      ),
      const SizedBox(width: 8),
      BarButton(
        icon: _gridView
            ? Icons.view_list_rounded
            : Icons.grid_view_rounded,
        tooltip: _gridView ? tr('列表') : tr('图册'),
        onPressed: _toggleGridView,
      ),
      FocusRing(
        radius: 20,
        child: TextButton(
          // 退出选择模式不受 busy 限制，批量执行中也能点完成。
          onPressed: _selecting || _canInstall
              ? () => setState(() {
                  _selecting = !_selecting;
                  if (!_selecting) _checked.clear();
                })
              : null,
          child: Text(_selecting ? tr('完成') : tr('选择')),
        ),
      ),
    ],
  );

  /// 选择模式批量栏：一键三钮对当前分类全部源，启用/停用/删除
  /// 只对当前分类里勾选的源。
  Widget _batchBar(List<SourceModule> filtered) {
    final checked = [
      for (final module in filtered)
        if (_checked.contains(module.id)) module,
    ];
    final enabled = _canInstall;
    Widget button(String label, VoidCallback? onPressed) => FocusRing(
      radius: 20,
      child: FilledButton.tonal(
        style: _cardButton(Theme.of(context).colorScheme),
        onPressed: onPressed,
        child: Text(label),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Text(
          tr('已选 {0} 个', [checked.length]),
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            button(
              tr('一键启用'),
              enabled && filtered.isNotEmpty
                  ? () => _batchToggle(filtered, true)
                  : null,
            ),
            button(
              tr('一键停用'),
              enabled && filtered.isNotEmpty
                  ? () => _batchToggle(filtered, false)
                  : null,
            ),
            button(
              tr('一键删除'),
              enabled && filtered.isNotEmpty
                  ? () => _batchDelete(filtered, allInCategory: true)
                  : null,
            ),
            button(
              tr('启用'),
              enabled && checked.isNotEmpty
                  ? () => _batchToggle(checked, true)
                  : null,
            ),
            button(
              tr('停用'),
              enabled && checked.isNotEmpty
                  ? () => _batchToggle(checked, false)
                  : null,
            ),
            button(
              tr('删除'),
              enabled && checked.isNotEmpty
                  ? () => _batchDelete(checked, allInCategory: false)
                  : null,
            ),
          ],
        ),
      ],
    );
  }

  String _displayName(SourceModule module) =>
      SourceSite.nameOverride(module.id) ?? module.name;

  Future<void> _rename(SourceModule module) async {
    if (!_store.profile.admin || _store.locked) return;
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(
        initial: _displayName(module),
        original: module.name,
      ),
    );
    if (result == null || !mounted) return;
    // 与原名相同或清空都恢复原名（删改名记录）。
    final name = result.trim() == module.name ? '' : result.trim();
    await saveSetting(context, () => _store.setSourceName(module.id, name));
    if (mounted) setState(() => _revision++);
  }

  Future<void> _details(SourceModule module) => showDialog<void>(
    context: context,
    builder: (_) => _ModuleDialog(module: module, install: false),
  );

  Future<void> _menu(SourceModule module, ModuleIndexEntry? update) =>
      showDialog<void>(
        context: context,
        builder: (menu) => ListenableBuilder(
          listenable: _store,
          builder: (menu, _) {
            final enabled = _canInstall;
            return _ModuleMenu(
              module: module,
              update: update,
              enabled: _store.sourceEnabled(module.id),
              onToggle: _toggleFor(module),
              restricted: _showRestricted(module)
                  ? _restrictedOf(module)
                  : null,
              restrictedLocked: _restrictedLocked(module),
              onRestrictedChanged: _restrictedToggleFor(module),
              admin: _store.profile.admin,
              onUpdate: update != null && enabled
                  ? () {
                      Navigator.pop(menu);
                      _installIndexed(update);
                    }
                  : null,
              onUninstall: enabled
                  ? () async {
                      if (!await _confirmUninstall(module) || !menu.mounted) {
                        return;
                      }
                      Navigator.pop(menu);
                      await _remove(module);
                    }
                  : null,
            );
          },
        ),
      );

  Widget _list(List<Widget> children) => ListView.separated(
    padding: AppScope.of(context).television
        ? const EdgeInsets.fromLTRB(24, 8, televisionInset, 27)
        : const EdgeInsets.fromLTRB(16, 8, 16, 24),
    itemCount: children.length,
    itemBuilder: (_, index) => children[index],
    separatorBuilder: (_, _) => const SizedBox(height: 12),
  );

  Future<void> _reorder(List<SourceModule> modules, int from, int to) async {
    final ids = [for (final module in modules) module.id];
    ids.insert(to, ids.removeAt(from));
    setState(() => _moving = ids);
    await saveSetting(context, () => _store.setSourceOrder(ids));
    if (mounted) setState(() => _moving = null);
  }

  Widget _reorderable(
    List<SourceModule> modules,
    List<Widget> header,
    Widget Function(SourceModule) card,
  ) => ReorderableListView(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    buildDefaultDragHandles: false,
    header: header.isEmpty
        ? null
        : Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(spacing: 12, children: header),
          ),
    onReorderItem: (from, to) => _reorder(modules, from, to),
    proxyDecorator: (child, _, animation) => ScaleTransition(
      scale: Tween(begin: 1.0, end: 1.03).animate(animation),
      child: Material(type: MaterialType.transparency, child: child),
    ),
    children: [
      for (final (index, module) in modules.indexed)
        ReorderableDelayedDragStartListener(
          key: ValueKey(module.id),
          index: index,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: card(module),
          ),
        ),
    ],
  );

  Widget _installedTab() {
    final modules = switch (_modules) {
      final loaded? => _arranged(
        loaded,
        _moving ?? [for (final site in SourceSite.allValues) site.id],
      ),
      null => null,
    };
    final enabled = _canInstall;
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in _index?.entries ?? const <ModuleIndexEntry>[]) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    void check(SourceModule module, bool value) => setState(
      () => value ? _checked.add(module.id) : _checked.remove(module.id),
    );
    Widget card(SourceModule module) => _InstalledCard(
      key: ValueKey(module.id),
      module: module,
      update: _updateFor(module, latest[module.id]),
      enabled: _store.sourceEnabled(module.id),
      onToggle: _toggleFor(module),
      admin: _store.profile.admin,
      revision: _revision,
      selecting: _selecting,
      checked: _checked.contains(module.id),
      onCheck: (value) => check(module, value),
      restricted: _showRestricted(module) ? _restrictedOf(module) : null,
      restrictedLocked: _restrictedLocked(module),
      onRestrictedChanged: _restrictedToggleFor(module),
      onRename: _selecting ? null : () => _rename(module),
      onDetails: AppScope.of(context).television
          ? () => _menu(module, _updateFor(module, latest[module.id]))
          : () => _details(module),
      onUpdate: enabled ? () => _installIndexed(latest[module.id]!) : null,
      onUninstall: enabled ? () => _uninstall(module) : null,
    );
    Widget gridCard(SourceModule module) => _InstalledGridCard(
      key: ValueKey(module.id),
      module: module,
      update: _updateFor(module, latest[module.id]),
      enabled: _store.sourceEnabled(module.id),
      onToggle: _toggleFor(module),
      selecting: _selecting,
      checked: _checked.contains(module.id),
      onCheck: (value) => check(module, value),
      restricted: _showRestricted(module) ? _restrictedOf(module) : null,
      restrictedLocked: _restrictedLocked(module),
      onRestrictedChanged: _restrictedToggleFor(module),
      onTap: AppScope.of(context).television
          ? () => _menu(module, _updateFor(module, latest[module.id]))
          : () => _details(module),
      onRename: _selecting ? null : () => _rename(module),
      onUninstall: enabled ? () => _uninstall(module) : null,
    );
    if (modules == null) {
      return _list([
        if (_error case final error?) _Note(error),
        if (_error == null) const _Loading(),
      ]);
    }
    final filtered = [
      for (final module in modules)
        if ((_installedCategory == null ||
                _moduleGroupOf(module) == _installedCategory) &&
            (_matches(_displayName(module)) ||
                _matches(module.id) ||
                _matches(module.description)))
          module,
    ];
    final header = <Widget>[
      if (_error case final error?) _Note(error),
      _categoryRow(modules),
      if (_selecting) _batchBar(filtered),
    ];
    if (filtered.isEmpty) {
      return _list([
        ...header,
        _Note(
          modules.isEmpty
              ? tr('还没有安装模块。站源以模块的形式提供，可以从在线仓库、内置或手动安装。')
              : _query.isNotEmpty
              ? tr('没有找到匹配的模块。')
              : tr('本分类还没有站源。'),
        ),
      ]);
    }
    if (_gridView) {
      final television = AppScope.of(context).television;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: television
                ? const EdgeInsets.fromLTRB(24, 8, televisionInset, 12)
                : const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: header,
            ),
          ),
          Expanded(
            child: GridView.builder(
              padding: television
                  ? const EdgeInsets.fromLTRB(24, 0, televisionInset, 27)
                  : const EdgeInsets.fromLTRB(16, 0, 16, 24),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 280,
                mainAxisExtent: 176,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
              ),
              itemCount: filtered.length,
              itemBuilder: (_, index) => gridCard(filtered[index]),
            ),
          ),
        ],
      );
    }
    // 拖拽排序只在全部+列表+非选择时：分类子集/图册/勾选下
    // 排序会把子集顺序写回，语义不清，直接禁用。
    if (modules.length > 1 &&
        _query.isEmpty &&
        _installedCategory == null &&
        !_selecting &&
        _store.profile.admin &&
        !_store.locked &&
        !AppScope.of(context).television) {
      return _reorderable(modules, header, card);
    }
    return _list([...header, for (final module in filtered) card(module)]);
  }

  Widget _catalogTab({required bool bundled}) {
    final enabled = _canInstall;
    final installed = {for (final module in _modules ?? const []) module.id};
    final missing = _missingSources(_store, _repository);
    final warning = bundled ? '' : _index?.warning ?? '';
    final listed = [
      for (final entry in _index?.entries ?? const <ModuleIndexEntry>[])
        if (entry.bundled == bundled) entry,
    ];
    final uninstalled = [
      for (final entry in listed)
        if (!installed.contains(entry.id)) entry,
    ];
    final categories = bundled
        ? const <String>[]
        : [
            for (final title in moduleCategoryOrder)
              if (listed.any((entry) => entry.categoryTitle == title)) title,
          ];
    final selected = categories.contains(_storeCategory)
        ? _storeCategory
        : null;
    final entries =
        [
          for (final entry in uninstalled)
            if ((selected == null || entry.categoryTitle == selected) &&
                (_matches(entry.name) ||
                    _matches(entry.id) ||
                    _matches(entry.description) ||
                    _matches(entry.categoryTitle)))
              entry,
        ]..sort(
          (a, b) => (missing.containsKey(a.id) ? 0 : 1).compareTo(
            missing.containsKey(b.id) ? 0 : 1,
          ),
        );
    final installable = [
      for (final entry in entries)
        if (!entry.unsupported) entry,
    ];
    return _list([
      if (warning.isNotEmpty) _Note(warning),
      if (bundled)
        _Note(tr('红果短剧已合并为内置站源（本地核心取流，支持发现、搜索、完整分集、播放与下载），默认启用，可在「已安装」里停用或删除后在此重新加入。')),
      if (!bundled && categories.isNotEmpty)
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            spacing: 8,
            children: [
              ChoiceChip(
                label: Text(tr('全部 {0}', [listed.length])),
                selected: selected == null,
                onSelected: (_) => setState(() => _storeCategory = null),
              ),
              for (final title in categories)
                ChoiceChip(
                  label: Text(
                    '$title ${listed.where((entry) => entry.categoryTitle == title).length}',
                  ),
                  selected: selected == title,
                  onSelected: (_) =>
                      setState(() => _storeCategory = title),
                ),
            ],
          ),
        ),
      if (!bundled && installable.isNotEmpty)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.download_rounded,
              title: selected == null
                  ? tr('安装全部站源')
                  : tr('安装本分类全部站源'),
              subtitle: tr('在线仓库里还有 {0} 个未安装', [installable.length]),
              enabled: enabled,
              onTap: enabled ? () => _installAll(installable) : null,
            ),
          ],
        ),
      if (_indexError ?? _error case final error?)
        _Note(error)
      else if (_index == null || _modules == null)
        const _Loading()
      else if (listed.isEmpty && warning.isEmpty)
        _Note(bundled ? tr('这个安装包没有内置模块。') : tr('仓库里还没有模块。'))
      else if (entries.isEmpty && listed.isNotEmpty)
        _Note(
          _query.isNotEmpty
              ? tr('没有找到匹配的模块。')
              : bundled
              ? tr('内置模块都已安装。')
              : selected == null
              ? tr('仓库里的模块都已安装。')
              : tr('本分类模块都已安装。'),
        )
      else
        for (final entry in entries)
          _IndexCard(
            entry: entry,
            records: missing[entry.id],
            onInstall: enabled && !entry.unsupported
                ? () => _installIndexed(entry)
                : null,
          ),
    ]);
  }

  Widget _manualTab() {
    final enabled = _canInstall;
    return _list([
      GroupCard(
        children: [
          SettingsTile(
            title: tr('选择本地文件'),
            subtitle: tr(
              '可多选，多个源一起添加；支持 .zip 模块包、.js 源、.py 源与 CMS 配置/订阅 JSON，转换后安装（电视用内置文件浏览）',
            ),
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('输入下载地址'),
            subtitle: tr('模块包、.js 源、CMS 接口或订阅地址，转换后安装'),
            enabled: enabled,
            onTap: enabled ? _installAddress : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('手动添加 CMS 源'),
            subtitle: tr('填名称和采集接口地址（api.php/provide/vod/ 一类）'),
            enabled: enabled,
            onTap: enabled ? _installManualCMS : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('局域网传输安装'),
            subtitle: tr('同一局域网下扫码发送地址或上传 .zip / .js / .py / .json / .txt 源文件'),
            enabled: enabled,
            onTap: enabled ? _installLan : null,
          ),
        ],
      ),
    ]);
  }

  /// TVBOX 标签：输入/粘贴 TVBOX 配置链接（或选本地配置
  /// 文件）批量导入。sites 里的 CMS（type 0/1）、JS/PY
  /// （.js/.py）转换安装，jar 爬虫（csp_ 类）等不支持的在
  /// 确认页逐项标注原因，lives 直播源一并导入 IPTV。
  Widget _tvboxTab() {
    final enabled = _canInstall;
    return _list([
      GroupCard(
        children: [
          SettingsTile(
            title: tr('输入 TVBOX 配置地址'),
            subtitle: tr('粘贴配置链接，批量安装其中可支持的站源，直播源一并导入'),
            enabled: enabled,
            onTap: enabled ? _installTvBox : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('选择本地配置文件'),
            subtitle: tr('导入本机的 TVBOX 配置 JSON（或 base64 编码配置）'),
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
        ],
      ),
      _Note(
        tr(
          '支持 TVBOX 标准配置：sites 里的 CMS（type 0/1）、JS/PY 源（api 为 .js/.py 链接，ext 参数透传）会转换安装；jar 爬虫（csp_ 类）安卓版可装可跑（下载配置 spider jar 运行），iOS/Mac 会在确认页逐项标注跳过；T4、本地代理等无法运行的站点同样逐项标注原因，不会隐藏。lives 直播源导入到 IPTV；parses 解析接口不导入，播放走站源自身线路。多仓配置会先让你选择一个仓库。',
        ),
      ),
    ]);
  }

  /// 服务器标签：飞牛影视/Jellyfin/Emby 私有影视服务器。
  Widget _serverTab() => ServerTab(canEdit: _canInstall);

  /// IPTV 标签：直播源与频道管理（图册/列表切换、添加、
  /// 刷新/删除都在 LivePage 工具行与源管理弹窗里）。
  Widget _iptvTab() => LivePage(store: _store, embedded: true);

  Widget? _searchButton() => _tabs.index <= 1
      ? BarButton(
          icon: _searching
              ? Icons.search_off_rounded
              : Icons.search_rounded,
          tooltip: tr('搜索模块'),
          onPressed: () => setState(() {
            _searching = !_searching;
            if (!_searching) _searchController.clear();
          }),
        )
      : null;

  /// 模块搜索框：范围随当前标签（已安装搜已安装、在线仓库
  /// 搜在线仓库），输入即过滤。
  Widget _searchBar() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
    child: TextField(
      controller: _searchController,
      autofocus: true,
      decoration: InputDecoration(
        hintText: _tabs.index == 0 ? tr('搜索已安装模块') : tr('搜索在线仓库模块'),
        prefixIcon: const Icon(Icons.search_rounded),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                icon: const Icon(Icons.clear_rounded),
                tooltip: tr('清除'),
                onPressed: () => setState(_searchController.clear),
              ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
        isDense: true,
      ),
      onChanged: (_) => setState(() {}),
    ),
  );

  Widget? _refreshButton() => _tabs.index == 1
      ? BarButton(
          icon: Icons.refresh_rounded,
          tooltip: tr('刷新'),
          onPressed: _index == null && _indexError == null
              ? null
              : () => _loadIndex(manual: true),
        )
      : null;

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: TabBar(
      controller: _tabs,
      // 六个标签一行排开（已安装/在线仓库/内置/手动/TVBOX/IPTV），
      // 收紧标签内边距让常规手机宽度一屏放得下，窄屏仍可横滑。
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelPadding: const EdgeInsets.symmetric(horizontal: 14),
      labelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      unselectedLabelStyle: const TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w500,
      ),
      tabs: [for (final label in _tabLabels) Tab(text: label)],
    ),
  );

  Widget _body() => Column(
    children: [
      if (_busy) const LinearProgressIndicator(),
      if (_searching && _tabs.index <= 1) _searchBar(),
      Expanded(
        child: TabBarView(
          controller: _tabs,
          children: [
            _installedTab(),
            _catalogTab(bundled: false),
            _catalogTab(bundled: true),
            _manualTab(),
            _tvboxTab(),
            _serverTab(),
            _iptvTab(),
          ],
        ),
      ),
    ],
  );

  Widget _content() => switch (_tabs.index) {
    0 => _installedTab(),
    1 => _catalogTab(bundled: false),
    2 => _catalogTab(bundled: true),
    3 => _manualTab(),
    4 => _tvboxTab(),
    5 => _serverTab(),
    _ => _iptvTab(),
  };

  void _select(int index) => _tabs.index = index;

  FocusNode? _detailTarget({required bool resume}) {
    final last = _detailScope.focusedChild;
    if (resume && last != null && last.canRequestFocus) return last;
    final first = FocusTraversalGroup.of(
      context,
    ).findFirstFocus(_detailScope, ignoreCurrentFocus: true);
    return first == _detailScope ? null : first;
  }

  KeyEventResult _onGroupsKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    final target = _detailTarget(resume: true);
    if (target == null) return KeyEventResult.ignored;
    revealFocus(target);
    return KeyEventResult.handled;
  }

  KeyEventResult _onDetailKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus;
    if (focus != null && focus.focusInDirection(TraversalDirection.left)) {
      return KeyEventResult.handled;
    }
    revealFocus(_groupFocus[_tabs.index]);
    return KeyEventResult.handled;
  }

  Widget _groupList() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(televisionInset, 27, 12, 0),
        child: SizedBox(
          height: 48,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                tr('模块'),
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ),
        ),
      ),
      Expanded(
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(televisionInset, 4, 16, 27),
            children: [
              for (final (index, label) in _tabLabels.indexed)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: SettingsGroupItem(
                    label: label,
                    selected: index == _tabs.index,
                    focusNode: _groupFocus[index],
                    autofocus: index == _tabs.index,
                    onTap: () => _select(index),
                    onFocus: () => _select(index),
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _detail() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 27, televisionInset, 0),
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    _tabLabels[_tabs.index],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              ?_searchButton(),
              ?_refreshButton(),
            ],
          ),
        ),
      ),
      if (_searching && _tabs.index <= 1) _searchBar(),
      if (_busy) const LinearProgressIndicator(),
      Expanded(
        child: KeyedSubtree(key: ValueKey(_tabs.index), child: _content()),
      ),
    ],
  );

  Widget _television() => PopScope(
    canPop: !_detailFocused,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) revealFocus(_groupFocus[_tabs.index]);
    },
    child: Scaffold(
      body: SafeArea(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 280,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, event) => _onGroupsKey(event),
                child: FocusScope(node: _groupsScope, child: _groupList()),
              ),
            ),
            Expanded(
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) =>
                    setState(() => _detailFocused = focused),
                onKeyEvent: (_, event) => _onDetailKey(event),
                child: FocusScope(node: _detailScope, child: _detail()),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _store,
    builder: (context, _) => AppScope.of(context).television
        ? _television()
        : Scaffold(
            appBar: AppBar(
              title: Text(tr('模块')),
              actions: [
                ?_searchButton(),
                ?_refreshButton(),
                const SizedBox(width: 8),
              ],
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: _tabBar(),
              ),
            ),
            body: _body(),
          ),
  );
}

class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    required this.name,
    required this.adult,
    required this.version,
    required this.id,
    required this.body,
    this.trailing,
    this.leading = const [],
    this.actions = const [],
    this.onTap,
    this.onLongPress,
  });
  final String name;
  final bool adult;
  final String version;
  final String id;
  final List<Widget> body;
  final Widget? trailing;
  final List<Widget> leading;
  final List<Widget> actions;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  void _reveal(BuildContext context) {
    final box = context.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final television = AppScope.of(context).television;
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.35,
    );
    final footer = leading.isNotEmpty || actions.isNotEmpty;
    final bottom = footer ? 10.0 : 14.0;
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DefaultTextStyle.merge(
          style: theme.textTheme.titleMedium?.copyWith(fontSize: 18),
          child: _ModuleTitle(name, adult: adult),
        ),
        const SizedBox(height: 2),
        Text(
          tr('版本：{0}', [version.isEmpty ? tr('未标注') : version]),
          style: meta,
        ),
        Text(tr('标识：{0}', [id]), style: meta),
        if (body.isNotEmpty) ...[const SizedBox(height: 6), ...body],
      ],
    );
    final header = television
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _televisionDetails(details, bottom)),
              if (trailing case final trailing?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 14, 12, 0),
                  child: trailing,
                ),
            ],
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(18, 14, 12, bottom),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: details),
                ?trailing,
              ],
            ),
          );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused && television) _reveal(context);
      },
      child: GroupCard(
        children: [
          InkWell(
            onTap: television ? null : onTap,
            onLongPress: television ? null : onLongPress,
            child: Column(
              children: [
                header,
                if (footer) ...[
                  Divider(
                    height: 1,
                    indent: 18,
                    endIndent: 18,
                    color: theme.colorScheme.outlineVariant.withValues(
                      alpha: 0.6,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                    child: Row(
                      spacing: 8,
                      children: [...leading, const Spacer(), ...actions],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _televisionDetails(Widget details, double bottom) {
    final padded = Padding(
      padding: EdgeInsets.fromLTRB(18, 14, 12, bottom),
      child: details,
    );
    final tap = onTap;
    if (tap == null) return padded;
    return TileFocus(
      builder: (focusNode) =>
          InkWell(focusNode: focusNode, onTap: tap, child: padded),
    );
  }
}

ButtonStyle _cardButton(ColorScheme colors, {bool primary = false}) =>
    FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      backgroundColor: primary ? colors.primaryContainer : null,
      foregroundColor: primary ? colors.onPrimaryContainer : null,
    );

/// 「限制级」开关按钮（药丸）：开 = errorContainer 底色，关 =
/// 描边；模块自带 adult 时锁定禁用，tooltip 说明无法取消。
/// 内层 InkWell 吃掉点击，不触发卡片详情。
class _RestrictedToggle extends StatelessWidget {
  const _RestrictedToggle({
    required this.value,
    required this.locked,
    required this.onChanged,
    this.compact = false,
  });
  final bool value;
  final bool locked;
  final ValueChanged<bool>? onChanged;

  /// 图册卡底行空间紧，只显示文字。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = value
        ? colors.onErrorContainer
        : colors.onSurfaceVariant;
    return Tooltip(
      message: locked ? tr('该源自带限制级标记，无法取消') : tr('限制级'),
      child: FocusRing(
        radius: 20,
        child: Semantics(
          button: true,
          toggled: value,
          label: tr('限制级'),
          child: Material(
            color: value ? colors.errorContainer : Colors.transparent,
            shape: StadiumBorder(
              side: BorderSide(
                color: value ? Colors.transparent : colors.outlineVariant,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onChanged == null ? null : () => onChanged!(!value),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 7 : 10,
                  vertical: compact ? 5 : 7,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!compact) ...[
                      Icon(
                        locked
                            ? Icons.lock_outline_rounded
                            : Icons.shield_outlined,
                        size: 15,
                        color: foreground,
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      tr('限制级'),
                      style: TextStyle(
                        fontSize: compact ? 11 : 12.5,
                        fontWeight: FontWeight.w600,
                        color: foreground,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _InstalledCard extends StatelessWidget {
  const _InstalledCard({
    super.key,
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.revision,
    required this.onDetails,
    this.onRename,
    required this.onUpdate,
    required this.onUninstall,
    this.restricted,
    this.restrictedLocked = false,
    this.onRestrictedChanged,
    this.selecting = false,
    this.checked = false,
    this.onCheck,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final int revision;
  final bool selecting;
  final bool checked;
  final ValueChanged<bool>? onCheck;
  final VoidCallback onDetails;
  final VoidCallback? onRename;
  final VoidCallback? onUpdate;
  final VoidCallback? onUninstall;

  /// 有效限制级状态，null = 不显示开关（guo/内置）。
  final bool? restricted;
  final bool restrictedLocked;
  final ValueChanged<bool>? onRestrictedChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final card = _ModuleCard(
      name: SourceSite.nameOverride(module.id) ?? module.name,
      onLongPress: onRename,
      adult: restricted ?? module.adult,
      version: module.version,
      id: module.id,
      body: [
        if (module.error.isNotEmpty)
          Text(module.error, style: TextStyle(color: colors.error))
        else ...[
          if (module.description.isNotEmpty) Text(module.description),
          if (update case final update?)
            Text(
              tr('可更新到 {0}', [update.version]),
              style: TextStyle(color: colors.primary),
            ),
        ],
      ],
      trailing: selecting
          ? FocusRing(
              radius: 20,
              child: Checkbox(
                value: checked,
                onChanged: (value) => onCheck?.call(value ?? false),
              ),
            )
          : television
          ? null
          : FocusRing(
              radius: 20,
              child: Switch(value: enabled, onChanged: onToggle),
            ),
      onTap: selecting ? () => onCheck?.call(!checked) : onDetails,
      leading: [
        // 限制级开关在 actions 行最左，与卸载同一行；电视走菜单。
        if (!selecting && !television && restricted != null)
          // compact：与账号/更新/卸载同行时防窄屏溢出。
          _RestrictedToggle(
            value: restricted!,
            locked: restrictedLocked,
            onChanged: onRestrictedChanged,
            compact: true,
          ),
        if (!selecting && !television && sourceAccountAvailable(module.id))
          SourceAccountButton(
            key: ValueKey(module.id),
            source: module.id,
            sourceName: SourceSite.nameOverride(module.id) ?? module.name,
            admin: admin,
            revision: revision,
            style: _cardButton(colors),
          ),
      ],
      actions: television || selecting
          ? const []
          : [
              if (update != null) ...[
                FocusRing(
                  radius: 20,
                  child: FilledButton.tonalIcon(
                    style: _cardButton(colors, primary: true),
                    onPressed: onUpdate,
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: Text(tr('更新')),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    tooltip: tr('卸载'),
                    onPressed: onUninstall,
                    icon: const Icon(Icons.delete_outline_rounded),
                  ),
                ),
              ] else
                FocusRing(
                  radius: 20,
                  child: FilledButton.tonalIcon(
                    style: _cardButton(colors),
                    onPressed: onUninstall,
                    icon: const Icon(Icons.delete_outline_rounded),
                    label: Text(tr('卸载')),
                  ),
                ),
            ],
    );
    return television && !enabled ? Opacity(opacity: 0.4, child: card) : card;
  }
}

/// 已安装图册（网格）紧凑卡：名称/版本标识/简介或错误/更新提示，
/// 底行分类徽标 + 开关（选择模式换勾选框）+ 卸载；点卡看详情，
/// 选择模式点卡切换勾选。
class _InstalledGridCard extends StatelessWidget {
  const _InstalledGridCard({
    super.key,
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.selecting,
    required this.checked,
    required this.onCheck,
    required this.onTap,
    this.onRename,
    required this.onUninstall,
    this.restricted,
    this.restrictedLocked = false,
    this.onRestrictedChanged,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool selecting;
  final bool checked;
  final ValueChanged<bool> onCheck;
  final VoidCallback onTap;
  final VoidCallback? onRename;
  final VoidCallback? onUninstall;

  /// 有效限制级状态，null = 不显示开关（guo/内置）。
  final bool? restricted;
  final bool restrictedLocked;
  final ValueChanged<bool>? onRestrictedChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final television = AppScope.of(context).television;
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final card = GroupCard(
      children: [
        // Expanded 必须是 GroupCard 内 Column 的直接子级，
        // 否则卡内 Expanded 拿到无界高度直接报错。
        Expanded(
          child: InkWell(
            onTap: selecting ? () => onCheck(!checked) : onTap,
            onLongPress: selecting ? null : onRename,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DefaultTextStyle.merge(
                    style: theme.textTheme.titleMedium?.copyWith(fontSize: 16),
                    child: _ModuleTitle(
                      SourceSite.nameOverride(module.id) ?? module.name,
                      adult: restricted ?? module.adult,
                      maxLines: 2,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${module.version.isEmpty ? tr('未标注') : module.version} · ${module.id}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: meta,
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: Text(
                      module.error.isNotEmpty
                          ? module.error
                          : update != null
                          ? tr('可更新到 {0}', [update!.version])
                          : module.description,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: module.error.isNotEmpty
                          ? TextStyle(color: colors.error)
                          : update != null
                          ? TextStyle(color: colors.primary)
                          : theme.textTheme.bodySmall,
                    ),
                  ),
                  Row(
                    children: [
                      // 限制级开关在底行左侧与卸载同一行；底行空间
                      // 紧，显示时顶替分类徽标。电视走菜单、选择
                      // 模式保留徽标。
                      if (!selecting && !television && restricted != null)
                        _RestrictedToggle(
                          value: restricted!,
                          locked: restrictedLocked,
                          onChanged: onRestrictedChanged,
                          compact: true,
                        )
                      else
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: colors.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _moduleGroupOf(module),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      const Spacer(),
                      if (!selecting)
                        FocusRing(
                          radius: 20,
                          child: IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: tr('卸载'),
                            onPressed: onUninstall,
                            icon: const Icon(Icons.delete_outline_rounded),
                          ),
                        ),
                      FocusRing(
                        radius: 20,
                        child: selecting
                            ? Checkbox(
                                value: checked,
                                onChanged: (value) => onCheck(value ?? false),
                              )
                            : Switch(value: enabled, onChanged: onToggle),
                      ),
                    ],
                  ),
                ],
              ),
              ),
            ),
        ),
      ],
    );
    return television && !enabled ? Opacity(opacity: 0.4, child: card) : card;
  }
}

class _IndexCard extends StatelessWidget {
  const _IndexCard({
    required this.entry,
    required this.records,
    required this.onInstall,
  });
  final ModuleIndexEntry entry;
  final String? records;
  final VoidCallback? onInstall;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return _ModuleCard(
      name: entry.name,
      adult: entry.adult,
      version: entry.version,
      id: entry.id,
      body: [
        if (entry.description.isNotEmpty) Text(entry.description),
        if (entry.unsupported)
          Text(
            tr('{0}模块，本应用不支持安装', [entry.categoryTitle]),
            style: TextStyle(color: colors.error),
          ),
        if (records != null)
          Text(
            tr('待恢复：{0}', [records]),
            style: TextStyle(color: colors.primary),
          ),
      ],
      trailing: FocusRing(
        radius: 20,
        child: FilledButton.tonalIcon(
          style: _cardButton(colors, primary: true),
          onPressed: onInstall,
          icon: const Icon(Icons.download_rounded),
          label: Text(tr('安装')),
        ),
      ),
    );
  }
}

class _ModuleTitle extends StatelessWidget {
  const _ModuleTitle(this.text, {required this.adult, this.maxLines});
  final String text;
  final bool adult;
  final int? maxLines;

  @override
  Widget build(BuildContext context) {
    if (!adult) {
      return Text(
        text,
        maxLines: maxLines,
        overflow: maxLines == null ? null : TextOverflow.ellipsis,
      );
    }
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(
          child: Text(
            text,
            maxLines: maxLines,
            overflow: maxLines == null ? null : TextOverflow.ellipsis,
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: colors.errorContainer,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            tr('限制级'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onErrorContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

List<(String, String, int, bool, bool)> _moduleFacts(
  SourceModule module, {
  required bool install,
}) {
  final version = module.version.isEmpty ? tr('未标注') : module.version;
  final dynamicHosts = module.dynamicHosts;
  return [
    (
      tr('版本'),
      install && module.installed
          ? '${module.previous.isEmpty ? tr('未标注') : module.previous} → $version'
          : version,
      1,
      false,
      false,
    ),
    (tr('标识'), module.id, 1, false, false),
    (tr('内容分级'), module.adult ? tr('限制级') : tr('非限制级'), 1, false, false),
    (
      tr('可访问的域名'),
      module.hosts.isEmpty ? tr('无') : module.hosts.join('\n'),
      1,
      false,
      true,
    ),
    if (dynamicHosts != null)
      (
        tr('动态域名'),
        describeDynamicHostPolicy(module),
        3,
        isDynamicHostWarning(module),
        false,
      ),
    if (!install && dynamicHosts != null)
      (
        tr('当前动态域名'),
        dynamicHosts.active.isEmpty
            ? tr('尚未获取')
            : dynamicHosts.active.join('\n'),
        1,
        false,
        true,
      ),
    (
      tr('提供的功能'),
      [
        tr('目录、详情和播放'),
        for (final name in module.capabilities)
          moduleCapabilityNames[name] ?? name,
      ].join(tr('、')),
      2,
      false,
      false,
    ),
  ];
}

class _ModuleFact extends StatelessWidget {
  const _ModuleFact(this.title, this.body, {this.warning = false});
  final String title;
  final String body;
  final bool warning;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        Text(
          body,
          style: warning
              ? TextStyle(color: Theme.of(context).colorScheme.error)
              : null,
        ),
      ],
    ),
  );
}

class _ModuleDetails extends StatelessWidget {
  const _ModuleDetails({
    required this.module,
    required this.install,
    this.notes = const [],
  });
  final SourceModule module;
  final bool install;
  final List<Widget> notes;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final theme = Theme.of(context);
    final label = theme.textTheme.labelLarge;
    final facts = _moduleFacts(module, install: install);
    final content = SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: television ? 4 : 0,
        children: [
          ...notes,
          if (module.description.isNotEmpty)
            television
                ? _FoldedText(module.description, maxLines: 3)
                : Text(module.description),
          if (television)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Table(
                columnWidths: const {0: IntrinsicColumnWidth()},
                defaultVerticalAlignment: TableCellVerticalAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  for (final (title, body, lines, warning, list) in facts)
                    TableRow(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 24, bottom: 12),
                          child: Text(title, style: label),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: DefaultTextStyle.merge(
                            style: warning
                                ? TextStyle(color: theme.colorScheme.error)
                                : null,
                            child: _FoldedText(
                              body,
                              maxLines: lines,
                              list: list && body.contains('\n'),
                            ),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            )
          else
            for (final (title, body, _, warning, _) in facts)
              _ModuleFact(title, body, warning: warning),
        ],
      ),
    );
    return television ? SizedBox(width: 600, child: content) : content;
  }
}

class _FoldedText extends StatelessWidget {
  const _FoldedText(this.text, {required this.maxLines, this.list = false});
  final String text;
  final int maxLines;
  final bool list;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final items = list ? text.split('\n') : [text];
      final shown = items.first;
      final suffix = items.length > 1 ? ' +${items.length - 1}' : null;
      final painter = TextPainter(
        text: TextSpan(text: shown, style: DefaultTextStyle.of(context).style),
        maxLines: maxLines,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: constraints.maxWidth);
      final folded = suffix != null || painter.didExceedMaxLines;
      painter.dispose();
      final label = Text(
        shown,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      );
      final content = suffix == null
          ? label
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: label),
                Text(suffix),
              ],
            );
      if (!folded) return content;
      return FocusRing(
        radius: 8,
        scale: 1,
        child: InkWell(
          focusColor: Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          onTap: () => showDialog<void>(
            context: context,
            builder: (_) => _FullTextDialog(text),
          ),
          child: content,
        ),
      );
    },
  );
}

class _FullTextDialog extends StatefulWidget {
  const _FullTextDialog(this.text);
  final String text;

  @override
  State<_FullTextDialog> createState() => _FullTextDialogState();
}

class _FullTextDialogState extends State<_FullTextDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = _scroll.position;
    _scroll.animateTo(
      (position.pixels + step).clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    content: SizedBox(
      width: 600,
      child: Focus(
        autofocus: true,
        onKeyEvent: (_, event) => _onKey(event),
        child: SingleChildScrollView(
          controller: _scroll,
          child: Text(widget.text),
        ),
      ),
    ),
  );
}

class _ModuleDialog extends StatelessWidget {
  const _ModuleDialog({required this.module, required this.install});
  final SourceModule module;
  final bool install;

  @override
  Widget build(BuildContext context) {
    // 多站点导入（订阅/TVBOX 配置）：一次确认、全部安装；
    // 单站源但带直播源/跳过说明、或没有可装站源只有直播源/
    // 跳过说明时也走这个列表弹窗，逐项展示不隐藏。
    final entries = module.batch.isNotEmpty
        ? module.batch
        : module.token.isNotEmpty
        ? [module]
        : const <SourceModule>[];
    if (install &&
        (entries.length > 1 ||
            module.batchLives.isNotEmpty ||
            module.batchSkipped.isNotEmpty)) {
      final colors = Theme.of(context).colorScheme;
      final adult = entries.where((entry) => entry.adult).length;
      final canConfirm = entries.isNotEmpty || module.batchLives.isNotEmpty;
      return AlertDialog(
        title: Text(
          entries.length > 1
              ? tr('安装 {0} 个站源？', [entries.length])
              : entries.length == 1
              ? module.installed
              ? tr('更新 {0}？', [module.name])
              : tr('安装 {0}？', [module.name])
              : module.batchLives.isNotEmpty
              ? tr('导入 {0} 个直播源？', [module.batchLives.length])
              : tr('没有可安装的站源'),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              if (entries.isNotEmpty) Text(tr('这些站源会逐个安装并启用。')),
              if (module.description.isNotEmpty) Text(module.description),
              if (entries.isNotEmpty)
                Text(tr('各站源可访问的域名和功能，安装后可在「已安装」里查看。')),
              for (final entry in entries)
                Row(
                  spacing: 8,
                  children: [
                    Expanded(
                      child: Text(
                        entry.hosts.isEmpty
                            ? entry.name
                            : '${entry.name} · ${entry.hosts.join(tr('、'))}',
                      ),
                    ),
                    if (entry.adult)
                      Text(
                        tr('限制级'),
                        style: TextStyle(color: colors.error),
                      ),
                  ],
                ),
              if (adult > 0)
                Text(
                  tr('包含 {0} 个限制级站源。', [adult]),
                  style: TextStyle(color: colors.error),
                ),
              if (module.batchLives.isNotEmpty) ...[
                Text(tr('以下直播源将一并导入到 IPTV：')),
                for (final live in module.batchLives)
                  Text('${live.name} · ${live.url}'),
              ],
              if (module.batchSkipped.isNotEmpty) ...[
                Text(
                  tr('以下内容无法转换或未导入，已跳过：'),
                  style: TextStyle(color: colors.error),
                ),
                for (final skipped in module.batchSkipped) Text(skipped),
              ],
              if (entries.isNotEmpty) Text(tr('安装失败的会跳过，完成后提示结果。')),
            ],
          ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: Text(canConfirm ? tr('取消') : tr('关闭')),
            ),
          ),
          if (canConfirm)
            FocusRing(
              radius: 20,
              child: FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(
                  entries.length > 1
                      ? tr('全部安装')
                      : entries.length == 1
                      ? tr('安装')
                      : tr('导入直播源'),
                ),
              ),
            ),
        ],
      );
    }
    return AlertDialog(
      title: Text(
        !install
            ? module.name
            : module.installed
            ? tr('更新 {0}？', [module.name])
            : tr('安装 {0}？', [module.name]),
      ),
      content: _ModuleDetails(module: module, install: install),
      actions: [
        if (install) ...[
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
              onPressed: () => Navigator.pop(context, true),
              child: Text(module.installed ? tr('更新') : tr('安装')),
            ),
          ),
        ] else
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context),
              child: Text(tr('关闭')),
            ),
          ),
      ],
    );
  }
}

class _ModuleMenu extends StatelessWidget {
  const _ModuleMenu({
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.onUpdate,
    required this.onUninstall,
    this.restricted,
    this.restrictedLocked = false,
    this.onRestrictedChanged,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final VoidCallback? onUpdate;
  final VoidCallback? onUninstall;

  /// 有效限制级状态，null = 不显示（guo/内置）。
  final bool? restricted;
  final bool restrictedLocked;
  final ValueChanged<bool>? onRestrictedChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final toggle = onToggle;
    return AlertDialog(
      title: Text(module.name),
      content: _ModuleDetails(
        module: module,
        install: false,
        notes: [
          if (module.error.isNotEmpty)
            Text(module.error, style: TextStyle(color: colors.error)),
          if (update case final update?)
            Text(
              tr('可更新到 {0}', [update.version]),
              style: TextStyle(color: colors.primary),
            ),
        ],
      ),
      actions: [
        if (sourceAccountAvailable(module.id))
          SourceAccountButton(
            source: module.id,
            sourceName: module.name,
            admin: admin,
          ),
        if (update != null)
          FocusRing(
            radius: 20,
            child: FilledButton.tonalIcon(
              onPressed: onUpdate,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: Text(tr('更新')),
            ),
          ),
        if (restricted != null)
          FocusRing(
            radius: 20,
            child: FilledButton.tonalIcon(
              onPressed: onRestrictedChanged == null
                  ? null
                  : () => onRestrictedChanged!(!restricted!),
              icon: Icon(
                restrictedLocked
                    ? Icons.lock_outline_rounded
                    : Icons.shield_outlined,
              ),
              label: Text(
                restrictedLocked
                    ? tr('该源自带限制级标记，无法取消')
                    : '${tr('限制级')} · ${restricted! ? tr('已开启') : tr('关闭')}',
              ),
            ),
          ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: toggle == null,
            onPressed: onUninstall,
            icon: const Icon(Icons.delete_outline_rounded),
            label: Text(tr('卸载')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: true,
            onPressed: toggle == null ? null : () => toggle(!enabled),
            icon: Icon(
              enabled
                  ? Icons.block_rounded
                  : Icons.check_circle_outline_rounded,
            ),
            label: Text(enabled ? tr('禁用') : tr('启用')),
          ),
        ),
      ],
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial, required this.original});
  final String initial;
  final String original;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('修改显示名称')),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FormTextField(
          controller: _controller,
          autofocus: true,
          decoration: InputDecoration(hintText: widget.original),
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 8),
        Text(
          tr('清空或填回原名即恢复原名：{0}', [widget.original]),
          style: Theme.of(context).textTheme.bodySmall,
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
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}

class _AddressDialog extends StatefulWidget {
  const _AddressDialog();

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('从地址安装')),
    content: FormTextField(
      controller: _controller,
      autofocus: true,
      url: true,
      decoration: const InputDecoration(
        hintText: 'https://…/module.zip、source.js 或 CMS 接口',
      ),
      onSubmitted: (_) => _submit(),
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
        child: FilledButton(onPressed: _submit, child: Text(tr('下一步'))),
      ),
    ],
  );
}

class _TvBoxAddressDialog extends StatefulWidget {
  const _TvBoxAddressDialog();

  @override
  State<_TvBoxAddressDialog> createState() => _TvBoxAddressDialogState();
}

class _TvBoxAddressDialogState extends State<_TvBoxAddressDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('输入 TVBOX 配置地址')),
    content: FormTextField(
      controller: _controller,
      autofocus: true,
      url: true,
      decoration: InputDecoration(
        hintText: 'http://… 或 https://…/index.json',
        helperText: tr('粘贴 TVBOX 配置链接，没写协议时按 https 处理'),
      ),
      onSubmitted: (_) => _submit(),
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
        child: FilledButton(onPressed: _submit, child: Text(tr('下一步'))),
      ),
    ],
  );
}

/// TVBOX 多仓配置选择：列出全部仓库（名称+地址），点一条按
/// 该配置地址继续导入。
class _WarehouseDialog extends StatelessWidget {
  const _WarehouseDialog({required this.warehouses});
  final List<TvBoxWarehouse> warehouses;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('选择 TVBOX 仓库')),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(tr('这是多仓配置，选择一个仓库导入其中的站源与直播源。')),
            const SizedBox(height: 8),
            for (final (index, warehouse) in warehouses.indexed)
              FocusRing(
                radius: 12,
                child: ListTile(
                  autofocus: index == 0,
                  title: Text(warehouse.name),
                  subtitle: Text(
                    warehouse.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => Navigator.pop(context, warehouse),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
    ],
  );
}

class _ManualCMSDialog extends StatefulWidget {
  const _ManualCMSDialog();

  @override
  State<_ManualCMSDialog> createState() => _ManualCMSDialogState();
}

class _ManualCMSDialogState extends State<_ManualCMSDialog> {
  final _name = TextEditingController();
  final _api = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _api.dispose();
    super.dispose();
  }

  void _submit() {
    final api = _api.text.trim();
    if (api.isEmpty) return;
    Navigator.pop(context, (name: _name.text.trim(), api: api));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('手动添加 CMS 源')),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        FormTextField(
          controller: _name,
          autofocus: true,
          decoration: InputDecoration(
            labelText: tr('名称'),
            hintText: tr('如：牛牛资源'),
          ),
        ),
        FormTextField(
          controller: _api,
          url: true,
          decoration: const InputDecoration(
            labelText: 'CMS 接口地址',
            hintText: 'https://…/api.php/provide/vod/',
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
        child: FilledButton(onPressed: _submit, child: Text(tr('下一步'))),
      ),
    ],
  );
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.all(24),
    child: Center(child: CircularProgressIndicator()),
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        height: 1.6,
      ),
    ),
  );
}
