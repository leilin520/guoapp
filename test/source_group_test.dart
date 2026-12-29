import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/explore/source_actions.dart';
import 'package:flutter_test/flutter_test.dart';

SourceSite _site(String id, {String convertedFrom = ''}) =>
    SourceSite(id, id, '', convertedFrom: convertedFrom);

void main() {
  group('sourceGroupOf convertedFrom', () {
    test('tvbox marker groups as TVBOX regardless of case', () {
      // Go 侧 manifest 写小写 'tvbox'；旧版存量数据可能写
      // 大写 'TVBOX'，判定不分大小写，两者都归 TVBOX 分类。
      expect(sourceGroupOf(_site('a1', convertedFrom: 'tvbox')), 'TVBOX');
      expect(sourceGroupOf(_site('a2', convertedFrom: 'TVBOX')), 'TVBOX');
      expect(sourceGroupOf(_site('a3', convertedFrom: 'TvBox')), 'TVBOX');
    });

    test('jar spider id groups as TVBOX without marker', () {
      expect(sourceGroupOf(_site('jar0123456789ab')), 'TVBOX');
    });

    test('other converted sources keep their prefix groups', () {
      expect(sourceGroupOf(_site('cms-1', convertedFrom: 'cms')), 'cms');
      expect(sourceGroupOf(_site('js-1')), 'js/py');
      expect(sourceGroupOf(_site('hongguo')), 'guo');
    });
  });
}
