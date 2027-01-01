import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../search/search_page.dart';
import '../modules/modules_page.dart';
import '../shell/app_shell.dart';
import '../widgets/choice_panel.dart';

/// 站源分类（切换源面板筛选）：TVBOX 配置导入的源（manifest
/// convertedFrom=tvbox（Go 侧小写，判定不分大小写兼容旧数据），
/// 含 JAR 爬虫 jar+12 位哈希）归 TVBOX；
/// 其余转换源靠模块 id 前缀区分——CMS 是 cms-，JS 爬虫 js-、
/// DRpy 规则 rule-、PY 是 py+12 位哈希，合并 js/py；剩下的
/// （guo 模块、内置红果）都算 guo。旧版导入的 TVBox 源没有
/// convertedFrom 标记，仍按 id 前缀分，重新导入后进 TVBOX。
String sourceGroupOf(SourceSite source) {
  final id = source.id;
  if (source.convertedFrom.toLowerCase() == 'server' ||
      id.startsWith('srv-')) {
    return tr('服务器');
  }
  if (source.convertedFrom.toLowerCase() == 'tvbox' ||
      RegExp(r'^jar[0-9a-f]{12}$').hasMatch(id)) {
    return 'TVBOX';
  }
  if (id.startsWith('cms-')) return 'cms';
  if (id.startsWith('js-') ||
      id.startsWith('rule-') ||
      RegExp(r'^py[0-9a-f]{12}$').hasMatch(id)) {
    return 'js/py';
  }
  return 'guo';
}

Future<void> pickSource(BuildContext anchor, LocalStore store) async {
  final value = await showChoicePanel<String>(
    context: anchor,
    title: tr('全部站源'),
    filters: [tr('全部站源'), 'guo', 'cms', 'js/py', 'TVBOX', tr('服务器')],
    options: [
      for (final source in store.sources)
        ChoiceOption(source.id, source.name, group: sourceGroupOf(source)),
    ],
    selected: store.source,
    grid: ChoiceGrid.sources,
    // 桌面/Mac：源选择框锚定在切换源按钮正下方（左缘对齐）；
    // 手机底 sheet、平板/电视保持原样。
    belowAnchor: desktopPlatform,
    action: store.profile.admin
        ? (
            label: tr('管理站源'),
            icon: Icons.tune_rounded,
            onPressed: () =>
                openPage<void>(anchor, (_) => ModulesPage(store: store)),
          )
        : null,
  );
  if (value == null || value == store.source) return;
  try {
    await store.setSource(value);
  } catch (_) {
    if (!anchor.mounted) return;
    ScaffoldMessenger.maybeOf(
      anchor,
    )?.showSnackBar(SnackBar(content: Text(tr('未能切换站源，请重试'))));
  }
}

Future<void> openSearch(
  BuildContext context,
  LocalStore store,
  SourceSite source, {
  String query = '',
}) => openPage<void>(
  context,
  (_) => SearchPage(store: store, source: source, query: query),
);
