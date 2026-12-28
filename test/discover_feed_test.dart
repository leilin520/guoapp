import 'package:duanju_app/discover_feed.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iqiyi items carry direct cover, rating, actors', () {
    final items = parseIqiyiItems({
      'code': 'A00000',
      'data': {
        'list': [
          {
            'albumId': 2832146796149801,
            'name': '心诉',
            'imageUrl': 'http://pic6.iqiyipic.com/image/20261214/c3/5f/a_100598193_m_601_m7.jpg',
            'score': 8.5,
            'period': '2026-12-24',
            'categories': ['罪案', '普通话', '内地'],
            'latestOrder': 22,
            'videoCount': 30,
            'people': {
              'main_charactor': [
                {'name': '王阳'},
                {'name': '孙千'},
              ],
            },
          },
          {'albumId': 1, 'name': '无封面', 'imageUrl': ''},
        ],
      },
    });
    expect(items, hasLength(1));
    expect(
      items.single.cover,
      'https://pic6.iqiyipic.com/image/20261214/c3/5f/a_100598193_m_601_m7.jpg',
    );
    expect(items.single.rating, 8.5);
    expect(items.single.year, '2026');
    expect(items.single.subtitle, contains('更新至22集'));
    expect(items.single.actors, ['王阳', '孙千']);
    expect(items.single.referer, 'https://www.iqiyi.com/');
  });

  test('bili items thumbnail cover and backdrop, parse rating', () {
    final items = parseBiliItems({
      'code': 0,
      'data': {
        'list': [
          {
            'season_id': 317366,
            'title': '欢迎来龙餐馆',
            'cover': 'https://i0.hdslb.com/bfs/bangumi/image/3208f441ea7b023e8ff3be4d1431cfd3ddfd26fa.png',
            'ss_horizontal_cover': 'https://i0.hdslb.com/bfs/bangumi/image/076e71f20f6e38949f86cac5e3a4c9b801560ffa.png',
            'rating': '9.8分',
            'desc': '8.9万弹幕',
            'new_ep': {'index_show': '2026-08-11上映'},
          },
        ],
      },
    });
    expect(items, hasLength(1));
    expect(items.single.cover, endsWith('@360w_480h_1c.jpg'));
    expect(items.single.backdrop, endsWith('@720w_405h_1c.jpg'));
    expect(items.single.rating, 9.8);
    expect(items.single.subtitle, contains('8.9万弹幕'));
  });

  test('maoyan items thumbnail cover, split cast', () {
    final items = parseMaoyanItems({
      'movieList': [
        {
          'id': 1474442,
          'nm': '复仇者联盟5',
          'img': 'https://p0.pipi.cn/mediaplus/friday_image_fe/abc.jpeg?imageMogr2/quality/80',
          'sc': 9.1,
          'star': '小罗伯特·唐尼,克里斯·埃文斯',
          'rt': '2026-12-16',
          'showInfo': '今天283家影院放映5294场',
        },
      ],
    }, 'movieList');
    expect(items, hasLength(1));
    expect(
      items.single.cover,
      'https://p0.pipi.cn/mediaplus/friday_image_fe/abc.jpeg'
      '?imageMogr2/thumbnail/360x480%3E/quality/80',
    );
    expect(items.single.rating, 9.1);
    expect(items.single.actors, ['小罗伯特·唐尼', '克里斯·埃文斯']);
  });

  test('empty or malformed payloads yield no items for fallback', () {
    expect(parseIqiyiItems({'data': {}}), isEmpty);
    expect(parseBiliItems({'code': 0}), isEmpty);
    expect(parseMaoyanItems({}, 'coming'), isEmpty);
  });

  test('television sections merge extras in order without duplicates', () {
    DiscoverSection section(String title) =>
        DiscoverSection(title: title, items: const []);
    final merged = mergeTelevisionSections(
      [section('今日剧集'), section('热门电影'), section('纪录片')],
      [section('即将上映'), section('热门电影'), section('综艺精选')],
    );
    expect(
      merged.map((s) => s.title),
      ['今日剧集', '热门电影', '即将上映', '综艺精选', '纪录片'],
    );
    // 电视增补 5 分类，基础 8 + 增补 5 = 13（手机发现页不变）。
    expect(televisionExtraSectionTitles, hasLength(5));
    expect(televisionSectionOrder, hasLength(13));
    expect(
      televisionSectionOrder.toSet(),
      containsAll(televisionExtraSectionTitles),
    );
  });
}
