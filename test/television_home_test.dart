import 'package:duanju_app/app_language.dart';
import 'package:duanju_app/discover_feed.dart';
import 'package:duanju_app/ui/shell/television_home.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => applyLanguage('zh'));

  test('television clock formats date, weekday and time to the second', () {
    applyLanguage('zh');
    // 2026-12-27 是周日；时区名随运行环境，只断言日期与星期部分。
    final (date, time) = formatTelevisionClock(
      DateTime(2026, 12, 27, 21, 5, 9),
    );
    expect(date, startsWith('2026-12-27 周日'));
    expect(time, '21:05:09');
  });

  test('television clock pads single digits and translates weekday', () {
    applyLanguage('en');
    // 2026-01-05 是周一。
    final (date, time) = formatTelevisionClock(DateTime(2026, 1, 5, 3, 4, 5));
    expect(date, startsWith('2026-01-05 Mon'));
    expect(time, '03:04:05');
  });

  test('television home layout narrows live and shrinks search', () {
    // 1280 宽电视：内容区 1280-36*2=1208。
    final layout = televisionHomeLayout(1208);
    expect(layout.leftWidth, closeTo(169.12, 0.01));
    expect(layout.rightWidth, closeTo(181.2, 0.01));
    expect(layout.liveWidth, closeTo(821.68, 0.01));
    // 直播占比明显低于旧版约 77%，搜索框不再占满顶行。
    expect(layout.liveWidth / 1208, lessThan(0.72));
    expect(layout.searchWidth, closeTo(410.72, 0.01));
    expect(layout.searchWidth, lessThan(1208 / 2));
    // 窄/宽电视都钳制在协调区间，直播始终为正。
    for (final width in [888.0, 1848.0]) {
      final other = televisionHomeLayout(width);
      expect(other.liveWidth, greaterThan(0));
      expect(other.searchWidth, inInclusiveRange(300, 520));
      expect(other.rightWidth, greaterThan(104)); // 右列横版宽于旧 104
    }
  });

  test('television today section is fixed regardless of category order', () {
    DiscoverSection section(String title) =>
        DiscoverSection(title: title, items: const []);
    final sections = [section('热门电影'), section('今日剧集'), section('纪录片')];
    expect(televisionTodaySection(sections)?.title, '今日剧集');
    // 今日剧集拉取失败时回退首个分区，不空白。
    expect(televisionTodaySection(sections.skip(2).toList())?.title, '纪录片');
    expect(televisionTodaySection(const []), isNull);
  });
}
