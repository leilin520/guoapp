import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../local_file_browser.dart';
import 'focus_ring.dart';

/// 内置文件浏览弹窗：电视没有系统文件管理器时导入本地文件。
/// 遥控器方向键在列表/按钮间移动焦点，确认键进文件夹或勾选
/// 文件，返回键回上级目录（根目录再按返回关闭）。
/// 返回所选文件路径列表，取消返回 null。
Future<List<String>?> showLocalFileBrowser(
  BuildContext context, {
  required String title,
  required List<String> extensions,
  bool multiple = true,
}) => showDialog<List<String>>(
  context: context,
  builder: (_) => _LocalFileBrowserDialog(
    title: title,
    extensions: extensions,
    multiple: multiple,
  ),
);

class _LocalFileBrowserDialog extends StatefulWidget {
  const _LocalFileBrowserDialog({
    required this.title,
    required this.extensions,
    required this.multiple,
  });

  final String title;
  final List<String> extensions;
  final bool multiple;

  @override
  State<_LocalFileBrowserDialog> createState() =>
      _LocalFileBrowserDialogState();
}

class _LocalFileBrowserDialogState extends State<_LocalFileBrowserDialog>
    with WidgetsBindingObserver {
  /// 目录栈：空 = 根目录列表，末尾 = 当前目录。
  final _stack = <String>[];
  List<BrowserEntry> _roots = const [];
  List<BrowserEntry> _entries = const [];
  final _selected = <String>{};
  final _firstFocus = FocusNode(debugLabel: 'file-browser-first');
  var _loading = true;
  String? _error;
  var _granted = true;
  var _ticket = 0;

  bool get _android => defaultTargetPlatform == TargetPlatform.android;
  String? get _current => _stack.isEmpty ? null : _stack.last;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadRoots());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _firstFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统「所有文件访问」设置页回来后复查授权并刷新列表。
    if (state == AppLifecycleState.resumed && _android && !_granted) {
      unawaited(_recheckGrant());
    }
  }

  Future<void> _recheckGrant() async {
    final granted = await AppDevice.storageReadGranted();
    if (!mounted || granted == _granted) return;
    setState(() => _granted = granted);
    if (granted) {
      // 授权前被 exists() 过滤掉的根目录（U 盘等）要重新
      // 枚举，不能只刷新当前目录。
      await _loadRoots();
      if (_current != null) await _reload();
    }
  }

  Future<void> _loadRoots() async {
    final extra = <String>[];
    Future<void> collect(Future<Directory?> Function() load) async {
      try {
        final directory = await load();
        if (directory != null) extra.add(directory.path);
      } catch (_) {}
    }

    await collect(getApplicationDocumentsDirectory);
    await collect(getDownloadsDirectory);
    if (_android) {
      try {
        final directories = await getExternalStorageDirectories();
        for (final directory in directories ?? const <Directory>[]) {
          extra.add(directory.path);
        }
      } catch (_) {}
    }
    final candidates = browserRootCandidates(
      android: _android,
      extra: extra,
      home: Platform.environment['HOME'] ?? '',
    );
    final roots = <BrowserEntry>[];
    for (final candidate in candidates) {
      try {
        if (await Directory(candidate).exists()) {
          roots.add(
            BrowserEntry(
              path: candidate,
              name: _rootLabel(candidate),
              isDirectory: true,
            ),
          );
        }
      } catch (_) {}
    }
    final granted = await AppDevice.storageReadGranted();
    if (!mounted) return;
    setState(() {
      _roots = roots;
      _granted = granted;
      _loading = false;
      _error = null;
    });
    _focusFirst();
  }

  String _rootLabel(String root) {
    final normalized = path.normalize(root);
    if (normalized == '/storage') return tr('存储设备（U 盘等）');
    if (path.basename(normalized) == 'Download' ||
        path.basename(normalized) == 'Downloads') {
      return tr('下载目录');
    }
    if (normalized == '/storage/emulated/0' || normalized == '/sdcard') {
      return tr('内置存储');
    }
    return path.basename(normalized);
  }

  Future<void> _reload() async {
    final current = _current;
    if (current == null) {
      setState(() {
        _entries = const [];
        _error = null;
        _loading = false;
      });
      _focusFirst();
      return;
    }
    final ticket = ++_ticket;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await listBrowserEntries(current, widget.extensions);
      if (!mounted || ticket != _ticket) return;
      setState(() {
        // 目录里文件再多也只展示前 800 个，保证遥控焦点可达。
        _entries = entries.take(800).toList();
        _loading = false;
      });
    } catch (_) {
      if (!mounted || ticket != _ticket) return;
      setState(() {
        _entries = const [];
        _loading = false;
        _error = _granted
            ? tr('这个目录读不了，换个目录试试，或用局域网上传。')
            : tr('还没有读取存储的授权，点上方「授权读取存储」后重试，或用局域网上传。');
      });
    }
    _focusFirst();
  }

  void _focusFirst() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _firstFocus.canRequestFocus) {
        _firstFocus.requestFocus();
      }
    });
  }

  void _open(String directory) {
    _stack.add(directory);
    unawaited(_reload());
  }

  void _up() {
    if (_stack.isEmpty) return;
    _stack.removeLast();
    unawaited(_reload());
  }

  void _tapFile(BrowserEntry entry) {
    if (!widget.multiple) {
      Navigator.pop(context, [entry.path]);
      return;
    }
    setState(() {
      if (!_selected.remove(entry.path)) _selected.add(entry.path);
    });
  }

  Future<void> _requestGrant() async {
    bool granted;
    try {
      granted = await AppDevice.requestStorageRead();
    } catch (_) {
      // 系统授权设置页打不开（精简 TV 固件）：明确提示，
      // 不能点了没反应。
      if (mounted) {
        setState(() {
          _error = tr('打不开系统授权设置，请改用局域网上传。');
          _loading = false;
        });
      }
      return;
    }
    if (!mounted) return;
    if (granted) {
      setState(() => _granted = true);
      await _loadRoots();
      if (_current != null) await _reload();
    }
    // 跳设置页授权时 granted 为 false，回来由生命周期复查。
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final current = _current;
    final items = current == null ? _roots : _entries;
    final size = MediaQuery.sizeOf(context);
    return PopScope(
      // 子目录里返回键先回上级，根目录才关弹窗。
      canPop: _stack.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _up();
      },
      child: AlertDialog(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.title),
            const SizedBox(height: 4),
            Text(
              current ??
                  tr('选择存储位置 · 只显示 {0} 文件', [
                    widget.extensions.map((e) => '.$e').join(' / '),
                  ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: 13,
                fontWeight: FontWeight.w400,
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: size.width > 720 ? 640 : size.width * 0.92,
          height: size.height * 0.62,
          child: Column(
            children: [
              if (_android && !_granted)
                Card(
                  color: colors.surfaceContainerHigh,
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.folder_off_outlined),
                    title: Text(tr('读取内置存储 / U 盘需要授权')),
                    subtitle: Text(
                      tr('授权后才能浏览下载目录等位置；不授权也可以用局域网上传。'),
                    ),
                    trailing: FocusRing(
                      radius: 20,
                      child: FilledButton(
                        onPressed: _requestGrant,
                        child: Text(tr('授权读取存储')),
                      ),
                    ),
                  ),
                ),
              Expanded(child: _list(items, colors)),
            ],
          ),
        ),
        actions: [
          if (_stack.isNotEmpty)
            FocusRing(
              radius: 20,
              child: TextButton(
                onPressed: _up,
                child: Text(tr('返回上级')),
              ),
            ),
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('取消')),
            ),
          ),
          if (widget.multiple)
            FocusRing(
              radius: 20,
              child: FilledButton(
                onPressed: _selected.isEmpty
                    ? null
                    : () => Navigator.pop(context, _selected.toList()),
                child: Text(tr('导入所选（{0}）', [_selected.length])),
              ),
            ),
        ],
      ),
    );
  }

  Widget _list(List<BrowserEntry> items, ColorScheme colors) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _error!,
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
        ),
      );
    }
    if (items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _current == null
                ? tr('没有可浏览的存储位置，可以用局域网上传。')
                : tr('这个目录里没有 {0} 文件', [
                    widget.extensions.map((e) => '.$e').join(' / '),
                  ]),
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
        ),
      );
    }
    // 全部行都构建（已截断到 800），遥控方向键焦点才走得通；
    // 只建可见行时焦点会卡在未构建的行上。
    return ListView(
      children: [
        for (final (index, entry) in items.indexed)
          FocusRing(
            radius: 10,
            child: ListTile(
              focusNode: index == 0 ? _firstFocus : null,
              autofocus: index == 0,
              leading: Icon(
                entry.isDirectory
                    ? Icons.folder_rounded
                    : Icons.description_outlined,
                color: entry.isDirectory
                    ? colors.primary
                    : colors.onSurfaceVariant,
              ),
              title: Text(
                entry.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                entry.isDirectory
                    ? entry.path
                    : formatBrowserSize(entry.size),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: entry.isDirectory
                  ? const Icon(Icons.chevron_right_rounded)
                  : widget.multiple
                  ? ExcludeFocus(
                      child: Checkbox(
                        value: _selected.contains(entry.path),
                        onChanged: (_) => _tapFile(entry),
                      ),
                    )
                  : null,
              onTap: () =>
                  entry.isDirectory ? _open(entry.path) : _tapFile(entry),
            ),
          ),
      ],
    );
  }
}
