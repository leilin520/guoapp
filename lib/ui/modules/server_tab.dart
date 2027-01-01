import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../server_sources.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

/// 模块页「服务器」标签：飞牛影视 / Jellyfin / Emby
/// 私有影视服务器的添加、编辑、启停与删除。保存时
/// Go 侧先登录验证，通过后注册为点播站源（分类即
/// 媒体库）。凭据只存本机，全量备份才带走。
class ServerTab extends StatefulWidget {
  const ServerTab({super.key, required this.canEdit});
  final bool canEdit;

  @override
  State<ServerTab> createState() => _ServerTabState();
}

class _ServerTabState extends State<ServerTab> {
  List<MediaServerConfig>? _servers;
  String? _error;
  var _busy = false;

  AppRepository get _repository => AppScope.of(context).repository;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    try {
      final servers = await _repository.servers();
      if (mounted) {
        setState(() {
          _servers = servers;
          _error = null;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _edit([MediaServerConfig? existing]) async {
    final config = await showDialog<MediaServerConfig>(
      context: context,
      builder: (_) => _ServerDialog(existing: existing),
    );
    if (config == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await _repository.saveServer(config);
      await _load();
      _notice(
        result.warning.isEmpty
            ? tr('已连接 {0}，共 {1} 个媒体库，去点播里切换到这个源即可观看', [
                config.displayName,
                result.libraries,
              ])
            : result.warning,
      );
    } catch (failure) {
      _notice('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggle(MediaServerConfig server, bool enabled) async {
    setState(() => _busy = true);
    try {
      await _repository.saveServer(
        MediaServerConfig(
          id: server.id,
          kind: server.kind,
          name: server.name,
          address: server.address,
          username: server.username,
          enabled: enabled,
          insecure: server.insecure,
        ),
      );
      await _load();
    } catch (failure) {
      _notice('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(MediaServerConfig server) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('删除服务器？')),
        content: Text(
          tr('将删除 {0} 的连接与本机保存的凭据，收藏与观看记录保留。', [
            server.displayName,
          ]),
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
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('删除')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _repository.deleteServer(server.id);
      await _load();
    } catch (failure) {
      _notice('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final servers = _servers;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: [
        if (_busy) const LinearProgressIndicator(),
        GroupCard(
          children: [
            SettingsTile(
              title: tr('添加服务器'),
              subtitle: tr('飞牛影视 / Jellyfin / Emby，登录观看自己的私有影视'),
              enabled: widget.canEdit && !_busy,
              onTap: widget.canEdit && !_busy ? () => _edit() : null,
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(_error!),
          )
        else if (servers == null)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (servers.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              tr('还没有服务器。添加后它会出现在点播的站源列表里，分类就是服务器的媒体库。'),
            ),
          )
        else
          GroupCard(
            children: [
              for (final server in servers)
                SettingsTile(
                  title: server.displayName,
                  subtitle:
                      '${server.kindLabel} · ${server.address} · ${server.username}',
                  enabled: widget.canEdit && !_busy,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch(
                        value: server.enabled,
                        onChanged: widget.canEdit && !_busy
                            ? (value) => _toggle(server, value)
                            : null,
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline_rounded),
                        tooltip: tr('删除'),
                        onPressed: widget.canEdit && !_busy
                            ? () => _delete(server)
                            : null,
                      ),
                    ],
                  ),
                  onTap: widget.canEdit && !_busy
                      ? () => _edit(server)
                      : null,
                ),
            ],
          ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            tr(
              '飞牛影视：地址填局域网网址（如 http://192.168.1.2:5666）或 FN ID（远程访问，需在 fnOS 开启 FN Connect，中继时可能限速）；账号是飞牛影视应用内的账号，与 NAS 系统账号是两套体系。Jellyfin / Emby：地址填服务器网址（如 http://192.168.1.3:8096），用服务器账号登录。凭据只保存在本机，全量备份会带走、普通备份不带。',
            ),
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              height: 1.6,
            ),
          ),
        ),
      ],
    );
  }
}

class _ServerDialog extends StatefulWidget {
  const _ServerDialog({this.existing});
  final MediaServerConfig? existing;

  @override
  State<_ServerDialog> createState() => _ServerDialogState();
}

class _ServerDialogState extends State<_ServerDialog> {
  late String _kind = widget.existing?.kind ?? 'feiniu';
  late final _name = TextEditingController(text: widget.existing?.name ?? '');
  late final _address = TextEditingController(
    text: widget.existing?.address ?? '',
  );
  late final _username = TextEditingController(
    text: widget.existing?.username ?? '',
  );
  final _password = TextEditingController();
  final _accessCode = TextEditingController();
  late bool _insecure = widget.existing?.insecure ?? false;

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _username.dispose();
    _password.dispose();
    _accessCode.dispose();
    super.dispose();
  }

  String get _addressHint => switch (_kind) {
    'feiniu' => 'http://192.168.1.2:5666 或 FN ID',
    _ => 'http://192.168.1.3:8096',
  };

  void _submit() {
    final address = _address.text.trim();
    final username = _username.text.trim();
    if (address.isEmpty || username.isEmpty) return;
    if (widget.existing == null && _password.text.isEmpty) return;
    Navigator.pop(
      context,
      MediaServerConfig(
        id: widget.existing?.id ?? '',
        kind: _kind,
        name: _name.text.trim(),
        address: address,
        username: username,
        password: _password.text,
        accessCode: _accessCode.text.trim(),
        enabled: widget.existing?.enabled ?? true,
        insecure: _insecure,
      ),
    );
  }

  // 标签固定在输入框上一行（lei 2027-01-02）：不用浮动
  // labelText，框内只留占位文字，空时显示、输入后消失。
  Widget _field(String label, FormTextField field) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 6,
    children: [
      Text(
        label,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
      field,
    ],
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.existing == null ? tr('添加服务器') : tr('编辑服务器')),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'feiniu', label: Text('飞牛影视')),
                ButtonSegment(value: 'jellyfin', label: Text('Jellyfin')),
                ButtonSegment(value: 'emby', label: Text('Emby')),
              ],
              selected: {_kind},
              onSelectionChanged: (selection) =>
                  setState(() => _kind = selection.first),
            ),
            _field(
              tr('名称（可选）'),
              FormTextField(
                controller: _name,
                decoration: InputDecoration(hintText: tr('如：家里 NAS')),
              ),
            ),
            _field(
              _kind == 'feiniu' ? tr('局域网网址或 FN ID') : tr('服务器地址'),
              FormTextField(
                controller: _address,
                autofocus: true,
                url: true,
                decoration: InputDecoration(hintText: _addressHint),
              ),
            ),
            _field(
              _kind == 'feiniu' ? tr('飞牛影视账号') : tr('用户名'),
              FormTextField(
                controller: _username,
                decoration: InputDecoration(
                  hintText: _kind == 'feiniu'
                      ? tr('飞牛影视应用内的账号')
                      : tr('服务器账号'),
                ),
              ),
            ),
            _field(
              tr('密码'),
              FormTextField(
                controller: _password,
                obscure: true,
                decoration: InputDecoration(
                  hintText: widget.existing?.hasPassword == true
                      ? tr('留空不修改')
                      : tr('服务器密码'),
                ),
                onSubmitted: (_) => _submit(),
              ),
            ),
            if (_kind == 'feiniu')
              _field(
                tr('NAS 访问码（可选）'),
                FormTextField(
                  controller: _accessCode,
                  obscure: true,
                  decoration: InputDecoration(
                    hintText: widget.existing?.hasAccessCode == true
                        ? tr('留空不修改')
                        : tr('开启了访问码保护才填'),
                  ),
                ),
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(tr('信任自签名证书')),
              subtitle: Text(tr('局域网 https 且证书自签时开启')),
              value: _insecure,
              onChanged: (value) => setState(() => _insecure = value),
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
      FocusRing(
        radius: 20,
        child: FilledButton(
          onPressed: _submit,
          child: Text(tr('登录并保存')),
        ),
      ),
    ],
  );
}
