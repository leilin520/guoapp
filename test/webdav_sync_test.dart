import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/webdav_client.dart';
import 'package:duanju_app/webdav_sync.dart';
import 'package:duanju_app/webdav_sync_data.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

class _FakeWebDavServer {
  _FakeWebDavServer._(this._server, this.username, this.password) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final String username;
  final String password;
  final Set<String> collections = {'/dav/'};
  final Map<String, ({List<int> bytes, String etag})> files = {};
  static const path = '/dav/guoapp/sync-default.json';
  WebDavConfig get config => WebDavConfig(
    url: baseUrl,
    directory: 'guoapp',
    username: username,
    password: password,
    autoSync: false,
  );
  SyncSnapshot get snapshot {
    final data = files[path]!.bytes;
    return SyncSnapshot.decode(
      utf8.decode(data.first == 0x1f ? gzip.decode(data) : data),
    );
  }

  int downloadedBytes = 0;
  int notModified = 0;
  int conflicts = 0;
  bool sendEtag = true;
  bool rejectWrites = false;
  bool supportMove = true;
  bool supportStagingCondition = true;
  bool moveChecksSource = false;
  bool getPreconditionOnMatch = false;
  bool etagInPropfindOnly = false;
  bool bareEtag = false;
  bool weakEtag = false;
  int moveConflicts = 0;
  int targetPutConflicts = 0;
  int moveRequests = 0;
  int deleteRequests = 0;
  Future<void> Function()? beforeGet;
  Future<void> Function()? beforePut;
  String? lastMatch;
  int _rev = 0;
  int getRequests = 0;
  int putRequests = 0;

  String get baseUrl => 'http://127.0.0.1:${_server.port}/dav/';

  static Future<_FakeWebDavServer> start({
    String username = 'alice',
    String password = 'secret',
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _FakeWebDavServer._(server, username, password);
  }

  Future<void> close() => _server.close(force: true);

  bool _authorized(HttpRequest request) {
    final expected =
        'Basic ${base64Encode(utf8.encode('$username:$password'))}';
    return request.headers.value(HttpHeaders.authorizationHeader) == expected;
  }

  String _newEtag() {
    final rev = ++_rev;
    if (weakEtag) return 'W/"v$rev"';
    return bareEtag ? 'v$rev' : '"v$rev"';
  }

  bool get _headerEtag => sendEtag && !etagInPropfindOnly;

  Future<void> _handle(HttpRequest request) async {
    if (!_authorized(request)) {
      request.response
        ..statusCode = HttpStatus.unauthorized
        ..headers.set(HttpHeaders.wwwAuthenticateHeader, 'Basic realm="dav"');
      await request.response.close();
      return;
    }
    final reqPath = request.uri.path;
    switch (request.method) {
      case 'PROPFIND':
        final entry = files[reqPath];
        if (entry != null) {
          request.response
            ..statusCode = 207
            ..headers.contentType = ContentType('application', 'xml')
            ..write(
              '<?xml version="1.0"?><multistatus xmlns="DAV:"><response>'
              '<href>$reqPath</href><propstat><prop>'
              '${sendEtag ? '<getetag>${entry.etag}</getetag>' : ''}'
              '</prop></propstat></response></multistatus>',
            );
          await request.response.close();
          return;
        }
        final normalized = reqPath.endsWith('/') ? reqPath : '$reqPath/';
        if (!collections.contains(normalized)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        final depth = request.headers.value('depth') ?? '0';
        final children = depth == '1'
            ? files.keys.where((path) => path.startsWith(normalized))
            : const <String>[];
        request.response
          ..statusCode = 207
          ..headers.contentType = ContentType('application', 'xml')
          ..write(
            '<?xml version="1.0"?><multistatus xmlns="DAV:">'
            '<response><href>$normalized</href></response>'
            '${children.map((path) => '<response><href>$path</href></response>').join()}'
            '</multistatus>',
          );
        await request.response.close();
      case 'MKCOL':
        final normalized = reqPath.endsWith('/') ? reqPath : '$reqPath/';
        if (collections.contains(normalized)) {
          request.response.statusCode = HttpStatus.methodNotAllowed;
          await request.response.close();
          return;
        }
        final trimmed = normalized.substring(0, normalized.length - 1);
        final slash = trimmed.lastIndexOf('/');
        final parent = slash <= 0 ? '/' : '${trimmed.substring(0, slash)}/';
        if (!collections.contains(parent)) {
          request.response.statusCode = HttpStatus.conflict;
          await request.response.close();
          return;
        }
        collections.add(normalized);
        request.response.statusCode = HttpStatus.created;
        await request.response.close();
      case 'GET':
        getRequests++;
        final onGet = beforeGet;
        beforeGet = null;
        await onGet?.call();
        final entry = files[reqPath];
        if (entry == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        if (_headerEtag) {
          request.response.headers.set(HttpHeaders.etagHeader, entry.etag);
        }
        if (getPreconditionOnMatch &&
            request.headers.value(HttpHeaders.ifNoneMatchHeader) ==
                entry.etag) {
          request.response.statusCode = HttpStatus.preconditionFailed;
          await request.response.close();
          return;
        }
        if (request.headers.value(HttpHeaders.ifNoneMatchHeader) ==
            entry.etag) {
          notModified++;
          request.response.statusCode = HttpStatus.notModified;
          await request.response.close();
          return;
        }
        downloadedBytes += entry.bytes.length;
        request.response
          ..statusCode = HttpStatus.ok
          ..add(entry.bytes);
        await request.response.close();
      case 'PUT':
        putRequests++;
        final slash = reqPath.lastIndexOf('/');
        final parent = slash <= 0 ? '/' : '${reqPath.substring(0, slash)}/';
        if (!collections.contains(parent)) {
          request.response.statusCode = HttpStatus.conflict;
          await request.response.close();
          return;
        }
        final bytes = await request.fold<List<int>>(
          [],
          (data, chunk) => data..addAll(chunk),
        );
        final hook = beforePut;
        beforePut = null;
        await hook?.call();
        final match = request.headers.value(HttpHeaders.ifMatchHeader);
        if (reqPath == path) lastMatch = match;
        final create =
            request.headers.value(HttpHeaders.ifNoneMatchHeader) == '*';
        if (reqPath == path && targetPutConflicts > 0) {
          targetPutConflicts--;
          request.response.statusCode = HttpStatus.conflict;
          await request.response.close();
          return;
        }
        if (rejectWrites ||
            (!supportStagingCondition && create && reqPath != path) ||
            (create && files.containsKey(reqPath)) ||
            (match != null && match != files[reqPath]?.etag)) {
          conflicts++;
          request.response.statusCode = HttpStatus.preconditionFailed;
          await request.response.close();
          return;
        }
        final etag = _newEtag();
        files[reqPath] = (bytes: bytes, etag: etag);
        request.response.statusCode = HttpStatus.created;
        if (_headerEtag) {
          request.response.headers.set(HttpHeaders.etagHeader, etag);
        }
        await request.response.close();
      case 'MOVE':
        moveRequests++;
        if (!supportMove) {
          request.response.statusCode = HttpStatus.methodNotAllowed;
          await request.response.close();
          return;
        }
        if (moveConflicts > 0) {
          moveConflicts--;
          request.response.statusCode = HttpStatus.conflict;
          await request.response.close();
          return;
        }
        final destination = Uri.parse(
          request.headers.value('destination') ?? '',
        ).path;
        final source = files[reqPath];
        if (source == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        final match = request.headers.value(HttpHeaders.ifMatchHeader);
        if (destination == path) lastMatch = match;
        final create =
            request.headers.value(HttpHeaders.ifNoneMatchHeader) == '*';
        final compared = moveChecksSource
            ? source.etag
            : files[destination]?.etag;
        if (rejectWrites ||
            (create && files.containsKey(destination)) ||
            (match != null && match != compared)) {
          conflicts++;
          request.response.statusCode = HttpStatus.preconditionFailed;
          await request.response.close();
          return;
        }
        final existed = files.containsKey(destination);
        final etag = _newEtag();
        files[destination] = (bytes: source.bytes, etag: etag);
        files.remove(reqPath);
        request.response.statusCode = existed
            ? HttpStatus.noContent
            : HttpStatus.created;
        if (_headerEtag) {
          request.response.headers.set(HttpHeaders.etagHeader, etag);
        }
        await request.response.close();
      case 'DELETE':
        deleteRequests++;
        files.remove(reqPath);
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      default:
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
    }
  }
}

Future<LocalStore> _newStore() => openStore(const {}, null, temporaryFiles());

Future<_FakeWebDavServer> _server() async {
  final server = await _FakeWebDavServer.start();
  addTearDown(server.close);
  server.collections.add('/dav/guoapp/');
  return server;
}

Future<WebDavSyncController> _device(
  _FakeWebDavServer server, {
  bool autoSync = false,
}) async {
  final controller = WebDavSyncController(
    await openStore(),
    debounceDelay: const Duration(milliseconds: 10),
    progressDelay: const Duration(milliseconds: 500),
  );
  addTearDown(controller.dispose);
  await controller.saveConfig(server.config.copyWith(autoSync: autoSync));
  return controller;
}

Future<void> _nextSync(WebDavSyncController controller) {
  final done = Completer<void>();
  void listener() {
    if (!controller.syncing) {
      controller.removeListener(listener);
      done.complete();
    }
  }

  controller.addListener(listener);
  return done.future.timeout(const Duration(seconds: 4));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('reads legacy JSON and uploads plain JSON on the next change', () async {
    final server = await _server();
    final device = await _device(server);
    final history = [
      for (var i = 0; i < 300; i++)
        watching(
          Drama(
            id: 'hongguo:$i',
            source: 'hongguo',
            title: '短剧 $i',
            episodes: 50,
            cover: 'https://example.org/covers/$i.webp',
            description: List.generate(
              70,
              (j) => String.fromCharCode(0x4e00 + (i * 71 + j * j) % 6000),
            ).join(),
          ),
        ),
    ];
    final old = SyncSnapshot(
      history: history,
      favorites: const [],
      followStates: const {},
      meta: const SyncMeta(),
    );
    server.files[_FakeWebDavServer.path] = (
      bytes: utf8.encode(old.encode()),
      etag: '"legacy"',
    );
    await device.syncNow();
    expect(server.putRequests, 0);
    expect(device.store.watched('hongguo:299'), isNotNull);
    await device.store.rememberSearch('悬疑');
    await device.syncNow();
    final bytes = server.files[_FakeWebDavServer.path]!.bytes;
    expect(bytes.first, 0x7b); // 明文 JSON，不再 gzip
    expect(SyncSnapshot.decode(utf8.decode(bytes)).recentSearches, ['悬疑']);
    final other = await _device(server);
    await other.pullOverwrite();
    expect(
      (await other.store.exportSyncSnapshot()).fingerprint,
      server.snapshot.fingerprint,
    );
    expect(other.store.recentSearches, ['悬疑']);
  });

  test(
    'invalid or oversized compressed files are never written back',
    () async {
      final server = await _server();
      final device = await _device(server);
      await device.store.rememberSearch('本地');
      final valid = gzip.encode(utf8.encode(SyncSnapshot.empty().encode()));
      for (final bytes in [
        [0x1f, 0x8b, 0, 0, 0, 0],
        valid.sublist(0, valid.length - 4),
        gzip.encode(List.filled(webDavMaxSyncBytes + 1, 32)),
      ]) {
        server.files[_FakeWebDavServer.path] = (
          bytes: bytes,
          etag: '"invalid"',
        );
        await expectLater(device.syncNow(), throwsA(isA<WebDavException>()));
        expect(device.store.recentSearches, ['本地']);
        expect(server.putRequests, 0);
      }
    },
  );

  test(
    'restart reuses validators only with a matching local snapshot',
    () async {
      final server = await _server();
      final store = await openStore();
      final first = WebDavSyncController(store);
      await first.saveConfig(server.config);
      await store.rememberSearch('甲');
      await first.syncNow();
      first.dispose();
      final second = WebDavSyncController(store);
      expect((await second.syncNow()).skipped, isTrue);
      await store.rememberSearch('乙');
      expect((await second.syncNow()).uploaded, isTrue);
      expect(server.notModified, 2);
      expect(server.downloadedBytes, 0);
      expect(server.lastMatch, '"v1"');
      second.dispose();
      await store.rememberSearch('丙');
      final third = WebDavSyncController(store);
      addTearDown(third.dispose);
      expect((await third.syncNow()).uploaded, isTrue);
      expect(server.downloadedBytes, greaterThan(0));
      expect(server.snapshot.recentSearches, unorderedEquals(['甲', '乙', '丙']));
    },
  );

  test('local changes during conditional GET are included on 304', () async {
    final server = await _server();
    final device = await _device(server);
    await device.syncNow();
    server.beforeGet = () => device.store.rememberSearch('临时修改');
    final result = await device.syncNow();
    expect(result.uploaded, isTrue);
    expect(server.notModified, 1);
    expect(server.snapshot.recentSearches, ['临时修改']);
  });

  test(
    'another profile cannot inherit a pending progress sync or baseline',
    () async {
      final server = await _server();
      final store = await openStore();
      await store.saveProfile(
        id: 'default',
        name: '管理员',
        sources: const [],
        download: true,
        pin: '123456',
      );
      await store.saveProfile(
        name: '访客',
        sources: const ['hongguo'],
        download: false,
      );
      final viewer = store.profiles.firstWhere((p) => !p.admin);
      final device = WebDavSyncController(
        store,
        startDelay: const Duration(hours: 1),
      );
      addTearDown(device.dispose);
      await device.saveConfig(server.config.copyWith(autoSync: true));
      await store.rememberSearch('管理员');
      await device.syncNow();
      await store.saveWatch(watching(drama('1')));
      await store.switchProfile(viewer.id);
      await device.onPaused();
      expect(server.putRequests, 1);
      await device.syncNow();
      expect(server.files.keys, contains('/dav/guoapp/sync-${viewer.id}.json'));
      expect(store.recentSearches, isEmpty);
      expect(store.watched('hongguo:1'), isNull);
    },
  );

  test('concurrent create and update re-read and merge after 412', () async {
    final server = await _server();
    final a = await _device(server);
    final b = await _device(server);
    for (var round = 1; round <= 2; round++) {
      await a.store.toggleFavorite(drama('a$round'));
      await b.store.toggleFavorite(drama('b$round'));
      server.beforePut = () async {
        await b.syncNow();
      };
      await a.syncNow();
      expect(server.conflicts, round);
      expect(server.snapshot.favorites, hasLength(2 * round));
      expect(a.store.favorites, hasLength(2 * round));
    }
    await b.syncNow();
    expect(b.store.favorites, hasLength(4));
  });

  test(
    'persistent conflicts stop after one retry without overwriting',
    () async {
      final server = await _server();
      final device = await _device(server);
      server.rejectWrites = true;
      await expectLater(
        device.syncNow(),
        throwsA(
          isA<WebDavException>().having((e) => e.statusCode, 'status', 412),
        ),
      );
      // 每轮暂存探针 412 + 回退直传 412，两轮共 4 次。
      expect(server.conflicts, 4);
      expect(server.files, isEmpty);
      expect(device.lastSyncAt, isNull);
    },
  );

  test(
    'local edits during a merged PUT survive and sync on the next pass',
    () async {
      final server = await _server();
      final a = await _device(server);
      final b = await _device(server);
      await b.store.toggleFavorite(drama('remote'));
      await b.syncNow();
      await a.store.toggleFavorite(drama('local'));
      server.beforePut = () => a.store.rememberSearch('新增');
      await a.syncNow();
      expect(a.store.recentSearches, ['新增']);
      await a.syncNow();
      expect(a.store.favorites, hasLength(2));
      expect(server.snapshot.recentSearches, ['新增']);
    },
  );

  test('without an ETag sync aborts instead of overwriting', () async {
    final server = await _server();
    server.sendEtag = false;
    final device = await _device(server);
    await device.syncNow();
    await device.store.rememberSearch('新剧');
    await expectLater(device.syncNow(), throwsA(isA<WebDavException>()));
    expect(server.snapshot.recentSearches, isEmpty);
    expect(server.putRequests, 1);
  });

  test(
    'progress batches across episodes but edits and pause flush early',
    () async {
      final server = await _server();
      final device = await _device(server, autoSync: true);
      final item = drama('1');
      final first = _nextSync(device);
      for (var i = 1; i <= 5; i++) {
        await device.store.saveWatch(
          watching(item, episode: i),
          quiet: i.isEven,
        );
        device.onResumed();
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(server.getRequests, 0);
      await first;
      expect(server.putRequests, 1);
      expect(server.snapshot.history.single.episode, 5);
      final edit = _nextSync(device);
      await device.store.saveWatch(watching(item, episode: 6));
      await device.store.toggleFavorite(item);
      await edit.timeout(const Duration(milliseconds: 400));
      expect(server.snapshot.favorites.single.id, item.id);
      expect(server.snapshot.history.single.episode, 6);
      final pause = _nextSync(device);
      await device.store.saveWatch(watching(item, episode: 7), quiet: true);
      device.onPaused();
      await pause;
      expect(server.snapshot.history.single.episode, 7);
      expect(server.putRequests, 3);
    },
  );

  test('WebDavClient tests connection, creates nested folder, uploads and handles 304', () async {
    final server = await _FakeWebDavServer.start();
    addTearDown(server.close);

    final config = WebDavConfig(
      url: server.baseUrl,
      directory: 'guoapp/sub',
      username: 'alice',
      password: 'secret',
    );
    final client = WebDavClient(config);

    await client.testConnection();
    expect(server.collections, contains('/dav/guoapp/'));
    expect(server.collections, contains('/dav/guoapp/sub/'));

    final missing = await client.download('sync-default.json');
    expect(missing.notFound, isTrue);

    final etag = await client.upload('sync-default.json', '{"hello":1}');
    expect(etag, isNotNull);

    final downloaded = await client.download('sync-default.json');
    expect(downloaded.content, '{"hello":1}');
    expect(downloaded.etag, etag);

    final cached = await client.download(
      'sync-default.json',
      ifNoneMatch: etag,
    );
    expect(cached.notModified, isTrue);

    final wrongPass = WebDavClient(config.copyWith(password: 'wrong'));
    await expectLater(
      wrongPass.testConnection(),
      throwsA(
        isA<WebDavException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
  });

  test('two devices bidirectionally merge follows, unfollows, states and watch history', () async {
    final server = await _FakeWebDavServer.start();
    addTearDown(server.close);

    final storeA = await _newStore();
    final storeB = await _newStore();

    final config = WebDavConfig(
      url: server.baseUrl,
      directory: 'guoapp',
      username: 'alice',
      password: 'secret',
      autoSync: false,
    );
    final syncA = WebDavSyncController(storeA);
    final syncB = WebDavSyncController(storeB);
    addTearDown(() {
      syncA.dispose();
      syncB.dispose();
    });

    await syncA.saveConfig(config);
    await syncB.saveConfig(config);

    final drama1 = drama('1', title: '第一部', episodes: 50);
    final drama2 = drama('2', title: '第二部', episodes: 40);
    final drama3 = drama('3', title: '第三部', episodes: 60);

    await storeA.toggleFavorite(drama1);
    await storeA.toggleFavorite(drama2);
    await storeA.saveWatch(
      WatchEntry(
        drama: drama1,
        episode: 3,
        position: 25,
        duration: 100,
        updatedAt: DateTime.utc(2026, 11, 30, 10, 0),
      ),
    );

    final firstUpload = await syncA.syncNow();
    expect(firstUpload.uploaded, isTrue);
    expect(firstUpload.downloaded, isFalse);

    final bPull = await syncB.syncNow();
    expect(bPull.downloaded, isTrue);
    expect(storeB.favorites.map((d) => d.id).toSet(), {drama1.id, drama2.id});
    expect(storeB.watched(drama1.id)?.episode, 3);

    await storeB.toggleFavorite(drama2);
    await storeB.toggleFavorite(drama3);
    await storeB.refreshDrama(drama('1', title: '第一部', episodes: 58));
    await storeB.markUpdatesRead(drama1.id);
    await storeB.saveWatch(
      WatchEntry(
        drama: drama1,
        episode: 6,
        position: 40,
        duration: 100,
        updatedAt: DateTime.utc(2026, 11, 30, 11, 0),
      ),
    );

    await syncB.syncNow();

    final aMerge = await syncA.syncNow();
    expect(aMerge.downloaded, isTrue);
    expect(storeA.favorites.map((d) => d.id).toSet(), {drama1.id, drama3.id});
    expect(storeA.isFavorite(drama2.id), isFalse);
    expect(storeA.watched(drama1.id)?.episode, 6);
    expect(storeA.following(drama1.id)?.knownEpisodes, 58);
    expect(storeA.following(drama1.id)?.readEpisodes, 58);

    final backupJson = await storeA.exportBackup();
    expect(backupJson, isNot(contains('secret')));
    expect(backupJson, isNot(contains(server.baseUrl)));
  });

  test('pushOverwrite and pullOverwrite replace target directly', () async {
    final server = await _FakeWebDavServer.start();
    addTearDown(server.close);

    final storeA = await _newStore();
    final storeB = await _newStore();
    final syncA = WebDavSyncController(storeA);
    final syncB = WebDavSyncController(storeB);
    addTearDown(() {
      syncA.dispose();
      syncB.dispose();
    });

    final config = WebDavConfig(
      url: server.baseUrl,
      directory: 'guoapp',
      username: 'alice',
      password: 'secret',
      autoSync: false,
    );
    await syncA.saveConfig(config);
    await syncB.saveConfig(config);

    final d1 = drama('1', title: '甲');
    final d2 = drama('2', title: '乙');
    await storeA.toggleFavorite(d1);
    await storeA.rememberSearch('甜宠');
    await storeA.rememberSearch('悬疑');
    await syncA.pushOverwrite();

    await storeB.toggleFavorite(d2);
    await storeB.rememberSearch('古装');
    await syncB.pullOverwrite();
    expect(storeB.favorites.map((d) => d.id).toList(), [d1.id]);
    expect(storeB.recentSearches, ['悬疑', '甜宠']);

    await storeB.forgetSearch('甜宠');
    await storeB.rememberSearch('重生');
    await syncB.syncNow();

    final mergedA = await syncA.syncNow();
    expect(mergedA.downloaded, isTrue);
    expect(storeA.recentSearches, ['重生', '悬疑']);

    await storeA.clearRecentSearches();
    await syncA.syncNow();
    await syncB.syncNow();
    expect(storeB.recentSearches, isEmpty);
  });

  test('auto sync debounces edits and flushes dirty state on pause', () async {
    final server = await _FakeWebDavServer.start();
    addTearDown(server.close);

    final store = await _newStore();
    final controller = WebDavSyncController(
      store,
      startDelay: const Duration(hours: 1),
      debounceDelay: const Duration(hours: 1),
    );
    addTearDown(() {
      controller.dispose();
    });

    await controller.saveConfig(
      WebDavConfig(
        url: server.baseUrl,
        directory: 'guoapp',
        username: 'alice',
        password: 'secret',
        autoSync: true,
      ),
    );

    final flush = controller.onPaused();
    await store.saveWatch(watching(drama('1'), episode: 2), quiet: true);
    await flush;
    expect(server.files.containsKey('/dav/guoapp/sync-default.json'), isTrue);
    final uploaded = server.snapshot;
    expect(uploaded.history.single.episode, 2);
  });

  test(
    'WebDavClient follows cross-origin GET 302 without leaking credentials and sends identity encoding',
    () async {
      String? cdnAuth;
      String? cdnIfNoneMatch;
      String? cdnAcceptEncoding;
      var cdnPutHits = 0;

      final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => cdn.close(force: true));
      cdn.listen((request) async {
        if (request.method == 'PUT') {
          cdnPutHits++;
          request.response.statusCode = HttpStatus.created;
          await request.response.close();
          return;
        }
        if (request.uri.path == '/hop') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set(HttpHeaders.locationHeader, '/final');
          await request.response.close();
          return;
        }
        if (request.uri.path == '/unauth') {
          cdnAuth = request.headers.value(HttpHeaders.authorizationHeader);
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set(
              HttpHeaders.wwwAuthenticateHeader,
              'Digest realm="cdn", nonce="123"',
            );
          await request.response.close();
          return;
        }
        cdnAuth = request.headers.value(HttpHeaders.authorizationHeader);
        cdnIfNoneMatch = request.headers.value(HttpHeaders.ifNoneMatchHeader);
        cdnAcceptEncoding = request.headers.value(
          HttpHeaders.acceptEncodingHeader,
        );
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..headers.set(HttpHeaders.etagHeader, '"cdn-v1"')
          ..write('{"from":"cdn"}');
        await request.response.close();
      });

      String? davAcceptEncoding;
      final dav = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => dav.close(force: true));
      dav.listen((request) async {
        final expected = 'Basic ${base64Encode(utf8.encode('alice:secret'))}';
        if (request.headers.value(HttpHeaders.authorizationHeader) !=
            expected) {
          request.response.statusCode = HttpStatus.unauthorized;
          await request.response.close();
          return;
        }
        if (request.method == 'GET') {
          davAcceptEncoding = request.headers.value(
            HttpHeaders.acceptEncodingHeader,
          );
          final target = request.uri.path.endsWith('/unauth.json')
              ? 'http://127.0.0.1:${cdn.port}/unauth'
              : 'http://127.0.0.1:${cdn.port}/hop';
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set(HttpHeaders.locationHeader, target);
          await request.response.close();
          return;
        }
        if (request.method == 'PUT') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${cdn.port}/upload',
            );
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
      });

      final client = WebDavClient(
        WebDavConfig(
          url: 'http://127.0.0.1:${dav.port}/dav/',
          directory: 'guoapp',
          username: 'alice',
          password: 'secret',
        ),
      );

      final result = await client.download(
        'sync-default.json',
        ifNoneMatch: '"stale-etag"',
      );
      expect(result.content, '{"from":"cdn"}');
      expect(result.etag, isNull);
      expect(davAcceptEncoding, 'identity');
      expect(cdnAcceptEncoding, 'identity');
      expect(cdnAuth, isNull);
      expect(cdnIfNoneMatch, isNull);

      await expectLater(
        client.download('unauth.json'),
        throwsA(
          isA<WebDavException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
      expect(cdnAuth, isNull);

      await expectLater(
        client.upload('sync-default.json', '{"local":1}'),
        throwsA(
          isA<WebDavException>().having((e) => e.statusCode, 'status', 302),
        ),
      );
      expect(cdnPutHits, 0);
    },
  );
  test('atomic upload moves temp file and cleans stale residuals', () async {
    final server = await _server();
    final staleStamp =
        DateTime.now().millisecondsSinceEpoch -
        const Duration(hours: 1).inMilliseconds;
    for (var i = 0; i < 6; i++) {
      server.files['/dav/guoapp/sync-default.json.tmp-${staleStamp + i}-1'] = (
        bytes: utf8.encode('{}'),
        etag: '"tmp$i"',
      );
    }
    final freshStamp = DateTime.now().millisecondsSinceEpoch;
    server.files['/dav/guoapp/sync-default.json.tmp-$freshStamp-1'] = (
      bytes: utf8.encode('{}'),
      etag: '"fresh"',
    );
    final client = WebDavClient(server.config);
    final etag = await client.upload('sync-default.json', '{"hello":1}');
    expect(etag, isNotNull);
    expect(server.moveRequests, 1);
    expect(
      utf8.decode(server.files[_FakeWebDavServer.path]!.bytes),
      '{"hello":1}',
    );
    final remaining = server.files.keys
        .where((path) => path.contains('.tmp-'))
        .toList();
    // 残留每次最多清 4 个，新的临时文件不删。
    expect(remaining, hasLength(3));
    expect(remaining.any((path) => path.contains('$freshStamp')), isTrue);
  });

  test('upload falls back to direct PUT when MOVE is unsupported', () async {
    final server = await _server();
    server.supportMove = false;
    final client = WebDavClient(server.config);
    await client.upload('sync-default.json', '{"a":1}');
    expect(
      utf8.decode(server.files[_FakeWebDavServer.path]!.bytes),
      '{"a":1}',
    );
    expect(server.files.keys.where((p) => p.contains('.tmp-')), isEmpty);
  });

  test('staging probe 412 falls back to conditional direct PUT', () async {
    final server = await _server();
    server.supportStagingCondition = false;
    final client = WebDavClient(server.config);
    final etag = await client.upload('sync-default.json', '{"a":1}');
    expect(etag, isNotNull);
    expect(
      utf8.decode(server.files[_FakeWebDavServer.path]!.bytes),
      '{"a":1}',
    );
  });

  test('MOVE 409 falls back to direct PUT', () async {
    final server = await _server();
    server.moveConflicts = 1;
    final client = WebDavClient(server.config);
    await client.upload('sync-default.json', '{"a":1}');
    expect(
      utf8.decode(server.files[_FakeWebDavServer.path]!.bytes),
      '{"a":1}',
    );
    expect(server.files.keys.where((p) => p.contains('.tmp-')), isEmpty);
  });

  test('MOVE If-Match misjudged against source falls back to direct', () async {
    final server = await _server();
    final client = WebDavClient(server.config);
    final etag = await client.upload('sync-default.json', '{"a":1}');
    server.moveChecksSource = true;
    final next = await client.upload(
      'sync-default.json',
      '{"a":2}',
      ifMatch: etag,
    );
    expect(next, isNotNull);
    expect(
      utf8.decode(server.files[_FakeWebDavServer.path]!.bytes),
      '{"a":2}',
    );
  });

  test('bare ETag (Nutstore style) is used as write condition', () async {
    final server = await _server();
    server.bareEtag = true;
    final device = await _device(server);
    await device.store.rememberSearch('甲');
    await device.syncNow();
    await device.store.rememberSearch('乙');
    await device.syncNow();
    expect(server.lastMatch, 'v1');
    expect(server.snapshot.recentSearches, unorderedEquals(['甲', '乙']));
  });

  test('weak ETag only aborts instead of unconditional overwrite', () async {
    final server = await _server();
    server.weakEtag = true;
    final device = await _device(server);
    await device.syncNow();
    await device.store.rememberSearch('新剧');
    await expectLater(device.syncNow(), throwsA(isA<WebDavException>()));
    expect(server.snapshot.recentSearches, isEmpty);
    expect(server.putRequests, 1);
  });

  test('PROPFIND getetag supplies the version when GET has none', () async {
    final server = await _server();
    server.etagInPropfindOnly = true;
    final device = await _device(server);
    await device.store.rememberSearch('甲');
    await device.syncNow();
    await device.store.rememberSearch('乙');
    await device.syncNow();
    expect(server.lastMatch, '"v1"');
    expect(server.snapshot.recentSearches, unorderedEquals(['甲', '乙']));
  });

  test('GET If-None-Match 412 retries without the condition', () async {
    final server = await _server();
    final client = WebDavClient(server.config);
    final etag = await client.upload('sync-default.json', '{"a":1}');
    server.getPreconditionOnMatch = true;
    final downloaded = await client.download(
      'sync-default.json',
      ifNoneMatch: etag,
    );
    expect(downloaded.content, '{"a":1}');
    expect(downloaded.etag, etag);
  });

  test('create conflict 409 re-reads, merges and re-uploads', () async {
    final server = await _server();
    final a = await _device(server);
    final b = await _device(server);
    await a.store.toggleFavorite(drama('a'));
    await b.store.toggleFavorite(drama('b'));
    server.beforePut = () async {
      await b.syncNow();
      server.moveConflicts = 1;
      server.targetPutConflicts = 2;
    };
    await a.syncNow();
    expect(server.snapshot.favorites, hasLength(2));
    expect(a.store.favorites, hasLength(2));
  })}
