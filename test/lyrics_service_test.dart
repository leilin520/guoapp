import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/lyrics_service.dart';

void main() {
  test('parseLrc parses timestamps and sorts', () {
    final lines = parseLrc('[00:15.34]第二行\n[00:13.79]第一行\n[ti:标题]');
    expect(lines.length, 2);
    expect(lines.first.text, '第一行');
    expect(lines.first.time, const Duration(seconds: 13, milliseconds: 790));
  });
}
