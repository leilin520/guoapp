import 'package:duanju_app/live_epg.dart';
import 'package:duanju_app/live_sources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('m3u header epg url and channel tvg-id are parsed', () {
    final playlist = parseLivePlaylist('''
#EXTM3U x-tvg-url="https://example.com/epg.xml.gz" 
#EXTINF:-1 tvg-id="cctv1" group-title="央视",CCTV-1 综合
https://example.com/cctv1.m3u8
''');
    expect(playlist.epgUrl, 'https://example.com/epg.xml.gz');
    expect(playlist.channels.single.tvgId, 'cctv1');
  });

  test('relative epg url resolves against subscription url', () {
    final playlist = parseLivePlaylist(
      '#EXTM3U url-tvg="epg.xml"\n#EXTINF:-1,频道\nhttps://example.com/a.m3u8\n',
      baseUrl: 'https://example.com/list/live.m3u',
    );
    expect(playlist.epgUrl, 'https://example.com/list/epg.xml');
  });

  test('xmltv programs match by tvg-id and by display name', () {
    final now = DateTime(2026, 12, 28, 20, 30);
    String stamp(DateTime time) =>
        '${time.year}${time.month.toString().padLeft(2, '0')}'
        '${time.day.toString().padLeft(2, '0')}'
        '${time.hour.toString().padLeft(2, '0')}'
        '${time.minute.toString().padLeft(2, '0')}00';
    final epg = parseXmltv('''
<?xml version="1.0" encoding="UTF-8"?>
<tv>
<channel id="cctv1"><display-name>CCTV-1 综合</display-name></channel>
<programme start="${stamp(DateTime(2026, 12, 28, 19))}" stop="${stamp(DateTime(2026, 12, 28, 20))}" channel="cctv1"><title>新闻联播</title></programme>
<programme start="${stamp(DateTime(2026, 12, 28, 20))}" stop="${stamp(DateTime(2026, 12, 28, 21))}" channel="cctv1"><title>焦点访谈 &amp; 特别节目</title></programme>
<programme start="${stamp(DateTime(2026, 12, 28, 21))}" stop="${stamp(DateTime(2026, 12, 28, 22))}" channel="cctv1"><title><![CDATA[晚间新闻]]></title></programme>
</tv>
''', now: now);
    final byId = LiveChannel(
      name: '随便什么名',
      urls: const ['https://example.com/a.m3u8'],
      tvgId: 'cctv1',
    );
    final upcoming = epg.upcoming(byId, now, 3);
    expect(upcoming.map((program) => program.title), [
      '焦点访谈 & 特别节目',
      '晚间新闻',
    ]);
    expect(upcoming.first.isOnAt(now), isTrue);

    final byName = LiveChannel(
      name: 'CCTV-1 综合',
      urls: const ['https://example.com/a.m3u8'],
    );
    expect(epg.programsFor(byName), hasLength(3));
  });

  test('xmltv time with timezone converts to local', () {
    final parsed = parseXmltvTime('20261228200000 +0800');
    expect(parsed, isNotNull);
    expect(parsed!.toUtc(), DateTime.utc(2026, 12, 28, 12));
    expect(parseXmltvTime('garbage'), isNull);
  });
}
