import 'dart:io';

import 'package:path/path.dart' as path;

/// 内置文件浏览（电视没有系统文件管理器时的本地导入兜底）：
/// 枚举常见存储根目录（内置存储、Download、U 盘挂载点、
/// 应用目录），按扩展名过滤文件，遥控器方向键 + 确认键操作。
class BrowserEntry {
  const BrowserEntry({
    required this.path,
    required this.name,
    required this.isDirectory,
    this.size = 0,
  });

  final String path;
  final String name;
  final bool isDirectory;
  final int size;
}

/// 候选根目录（不保证存在/可读，界面过滤后展示）。
/// [extra] 为 path_provider 给的应用/下载目录。
List<String> browserRootCandidates({
  required bool android,
  List<String> extra = const [],
  String home = '',
}) {
  final candidates = <String>[
    if (android) ...[
      '/storage/emulated/0/Download',
      '/storage/emulated/0',
      '/sdcard/Download',
      '/sdcard',
      '/storage',
    ],
    if (home.isNotEmpty) ...[
      path.join(home, 'Downloads'),
      home,
    ],
    ...extra,
  ];
  final seen = <String>{};
  return [
    for (final candidate in candidates)
      if (candidate.isNotEmpty && seen.add(path.normalize(candidate)))
        candidate,
  ];
}

bool browserFileMatches(String name, List<String> extensions) {
  if (extensions.isEmpty) return true;
  final extension = path.extension(name).replaceFirst('.', '').toLowerCase();
  return extensions.contains(extension);
}

/// 列一个目录：文件夹在前、文件在后，各自按名称（不分大小写）
/// 排序；隐藏文件（. 开头）不显示；文件只留 [extensions] 匹配的。
/// 目录不可读时抛 [FileSystemException]，界面据此提示授权/换目录。
Future<List<BrowserEntry>> listBrowserEntries(
  String directory,
  List<String> extensions,
) async {
  final entries = <BrowserEntry>[];
  await for (final entity in Directory(directory).list(followLinks: false)) {
    final name = path.basename(entity.path);
    if (name.startsWith('.')) continue;
    // 符号链接（U 盘挂载点常见）按目标类型展示，断链跳过；
    // followLinks:false 时 Link 既不是 Directory 也不是 File。
    var isDirectory = entity is Directory;
    var isFile = entity is File;
    if (entity is Link) {
      final type = await FileSystemEntity.type(entity.path);
      isDirectory = type == FileSystemEntityType.directory;
      isFile = type == FileSystemEntityType.file;
    }
    if (isDirectory) {
      entries.add(
        BrowserEntry(path: entity.path, name: name, isDirectory: true),
      );
    } else if (isFile && browserFileMatches(name, extensions)) {
      var size = 0;
      try {
        size = await File(entity.path).length();
      } catch (_) {}
      entries.add(
        BrowserEntry(
          path: entity.path,
          name: name,
          isDirectory: false,
          size: size,
        ),
      );
    }
  }
  entries.sort((a, b) {
    if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return entries;
}

String formatBrowserSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
}
