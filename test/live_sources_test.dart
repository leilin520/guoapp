import 'package:duanju_app/live_sources.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('txt playlist', () {
    test('parses groups, commas in names and backup lines', () {
      final playlist = parseLivePlaylist('''
央视,#genre#
CCTV-1,https://example.com/cctv1.m3u8
新闻,综合频道,https://example.com/news.m3u8#https://backup.example.com/news.flv\$备用
卫视,#genre#
湖南卫视,http://example.com/hunan.m3u8|User-Agent=TestAgent&Referer=https://example.com/
''');
      expect(playlist.groups.map((group) => group.name), ['央视', '卫视']);
      expect(playlist.channelCount, 3);
      final news = playlist.channels[1];
      expect(news.name, '新闻,综合频道');
      expect(news.urls, [
        'https://example.com/news.m3u8',
        'https://backup.example.com/news.flv',
      ]);
      expect(news.lineNames, ['', '备用']);
      expect(playlist.channels[2].headers, {
        'User-Agent': 'TestAgent',
        'Referer': 'https://example.com/',
      });
    });

    test('channels before the first genre are ungrouped', () {
      final playlist = parseLivePlaylist(
        '散台,rtmp://example.com/live/stream\n',
      );
      expect(playlist.groups.single.name, '');
      expect(playlist.channels.single.urls.single, startsWith('rtmp://'));
    });
  });

  group('m3u playlist', () {
    test('parses EXTINF attributes, EXTGRP and VLC options', () {
      final playlist = parseLivePlaylist('''
#EXTM3U
#EXTINF:-1 tvg-id="cctv1" tvg-logo="https://example.com/logo.png" group-title="央视",CCTV-1 综合
#EXTVLCOPT:http-user-agent=Agent/1.0
https://example.com/cctv1.m3u8
#EXTGRP:卫视
#EXTINF:-1,湖南卫视
relative/hunan.m3u8
''', baseUrl: 'https://example.com/list/live.m3u');
      expect(playlist.channelCount, 2);
      final first = playlist.channels.first;
      expect(first.name, 'CCTV-1 综合');
      expect(first.group, '央视');
      expect(first.logo, 'https://example.com/logo.png');
      expect(first.headers, {'User-Agent': 'Agent/1.0'});
      final second = playlist.channels[1];
      expect(second.group, '卫视');
      expect(second.urls.single, 'https://example.com/list/relative/hunan.m3u8');
    });
  });

  test('live channel detail carries direct urls per line', () {
    const source = LiveSource(id: 's1', name: '测试源');
    final channel = LiveChannel(
      name: '频道',
      group: '分组',
      urls: ['https://example.com/a.m3u8', 'https://example.com/b.flv'],
      headers: const {'Referer': 'https://example.com/'},
    );
    final detail = liveChannelDetail(source: source, channel: channel);
    expect(detail.drama.source, liveSourceId);
    expect(detail.episodes, hasLength(1));
    expect(detail.lines, hasLength(2));
    final plan = livePlaybackPlan(detail.lines[1].episodes.single);
    expect(plan?.url, 'https://example.com/b.flv');
    expect(plan?.headers, {'Referer': 'https://example.com/'});
  });

  test('decodes utf-8 bom and utf-16 playlists', () {
    expect(decodeLivePlaylistBytes([0xEF, 0xBB, 0xBF, 0x61]), 'a');
    expect(
      decodeLivePlaylistBytes([0xFF, 0xFE, 0x61, 0x00, 0x62, 0x00]),
      'ab',
    );
  });
}
