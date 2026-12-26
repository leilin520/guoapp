import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'follow_state.dart';
import 'local_store.dart';
import 'models.dart';
import 'play_lines.dart';

const episodeGroupSize = 30;

class DramaDetails extends ChangeNotifier {
  DramaDetails(this.repository, this.store, Drama drama)
    : _drama = repository.catalogUpdates.current(drama),
      _epoch = store.profileEpoch {
    store.addListener(_onStoreChanged);
    load();
  }
  final AppRepository repository;
  final LocalStore store;
  final int _epoch;
  Drama _drama;
  List<Episode> _episodes = const [];
  List<PlayLine> _lines = const [];
  Map<PlayLine, int> _lineOrder = const {};
  final _lineProbes = <PlayLine, LineProbeResult?>{};
  int _lineIndex = 0;
  bool _lineChosenByUser = false;
  bool _probingLines = false;
  int _lineVersion = 0;
  List<DramaSeason> _seasons = const [];
  String _warning = '';
  String? _error;
  String _errorCode = '';
  bool _loading = false;
  bool _seasonsLoaded = false;
  int _group = 0;
  int _generation = 0;
  bool _disposed = false;

  Drama get drama => _drama;

  /// 当前选中播放源的分集；单线路源就是全部分集。
  List<Episode> get episodes => _lines.length > 1
      ? _lines[_lineIndex.clamp(0, _lines.length - 1)].episodes
      : _episodes;

  /// 多条播放源（探活后可用按速度在前、不可用在最后）；单线路为空。
  List<PlayLine> get lines => _lines;
  int get lineIndex => _lineIndex;
  PlayLine? get currentLine =>
      _lines.length > 1 ? _lines[_lineIndex.clamp(0, _lines.length - 1)] : null;
  bool get probingLines => _probingLines;

  /// 选中线路变化计数：详情页据此作废按旧线路预开的播放会话。
  int get lineVersion => _lineVersion;

  LineProbeResult? probeOf(PlayLine line) => _lineProbes[line];
  List<LineProbeResult?> get lineProbes => [
    for (final line in _lines) _lineProbes[line],
  ];
  List<DramaSeason> get seasons => _seasons;
  String get warning => _warning;
  String? get error => _error;
  String get errorCode => _errorCode;
  bool get loading => _loading;
  bool get allowed =>
      store.profileEpoch == _epoch && store.allowsSource(_drama.source);
  WatchEntry? get watch => allowed ? store.watched(_drama.id) : null;
  int get resumeIndex => resumeEpisodeIndex(episodes, watch);
  int? get currentIndex {
    final number = watch?.episode;
    final index = episodes.indexWhere((episode) => episode.number == number);
    return index < 0 ? null : index;
  }

  int get groupCount => (episodes.length / episodeGroupSize).ceil();
  int get group => _group;
  List<Episode> get groupEpisodes => episodesIn(_group);

  List<Episode> episodesIn(int group) =>
      episodes.skip(group * episodeGroupSize).take(episodeGroupSize).toList();

  String groupLabel(int group) {
    final start = group * episodeGroupSize;
    final end = (start + episodeGroupSize).clamp(0, episodes.length) - 1;
    return '${episodes[start].number}-${episodes[end].number}';
  }

  void selectGroup(int group) {
    if (group == _group || group < 0 || group >= groupCount) return;
    _group = group;
    _notify();
  }

  /// 选播放源：分集列表换成这条线路的。手动选过后探活排序不再自动改选；
  /// [user] 为假时是播放页换源后的回同步，不算手动选择。
  void selectLine(int index, {bool user = true}) {
    if (index < 0 || index >= _lines.length) return;
    if (user) _lineChosenByUser = true;
    if (index == _lineIndex) return;
    _applyLineIndex(index);
    _notify();
  }

  void _applyLineIndex(int index) {
    _lineIndex = index;
    _lineVersion++;
    _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
  }

  void _resetLines() {
    _lines = const [];
    _lineOrder = const {};
    _lineProbes.clear();
    _lineIndex = 0;
    _lineChosenByUser = false;
    _probingLines = false;
    _lineVersion++;
  }

  /// 详情加载后探活全部播放源：边测边排（可用按速度在前、不可用最后），
  /// 用户没手动选过时自动选中最快可用的那条。
  Future<void> _probeLines(int generation) async {
    if (_lines.length < 2) return;
    _probingLines = true;
    for (final line in _lines) {
      _lineProbes[line] = const LineProbeResult.probing();
    }
    _notify();
    final resumeNumber = episodes.isEmpty
        ? 1
        : episodes[resumeIndex.clamp(0, episodes.length - 1)].number;
    await probePlayLines(
      repository: repository,
      drama: _drama,
      lines: _lines,
      episodeFor: (line) => line.episodes[line.indexForEpisode(
        Episode({'currentEpisode': resumeNumber}, resumeNumber),
        resumeIndex,
      )],
      cancelled: () => !_current(generation),
      onResult: (line, result) {
        _lineProbes[line] = result;
        final selected = currentLine;
        _lines = sortPlayLines(_lines, _lineProbes, originalOrder: _lineOrder);
        if (selected != null) {
          final followed = _lines.indexOf(selected);
          if (followed >= 0) _lineIndex = followed;
        }
        // 当前条已确认不可用就先切到可用的；最快的那条等全部测完再定，
        // 免得结果陆续回来时反复改选、作废预开的播放会话。
        if (!_lineChosenByUser &&
            _lineProbes[currentLine]?.failed == true) {
          final firstOk = _lines.indexWhere(
            (item) => _lineProbes[item]?.ok == true,
          );
          if (firstOk >= 0 && firstOk != _lineIndex) {
            _applyLineIndex(firstOk);
          }
        }
        _notify();
      },
    );
    if (!_current(generation)) return;
    _probingLines = false;
    if (!_lineChosenByUser) {
      final firstOk = _lines.indexWhere(
        (item) => _lineProbes[item]?.ok == true,
      );
      if (firstOk >= 0 && firstOk != _lineIndex) _applyLineIndex(firstOk);
    }
    _notify();
  }

  Future<void> load() async {
    if (!allowed) return;
    final generation = ++_generation;
    _loading = true;
    _error = null;
    _errorCode = '';
    _notify();
    if (!_seasons.any((season) => season.drama.id == _drama.id)) {
      _seasonsLoaded = false;
      unawaited(_loadSeasons(generation));
    }
    try {
      final detail = await repository.detail(_drama);
      if (!_current(generation)) return;
      _drama = repository.catalogUpdates.current(_drama).merge(detail.drama);
      _episodes = detail.episodes;
      _resetLines();
      _lines = detail.lines;
      _lineOrder = {
        for (var i = 0; i < _lines.length; i++) _lines[i]: i,
      };
      _warning = detail.warning;
      _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
      _loading = false;
      _notify();
      repository.catalogUpdates.publish(_drama, retryCover: true);
      unawaited(store.refreshDrama(_drama).catchError((Object _) {}));
      unawaited(_supplement(generation));
      unawaited(_probeLines(generation));
    } catch (error) {
      if (!_current(generation)) return;
      _error = error is AppFailure ? error.message : error.toString();
      _errorCode = error is AppFailure ? error.code : '';
      _loading = false;
      _notify();
      repository.catalogUpdates.publish(_drama, retryCover: true);
    }
  }

  Future<void> _loadSeasons(int generation) async {
    try {
      final seasons = await repository.seasons(_drama);
      if (!_current(generation)) return;
      _seasons = seasons;
      _seasonsLoaded = true;
      _notify();
      _seedFollowSeasons();
    } catch (_) {}
  }

  void _seedFollowSeasons() {
    if (!_seasonsLoaded || !allowed) return;
    if (_seasons.isEmpty) {
      if (!SourceSite.byId(_drama.source).seasons ||
          !store.isFavorite(_drama.id)) {
        return;
      }
      final state = store.following(_drama.id);
      if (state == null ||
          (state.seasonsSeeded &&
              state.seasonsCataloged &&
              state.seriesCatalog.isEmpty)) {
        return;
      }
      unawaited(
        store
            .observeFollowSeasons(_drama.id, const [], baseline: true)
            .catchError((Object _) {}),
      );
      return;
    }
    final catalog = catalogFromDramaSeasons(_seasons);
    final targets = <String, List<DramaSeason>>{};
    for (final season in _seasons) {
      final id = season.drama.id;
      if (!store.isFavorite(id)) continue;
      final state = store.following(id);
      if (state == null) continue;
      if (!state.seasonsSeeded ||
          !state.seasonsCataloged ||
          !sameSeriesCatalog(state.seriesCatalog, catalog)) {
        targets[id] = _seasons;
      }
    }
    if (targets.isEmpty) return;
    unawaited(
      store
          .observeFollowSeasonsBatch(targets, baseline: true)
          .catchError((Object _) {}),
    );
  }

  void _onStoreChanged() {
    _seedFollowSeasons();
    _notify();
  }

  Future<void> selectSeason(DramaSeason season) async {
    if (!allowed || season.drama.id == _drama.id) return;
    _drama = repository.catalogUpdates.current(season.drama);
    _episodes = const [];
    _resetLines();
    unawaited(repository.cancelProbe().catchError((Object _) {}));
    _warning = '';
    _group = 0;
    _notify();
    await load();
  }

  Future<void> _supplement(int generation) async {
    try {
      final fresh = await repository.supplementMetadata(_drama);
      if (fresh == null || !_current(generation)) return;
      _drama = _drama.merge(fresh);
      _notify();
      repository.catalogUpdates.publish(_drama);
      await store.refreshDrama(_drama);
    } catch (_) {}
  }

  bool _current(int generation) =>
      !_disposed && generation == _generation && allowed;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    unawaited(repository.cancelProbe().catchError((Object _) {}));
    store.removeListener(_onStoreChanged);
    super.dispose();
  }
}
