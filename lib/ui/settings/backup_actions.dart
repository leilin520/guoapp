import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_build.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../crash_log.dart';
import '../../lan_module_server.dart';
import '../../local_store.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../modules/lan_transfer_dialog.dart';
import '../users/password_dialog.dart';
import '../widgets/focus_ring.dart';

Future<T> _runFilePicker<T>(Future<T> Function() work) async {
  try {
    return await work();
  } on PlatformException catch (error) {
    if (error.code == 'explorer_not_found') {
      throw AppFailure(tr('当前设备没有系统文件管理器，无法选择或保存文件'));
    }
    rethrow;
  }
}

Future<String?> exportBackupFile(BuildContext context, LocalStore store) async {
  final repository = AppScope.of(context).repository;
  final List<String> modules;
  try {
    modules = [for (final module in await repository.modules()) module.id];
  } catch (failure) {
    throw StateError(tr('无法读取已安装模块，尚未写出备份文件：{0}', [failure]));
  }
  final content = await store.exportBackup(modules: modules);
  final saved = await _runFilePicker(
    () => FilePicker.saveFile(
      fileName:
          '$appSlug-backup-${DateTime.now().toIso8601String().substring(0, 10)}.json',
      bytes: Uint8List.fromList(utf8.encode(content)),
      mimeType: 'application/json',
    ),
  );
  return saved == null ? null : tr('备份已保存');
}

/// 全量备份：模块本体（Go 侧打包）+ 历史/收藏/书架 +
/// 系统设置（含背景图）。未能打包的模块逐项提示，
/// 不中断导出。
Future<String?> exportFullBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final repository = AppScope.of(context).repository;
  final List<String> modules;
  final ModulePackageExport exported;
  try {
    modules = [for (final module in await repository.modules()) module.id];
    exported = await repository.exportModulePackages();
  } catch (failure) {
    throw StateError(tr('无法读取已安装模块，尚未写出备份文件：{0}', [failure]));
  }
  final backup = await store.exportFullBackup(
    modules: modules,
    modulePackages: [for (final item in exported.items) item.toJson()],
    servers: await repository.exportServers(),
  );
  final saved = await _runFilePicker(
    () => FilePicker.saveFile(
      fileName:
          '$appSlug-full-backup-${DateTime.now().toIso8601String().substring(0, 10)}.json',
      bytes: Uint8List.fromList(utf8.encode(backup.content)),
      mimeType: 'application/json',
    ),
  );
  if (saved == null) return null;
  final warnings = [
    ...backup.warnings,
    for (final skipped in exported.skipped)
      tr('模块 {0} 未能打包：{1}', [skipped.id, skipped.error]),
  ];
  return warnings.isEmpty
      ? tr('全量备份已保存（含 {0} 个模块）', [exported.items.length])
      : tr('全量备份已保存（含 {0} 个模块）；{1}', [
          exported.items.length,
          warnings.join(tr('；')),
        ]);
}

Future<String?> _pickBackup() async {
  final file = await _runFilePicker(
    () =>
        FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['json']),
  );
  if (file == null) return null;
  final size = await file.length();
  if (size == null || size > fullBackupMaxBytes) {
    throw FormatException(tr('备份文件过大或无法读取'));
  }
  return utf8.decode(await file.readAsBytes());
}

Future<String?> restoreBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final content = await _pickBackup();
  if (content == null || !context.mounted) return null;
  return _restoreBackupContent(context, store, content);
}

/// 全量恢复：选择全量备份包（普通备份也可，缺的模块
/// 恢复后按原流程提示从仓库安装）。
Future<String?> restoreFullBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final content = await _pickBackup();
  if (content == null || !context.mounted) return null;
  return _restoreBackupContent(context, store, content);
}

/// 局域网恢复：扫码/打开地址后上传备份文件到本机，
/// 收到后走与文件恢复相同的确认与恢复流程。只收
/// .json 文件（≤48 MiB），不接受下载地址。
Future<String?> restoreLanBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final payload = await showLanTransferDialog(
    context,
    config: const LanTransferConfig(
      extensions: ['json'],
      maxBytes: fullBackupMaxBytes,
      title: '局域网恢复',
      hint: '上传备份文件（普通备份或全量备份的 .json），提交后请在目标设备确认恢复。',
      allowUrl: false,
    ),
    guide: '用同一局域网下的手机或电脑扫码，或在浏览器打开下方地址，即可上传备份文件到本机。传输为局域网明文，请只在可信网络使用；恢复前请核对确认弹窗里的文件名与模块名单。',
  );
  if (payload == null) return null;
  if (!context.mounted) {
    // 页面已离开：删掉已上传的备份文件，不留含管理员
    // 密码哈希的孤儿文件在缓存目录。
    if (payload is LanModuleFile) {
      try {
        await File(payload.path).delete();
      } catch (_) {}
    }
    return null;
  }
  switch (payload) {
    case LanModuleUrl():
      throw StateError(tr('局域网恢复只接受上传的备份文件'));
    case LanModuleFile(:final path, :final name):
      try {
        final file = File(path);
        if (await file.length() > fullBackupMaxBytes) {
          throw FormatException(tr('备份文件过大或无法读取'));
        }
        final content = utf8.decode(await file.readAsBytes());
        if (!context.mounted) return null;
        return await _restoreBackupContent(
          context,
          store,
          content,
          sourceName: name,
        );
      } finally {
        try {
          await File(path).delete();
        } catch (_) {}
      }
  }
}

List<BackupModulePackage> _backupPackages(Map<String, dynamic> data) => [
  for (final row in data['modulePackages'] as List? ?? const [])
    if (row is Map)
      BackupModulePackage.fromJson(Map<String, dynamic>.from(row)),
];

bool _backupHasLive(Map<String, dynamic> data) {
  final libraries = data['libraries'];
  if (libraries is! Map) return false;
  return libraries.values.any(
    (library) => library is Map && library['liveSources'] is List,
  );
}

/// 确认弹窗列清备份内容（用户/模块数、要装的模块名、
/// 直播源数）：恢复等于安装代码，不能只报计数盲签
/// （局域网恢复尤其要核对是不是自己传的那份）。
/// [installPackages] 为假时（解锁页恢复入口不装模块）
/// 只列名单核对，不承诺直接安装。
List<String> _backupContentsLines(
  Map<String, dynamic> data, {
  required bool installPackages,
}) {
  final modules = (data['modules'] as List?)?.length ?? 0;
  final packages = _backupPackages(data);
  final packageNames = [
    for (final package in packages.take(20))
      package.name.isEmpty ? package.id : package.name,
  ].join(tr('、'));
  var liveCount = 0;
  var hasLive = false;
  final libraries = data['libraries'];
  if (libraries is Map) {
    for (final library in libraries.values) {
      if (library is Map && library['liveSources'] is List) {
        hasLive = true;
        liveCount += (library['liveSources'] as List).length;
      }
    }
  }
  return [
    modules > 0
        ? tr('包含 {0} 个用户、{1} 个模块。', [
            (data['profiles'] as List).length,
            modules,
          ])
        : tr('包含 {0} 个用户。', [(data['profiles'] as List).length]),
    if (packages.isNotEmpty && installPackages)
      tr('其中 {0} 个模块带本体包，将直接安装（同名模块会被备份版本覆盖）。', [packages.length]),
    if (packages.isNotEmpty && !installPackages)
      tr('其中 {0} 个模块带本体包（此入口不安装模块，恢复后按提示安装）。', [packages.length]),
    if (packages.isNotEmpty && installPackages)
      packages.length > 20
          ? tr('将安装的模块：{0} 等 {1} 个。', [packageNames, packages.length])
          : tr('将安装的模块：{0}。', [packageNames]),
    if (packages.isNotEmpty && !installPackages)
      packages.length > 20
          ? tr('备份内的模块：{0} 等 {1} 个。', [packageNames, packages.length])
          : tr('备份内的模块：{0}。', [packageNames]),
    if (hasLive)
      tr('包含 {0} 个直播源，将替换本机现有直播源。', [liveCount]),
    if (data['servers'] is List && (data['servers'] as List).isNotEmpty)
      tr('包含 {0} 个私有服务器（含登录凭据），将替换本机现有服务器。', [
        (data['servers'] as List).length,
      ]),
  ];
}

/// 确认后恢复一份备份：先逐个安装全量备份里的模块本体
/// （此时当前管理员尚未被备份用户替换、未锁定；失败逐项
/// 收集不中断），再导入用户/历史/收藏/系统设置。已装
/// 好的模块不再走仓库安装提示；清单里其余模块（如内置
/// 红果、安装失败的）恢复后仍按原流程提示。
Future<String?> _restoreBackupContent(
  BuildContext context,
  LocalStore store,
  String content, {
  String sourceName = '',
}) async {
  final data = store.validateBackup(content);
  if (!context.mounted) return null;
  final modules = (data['modules'] as List?)?.length ?? 0;
  final packages = _backupPackages(data);
  final accepted = await _confirm(
    context,
    title: tr('恢复备份？'),
    message: [
      if (sourceName.isNotEmpty) tr('文件：{0}。', [sourceName]),
      ..._backupContentsLines(data, installPackages: true),
      tr('将替换本机的用户、收藏、观看记录、偏好设置和站源开关；已下载视频保留。'),
      if (!_backupHasLive(data)) tr('本机现有直播源保留。'),
      modules > packages.length
          ? tr('恢复后使用备份内的管理员密码登录，并可选择安装本机缺少的模块。')
          : tr('恢复后使用备份内的管理员密码登录。'),
    ].join(),
    action: tr('恢复'),
  );
  if (accepted != true || !context.mounted) return null;
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);
  final repository = AppScope.of(context).repository;
  final installed = <String>{};
  final failures = <String>[];
  if (packages.isNotEmpty) {
    messenger.showSnackBar(
      SnackBar(content: Text(tr('正在安装 {0} 个模块', [packages.length]))),
    );
  }
  for (final package in packages) {
    try {
      installed.add(
        await repository.installModulePackage(
          package.package,
          expectedId: package.id,
        ),
      );
    } catch (failure) {
      failures.add(
        tr('{0}：{1}', [
          package.name.isEmpty ? package.id : package.name,
          failure,
        ]),
      );
    }
  }
  // 记录导入前先禁用刚装好的模块：导入成功会被备份里
  // 的站源开关覆盖；导入失败时新模块（可能含限制级）
  // 不会按恢复前的开关/青少年设置先亮出来。
  for (final id in installed) {
    try {
      await store.setSourceEnabled(id, false);
    } catch (_) {}
  }
  try {
    await store.importBackup(content, installedModuleIds: installed);
    // 全量备份的私有服务器在记录导入后写回 Go 侧并注册；
    // 旧备份没有 servers 键则保留本机现有服务器。
    if (data['servers'] is List) {
      await repository.importServers(data['servers'] as List);
    }
  } catch (failure) {
    // 模块先装（恢复后管理员可能锁定，装不了）；记录
    // 导入失败时模块已装好，提示里说清，修好后重导即可。
    if (installed.isEmpty) rethrow;
    throw StateError(
      tr('记录恢复失败（{0} 个模块已安装）：{1}', [installed.length, failure]),
    );
  }
  // 背景图同名写回时 provider key 不变，清图片缓存
  // 免得恢复后还显示旧背景、要重启才换。
  PaintingBinding.instance.imageCache.clear();
  navigator.popUntil((route) => route.isFirst);
  if (packages.isNotEmpty) {
    messenger.showSnackBar(
      SnackBar(
        duration: Duration(seconds: failures.isEmpty ? 4 : 10),
        content: Text(
          failures.isEmpty
              ? tr('已恢复，并安装 {0} 个模块', [installed.length])
              : tr('已恢复，安装 {0} 个模块，{1} 个失败：{2}', [
                  installed.length,
                  failures.length,
                  failures.join(tr('；')),
                ]),
        ),
      ),
    );
  }
  return null;
}

Future<String?> recoverBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final content = await _pickBackup();
  if (content == null || !context.mounted) return null;
  final data = store.validateBackup(content);
  final accepted = await _confirm(
    context,
    title: tr('从备份恢复用户与记录？'),
    message: [
      ..._backupContentsLines(data, installPackages: false),
      tr('将使用这份备份替换损坏的用户配置、收藏、观看记录和偏好设置；已下载视频保留。建议先导出原始配置。'),
      if (!_backupHasLive(data)) tr('本机现有直播源保留。'),
    ].join(),
    action: tr('继续恢复'),
  );
  if (accepted != true || !context.mounted) return null;
  await showPasswordDialog(
    context,
    title: tr('验证管理员'),
    helper: tr('原配置或备份中的管理员密码'),
    onSubmit: (pin) => store.recoverBackup(content, pin: pin),
  );
  PaintingBinding.instance.imageCache.clear();
  return null;
}

Future<String?> exportRecoveryFile(LocalStore store) async {
  final content = await store.exportRecoveryData();
  final saved = await _runFilePicker(
    () => FilePicker.saveFile(
      fileName: '$appSlug-recovery.json',
      bytes: Uint8List.fromList(utf8.encode(content)),
      mimeType: 'application/json',
    ),
  );
  return saved == null ? null : tr('原始配置已保存');
}

Future<bool?> _confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) => showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    // 模块名单可能很长，内容可滚动不溢出小屏。
    content: SingleChildScrollView(child: Text(message)),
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
          child: Text(action),
        ),
      ),
    ],
  ),
);

/// 导出崩溃日志：合并 Dart/安卓/Go/日记，保存为文本文件；
/// 无文件管理器（电视常见）时复制到剪贴板并保留落盘副本路径。
Future<String?> exportCrashLogFile(BuildContext context) async {
  final version = AppScope.of(context).version;
  final content = await CrashLog.compose(version: version);
  final copyPath = await CrashLog.saveCopy(content);
  try {
    final saved = await _runFilePicker(
      () => FilePicker.saveFile(
        fileName:
            '$appSlug-crash-${DateTime.now().toIso8601String().substring(0, 10)}.txt',
        bytes: Uint8List.fromList(utf8.encode(content)),
        mimeType: 'text/plain',
      ),
    );
    return saved == null ? null : tr('崩溃日志已保存');
  } catch (_) {
    // 剪贴板 Binder 上限约 1MB：只放尾部截断版，
    // 失败也不掩盖落盘副本路径。
    final clipped = content.length > 200 * 1024
        ? content.substring(content.length - 200 * 1024)
        : content;
    var copied = true;
    try {
      await Clipboard.setData(ClipboardData(text: clipped));
    } catch (_) {
      copied = false;
    }
    if (copyPath != null) {
      return copied
          ? tr('崩溃日志已复制到剪贴板，文件在 {0}', [copyPath])
          : tr('崩溃日志文件在 {0}', [copyPath]);
    }
    return copied ? tr('崩溃日志已复制到剪贴板') : tr('崩溃日志导出失败');
  }
}
