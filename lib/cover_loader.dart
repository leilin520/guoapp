import 'dart:async';

import 'core_bridge.dart';
import 'models.dart';

class CoverRequest {
  CoverRequest._(this._start);
  CoverRequest._completed(CoverAsset asset) : _start = (() async => asset) {
    _result.complete(asset);
  }
  final Future<CoverAsset> Function() _start;
  final _result = Completer<CoverAsset>();
  Timer? _delay;
  bool _cancelled = false;

  Future<CoverAsset> get asset => _result.future;

  void cancel() {
    if (_cancelled || _result.isCompleted) return;
    _cancelled = true;
    _delay?.cancel();
    // 等待队列里立刻摘掉，不占 drain 扫描；已运行的无法
    // 中断 Go 下载，但结果无人等、槽位释放后新图优先。
    CoverLoader._waiting.remove(this);
  }

  void _run() {
    CoverLoader._running++;
    _start()
        .then(_result.complete, onError: _result.completeError)
        .whenComplete(() {
          CoverLoader._running--;
          CoverLoader._drain();
        });
  }
}

abstract final class CoverLoader {
  static const _limit = 8;
  static const _delay = Duration(milliseconds: 150);
  static const _assetLimit = 512;
  static final _waiting = <CoverRequest>[];
  static var _running = 0;
  static var _recent = 0;
  static Timer? _recentTimer;

  /// 已完成封面按稳定身份缓存：红果等源的封面 URL 带签名
  /// 参数（byteimg 的 x-expires/x-signature 一类），每次刷新
  /// 目录 URL 都变，仓库缓存 key（id+完整 URL）随之失效，
  /// 列表滚动回收/刷新重建时只能重新走一遍加载，先闪占位
  /// 图标再淡入。这里按「源+剧 id+去签名参数的封面路径」
  /// 记已完成资产，重建时同步命中（peek），不再闪。
  static final _assets = <String, CoverAsset>{};
  static final _inflight = <String, Future<CoverAsset>>{};

  /// 签名参数轮换的已知图床：去掉 query 后路径即封面身份。
  /// 其它源保留完整 URL，避免把靠 query 区分图片的封面合并。
  static const _signedHosts = [
    'byteimg.com',
    'bytecdn.cn',
    'doubanio.com',
    // 红果详情 SSR 的签名封面域名，漏了它详情封面身份
    // 每次刷新都变（与 Go signedCoverHosts 同口径）。
    'fqnovelpic.com',
    'pstatp.com',
    'douyinpic.com',
  ];

  static String stableKey(Drama drama) =>
      '${drama.source}\u0000${drama.id}\u0000${_normalizeCover(drama.cover)}';

  /// 封面身份按剧锁存（lei 2026-12-31）：第一次成功获取后，
  /// 同剧后续返回的封面 URL 无论 host/后缀/query 怎么变都不再
  /// 刷新，避免探活/预开可播时封面重挂白闪。仅清缓存
  /// （clear/forget）或手动下拉刷新（forceCover）才重新获取。
  /// id 为空时无剧身份可锁，回退稳定 URL 身份。
  static String identityKey(Drama drama) => drama.id.isEmpty
      ? stableKey(drama)
      : '${drama.source}\u0000${drama.id}';

  /// novel-pic 的 hash 是封面身份：分类是 byteimg 无签名
  /// shrink:640、详情是 fqnovelpic 签名 superreso:1200，
  /// host/后缀/query 全不同，只去 query 仍是两个身份，
  /// 进详情 peek 不命中闪占位。归一到 hash 后存量签名
  /// 封面与 Go 规范化后的新 URL 同一身份。
  static final _novelPicPattern = RegExp(r'/novel-pic/([A-Za-z0-9_-]+)');

  static String _normalizeCover(String cover) {
    final trimmed = cover.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return trimmed;
    final novelPic = _novelPicPattern.firstMatch(uri.path);
    if (novelPic != null) return 'novel-pic/${novelPic.group(1)}';
    if (uri.query.isEmpty) return trimmed;
    final signed = _signedHosts.any(
      (host) => uri.host == host || uri.host.endsWith('.$host'),
    );
    if (!signed) return trimmed;
    return '${uri.scheme}://${uri.host}${uri.path}';
  }

  /// 同步取已完成资产（无则 null）。控件重建时先查这里，
  /// 命中直接出图，不经 FutureBuilder 的等待帧。
  static CoverAsset? peek(Drama drama) => _peekKey(identityKey(drama));

  static CoverAsset? _peekKey(String key) {
    final asset = _assets.remove(key);
    if (asset != null) _assets[key] = asset;
    return asset;
  }

  /// 资产失效（文件被清/解码失败）时忘掉稳定缓存，
  /// 下次重新走仓库加载，不会反复命中坏资产。在途请求
  /// 一并摘掉：其完成时不再把旧资产锁存回来（手动刷新
  /// 强制重取期间旧请求后完成会盖掉新封面）。
  static void forget(Drama drama) {
    _assets.remove(identityKey(drama));
    _inflight.remove(identityKey(drama));
  }

  /// 绕过本类直接取到的资产（手动刷新强制重取）重新锁存，
  /// 否则回列表后 peek 不命中、按旧 URL 重下，签名过期
  /// 即空白，成功锁存被一次手动刷新解除。
  static void remember(Drama drama, CoverAsset asset) =>
      _remember(identityKey(drama), asset);

  /// 清缓存时一并忘掉稳定缓存，否则 peek 还会返回已删文件。
  static void clear() {
    _assets.clear();
    _inflight.clear();
  }

  static void _remember(String key, CoverAsset asset) {
    // 内存资产（无痕源/字节封面）不进长驻缓存，避免无痕
    // 封面在仓库清理后仍被这里留住；文件资产只记路径。
    if (asset.path == null) return;
    _assets.remove(key);
    _assets[key] = asset;
    if (_assets.length > _assetLimit) _assets.remove(_assets.keys.first);
  }

  static Future<CoverAsset> _track(
    AppRepository repository,
    Drama drama,
    String key,
  ) {
    final pending = _inflight[key];
    if (pending != null) return pending;
    late final Future<CoverAsset> future;
    future = repository.cover(drama).then((asset) {
      // forget/clear 已摘掉本请求时不锁存，避免旧资产
      // 盖掉手动刷新刚取到的新封面。
      if (identical(_inflight[key], future)) _remember(key, asset);
      return asset;
    });
    _inflight[key] = future;
    future
        .whenComplete(() {
          if (identical(_inflight[key], future)) _inflight.remove(key);
        })
        .ignore();
    return future;
  }

  static Future<CoverAsset>? cached(AppRepository repository, Drama drama) {
    // stableKey 要 parse URL+正则，同一请求只算一次（网格
    // 滚动重建时每张封面都会走这里）。
    final key = identityKey(drama);
    final hit = _peekKey(key);
    if (hit != null) return Future.value(hit);
    return repository.coverCached(drama)
        ? _track(repository, drama, key)
        : null;
  }

  static CoverRequest request(AppRepository repository, Drama drama) {
    final key = identityKey(drama);
    final hit = _peekKey(key);
    if (hit != null) return CoverRequest._completed(hit);
    final request = CoverRequest._(() => _track(repository, drama, key));
    // 首屏/切分类一屏约 12 张：整屏立即入队，不再人为
    // +150ms；只有滚动连刷超出整屏的才延迟防浪费。
    final idle = _recent < 12;
    _recent++;
    (_recentTimer ??= Timer(const Duration(milliseconds: 200), () {
      _recent = 0;
      _recentTimer = null;
    }));
    if (idle) {
      _waiting.add(request);
      _drain();
    } else {
      request._delay = Timer(_delay, () {
        if (request._cancelled) return;
        _waiting.add(request);
        _drain();
      });
    }
    return request;
  }

  static void _drain() {
    while (_running < _limit && _waiting.isNotEmpty) {
      final next = _waiting.removeLast();
      if (next._cancelled) continue;
      next._run();
    }
  }
}
