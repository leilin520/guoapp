import 'dart:io';

import 'package:duanju_app/local_file_browser.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

void main() {
  test('android root candidates put Download first and dedupe', () {
    final roots = browserRootCandidates(
      android: true,
      extra: ['/storage/emulated/0', '/data/app/files'],
    );
    expect(roots.first, '/storage/emulated/0/Download');
    expect(roots.where((root) => root == '/storage/emulated/0'), hasLength(1));
    expect(roots, contains('/storage'));
    expect(roots, contains('/data/app/files'));
  });

  test('extension matching is case-insensitive', () {
    expect(browserFileMatches('live.M3U', ['m3u']), isTrue);
    expect(browserFileMatches('live.m3u8', ['m3u']), isFalse);
    expect(browserFileMatches('anything', const []), isTrue);
  });

  test('listing sorts folders first and filters files', () async {
    final temp = await Directory.systemTemp.createTemp('browser_test_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    await Directory(path.join(temp.path, 'zeta')).create();
    await Directory(path.join(temp.path, 'Alpha')).create();
    await File(path.join(temp.path, 'b.m3u')).writeAsString('x');
    await File(path.join(temp.path, 'A.txt')).writeAsString('xx');
    await File(path.join(temp.path, 'skip.exe')).writeAsString('x');
    await File(path.join(temp.path, '.hidden.m3u')).writeAsString('x');

    final entries = await listBrowserEntries(temp.path, ['m3u', 'txt']);
    expect(entries.map((entry) => entry.name), [
      'Alpha',
      'zeta',
      'A.txt',
      'b.m3u',
    ]);
    expect(entries.last.size, 1);
  });
}
