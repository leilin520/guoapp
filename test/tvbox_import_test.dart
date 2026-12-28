import 'dart:io';

import 'package:duanju_app/live_sources.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:duanju_app/tvbox_import.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 默认 mock HttpClient，本地服务器测试要关掉。
  HttpOverrides.global = null;

  group('normalizeTvBoxAddress', () {
    test('keeps http(s) links and trims quotes', () {
      expect(
        normalizeTvBoxAddress('  "https://example.com/index.json" '),
        'https://example.com/index.json',
      );
      expect(
        normalizeTvBoxAddress('http://example.com'),
        'http://example.com',
      );
    });

    test('adds https when the scheme is missing', () {
      expect(
        normalizeTvBoxAddress('example.com/tvbox.json'),
        'https://example.com/tvbox.json',
      );
    });

    test('keeps IDN hosts for the Go side to punycode', () {
      expect(
        normalizeTvBoxAddress('http://tvbox.王二小放牛娃.top'),
        'http://tvbox.王二小放牛娃.top',
      );
    });

    test('rejects local, proxy and empty addresses', () {
      for (final input in [
        '',
        'clan://localhost/tvbox.json',
        'file:///sdcard/tvbox.json',
        'proxy://do=live',
        'ftp://example.com/tvbox.json',
      ]) {
        expect(
          () => normalizeTvBoxAddress(input),
          throwsFormatException,
          reason: input,
        );
      }
    });
  });

  group('withLiveEpg', () {
    test('injects x-tvg-url into an m3u header without one', () {
      final text = withLiveEpg(
        '#EXTM3U\n#EXTINF:-1,CCTV-1\nhttps://example.com/cctv1.m3u8\n',
        'https://epg.example.com/guide.xml',
      );
      expect(
        text,
        contains('#EXTM3U x-tvg-url="https://epg.example.com/guide.xml"'),
      );
      expect(
        parseLivePlaylist(text).epgUrl,
        'https://epg.example.com/guide.xml',
      );
    });

    test('leaves txt playlists and template epg untouched', () {
      const txt = '央视,#genre#\nCCTV-1,https://example.com/cctv1.m3u8\n';
      expect(withLiveEpg(txt, 'https://epg.example.com/guide.xml'), txt);
      const m3u =
          '#EXTM3U\n#EXTINF:-1,CCTV-1\nhttps://example.com/cctv1.m3u8\n';
      expect(
        withLiveEpg(m3u, 'https://epg.example.com/{name}/{date}.xml'),
        m3u,
      );
      expect(
        withLiveEpg(
          '#EXTM3U x-tvg-url="https://old.example.com/g.xml"\n',
          'https://epg.example.com/guide.xml',
        ),
        contains('old.example.com'),
      );
    });
  });

  group('importTvBoxLives', () {
    late Directory root;
    late HttpServer server;
    late String base;
    String? seenUserAgent;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('tvbox-lives-');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://127.0.0.1:${server.port}';
      server.listen((request) async {
        if (request.uri.path == '/live.txt') {
          seenUserAgent = request.headers.value(HttpHeaders.userAgentHeader);
          request.response.write(
            '央视,#genre#\nCCTV-1,https://example.com/cctv1.m3u8\n'
            'CCTV-2,https://example.com/cctv2.m3u8\n',
          );
        } else if (request.uri.path == '/empty.txt') {
          request.response.write('没有频道\n');
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      await root.delete(recursive: true);
    });

    test('imports, updates by url, and summarizes failures', () async {
      final result = await importTvBoxLives(
        root: root,
        profileId: 'default',
        lives: [
          TvBoxLiveSource(
            name: '直播一',
            url: '$base/live.txt',
            ua: 'TestUA/1.0',
          ),
          TvBoxLiveSource(name: '空直播', url: '$base/empty.txt'),
          TvBoxLiveSource(name: '坏直播', url: '$base/missing.txt'),
        ],
      );
      expect(result.imported, 1);
      expect(result.channels, 2);
      expect(result.failures, hasLength(2));
      expect(result.failures.join(), contains('空直播'));
      expect(result.failures.join(), contains('坏直播'));
      expect(seenUserAgent, 'TestUA/1.0');

      final store = LiveSourceStore(root, 'default');
      var sources = await store.load();
      expect(sources, hasLength(1));
      expect(sources.single.name, '直播一');
      expect(sources.single.url, '$base/live.txt');
      expect(sources.single.ua, 'TestUA/1.0');
      expect(sources.single.channelCount, 2);
      final firstId = sources.single.id;

      // 同地址再次导入视为更新，不新增一条。
      final again = await importTvBoxLives(
        root: root,
        profileId: 'default',
        lives: [TvBoxLiveSource(name: '直播一改名', url: '$base/live.txt')],
      );
      expect(again.imported, 1);
      sources = await store.load();
      expect(sources, hasLength(1));
      expect(sources.single.id, firstId);
      expect(sources.single.name, '直播一改名');
    });
  });

  group('SourceModule tvbox fields', () {
    test('parses batchLives and batchWarehouses', () {
      final module = SourceModule.fromJson({
        'id': '',
        'name': 'tvbox 配置',
        'batchSkipped': ['JAR站（JAR）：需要 spider jar'],
        'batchLives': [
          {
            'name': '直播',
            'url': 'https://live.example.com/l.txt',
            'epg': 'https://epg.example.com/g.xml',
            'ua': 'UA',
          },
        ],
        'batchWarehouses': [
          {'name': '仓一', 'url': 'https://example.com/one.json'},
        ],
      });
      expect(module.batchLives.single.name, '直播');
      expect(module.batchLives.single.ua, 'UA');
      expect(
        module.batchWarehouses.single.url,
        'https://example.com/one.json',
      );
      expect(module.batchSkipped, hasLength(1));
    });
  });
}
