/// 私有影视服务器（飞牛影视 / Jellyfin / Emby）配置。
/// 凭据只存本机 Go 侧 servers.json，列表回读不带密码
/// 明文；全量备份才带完整配置，普通备份不带。
class MediaServerConfig {
  const MediaServerConfig({
    this.id = '',
    required this.kind,
    this.name = '',
    required this.address,
    required this.username,
    this.password = '',
    this.accessCode = '',
    this.hasPassword = false,
    this.hasAccessCode = false,
    this.enabled = true,
    this.insecure = false,
  });

  final String id;

  /// feiniu / jellyfin / emby
  final String kind;
  final String name;
  final String address;
  final String username;
  final String password;
  final String accessCode;
  final bool hasPassword;
  final bool hasAccessCode;
  final bool enabled;

  /// 信任自签名证书（局域网 https NAS）。
  final bool insecure;

  String get kindLabel => switch (kind) {
    'feiniu' => '飞牛影视',
    'jellyfin' => 'Jellyfin',
    'emby' => 'Emby',
    _ => '服务器',
  };

  String get displayName => name.trim().isEmpty ? kindLabel : name.trim();

  factory MediaServerConfig.fromJson(Map<String, dynamic> json) =>
      MediaServerConfig(
        id: json['id'] as String? ?? '',
        kind: json['kind'] as String? ?? '',
        name: json['name'] as String? ?? '',
        address: json['address'] as String? ?? '',
        username: json['username'] as String? ?? '',
        hasPassword: json['hasPassword'] == true,
        hasAccessCode: json['hasAccessCode'] == true,
        enabled: json['enabled'] != false,
        insecure: json['insecure'] == true,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'name': name,
    'address': address,
    'username': username,
    'password': password,
    'accessCode': accessCode,
    'enabled': enabled,
    'insecure': insecure,
  };
}
