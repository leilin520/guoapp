import 'app_language.dart';

class DynamicHostPolicy {
  const DynamicHostPolicy({
    required this.mode,
    this.sources = const [],
    this.max = 4,
    this.httpsOnly = true,
    this.includeSubdomains = false,
    this.active = const [],
  });
  factory DynamicHostPolicy.fromJson(Map<String, dynamic> json) =>
      DynamicHostPolicy(
        mode: json['mode'] as String? ?? '',
        sources: (json['sources'] as List? ?? const [])
            .whereType<String>()
            .toList(),
        max: json['max'] as int? ?? 4,
        httpsOnly: json['httpsOnly'] != false,
        includeSubdomains: json['includeSubdomains'] == true,
        active: (json['active'] as List? ?? const [])
            .whereType<String>()
            .toList(),
      );
  final String mode;
  final List<String> sources;
  final int max;
  final bool httpsOnly;
  final bool includeSubdomains;
  final List<String> active;

  bool get isScript => mode == 'script';
  bool get isDiscovered => mode == 'discovered';
}

/// TVBOX 配置 lives 里一条可导入的直播源（Go 侧解析，确认后
/// Dart 侧走现有 IPTV 导入）。epg 为节目单地址（模板式忽略），
/// ua 为配置给的请求 UA。
class TvBoxLiveSource {
  const TvBoxLiveSource({
    required this.name,
    required this.url,
    this.epg = '',
    this.ua = '',
  });
  factory TvBoxLiveSource.fromJson(Map<String, dynamic> json) =>
      TvBoxLiveSource(
        name: json['name'] as String? ?? '',
        url: json['url'] as String? ?? '',
        epg: json['epg'] as String? ?? '',
        ua: json['ua'] as String? ?? '',
      );
  final String name;
  final String url;
  final String epg;
  final String ua;
}

/// TVBox 多仓配置（{"urls":[...]}）里的一条配置地址，弹窗
/// 选择后按该地址重新导入。
class TvBoxWarehouse {
  const TvBoxWarehouse({required this.name, required this.url});
  factory TvBoxWarehouse.fromJson(Map<String, dynamic> json) =>
      TvBoxWarehouse(
        name: json['name'] as String? ?? '',
        url: json['url'] as String? ?? '',
      );
  final String name;
  final String url;
}

class SourceModule {
  const SourceModule({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.api = 1,
    this.hosts = const [],
    this.dynamicHosts,
    this.capabilities = const [],
    this.adult = false,
    this.convertedFrom = '',
    this.installed = false,
    this.previous = '',
    this.token = '',
    this.error = '',
    this.batch = const [],
    this.batchSkipped = const [],
    this.batchLives = const [],
    this.batchWarehouses = const [],
  });
  factory SourceModule.fromJson(Map<String, dynamic> json) => SourceModule(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    version: json['version'] as String? ?? '',
    description: json['description'] as String? ?? '',
    api: json['api'] as int? ?? 1,
    hosts: (json['hosts'] as List? ?? const []).whereType<String>().toList(),
    dynamicHosts: json['dynamicHosts'] is Map<String, dynamic>
        ? DynamicHostPolicy.fromJson(
            json['dynamicHosts'] as Map<String, dynamic>,
          )
        : null,
    capabilities: (json['capabilities'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    adult: json['adult'] == true,
    convertedFrom: json['convertedFrom'] as String? ?? '',
    installed: json['installed'] == true,
    previous: json['previous'] as String? ?? '',
    token: json['token'] as String? ?? '',
    error: json['error'] as String? ?? '',
    batch: [
      for (final row in json['batch'] as List? ?? const [])
        if (row is Map) SourceModule.fromJson(Map<String, dynamic>.from(row)),
    ],
    batchSkipped: (json['batchSkipped'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    batchLives: [
      for (final row in json['batchLives'] as List? ?? const [])
        if (row is Map)
          TvBoxLiveSource.fromJson(Map<String, dynamic>.from(row)),
    ],
    batchWarehouses: [
      for (final row in json['batchWarehouses'] as List? ?? const [])
        if (row is Map)
          TvBoxWarehouse.fromJson(Map<String, dynamic>.from(row)),
    ],
  );
  final String id;
  final String name;
  final String version;
  final String description;
  final int api;
  final List<String> hosts;
  final DynamicHostPolicy? dynamicHosts;
  final List<String> capabilities;
  final bool adult;
  final String convertedFrom;
  final bool installed;
  final String previous;
  final String token;
  final String error;

  /// 同一次导入要一起安装的全部模块（含自身），仅 MacCMS 订阅等
  /// 多站点导入时非空；batchSkipped 是被跳过的站点说明。
  final List<SourceModule> batch;
  final List<String> batchSkipped;

  /// TVBOX 配置随附的可导入直播源与多仓地址。没有可装站源时
  /// 本对象是占位信息（token 为空），只承载这两者与
  /// batchSkipped，确认后导入直播源或选择仓库。
  final List<TvBoxLiveSource> batchLives;
  final List<TvBoxWarehouse> batchWarehouses;
}

String describeDynamicHostPolicy(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return '';
  final protocol = policy.httpsOnly ? 'HTTPS' : 'HTTP / HTTPS';
  final summary = policy.isScript
      ? (policy.includeSubdomains
            ? tr('模块可自行注册任意 {0} 公网域名及子域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ])
            : tr('模块可自行注册任意 {0} 公网域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ]))
      : (policy.includeSubdomains
            ? tr('由 {0} 动态发现的 {1} 公网域名及子域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ])
            : tr('由 {0} 动态发现的 {1} 公网域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ]));
  if (!module.capabilities.contains('account')) return summary;
  return '$summary\n${tr('注意：该模块支持账号登录，账号凭证可能发往动态域名')}';
}

bool isDynamicHostWarning(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return false;
  return policy.isScript ||
      !policy.httpsOnly ||
      module.capabilities.contains('account');
}

class ModuleIndexEntry {
  const ModuleIndexEntry({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    this.repo = '',
    this.adult = false,
    this.bundled = false,
    this.category = '',
    this.kind = '',
    this.unsupported = false,
  });
  factory ModuleIndexEntry.fromJson(Map<String, dynamic> json) =>
      ModuleIndexEntry(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        version: json['version'] as String? ?? '',
        description: json['description'] as String? ?? '',
        repo: json['repo'] as String? ?? '',
        adult: json['adult'] == true,
        bundled: json['bundled'] == true,
        category: json['category'] as String? ?? '',
        kind: json['kind'] as String? ?? '',
        unsupported: json['unsupported'] == true,
      );
  final String id;
  final String name;
  final String version;
  final String description;
  final String repo;
  final bool adult;
  final bool bundled;
  final String category;
  final String kind;
  final bool unsupported;

  /// 在线仓库分组名（新索引 category 字段；旧索引无
  /// 字段时按影视）。
  String get categoryTitle => switch (category) {
    'video' => tr('影视'),
    'drama' => tr('短剧'),
    'comic' => tr('漫画'),
    'live' => tr('直播'),
    'novel' => tr('小说'),
    'anime' => tr('动漫'),
    'gallery' => tr('图集'),
    'service' => tr('服务'),
    'audio' => tr('音频'),
    '' => tr('影视'),
    _ => tr('其他'),
  };
}

/// 在线仓库分类显示顺序。
List<String> get moduleCategoryOrder => [
  tr('影视'),
  tr('短剧'),
  tr('动漫'),
  tr('直播'),
  tr('漫画'),
  tr('小说'),
  tr('图集'),
  tr('音频'),
  tr('服务'),
  tr('其他'),
];

class ModuleStore {
  const ModuleStore(this.entries, {this.warning = ''});
  final List<ModuleIndexEntry> entries;
  final String warning;
}

bool isNewerModuleVersion(String latest, String installed) {
  List<int>? parse(String version) {
    final parts = version.split('.').map(int.tryParse).toList();
    return parts.length == 3 && !parts.contains(null)
        ? parts.cast<int>()
        : null;
  }

  final next = parse(latest);
  final current = parse(installed);
  if (next == null) return false;
  if (current == null) return latest != installed;
  for (var index = 0; index < 3; index++) {
    if (next[index] != current[index]) return next[index] > current[index];
  }
  return false;
}

Map<String, String> get moduleCapabilityNames => {
  'search': tr('搜索'),
  'account': tr('账号登录'),
  'suggestions': tr('搜索联想'),
  'recommendations': tr('推荐'),
  'danmaku': tr('弹幕'),
  'devices': tr('设备注册'),
  'rankings': tr('榜单'),
  'seasons': tr('分季'),
  'cover': tr('封面'),
  'metadata': tr('补充信息'),
  'catalogState': tr('目录状态'),
  'comic': tr('漫画'),
  'library': tr('收藏同步'),
};

/// 全量备份里的一个模块本体：标准模块 zip 的 base64，
/// 恢复时交 Go 侧 installModulePackage 校验安装。
class BackupModulePackage {
  const BackupModulePackage({
    required this.id,
    this.name = '',
    this.version = '',
    required this.package,
  });
  factory BackupModulePackage.fromJson(Map<String, dynamic> json) =>
      BackupModulePackage(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        version: json['version'] as String? ?? '',
        package: json['package'] as String? ?? '',
      );
  final String id;
  final String name;
  final String version;
  final String package;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'version': version,
    'package': package,
  };
}

/// Go 侧导出已装模块包的结果：[skipped] 是未能打包的
/// 模块（损坏/超大/总量超限），全量备份须提示用户。
typedef ModulePackageExport = ({
  List<BackupModulePackage> items,
  List<({String id, String error})> skipped,
});

String? missingSourceHint(Map<String, int> counts, String unit) {
  final total = counts.values.fold(0, (sum, count) => sum + count);
  return total == 0
      ? null
      : tr('有 {0} {1}来自未安装的站源，在 我的 › 模块 安装后恢复显示', [total, unit]);
}
