import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../content_translation.dart';
import '../../drama_details.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/choice_panel.dart';
import '../widgets/cover_image.dart';
import '../widgets/translated_text.dart';
import 'poster_glow.dart';

const _background = Color(0xFF101015);
const _accent = Color(0xFF8C7BFF);
const _focusText = Color(0xFF121216);

/// 电视模式选择面随主题色（聚焦底 primary、字 onPrimary、
/// 选中指示 primary）；平板横屏复用本页（touchMode）保持
/// 原白底黑字，不受电视新规影响。
bool _tv(BuildContext context) => AppScope.of(context).television;
Color _focusFill(BuildContext context) =>
    _tv(context) ? Theme.of(context).colorScheme.primary : Colors.white;
Color _focusInk(BuildContext context) => _tv(context)
    ? Theme.of(context).colorScheme.onPrimary
    : _focusText;
Color _accentFill(BuildContext context) =>
    _tv(context) ? Theme.of(context).colorScheme.primary : _accent;
const _scoreColor = Color(0xFFF5C451);
const _inset = 48.0;
const _columns = 10;
const _cellHeight = 48.0;
const _rowGap = 10.0;
const _columnGap = 8.0;
const _rowExtent = _cellHeight + _rowGap;
const _focusDuration = Duration(milliseconds: 150);
const _focusShadow = [
  BoxShadow(color: Color(0x80000000), blurRadius: 22, offset: Offset(0, 8)),
];
final _yearPattern = RegExp(r'^\d{4}');
final _arrows = {
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
};

TextStyle _text(
  double size,
  double line,
  Color color, [
  FontWeight weight = FontWeight.w400,
]) => TextStyle(
  fontSize: size,
  height: line / size,
  color: color,
  fontWeight: weight,
);

(List<double>, List<Color>) _eased(Color color, List<(double, double)> keys) {
  const steps = 8;
  final stops = <double>[];
  final colors = <Color>[];
  for (var i = 0; i + 1 < keys.length; i++) {
    final (from, fromAlpha) = keys[i];
    final (to, toAlpha) = keys[i + 1];
    for (var step = 0; step < steps; step++) {
      final t = step / steps;
      stops.add(from + (to - from) * t);
      colors.add(
        color.withValues(
          alpha: fromAlpha + (toAlpha - fromAlpha) * t * t * (3 - 2 * t),
        ),
      );
    }
  }
  final (last, lastAlpha) = keys.last;
  stops.add(last);
  colors.add(color.withValues(alpha: lastAlpha));
  return (stops, colors);
}

enum _Row { actions, seasons, lines, ranges, grid }

class TelevisionDetail extends StatefulWidget {
  const TelevisionDetail({
    super.key,
    required this.details,
    required this.store,
    required this.status,
    required this.onResume,
    required this.onEpisode,
    required this.onSeason,
    this.onOtherFollows,
    this.touchMode = false,
    this.topInset = 0,
    this.bottomInset = 0,
    this.onDownload,
    this.onRefresh,
  });
  final DramaDetails details;
  final LocalStore store;
  final Widget status;
  final VoidCallback? onResume;
  final ValueChanged<int> onEpisode;
  final ValueChanged<DramaSeason> onSeason;
  final VoidCallback? onOtherFollows;

  /// 平板横向借用本布局时为 true：触摸操作（可滑动返回、
  /// 内容可滚动、选集可翻行），并补下载/刷新入口。
  /// 真电视为 false，遥控焦点逻辑不变。
  final bool touchMode;

  /// 内容额外顶部下移（平板/Mac 让开左上角返回键、
  /// Mac 同时让开红绿灯，背景仍铺满）；真电视为 0。
  final double topInset;

  /// 底部胶囊底栏占高，内容滚动到底时留白不被遮住。
  final double bottomInset;
  final VoidCallback? onDownload;
  final VoidCallback? onRefresh;

  @override
  State<TelevisionDetail> createState() => TelevisionDetailState();
}

class TelevisionDetailState extends State<TelevisionDetail> {
  final _focus = FocusNode();
  final _statusFocus = FocusNode(canRequestFocus: false, skipTraversal: true);
  final _seasonKeys = <GlobalKey>[];
  final _lineKeys = <GlobalKey>[];
  final _rangeKeys = <GlobalKey>[];
  _Row _row = _Row.actions;
  int _action = 0;
  int? _season;
  int? _line;
  int _range = 0;
  int _top = 0;
  int? _cell;
  Object? _located;
  Timer? _repeat;
  LogicalKeyboardKey? _held;

  DramaDetails get _details => widget.details;
  List<Episode> get _episodes => _details.episodes;
  bool get _seasoned => _details.seasons.length > 1;
  bool get _lined => _details.lines.length > 1;
  int get _lineIndex => _line ?? _details.lineIndex;
  bool get _ranged => _episodes.length > 40;

  int get _rangeSize {
    final count = _episodes.length;
    if (count <= 40) return math.max(count, 1);
    if (count <= 200) return 20;
    return math.max(100, (count / 1000).ceil() * 100);
  }

  int get _rangeCount => (_episodes.length / _rangeSize).ceil();
  int get _start => _range * _rangeSize;
  int get _end => math.min(_start + _rangeSize, _episodes.length);
  int get _rows => ((_end - _start) / _columns).ceil();
  int get _maxTop => math.max(0, _rows - 2);
  int get _actionCount =>
      2 +
      (widget.onOtherFollows == null ? 0 : 1) +
      1 + // 换源（原简介按钮，lei 2026-12-31）
      (widget.touchMode && widget.onDownload != null ? 1 : 0) +
      (widget.touchMode && widget.onRefresh != null ? 1 : 0);

  int get _seasonIndex =>
      _season ??
      math.max(
        0,
        _details.seasons.indexWhere(
          (season) => season.drama.id == _details.drama.id,
        ),
      );

  List<_Row> get _available => [
    _Row.actions,
    if (_seasoned) _Row.seasons,
    if (_lined) _Row.lines,
    if (_ranged) _Row.ranges,
    if (_episodes.isNotEmpty) _Row.grid,
  ];

  @override
  void dispose() {
    _stopRepeat();
    _focus.dispose();
    _statusFocus.dispose();
    super.dispose();
  }

  void focusPlay() => _move(() {
    _row = _Row.actions;
    _action = 0;
  });

  void focusEpisode(int index) {
    _locate();
    if (index < 0 || index >= _episodes.length) return;
    _move(() {
      _row = _Row.grid;
      _show(index);
      _cell = index;
    });
  }

  void _locate() {
    final key = (_details.drama.id, _episodes.length);
    if (key == _located) return;
    _located = key;
    // 集数变化（刷新/换季）后 _cell 必须落回有效集：
    // 焦点还停在选集网格时置 null，下一次方向键 _cell! 崩。
    _cell = _episodes.isEmpty
        ? null
        : (_details.currentIndex ?? 0).clamp(0, _episodes.length - 1);
    if (_episodes.isEmpty && _row == _Row.grid) _row = _Row.actions;
    _season = null;
    _show(_details.currentIndex ?? 0);
  }

  void _show(int index) {
    _range = index ~/ _rangeSize;
    _keep(index);
  }

  void _keep(int index) {
    final row = (index - _start) ~/ _columns;
    _top =
        (row < _top
                ? row
                : row > _top + 1
                ? row - 1
                : _top)
            .clamp(0, _maxTop);
  }

  bool _visible(int index) {
    if (index < _start || index >= _end) return false;
    final row = (index - _start) ~/ _columns;
    return row == _top || row == _top + 1;
  }

  void _move(VoidCallback change) {
    setState(change);
    _focus.requestFocus();
    _reveal();
  }

  void _stopRepeat() {
    _repeat?.cancel();
    _repeat = null;
    _held = null;
  }

  KeyEventResult _onKey(KeyEvent event) {
    final key = event.logicalKey;
    if (!_arrows.contains(key) || !_focus.hasPrimaryFocus) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent) {
      if (key == _held) _stopRepeat();
      return KeyEventResult.ignored;
    }
    if (event is KeyRepeatEvent) {
      return key == _held ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    _stopRepeat();
    if (!_step(key)) return KeyEventResult.ignored;
    _held = key;
    _repeat = Timer(
      const Duration(milliseconds: 400),
      () => _accelerate(key, 0),
    );
    return KeyEventResult.handled;
  }

  void _accelerate(LogicalKeyboardKey key, int count) {
    if (!mounted || !_focus.hasPrimaryFocus || !_step(key)) {
      _stopRepeat();
      return;
    }
    _repeat = Timer(
      Duration(milliseconds: math.max(50, 150 - count * 10)),
      () => _accelerate(key, count + 1),
    );
  }

  bool _step(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      final down = key == LogicalKeyboardKey.arrowDown;
      // 电视新布局动作分两行（播放独占一行、收藏等下一行）：
      // 下键先从播放落到第二行，上键从第二行回播放，再往下
      // 才进季/线路/选集行。平板触摸单行不变。
      if (!widget.touchMode && _row == _Row.actions) {
        if (down && _action == 0 && _actionCount > 1) {
          _action = 1;
          _move(() {});
          return true;
        }
        if (!down && _action > 0) {
          _action = 0;
          _move(() {});
          return true;
        }
      }
      if (_row != _Row.grid || !_gridStep(down ? _columns : -_columns)) {
        final rows = _available;
        final next = rows.indexOf(_row) + (down ? 1 : -1);
        if (next >= rows.length) {
          if (_episodes.isEmpty) {
            _statusFocus.descendants
                .where((node) => node.canRequestFocus && !node.skipTraversal)
                .firstOrNull
                ?.requestFocus();
          }
          return true;
        }
        if (next < 0) return true;
        // 从下方行上键回动作区，落在第二行（与视觉位置一致）。
        if (!widget.touchMode && !down && rows[next] == _Row.actions) {
          _action = _action.clamp(1, _actionCount - 1);
        }
        _enter(rows[next]);
      }
    } else {
      _sideStep(key == LogicalKeyboardKey.arrowRight ? 1 : -1);
    }
    _move(() {});
    return true;
  }

  bool _gridStep(int delta) {
    if (_cell == null) return false;
    final cell = _cell!;
    final row = (cell - _start) ~/ _columns;
    if (delta < 0) {
      if (row == 0) return false;
      _cell = cell + delta;
    } else if (row + 1 < _rows) {
      _cell = math.min(cell + delta, _end - 1);
    } else if (_range + 1 < _rangeCount) {
      final column = (cell - _start) % _columns;
      _range++;
      _top = 0;
      _cell = math.min(_start + column, _end - 1);
    }
    _keep(_cell!);
    return true;
  }

  void _sideStep(int delta) {
    switch (_row) {
      case _Row.actions:
        // 电视两行动作：左右只在本行内移动，不串行。
        _action = widget.touchMode
            ? (_action + delta).clamp(0, _actionCount - 1)
            : _action == 0
            ? 0
            : (_action + delta).clamp(1, _actionCount - 1);
      case _Row.seasons:
        _season = (_seasonIndex + delta).clamp(0, _details.seasons.length - 1);
      case _Row.lines:
        _line = (_lineIndex + delta).clamp(0, _details.lines.length - 1);
      case _Row.ranges:
        final range = (_range + delta).clamp(0, _rangeCount - 1);
        if (range != _range) {
          _range = range;
          _top = 0;
        }
      case _Row.grid:
        if (_cell == null || _episodes.isEmpty) return;
        final cell = (_cell! + delta).clamp(0, _episodes.length - 1);
        final range = cell ~/ _rangeSize;
        if (range != _range) {
          _range = range;
          _top = delta > 0 ? 0 : _maxTop;
        }
        _cell = cell;
        _keep(cell);
    }
  }

  void _enter(_Row row) {
    _row = row;
    if (row != _Row.grid) return;
    final current = _details.currentIndex;
    _cell = [_cell, current].firstWhere(
      (cell) => cell != null && _visible(cell),
      orElse: () => _start + _top * _columns,
    );
  }

  void _activate() {
    switch (_row) {
      case _Row.actions:
        _actionItems[_action].$5();
      case _Row.seasons:
        widget.onSeason(_details.seasons[_seasonIndex]);
      case _Row.lines:
        _details.selectLine(_lineIndex);
        _line = null;
      case _Row.ranges:
        _move(() => _enter(_Row.grid));
      case _Row.grid:
        if (_cell != null) widget.onEpisode(_cell!);
    }
  }

  BuildContext? _anchor;

  void _tap(_Row row, int index, {BuildContext? anchor}) {
    _anchor = anchor;
    _move(() {
      _row = row;
      switch (row) {
        case _Row.actions:
          _action = index;
        case _Row.seasons:
          _season = index;
        case _Row.lines:
          _line = index;
        case _Row.ranges:
          _range = index;
          _top = 0;
        case _Row.grid:
          _cell = index;
      }
    });
    _activate();
  }

  /// 平板/电视详情换源（lei 2026-12-31，原简介按钮）：
  /// 点开播放源面板选线路；单线路也列当前源，不消失。
  Future<void> _switchSource() async {
    final lines = _details.lines;
    final anchor = _anchor;
    final picked = await showChoicePanel<PlayLine>(
      context: anchor != null && anchor.mounted ? anchor : context,
      title: tr('换源'),
      selected: _details.currentLine,
      grid: ChoiceGrid.sources,
      options: [
        if (lines.isEmpty)
          ChoiceOption(
            const PlayLine(name: '', episodes: []),
            _details.drama.source.isEmpty
                ? tr('播放源 {0}', [1])
                : SourceSite.byId(_details.drama.source).name,
          )
        else
          for (final (index, line) in lines.indexed)
            ChoiceOption(
              line,
              () {
                final name = line.name.isEmpty
                    ? tr('播放源 {0}', [index + 1])
                    : line.name;
                final probe = _details.probeOf(line);
                return probe == null ? name : '$name · ${probe.label}';
              }(),
            ),
      ],
    );
    if (!mounted || picked == null || lines.isEmpty) return;
    final index = _details.lines.indexOf(picked);
    if (index >= 0) {
      _details.selectLine(index);
      _line = null;
    }
  }

  void _toggleFollow() => unawaited(
    widget.store.toggleFavorite(_details.drama).catchError((Object failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
    }),
  );

  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    for (final key in [
      if (_seasoned) _key(_seasonKeys, _seasonIndex),
      if (_lined) _key(_lineKeys, _lineIndex),
      if (_ranged) _key(_rangeKeys, _range),
    ]) {
      final target = key.currentContext;
      final box = target?.findRenderObject();
      if (target == null || box == null) continue;
      unawaited(
        Scrollable.maybeOf(
          target,
          axis: Axis.horizontal,
        )?.position.ensureVisible(box, alignment: .5, duration: _focusDuration),
      );
    }
  });

  GlobalKey _key(List<GlobalKey> keys, int index) {
    while (keys.length <= index) {
      keys.add(GlobalKey());
    }
    return keys[index];
  }

  bool _focused(_Row row) => _focus.hasPrimaryFocus && _row == row;

  /// 电视新布局大封面宽：放大但按屏高封顶，选集仍一屏可见。
  double get _tvCoverWidth {
    final size = MediaQuery.sizeOf(context);
    return math
        .min(size.width * .34, size.height * .74 / 1.5)
        .clamp(260.0, 540.0);
  }

  /// 电视详情右上大封面：抵拢右边/上边边缘，左边与下边
  /// alpha 渐隐融入毛玻璃背景（同桌面详情）。低清垫底防闪。
  Widget _tvCover() {
    final width = _tvCoverWidth;
    return FadedEdgeCover(
      drama: _details.drama,
      width: width,
      height: width * 1.5,
      decodeWidth: 1080,
      placeholderColor: _background,
    );
  }

  @override
  Widget build(BuildContext context) {
    _locate();
    if (!_available.contains(_row)) _row = _Row.actions;
    _action = _action.clamp(0, _actionCount - 1);
    return PopScope(
      // 电视：先把焦点收回播放键再返回。平板横向是触摸，
      // 点过选集/收藏后也要能滑动/按键返回，不能禁 pop。
      canPop:
          widget.touchMode ||
          widget.onResume == null ||
          (_row == _Row.actions && _action == 0),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) focusPlay();
      },
      child: Actions(
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _activate();
              return null;
            },
          ),
        },
        child: Focus(
          focusNode: _focus,
          onFocusChange: (focused) {
            if (!focused) _stopRepeat();
            setState(() {});
          },
          onKeyEvent: (_, event) => _onKey(event),
          child: ColoredBox(
            color: _background,
            child: Stack(
              children: [
                ..._backdrop(),
                if (!widget.touchMode)
                  Positioned(top: 0, right: 0, child: _tvCover()),
                Positioned.fill(
                  child: SingleChildScrollView(
                    // 小平板横向高度不够时内容可滚动，不裁切；
                    // 电视保持不可滚动（遥控选集翻行）。
                    physics: widget.touchMode
                        ? const ClampingScrollPhysics()
                        : const NeverScrollableScrollPhysics(),
                    padding: EdgeInsets.only(
                      // 电视新布局剧名/按钮在头部内下移，
                      // 内容顶不再留 36（封面抵拢上边）。
                      top: widget.touchMode ? 36 + widget.topInset : 0,
                      bottom: 24 + widget.bottomInset,
                    ),
                    child: _content(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 全屏封面毛玻璃背景：模糊封面铺满，叠横向（左深右浅，
  /// 保标题/简介/按钮可读）与纵向（下深，保选集网格可读）
  /// 两层暗化渐变。左上竖版封面在 _header 里，不受影响；
  /// 无封面时 PosterGlow 为空，退回纯底色。
  List<Widget> _backdrop() {
    // 封面毛玻璃铺满全屏：暗化只保可读性，不压成纯色/暗色
    // （旧值横竖两层叠加后封面几乎看不见）。
    final (sideStops, sideColors) = _eased(_background, const [
      (0, .68),
      (.45, .42),
      (1, .18),
    ]);
    final (verticalStops, verticalColors) = _eased(_background, const [
      (0, .08),
      (.5, .22),
      (1, .55),
    ]);
    return [
      Positioned.fill(
        child: PosterGlow(drama: _details.drama, background: _background),
      ),
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(stops: sideStops, colors: sideColors),
            ),
          ),
        ),
      ),
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: verticalStops,
                colors: verticalColors,
              ),
            ),
          ),
        ),
      ),
    ];
  }

  Widget _content() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        // 平板横版（含 CarPlay 平板横版）左上返回键在
        // left 14、宽 40（右缘 54），封面原左缘 _inset=48
        // 与按钮横向重叠、只靠纵向错开，观感上压着按钮。
        // touchMode 时整个头部（封面+标题/动作行）右移 32，
        // 封面左缘到 80、与按钮留 26 间隔；真电视无返回键，
        // 保持 _inset 不变（选集网格等下方内容也不动）。
        padding: EdgeInsets.fromLTRB(
          _inset + (widget.touchMode ? 32 : 0),
          0,
          // 电视左列给右上大封面留位（可伸进渐隐区一点）；
          // 选集等下方行左右位置不变。
          widget.touchMode ? _inset : _tvCoverWidth * .84,
          0,
        ),
        child: ValueListenableBuilder(
          valueListenable: contentTranslation.active,
          builder: (_, translating, _) => SizedBox(
            height: widget.touchMode
                ? (translating ? 264 : 225)
                : (translating ? 444 : 412),
            child: _header(),
          ),
        ),
      ),
      if (_seasoned)
        Padding(padding: const EdgeInsets.only(top: 26), child: _seasonTabs()),
      if (_lined)
        Padding(padding: const EdgeInsets.only(top: 14), child: _lineTabs()),
      if (_episodes.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(_inset, 24, _inset, 0),
          child: SizedBox(
            height: 220,
            child: Theme(
              data: Theme.of(context).copyWith(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: Theme.of(context).colorScheme.primary,
                  brightness: Brightness.dark,
                ),
              ),
              child: Focus(
                focusNode: _statusFocus,
                onKeyEvent: (_, event) {
                  if (event is! KeyDownEvent ||
                      event.logicalKey != LogicalKeyboardKey.arrowUp) {
                    return KeyEventResult.ignored;
                  }
                  _move(() => _row = _available.last);
                  return KeyEventResult.handled;
                },
                child: widget.status,
              ),
            ),
          ),
        )
      else ...[
        if (_ranged)
          Padding(padding: const EdgeInsets.only(top: 12), child: _rangeTabs()),
        Padding(
          padding: const EdgeInsets.fromLTRB(_inset, 12, _inset, 0),
          child: _grid(),
        ),
        // 平板触摸没有遥控翻行：网格只露两行+渐隐第三行，
        // 给上下翻行按钮，否则第 3 行以后的集数够不到。
        if (widget.touchMode && _maxTop > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(_inset, 4, _inset, 0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8,
              children: [
                Text(
                  '${_episodes[_start + _top * _columns].number}'
                  '-${_episodes[math.min(_start + (_top + 2) * _columns, _end) - 1].number}',
                  style: _text(12, 16, const Color(0xFF9A9AAA)),
                ),
                _pageButton(
                  Icons.keyboard_arrow_up_rounded,
                  tr('上一行'),
                  _top > 0 ? () => setState(() => _top--) : null,
                ),
                _pageButton(
                  Icons.keyboard_arrow_down_rounded,
                  tr('下一行'),
                  _top < _maxTop ? () => setState(() => _top++) : null,
                ),
              ],
            ),
          ),
      ],
    ],
  );

  Widget _pageButton(IconData icon, String tooltip, VoidCallback? onTap) =>
      Tooltip(
        message: tooltip,
        child: GestureDetector(
          onTap: onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: onTap == null ? .04 : .12),
              borderRadius: BorderRadius.circular(18),
            ),
            child: SizedBox(
              width: 52,
              height: 36,
              child: Icon(
                icon,
                size: 22,
                color: Colors.white.withValues(
                  alpha: onTap == null ? .3 : .9,
                ),
              ),
            ),
          ),
        ),
      );

  Widget _header() {
    final drama = _details.drama;
    final count = _episodes.isNotEmpty ? _episodes.length : drama.episodes;
    final year = _yearPattern.stringMatch(drama.onlineDate);
    final status = [
      if (drama.releaseStatus.isNotEmpty && drama.releaseStatus != 'unknown')
        drama.releaseLabel,
      if (count > 0) tr('共 {0} 集', [count]),
    ].join(' · ');
    final meta = [
      if (drama.score.isNotEmpty)
        TextSpan(
          text: tr('{0} 分', [drama.score]),
          style: const TextStyle(
            color: _scoreColor,
            fontWeight: FontWeight.w700,
          ),
        ),
      if (year != null) TextSpan(text: year),
      if (status.isNotEmpty) TextSpan(text: status),
      TextSpan(text: SourceSite.byId(drama.source).name),
    ];
    if (!widget.touchMode) {
      // 电视新布局（同桌面，lei 2026-12-30）：大封面在右上
      // 抵边（_tvCover），剧名放大并与按钮整体下移，立即
      // 播放放大独占一行，收藏等原大小排下一行，简介在
      // 按钮下方；选集左右不变、随头部增高下移到原简介
      // 一带。遥控焦点两行适配见 _step/_sideStep。
      // lei 2026-12-31：剧名 <=5 字时剧名与播放按钮以简介
      // （宽 540）中心线左右居中，收藏/换源绑定播放按钮、
      // 在其左下角随之右移；
      // 超过五字按原左排版。
      final shortTitle =
          drama.title.trim().isNotEmpty &&
          drama.title.trim().runes.length <= 5;
      Widget centered(Widget child) => shortTitle
          ? ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 540),
              child: Align(alignment: Alignment.center, child: child),
            )
          : child;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 72),
          centered(
            Text(
              drama.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: shortTitle ? TextAlign.center : null,
              style: _text(
                52,
                62,
                Colors.white,
                FontWeight.w800,
              ).copyWith(letterSpacing: 1),
            ),
          ),
          centered(
            TranslatedText(
              drama.title,
              maxLines: 1,
              style: _text(16, 24, const Color(0xFFC9C9D3)),
            ),
          ),
          const SizedBox(height: 6),
          centered(
            Text.rich(
              TextSpan(
                children: [
                  for (final (index, span) in meta.indexed) ...[
                    if (index > 0)
                      const WidgetSpan(child: SizedBox(width: 10)),
                    span,
                  ],
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: shortTitle ? TextAlign.center : null,
              style: _text(15, 21, const Color(0xFFA9A9B6)),
            ),
          ),
          if (drama.tags.isNotEmpty) ...[
            const SizedBox(height: 10),
            centered(
              SizedBox(
                height: 24,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: shortTitle
                      ? WrapAlignment.center
                      : WrapAlignment.start,
                  clipBehavior: Clip.hardEdge,
                  children: [
                    for (final tag in drama.tags.take(12))
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: .08),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 2,
                          ),
                          child: TranslatedText(
                            tag,
                            builder: (translation) => Text(
                              '$tag · $translation',
                              style: _text(12, 20, const Color(0xFFC9C9D3)),
                            ),
                            placeholder: Text(
                              tag,
                              style: _text(12, 20, const Color(0xFFC9C9D3)),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 18),
          _actions(centerPlay: shortTitle),
          if (drama.description.isNotEmpty) ...[
            const SizedBox(height: 14),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 540),
              // 短剧名居中以简介中心线为准：简介定宽 540，
              // 不随短简介缩窄，中心线与剧名/播放按钮对齐。
              child: SizedBox(
                width: shortTitle ? 540 : null,
                child: TranslatedText(
                  drama.description,
                  builder: (translation) => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        drama.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _text(14, 22, const Color(0xFFB9B9C4)),
                      ),
                      Text(
                        translation,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _text(14, 22, const Color(0xFFB9B9C4)),
                      ),
                    ],
                  ),
                  placeholder: Text(
                    drama.description,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: _text(14, 22, const Color(0xFFB9B9C4)),
                  ),
                ),
              ),
            ),
          ],
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 24,
      children: [
        Align(
          alignment: Alignment.topLeft,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x73000000),
                  blurRadius: 30,
                  offset: Offset(0, 10),
                ),
              ],
            ),
            child: SizedBox(
              width: 150,
              height: 225,
              // 首帧防闪（同手机详情）：低清垫底同步出图，
              // 高清层透明占位淡入；占位同背景色、无图标，
              // 不闪浅灰块+图标。左上竖版封面保留。
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DramaCover(
                    drama: drama,
                    radius: 10,
                    details: false,
                    placeholderColor: _background,
                    placeholderIcon: false,
                  ),
                  DramaCover(
                    drama: drama,
                    radius: 10,
                    details: false,
                    decodeWidth: 750,
                    placeholderColor: Colors.transparent,
                    placeholderIcon: false,
                  ),
                ],
              ),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                drama.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _text(
                  32,
                  40,
                  Colors.white,
                  FontWeight.w700,
                ).copyWith(letterSpacing: 1),
              ),
              TranslatedText(
                drama.title,
                maxLines: 1,
                style: _text(16, 24, const Color(0xFFC9C9D3)),
              ),
              const SizedBox(height: 6),
              Text.rich(
                TextSpan(
                  children: [
                    for (final (index, span) in meta.indexed) ...[
                      if (index > 0)
                        const WidgetSpan(child: SizedBox(width: 10)),
                      span,
                    ],
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _text(14, 20, const Color(0xFFA9A9B6)),
              ),
              if (drama.tags.isNotEmpty) ...[
                const SizedBox(height: 10),
                SizedBox(
                  height: 24,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    clipBehavior: Clip.hardEdge,
                    children: [
                      for (final tag in drama.tags.take(12))
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: .08),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 2,
                            ),
                            child: TranslatedText(
                              tag,
                              builder: (translation) => Text(
                                '$tag · $translation',
                                style: _text(12, 20, const Color(0xFFC9C9D3)),
                              ),
                              placeholder: Text(
                                tag,
                                style: _text(12, 20, const Color(0xFFC9C9D3)),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              if (drama.description.isNotEmpty) ...[
                const SizedBox(height: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 600),
                  child: TranslatedText(
                    drama.description,
                    builder: (translation) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          drama.description,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _text(14, 22, const Color(0xFFB9B9C4)),
                        ),
                        Text(
                          translation,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: _text(14, 22, const Color(0xFFB9B9C4)),
                        ),
                      ],
                    ),
                    placeholder: Text(
                      drama.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: _text(14, 22, const Color(0xFFB9B9C4)),
                    ),
                  ),
                ),
              ],
              const Spacer(),
              _actions(),
            ],
          ),
        ),
      ],
    );
  }

  List<(IconData, String, FontWeight, double, VoidCallback)> get _actionItems {
    final watch = _details.watch;
    final episode = _episodes.isEmpty
        ? null
        : _episodes[_details.resumeIndex].number;
    final play = episode == null
        ? tr('播放')
        : watch != null
        ? tr('继续播放 第 {0} 集', [episode])
        : tr('播放 第 {0} 集', [episode]);
    final followed = widget.store.isFavorite(_details.drama.id);
    return [
      (
        Icons.play_arrow_outlined,
        play,
        FontWeight.w700,
        22.0,
        () => widget.onResume?.call(),
      ),
      (
        followed ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
        followed ? tr('已收藏') : tr('收藏'),
        FontWeight.w500,
        20.0,
        _toggleFollow,
      ),
      if (widget.onOtherFollows case final onOtherFollows?)
        (
          Icons.group_add_outlined,
          tr('为其他用户收藏'),
          FontWeight.w500,
          20.0,
          onOtherFollows,
        ),
      (
        Icons.swap_horiz_rounded,
        tr('换源'),
        FontWeight.w500,
        20.0,
        _switchSource,
      ),
      // 平板横向补下载/刷新（追加在末尾，不打乱已有顺序）。
      if (widget.onDownload case final onDownload? when widget.touchMode)
        (
          Icons.download_rounded,
          tr('下载选集'),
          FontWeight.w500,
          20.0,
          onDownload,
        ),
      if (widget.onRefresh case final onRefresh? when widget.touchMode)
        (
          Icons.refresh_rounded,
          tr('刷新'),
          FontWeight.w500,
          20.0,
          onRefresh,
        ),
    ];
  }

  Widget _actions({bool centerPlay = false}) {
    final buttons = _actionItems;
    Widget button(int index) {
      final (icon, label, weight, padding, _) = buttons[index];
      // 电视播放按钮放大独占一行；其余保持原大小下一行。
      final big = !widget.touchMode && index == 0;
      // 电视收藏按钮删文字只留图标（lei 2026-12-30，同桌面）；
      // 电视换源按钮同样删“换源”二字只留图标（lei
      // 2026-12-31）。平板保留文字。语义/tooltip 仍报状态。
      final iconOnly =
          !widget.touchMode &&
          (index == 1 || icon == Icons.swap_horiz_rounded);
      return Builder(
        builder: (context) {
          final focused = _focused(_Row.actions) && _action == index;
          final color = focused
              ? _focusInk(context)
              : const Color(0xFFF2F2F5);
          return _Surface(
            focused: focused,
            scale: 1.06,
            color: Colors.white.withValues(alpha: .12),
            radius: big ? 31 : 20,
            height: big ? 62 : 40,
            padding: big ? 72 : padding,
            onTap: () => _tap(_Row.actions, index, anchor: context),
            child: iconOnly
                ? Tooltip(
                    message: label,
                    child: Semantics(
                      label: label,
                      button: true,
                      excludeSemantics: true,
                      child: Icon(icon, size: 18, color: color),
                    ),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: big ? 10 : 8,
                    children: [
                      Icon(icon, size: big ? 22 : 16, color: color),
                      Text(
                        label,
                        style: _text(
                          big ? 18 : 15,
                          big ? 24 : 20,
                          color,
                          weight,
                        ),
                      ),
                    ],
                  ),
          );
        },
      );
    }

    if (!widget.touchMode) {
      // 第二行（收藏/换源）与播放按钮绑定（lei 2026-12-31
      // 澄清）：始终在播放按钮左下角，播放按钮移动它们跟着
      // 移动。IntrinsicWidth 让整组同宽、左缘对齐；短剧名
      // 时整组以简介宽 540 中心线居中，第二行随播放按钮
      // 右移到其左下角。
      final group = IntrinsicWidth(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            button(0),
            Row(
              spacing: 12,
              children: [
                for (var index = 1; index < buttons.length; index++)
                  button(index),
              ],
            ),
          ],
        ),
      );
      if (!centerPlay) return group;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540),
        child: Align(alignment: Alignment.center, child: group),
      );
    }
    final row = Row(
      spacing: 12,
      children: [
        for (var index = 0; index < buttons.length; index++) button(index),
      ],
    );
    // 小平板横向动作行可能超宽（补了下载/刷新后）：横滑不裁切。
    return widget.touchMode
        ? SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: row,
          )
        : row;
  }

  Widget _tabStrip({
    required double height,
    required double lead,
    required double spacing,
    required List<Widget> children,
    double trail = _inset,
  }) => ClipRect(
    clipper: const _BleedClip(),
    child: SizedBox(
      height: height,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        padding: EdgeInsets.only(left: lead, right: trail),
        child: Row(spacing: spacing, children: children),
      ),
    ),
  );

  Widget _seasonTabs() {
    final focusedRow = _focused(_Row.seasons);
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) => const LinearGradient(
        stops: [0, .86, 1],
        colors: [Colors.white, Colors.white, Colors.transparent],
      ).createShader(bounds),
      child: _tabStrip(
        height: 36,
        lead: _inset - 12,
        spacing: 6,
        children: [
          for (final (index, season) in _details.seasons.indexed)
            Builder(
              key: _key(_seasonKeys, index),
              builder: (context) {
                final focused = focusedRow && _seasonIndex == index;
                final selected = season.drama.id == _details.drama.id;
                return _Surface(
                  focused: focused,
                  scale: 1.06,
                  color: Colors.transparent,
                  radius: 17,
                  height: 34,
                  padding: 14,
                  onTap: () => _tap(_Row.seasons, index),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 3,
                    children: [
                      Text(
                        season.label,
                        style: _text(
                          16,
                          20,
                          focused
                              ? _focusInk(context)
                              : selected
                              ? Colors.white
                              : Colors.white.withValues(alpha: .6),
                          selected ? FontWeight.w700 : FontWeight.w400,
                        ),
                      ),
                      Container(
                        width: 16,
                        height: 3,
                        decoration: BoxDecoration(
                          color: selected ? _accentFill(context) : Colors.transparent,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _lineTabs() {
    final focusedRow = _focused(_Row.lines);
    return _tabStrip(
      height: 36,
      lead: _inset - 12,
      spacing: 6,
      children: [
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Text(
            tr('播放源'),
            style: _text(15, 20, Colors.white.withValues(alpha: .6), FontWeight.w700),
          ),
        ),
        for (final (index, line) in _details.lines.indexed)
          Builder(
            key: _key(_lineKeys, index),
            builder: (context) {
              final focused = focusedRow && _lineIndex == index;
              final selected = _details.lineIndex == index;
              final probe = _details.probeOf(line);
              final failed = probe?.failed == true;
              final color = focused
                  ? _focusInk(context)
                  : selected
                  ? Colors.white
                  : Colors.white.withValues(alpha: failed ? .35 : .6);
              final name = line.name.isEmpty
                  ? tr('播放源 {0}', [index + 1])
                  : line.name;
              return _Surface(
                focused: focused,
                scale: 1.06,
                color: Colors.transparent,
                radius: 17,
                height: 34,
                padding: 14,
                onTap: () => _tap(_Row.lines, index),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 3,
                  children: [
                    Text(
                      probe == null ? name : '$name · ${probe.label}',
                      style: _text(
                        15,
                        20,
                        color,
                        selected ? FontWeight.w700 : FontWeight.w400,
                      ),
                    ),
                    Container(
                      width: 16,
                      height: 3,
                      decoration: BoxDecoration(
                        color: selected ? _accentFill(context) : Colors.transparent,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _rangeTabs() {
    final focusedRow = _focused(_Row.ranges);
    final wide = _episodes.length > 200;
    final first = _start + _top * _columns;
    final last = math.min(_start + (_top + 2) * _columns, _end) - 1;
    final hint = _text(12, 16, const Color(0xFF9A9AAA));
    Widget arrow(String glyph, bool active) => Opacity(
      opacity: active ? 1 : .25,
      child: Text(glyph, style: hint.copyWith(fontSize: 10)),
    );
    return Row(
      children: [
        Expanded(
          child: _tabStrip(
            height: 28,
            lead: _inset - 10,
            spacing: 4,
            trail: 12,
            children: [
              for (var range = 0; range < _rangeCount; range++)
                Builder(
                  key: _key(_rangeKeys, range),
                  builder: (context) {
                    final focused = focusedRow && _range == range;
                    final selected = _range == range;
                    final start = range * _rangeSize;
                    final end =
                        math.min(start + _rangeSize, _episodes.length) - 1;
                    return _Surface(
                      focused: focused,
                      scale: 1.06,
                      color: selected
                          ? Colors.white.withValues(alpha: .14)
                          : Colors.transparent,
                      radius: 14,
                      height: 28,
                      padding: wide ? 9 : 12,
                      onTap: () => _tap(_Row.ranges, range),
                      child: Text(
                        '${_episodes[start].number}-${_episodes[end].number}',
                        style: _text(
                          13,
                          16,
                          focused
                              ? _focusInk(context)
                              : selected
                              ? Colors.white
                              : Colors.white.withValues(alpha: .6),
                          selected ? FontWeight.w700 : FontWeight.w400,
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: _inset),
          child: Row(
            spacing: 4,
            children: [
              arrow('▲', _top > 0),
              Text(
                '${_episodes[first].number}-${_episodes[last].number}',
                style: hint,
              ),
              arrow('▼', _top < _maxTop),
            ],
          ),
        ),
      ],
    );
  }

  double _rowOpacity(double position) {
    if (position < 0) return (1 + position).clamp(0, 1);
    if (position <= 1) return 1;
    if (position <= 2) return 1 - .7 * (position - 1);
    return (.3 * (3 - position)).clamp(0, 1);
  }

  Widget _grid() {
    final current = _details.currentIndex;
    final focusedRow = _focused(_Row.grid);
    return SizedBox(
      height: _cellHeight * 3 + _rowGap * 2,
      child: TweenAnimationBuilder<double>(
        key: ValueKey((_details.drama.id, _range)),
        tween: Tween(end: _top.toDouble()),
        duration: _focusDuration,
        curve: Curves.easeOut,
        builder: (context, offset, _) => Stack(
          clipBehavior: Clip.none,
          children: [
            for (
              var row = math.max(0, offset.floor() - 1);
              row < math.min(_rows, offset.ceil() + 4);
              row++
            )
              Positioned(
                left: 0,
                right: 0,
                top: (row - offset) * _rowExtent,
                height: _cellHeight,
                child: Opacity(
                  opacity: _rowOpacity(row - offset),
                  child: Row(
                    spacing: _columnGap,
                    children: [
                      for (var column = 0; column < _columns; column++)
                        Expanded(
                          child: switch (_start + row * _columns + column) {
                            final index when index < _end => _EpisodeTile(
                              episode: _episodes[index],
                              focused: focusedRow && _cell == index,
                              current: index == current,
                              watched: current != null && index < current,
                              onTap: () => _tap(_Row.grid, index),
                            ),
                            _ => const SizedBox.shrink(),
                          },
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BleedClip extends CustomClipper<Rect> {
  const _BleedClip();

  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(0, -40, size.width, size.height + 40);

  @override
  bool shouldReclip(_BleedClip oldClipper) => false;
}

class _Surface extends StatelessWidget {
  const _Surface({
    required this.focused,
    required this.scale,
    required this.color,
    required this.radius,
    required this.height,
    required this.onTap,
    required this.child,
    this.padding = 0,
  });
  final bool focused;
  final double scale;
  final Color color;
  final double radius;
  final double height;
  final double padding;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: AnimatedScale(
      scale: focused ? scale : 1,
      duration: _focusDuration,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: focused ? _focusFill(context) : color,
          borderRadius: BorderRadius.circular(radius),
          boxShadow: focused ? _focusShadow : null,
        ),
        child: SizedBox(
          height: height,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: padding),
            child: Center(widthFactor: 1, child: child),
          ),
        ),
      ),
    ),
  );
}

class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.episode,
    required this.focused,
    required this.current,
    required this.watched,
    required this.onTap,
  });
  final Episode episode;
  final bool focused;
  final bool current;
  final bool watched;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => _Surface(
    focused: focused,
    scale: 1.1,
    color: Colors.white.withValues(alpha: .07),
    radius: 8,
    height: _cellHeight,
    onTap: onTap,
    child: Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: Text(
            '${episode.number}',
            style: _text(
              17,
              22,
              focused
                  ? _focusInk(context)
                  : current
                  ? Colors.white
                  : watched
                  ? const Color(0xFF85859A)
                  : const Color(0xFFD2D2DC),
              current ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
        if (current)
          Positioned(
            top: 6,
            right: 6,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: _accentFill(context),
                shape: BoxShape.circle,
              ),
              child: SizedBox.square(dimension: 6),
            ),
          ),
        if (episode.vip)
          Positioned(
            top: 4,
            left: 6,
            child: Text(
              'VIP',
              style: _text(9, 12, _scoreColor, FontWeight.w800),
            ),
          ),
      ],
    ),
  );
}
