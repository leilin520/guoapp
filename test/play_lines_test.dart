import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/drama_details.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/play_lines.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';
import 'support/source_fixture.dart';

PlayLine _line(String name, {int count = 3}) => PlayLine(
  name: name,
  episodes: [
    for (var i = 1; i <= count; i++)
      Episode({'id': '$name-$i', 'currentEpisode': i}, i),
  ],
);

DramaDetail _detail(
  Drama show,
  List<PlayLine> lines, {
  List<LineProbeResult?> probes = const [],
}) => DramaDetail(
  show,
  lines.first.episodes,
  lines: lines,
  lineProbes: probes,
);

const _okFast = LineProbeResult(
  status: LineProbeStatus.ok,
  latencyMs: 100,
  bytesPerSecond: 2 * 1024 * 1024,
);
const _okSlow = LineProbeResult(
  status: LineProbeStatus.ok,
  latencyMs: 300,
  bytesPerSecond: 512 * 1024,
);

class _LineRepository extends FakeRepository {
  final resolved = <String>[];
  final probed = <String>[];
  final failLines = <String>{};
  var _sessions = 0;

  @override
  Future<LineProbeResult> probe(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    probed.add(episode.id);
    return switch (episode.id.split('-').first) {
      'A' => _okSlow,
      'B' => _okFast,
      _ => const LineProbeResult.failed('down'),
    };
  }

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    resolved.add(episode.id);
    final line = episode.id.split('-').first;
    if (failLines.contains(line)) throw AppFailure('线路 $line 解析失败');
    _sessions++;
    return PlaybackPlan(
      url: 'https://media.test/$_sessions.m3u8',
      session: 'session-$_sessions',
      routeName: line,
      routes: [line],
    );
  }

  @override
  Future<void> release(String session) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(installSourceFixture);
  final show = drama('lines', title: '多源剧');

  test('policy switches to next, retries one round, then gives up', () {
    final policy = LineSwitchPolicy();
    var outcome = policy.markFailed(current: 0, order: [0, 1, 2]);
    expect(outcome.decision, LineSwitchDecision.next);
    expect(outcome.next, 1);
    outcome = policy.markFailed(current: 1, order: [0, 1, 2]);
    expect(outcome.next, 2);
    outcome = policy.markFailed(current: 2, order: [0, 1, 2]);
    expect(outcome.decision, LineSwitchDecision.retryRound);
    expect(outcome.next, 0);
    expect(policy.round, 2);
    policy.markFailed(current: 0, order: [0, 1, 2]);
    policy.markFailed(current: 1, order: [0, 1, 2]);
    outcome = policy.markFailed(current: 2, order: [0, 1, 2]);
    expect(outcome.decision, LineSwitchDecision.giveUp);
  });

  test('sort puts usable by speed first and failed last', () {
    final a = _line('A');
    final b = _line('B');
    final c = _line('C');
    final sorted = sortPlayLines([a, b, c], {
      a: _okSlow,
      b: _okFast,
      c: const LineProbeResult.failed(),
    });
    expect(sorted, [b, a, c]);
  });

  test('detail probes lines, sorts, and auto-selects fastest usable', () async {
    final repository = _LineRepository();
    final lines = [_line('A'), _line('B'), _line('C')];
    repository.details[show.id] = _detail(show, lines);
    final details = DramaDetails(repository, await openStore(), show);
    addTearDown(details.dispose);
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await pumpEventQueue();

    expect(details.lines.map((line) => line.name), ['B', 'A', 'C']);
    expect(details.currentLine?.name, 'B');
    expect(details.episodes.first.id, 'B-1');
    expect(details.probeOf(details.lines.last)?.failed, isTrue);

    details.selectLine(2);
    expect(details.currentLine?.name, 'C');
    expect(details.episodes.first.id, 'C-1');
  });

  Future<(PlaybackSession, FakePlayer, _LineRepository)> openSession({
    Set<String> failLines = const {},
    double position = 0,
  }) async {
    final repository = _LineRepository()..failLines.addAll(failLines);
    final lines = [_line('A'), _line('B')];
    final player = FakePlayer();
    final session = PlaybackSession(
      repository: repository,
      store: await openStore(),
      detail: _detail(show, lines, probes: const [_okFast, _okSlow]),
      player: player,
      index: 0,
      position: position,
    );
    addTearDown(session.dispose);
    await pumpEventQueue();
    return (session, player, repository);
  }

  test('manual switch keeps episode and position', () async {
    final (session, player, repository) = await openSession(position: 30);
    expect(session.ready, isTrue);
    player.progress(const Duration(seconds: 35), duration: const Duration(seconds: 100));

    await session.switchLine(1);
    await pumpEventQueue();

    expect(session.lineIndex, 1);
    expect(session.episode.id, 'B-1');
    expect(repository.resolved.last, 'B-1');
    expect(player.opened.last.start, const Duration(seconds: 35));
  });

  test('resolve failure switches source immediately', () async {
    final (session, _, repository) = await openSession(failLines: {'A'});
    await pumpEventQueue();

    expect(repository.resolved, ['A-1', 'B-1']);
    expect(session.lines[session.lineIndex].name, 'B');
    expect(session.ready, isTrue);
    expect(session.error, isNull);
  });

  test('player error marks source and switches to next', () async {
    final (session, player, _) = await openSession();
    expect(session.ready, isTrue);

    player.fail('boom');
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await pumpEventQueue();

    expect(session.lines[session.lineIndex].name, 'B');
    expect(session.episode.id, 'B-1');
    expect(session.ready, isTrue);
  });

  test('all sources failing twice reports error', () async {
    final (session, player, repository) = await openSession();
    for (var attempt = 0; attempt < 4; attempt++) {
      expect(session.ready, isTrue, reason: 'attempt $attempt');
      player.fail('boom $attempt');
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await pumpEventQueue();
    }
    expect(session.error, contains('播放源全部不可用'));
    // A -> B -> (清标记重探，按速度从头) B -> A，共四次解析。
    expect(repository.resolved, ['A-1', 'B-1', 'B-1', 'A-1']);
  });
}
