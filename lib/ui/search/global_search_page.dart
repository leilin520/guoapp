import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../widgets/drama_grid.dart';
import '../widgets/follow_button.dart';
import '../widgets/page_header.dart';
import '../widgets/search_field.dart';
import '../widgets/status_view.dart';

/// 全局搜索：发现页右上角搜索按钮/点发现条目进入，在所有已启用
/// 站源里搜同一关键词，结果按站源分组逐个出现（先回来的先显示）。
class GlobalSearchPage extends StatefulWidget {
  const GlobalSearchPage({
    super.key,
    required this.store,
    this.initialQuery = '',
    this.showBack = false,
  });
  final LocalStore store;

  /// 非空时进页自动搜索（发现页点条目按片名搜）。
  final String initialQuery;
  final bool showBack;

  @override
  State<GlobalSearchPage> createState() => _GlobalSearchPageState();
}

class _GlobalSearchPageState extends State<GlobalSearchPage> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  final _groups = <(SourceSite, List<Drama>)>[];
  var _submitted = '';
  var _pending = 0;
  var _generation = 0;

  @override
  void initState() {
    super.initState();
    if (widget.initialQuery.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _submit(widget.initialQuery);
      });
    }
  }

  @override
  void dispose() {
    _generation++;
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit(String text) async {
    final query = text.trim();
    if (query.isEmpty) return;
    _controller.text = query;
    _focus.unfocus();
    unawaited(
      widget.store.rememberSearch(query).catchError((Object _) {}),
    );
    final generation = ++_generation;
    // 青少年模式：store.sources 已不含限制级源，不向其发搜索。
    final sources = widget.store.sources;
    setState(() {
      _submitted = query;
      _groups.clear();
      _pending = sources.length;
    });
    final repository = AppScope.of(context).repository;
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < sources.length && generation == _generation) {
        final source = sources[cursor++];
        await () async {
          List<Drama> items = const [];
          try {
            final page = await SourceCatalog(repository, source)
                .search(query)
                .timeout(const Duration(seconds: 25));
            items = [
              for (final drama in page.items)
                if (!widget.store.youthHidden(drama.source)) drama,
            ];
          } catch (_) {
            // 单个源失败/超时不影响其他源的结果。
          }
          if (!mounted || generation != _generation) return;
          setState(() {
            _pending--;
            if (items.isNotEmpty) {
              _groups.add((source, items));
              _groups.sort(
                (a, b) => sources
                    .indexOf(a.$1)
                    .compareTo(sources.indexOf(b.$1)),
              );
            }
          });
        }();
      }
    }

    await Future.wait([
      for (var i = 0; i < 8 && i < sources.length; i++) worker(),
    ]);
  }

  void _open(Drama drama) => openDramaDetail(context, widget.store, drama);

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final inset = form == FormFactor.phone ? 16.0 : 32.0;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            PageHeader(
              title: tr('搜索'),
              leading: widget.showBack
                  ? IconButton(
                      tooltip: tr('返回'),
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.arrow_back_rounded),
                    )
                  : null,
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
              child: SearchField(
                hint: tr('在所有站源中搜索'),
                controller: _controller,
                focusNode: _focus,
                // 电视推二级页：无初始关键词先落搜索框；
                // 有关键词（点海报）等结果首条 autofocus。
                autofocus:
                    AppScope.of(context).television &&
                    widget.initialQuery.trim().isEmpty,
                onSubmitted: _submit,
                letterKeyboard: widget.store.televisionKeyboard,
              ),
            ),
            Expanded(child: _body(inset)),
          ],
        ),
      ),
    );
  }

  Widget _body(double inset) {
    if (_submitted.isEmpty) {
      return ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) {
          final recent = widget.store.recentSearches;
          if (recent.isEmpty) {
            return StatusView(
              title: tr('在所有站源中搜索'),
              message: tr('输入剧名或关键词'),
              icon: Icons.search_rounded,
            );
          }
          return ListView(
            padding: EdgeInsets.fromLTRB(inset, 8, inset, 24),
            children: [
              Text(
                tr('最近搜索'),
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final query in recent)
                    ActionChip(
                      avatar: const Icon(Icons.history_rounded, size: 16),
                      label: Text(query),
                      onPressed: () => _submit(query),
                    ),
                ],
              ),
            ],
          );
        },
      );
    }
    // 青少年模式在结果展示期间开启时，已有分组也即时隐藏。
    final groups = [
      for (final group in _groups)
        if (!widget.store.youthHidden(group.$1.id)) group,
    ];
    if (groups.isEmpty) {
      return _pending > 0
          ? StatusView.loading(title: tr('正在搜索'))
          : StatusView(
              title: tr('没有找到「{0}」', [_submitted]),
              message: tr('换个关键词试试'),
              icon: Icons.search_off_rounded,
            );
    }
    final television = AppScope.of(context).television;
    return CustomScrollView(
      slivers: [
        if (_pending > 0)
          const SliverToBoxAdapter(child: LinearProgressIndicator()),
        for (final (groupIndex, (source, items)) in groups.indexed) ...[
          SliverPadding(
            // 电视焦点封面放大 1.06 并带焦点框描边，首行
            // 顶部溢出约 12–18；源名行下原只留 8，焦点框
            // 会盖住源名称。电视时源名行相对网格上移、
            // 间隔加到 24 让焦点框完整落在源名之下（每组
            // 首行同理，不只第一组）；非电视保持 8。
            padding: EdgeInsets.fromLTRB(
              inset,
              16,
              inset,
              television ? 24 : 8,
            ),
            sliver: SliverToBoxAdapter(
              child: Text(
                '${source.name} · ${items.length}',
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: inset),
            sliver: DramaSliverGrid(
              autofocus:
                  AppScope.of(context).television && groupIndex == 0,
              items: items,
              watchedOf: (drama) => widget.store.watched(drama.id) != null,
              onOpen: _open,
              onMore: (drama) => quickFollow(context, widget.store, drama),
            ),
          ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 24)),
      ],
    );
  }
}
