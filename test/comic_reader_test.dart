import 'package:duanju_app/models.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('source site parses comic and gallery flags', () {
    final comic = SourceSite.fromJson({
      'id': 'baozimh',
      'name': '包子漫画',
      'available': true,
      'comic': true,
    });
    expect(comic.comic, isTrue);
    expect(comic.image, isFalse);

    final gallery = SourceSite.fromJson({
      'id': 'danbooru',
      'name': 'Danbooru',
      'available': true,
      'comic': true,
      'image': true,
    });
    expect(gallery.comic, isTrue);
    expect(gallery.image, isTrue);

    final video = SourceSite.fromJson({
      'id': 'hongguo',
      'name': '红果',
      'available': true,
    });
    expect(video.comic, isFalse);
    expect(video.image, isFalse);
  });

  test('comic page parses url referer and bands', () {
    final page = ComicPage.fromJson({
      'url': 'https://img.example.com/1.jpg',
      'referer': 'https://example.com/',
      'bands': 10,
      'width': 800,
      'height': 1200,
    });
    expect(page.url, 'https://img.example.com/1.jpg');
    expect(page.referer, 'https://example.com/');
    expect(page.bands, 10);
    expect(page.width, 800);
    expect(page.height, 1200);
  });

  test('comic capability has a display name', () {
    expect(moduleCapabilityNames['comic'], isNotNull);
    expect(moduleCapabilityNames['library'], isNotNull);
  });
}
