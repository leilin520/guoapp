import 'dart:io';

import 'package:flutter/foundation.dart';

import 'app_language.dart';
import 'live_sources.dart';
import 'source_modules.dart';

/// tvbox 配置导入的 Dart 侧部分：配置地址规范化，以及确认安装
/// 后把配置 lives 里的直播源走现有 iptv 链路导入（抓取播放
/// 列表、解析频道、LiveSourceStore 落盘，同地址视为更新）。
/// sites 的转换与安装在 Go 侧（source_convert.go），不在这里。

/// 规范化用户输入/粘贴的 tvbox 配置地址：去掉首尾空白与引号，
/// 没写协议时补 https://。本地/代理形态（clan://、file://、
/// proxy://）与非 http(s) 地址抛 [FormatException]，消息可
/// 直接展示。中文域名原样保留，Go 侧下载时转 punycode。
String normalizeTvBoxAddress(String input) {
  var address = input.trim();
  while (address.length >= 2 &&
      ((address.startsWith('"') && address.endsWith('"')) ||
          (address.startsWith("'") && address.endsWith("'")))) {
    address = address.substring(1, address.length - 1).trim();
  }
  if (address.isEmpty) {
    throw FormatException(tr('请输入 tvbox 配置地址'));
  }
  final lower = address.toLowerCase();
  if (lower.startsWith('clan://') ||
      lower.startsWith('file://') ||
      lower.startsWith('proxy://')) {
    throw FormatException(
      tr('不支持本地或代理配置地址，请填 http(s) 配置链接，或选择本地配置文件导入'),
    );
  }
  if (!address.contains('://')) {
    address = 'https://$address';
  }
  final uri = Uri.tryParse(address);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    throw FormatException(tr('tvbox 配置地址无效，请输入 http(s) 链接'));
  }
  return address;
}

/// 把配置给的节目单地址并入 m3u 文本头：仅当 epg 是普通
/// http(s) XMLTV 地址（无 {name}/{date} 模板占位）、文本是
/// m3u 且尚未声明节目单时才注入 x-tvg-url；txt 文本不能加
/// #EXTM3U 头（会切换解析模式），原样返回。
String withLiveEpg(String text, String epg) {
  final address = epg.trim();
  if (address.isEmpty ||
      address.contains('{') ||
      !(address.startsWith('http://') || address.startsWith('https://'))) {
    return text;
  }
  final lines = text.split('\n');
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index].trim();
    if (line.isEmpty) continue;
    if (!line.startsWith('#EXTM3U')) return text;
    if (line.contains('x-tvg-url') ||
        line.contains('url-tvg') ||
        line.contains('tvg-url')) {
      return text;
    }
    lines[index] = '${lines[index].trimRight()} x-tvg-url="$address"';
    return lines.join('\n');
  }
  return text;
}

/// 批量导入 tvbox lives 直播源，逐个抓取/解析/落盘，单个失败
/// 不影响其余。返回成功数、频道总数与逐项失败说明。同地址
/// 已有直播源时更新它（保留 id，刷新名称/频道数/UA）。
Future<({int imported, int channels, List<String> failures})>
importTvBoxLives({
  required Directory root,
  required String profileId,
  required List<TvBoxLiveSource> lives,
}) async {
  final store = LiveSourceStore(root, profileId);
  final sources = [...await store.load()];
  var imported = 0;
  var channels = 0;
  final failures = <String>[];
  for (final live in lives) {
    final name = live.name.isEmpty ? tr('直播源') : live.name;
    try {
      final fetched = await fetchLivePlaylist(live.url, ua: live.ua);
      final text = withLiveEpg(fetched, live.epg);
      final playlist = await compute(parseLivePlaylistEntry, (text, live.url));
      if (playlist.isEmpty) {
        throw LiveSourceException(tr('没有解析到频道'));
      }
      final existingIndex = sources.indexWhere(
        (source) => source.url == live.url,
      );
      final base = existingIndex >= 0
          ? sources[existingIndex]
          : LiveSource(id: newLiveSourceId(), name: name, url: live.url);
      final saved = base.copyWith(
        name: name,
        url: live.url,
        ua: live.ua,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        channelCount: playlist.channelCount,
        groupCount: playlist.groups.length,
      );
      await store.writeText(saved.id, text);
      if (existingIndex >= 0) {
        sources[existingIndex] = saved;
      } else {
        sources.add(saved);
      }
      imported++;
      channels += playlist.channelCount;
    } catch (error) {
      failures.add(tr('{0}：{1}', [name, error]));
    }
  }
  if (imported > 0) {
    await store.saveAll(sources);
  }
  return (imported: imported, channels: channels, failures: failures);
}
