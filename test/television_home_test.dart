import 'package:duanju_app/app_language.dart';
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
}
