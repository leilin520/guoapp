import 'package:duanju_app/live_sources.dart';
import 'package:duanju_app/ui/live/live_channel_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

LiveSwitchSource _entry(String id, String name, String text) =>
    LiveSwitchSource(
      source: LiveSource(id: id, name: name),
      playlist: parseLivePlaylist(text),
    );

void main() {
  testWidgets('three columns: sources, categories, channels with remote keys',
      (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final first = _entry('s1', '源一', '''
央视,#genre#
CCTV-1,https://example.com/cctv1.m3u8
CCTV-2,https://example.com/cctv2.m3u8
卫视,#genre#
湖南卫视,https://example.com/hunan.m3u8
''');
    final second = _entry('s2', '源二', '''
地方,#genre#
北京卫视,https://example.com/btv.m3u8
''');
    final current = first.playlist.channels.first;
    LiveSwitchSource? pickedSource;
    LiveChannel? pickedChannel;
    var closed = false;
    final key = GlobalKey<LiveChannelDrawerState>();
    final liveSwitch = LiveChannelSwitch(
      sources: [first],
      currentSourceId: 's1',
      channel: current,
      loadSources: () async => [first, second],
      onSwitch: (_, _, _) {},
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LiveChannelDrawer(
            key: key,
            liveSwitch: liveSwitch,
            onSelect: (source, channel) {
              pickedSource = source;
              pickedChannel = channel;
            },
            onClose: () => closed = true,
          ),
        ),
      ),
    );
    await tester.pump();

    // 三栏齐全，左栏多条订阅源上下排（懒加载完成后出现源二）。
    expect(find.text('订阅源'), findsOneWidget);
    expect(find.text('分类'), findsOneWidget);
    expect(find.text('频道'), findsOneWidget);
    expect(find.text('源一'), findsOneWidget);
    expect(find.text('源二'), findsOneWidget);
    expect(find.text('央视'), findsWidgets);
    expect(find.text('CCTV-1'), findsOneWidget);

    final state = key.currentState!;
    state.prepareOpen();
    await tester.pump();

    // 焦点初始在频道栏：下移 + 确认切到 CCTV-2。
    expect(state.handleKey(LogicalKeyboardKey.arrowDown), isTrue);
    await tester.pump();
    expect(state.handleKey(LogicalKeyboardKey.enter), isTrue);
    expect(pickedSource?.source.id, 's1');
    expect(pickedChannel?.name, 'CCTV-2');

    // 左移到分类栏，下移预览卫视分类，频道栏跟着换。
    state.handleKey(LogicalKeyboardKey.arrowLeft);
    state.handleKey(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(find.text('湖南卫视'), findsOneWidget);

    // 再左移到订阅源栏，下移切到源二，分类/频道换成源二的。
    state.handleKey(LogicalKeyboardKey.arrowLeft);
    state.handleKey(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(find.text('北京卫视'), findsOneWidget);
    expect(find.text('地方'), findsWidgets);

    // 确认键逐栏进入：订阅源 -> 分类 -> 频道 -> 切台（跨源）。
    state.handleKey(LogicalKeyboardKey.enter);
    state.handleKey(LogicalKeyboardKey.enter);
    state.handleKey(LogicalKeyboardKey.enter);
    expect(pickedSource?.source.id, 's2');
    expect(pickedChannel?.name, '北京卫视');

    // 左栏再按左键关闭。
    state.handleKey(LogicalKeyboardKey.arrowLeft);
    state.handleKey(LogicalKeyboardKey.arrowLeft);
    state.handleKey(LogicalKeyboardKey.arrowLeft);
    expect(closed, isTrue);
  });
}
