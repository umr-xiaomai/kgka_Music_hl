import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/playback.dart';
import 'support/playlist_pages.dart';

class _Downloads extends Fake
    with ChangeNotifier
    implements DownloadController {
  final submissions = <List<Song>>[];

  @override
  bool isDownloaded(Song song) => false;
  @override
  Future<BatchDownloadResult> enqueueBatch(
    List<Song> songs,
    AudioQuality quality,
  ) async {
    submissions.add(songs);
    return BatchDownloadResult(enqueued: songs.length, skipped: 0, failed: 0);
  }
}

const _user = LoginSession(userId: '7', token: 'test-only');
const _list = PlaylistSummary(
  id: 'G',
  title: '测试歌单',
  sourceGlobalId: 'G',
  songCount: 201,
);
const _key = 'cache_playlist_7_G';
const _otherKey = 'cache_playlist_8_G';
const _old = Song(id: 'file-B', hash: 'B', title: '曲目B', artist: '歌手');

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  final timer = Stopwatch()..start();
  while (!ready()) {
    if (timer.elapsed > const Duration(seconds: 5)) fail('等待歌单响应超时');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 3)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late FileCacheStore disk;
  late MusicApi api;
  late ApiClient client;
  late AuthController auth;
  late SharedPreferences prefs;
  late List<String> pages;
  late List<String> paths;
  late FutureOr<Object> Function(Uri) tracks;
  Future<void>? detail;
  void rebuild() {
    disk = FileCacheStore(directory: root);
    api = MusicApi(client)..setSession(_user);
    auth = AuthController(api, CacheService(store: disk))
      ..session = _user
      ..isRestoring = false;
  }

  setUp(() async {
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prior);
    SharedPreferences.setMockInitialValues({
      'settings.auto_claim_vip_enabled': false,
    });
    prefs = await SharedPreferences.getInstance();
    root = await Directory.systemTemp.createTemp('ka-versions-');
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('http://127.0.0.1:${server.port}');
    pages = [];
    paths = [];
    tracks = playlistPage;
    detail = null;
    server.listen((request) async {
      await request.drain<void>();
      final uri = request.uri;
      paths.add(uri.path);
      Object body;
      switch (uri.path) {
        case '/playlist/track/all':
          expect(uri.queryParameters['id'], 'G');
          pages.add(
            "${uri.queryParameters['page']}/${uri.queryParameters['pagesize']}",
          );
          body = await tracks(uri);
        case '/playlist/detail':
          await detail;
          body = {'global_collection_id': 'G', 'name': '测试歌单', 'count': 201};
        case '/song/url':
          body = {
            'url': ['http://127.0.0.1:${server.port}/audio.flac'],
          };
        case '/playlist/tracks/del':
          expect(request.method, 'POST');
          expect(uri.queryParameters['fileids'], 'file-B');
          body = {'status': 1};
        case '/playlist/similar':
        case '/login/logout':
        case '/register/dev':
        case '/user/detail':
        case '/user/vip/detail':
        case '/lyric':
        case '/search/lyric':
        case '/song/climax':
          body = {'status': 1};
        case '/user/playlist':
          body = {'info': []};
        default:
          fail('意外请求 ${uri.path}');
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    client = ApiClient();
    addTearDown(client.close);
    rebuild();
    addTearDown(() => auth.dispose());
  });

  for (final count in [0, 1, 199, 200, 201, 400, 401, 2401]) {
    test('普通全量 $count 行按原始行数翻页，只有多页复查一次', () async {
      tracks = (uri) => playlistPage(uri, count: count);
      final songs = await api.playlistSongs('G', fetchAll: true);
      expect(songs.map((s) => s.hash), playlistOrder(12, count));
      expect(pages, [
        '1/200',
        for (var i = 2; i <= (count / 200).ceil(); i++) '$i/200',
        if (count > 200) '1/1',
      ]);
    });
  }

  test('版本兼容整数、整数字符串与 0，首页缺省、空或无法解析不强求版本', () async {
    for (final value in <Object?>[12, '12', 0, null, false, {}, 'bad']) {
      pages.clear();
      tracks = (uri) {
        final data = playlistPage(uri);
        if (data.containsKey('list_info')) {
          data['list_info'] = {
            'list_ver': pages.last == '1/1' && value == '12' ? 12 : value,
          };
        }
        return data;
      };
      expect(
        (await api.playlistSongs('G', fetchAll: true)).map((s) => s.hash),
        playlistOrder(12),
      );
      expect(pages, [
        '1/200',
        '2/200',
        if (value == 0 || value == 12 || value == '12') '1/1',
      ]);
    }
  });

  test('无总数无版本的整页允许末端空页，单页入口没有复查', () async {
    tracks = (uri) => playlistPage(uri, count: 400)
      ..remove('list_info')
      ..remove('count');
    expect(
      (await api.playlistSongs('G', fetchAll: true)).map((s) => s.hash),
      playlistOrder(12, 400),
    );
    expect(pages, ['1/200', '2/200', '3/200']);
    tracks = playlistPage;
    expect(
      (await api.playlistSongPage('G', page: 3, pageSize: 200)).rawItemCount,
      0,
    );
    expect((await api.playlistSongs('G')).length, 80);
    expect(pages.skip(3), ['3/200', '1/80']);
  });

  test('每页提供版本时不漏掉中间冲突，导出也不能用末次相同掩盖', () async {
    tracks = (uri) => playlistPage(
      uri,
      everyPage: true,
      count: 401,
      version: pages.last == '2/200' ? 11 : 12,
    );
    for (final export in [false, true]) {
      pages.clear();
      await expectLater(
        export
            ? api.playlistSongsForExport('G')
            : api.playlistSongs('G', fetchAll: true),
        throwsA(isA<ApiException>()),
      );
      // 同波次并发拉取第 2、3 页时，第 2 页版本冲突仍会立即中止后续波次且不触发 1/1 复查。
      expect(pages, containsAllInOrder(['1/200', '2/200']));
      expect(pages, isNot(contains('1/1')));
    }
  });

  test('仅后续页带可比较版本时也不能放过显式冲突', () async {
    tracks = (uri) {
      final data = playlistPage(
        uri,
        everyPage: true,
        count: 401,
        version: pages.last == '3/200' ? 12 : 11,
      );
      if (pages.length == 1) data.remove('list_info');
      return data;
    };
    await expectLater(
      api.playlistSongs('G', fetchAll: true),
      throwsA(isA<ApiException>()),
    );
    expect(pages, ['1/200', '2/200', '3/200']);
  });

  test('复查缺版本、冲突、状态拒绝、列表损坏或行数矛盾均不能返回完整结果', () async {
    const meta = {
      'list_info': {'list_ver': 12},
    };
    for (final check in [
      {'count': 201},
      {
        'list_info': {'list_ver': 11},
      },
      {
        'list_info': {'list_ver': null},
      },
      {'status': 0, 'data': meta},
      {
        'data': {...meta, 'error_code': 42},
      },
      {...meta, 'count': '?'},
      {...meta, 'count': 202},
      {
        ...meta,
        'songs': [null],
      },
      {...meta, 'songs': [], 'count': 201},
    ]) {
      pages.clear();
      tracks = (uri) => pages.last == '1/1' ? check : playlistPage(uri);
      await expectLater(
        api.playlistSongs('G', fetchAll: true),
        throwsA(isA<ApiException>()),
        reason: '$check',
      );
      expect(pages, ['1/200', '2/200', '1/1']);
    }
  });

  test('全页过滤为空时按原始行数续读，末页首批不等复查，导出保留重复和不可播行', () async {
    var preview = <Song>[];
    tracks = (uri) {
      final data = playlistPage(uri, count: 202, everyPage: true);
      if (pages.last == '1/200') {
        for (final row in data['songs']) {
          row.remove('hash');
        }
      } else if (pages.last == '2/200') {
        data['songs'][1] = data['songs'][0];
      } else {
        expect(preview.map((s) => s.hash), ['track-200', 'track-200']);
      }
      return data;
    };
    final result = await api.playlistSongs(
      'G',
      fetchAll: true,
      onFirstBatch: (batch) => preview = batch,
    );
    expect(result.map((s) => s.hash), ['track-200', 'track-200']);
    expect(pages, ['1/200', '2/200', '1/1']);
    final raw = await api.playlistSongsForExport('G');
    expect(raw.map((s) => s.id), [
      for (final key in playlistOrder(12, 202).take(201)) 'file-$key',
      'file-track-200',
    ]);
    expect(raw.where((s) => s.hash.isEmpty), hasLength(200));
    expect(pages.skip(3), ['1/200', '2/200', '1/1']);
  });

  for (final key in ['begin_idx', 'count']) {
    test('第二页 $key 矛盾在复查前中止', () async {
      tracks = (uri) => {...playlistPage(uri), if (pages.length == 2) key: 999};
      await expectLater(
        api.playlistSongs('G', fetchAll: true),
        throwsA(isA<ApiException>()),
      );
      expect(pages, ['1/200', '2/200']);
    });
  }

  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 3)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  late PlaybackRig active;
  Future<PlaybackRig> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    final rig = PlaybackRig(api);
    active = rig;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: PlaylistDetailPage(
          auth: auth,
          api: api,
          player: rig.player,
          playlist: _list,
        ),
      ),
    );
    await tester.pump();
    return rig;
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await active.dispose();
    await drain(tester);
    client.close();
    await tester.pump();
  }

  Map<String, dynamic> mixed(Uri uri) =>
      playlistPage(uri, version: pages.last == '1/200' ? 11 : 12);

  testWidgets('原入口首批先播，冲突不补队列、不落完整缓存，原页重试恢复并重建复用', (tester) async {
    final second = Completer<void>();
    tracks = (uri) async {
      if (pages.last == '2/200') await second.future;
      return mixed(uri);
    };
    final rig = await open(tester);
    await _until(
      tester,
      () => find.text('曲目A').hitTestable().evaluate().isNotEmpty,
    );
    await tester.tap(find.text('曲目A'));
    await _until(tester, () => rig.audio.playing);
    expect(rig.player.queue.map((s) => s.hash), playlistOrder(11).take(200));
    expect(rig.player.currentSong?.hash, 'A');
    expect(pages, ['1/200', '2/200']);
    second.complete();
    await _until(
      tester,
      () =>
          paths.contains('/playlist/similar') ||
          find.textContaining('重试').evaluate().isNotEmpty,
    );
    expect(rig.player.queue.map((s) => s.hash), playlistOrder(11).take(200));
    expect(rig.audio.playing, isTrue);
    expect(rig.player.currentSong?.hash, 'A');
    expect(await tester.runAsync(() => disk.readString(_key)), isNull);
    expect(
      await tester.runAsync(() => disk.readString('${_key}_full')),
      isNull,
    );
    expect(find.textContaining('重试').hitTestable(), findsOneWidget);
    expect(find.textContaining('ApiException'), findsNothing);
    tracks = playlistPage;
    await tester.tap(find.textContaining('重试'));
    await _until(tester, () => find.text('曲目B').evaluate().isNotEmpty);
    await drain(tester);
    await tester.runAsync(() async {
      final payload = jsonDecode((await disk.readString(_key))!)['payload'];
      expect(payload['complete'], true);
      expect([
        for (final row in payload['songs']) row['hash'],
      ], playlistOrder(12));
      await prefs.reload();
    });
    expect(find.textContaining('重试'), findsNothing);
    expect(pages, ['1/200', '2/200', '1/1', '1/200', '2/200', '1/1']);
    await tester.pumpWidget(const SizedBox());
    await rig.dispose();
    auth.dispose();
    rebuild();
    paths.clear();
    final restored = await open(tester);
    await _until(
      tester,
      () => find.text('曲目B').hitTestable().evaluate().isNotEmpty,
    );
    await _until(tester, () => paths.contains('/playlist/similar'));
    expect(paths.where((p) => p.startsWith('/playlist/')), [
      '/playlist/similar',
    ]);
    await tester.tap(find.text('201首歌曲'));
    await _until(tester, () => restored.audio.playing);
    expect(restored.player.queue.map((s) => s.hash), playlistOrder(12));
    await finish(tester);
  });

  for (final stage in ['2/200', '1/1']) {
    for (final change in ['退出', '切号']) {
      for (final late in ['成功', '失败']) {
        testWidgets('$stage 挂起后$change，旧账号$late不再复查、写回或提示', (tester) async {
          final response = Completer<void>();
          tracks = (uri) async {
            if (pages.last == stage) {
              await response.future;
              if (late == '失败') return {'status': 0};
            }
            return playlistPage(uri, version: 11);
          };
          final rig = await open(tester);
          await _until(
            tester,
            () =>
                pages.isNotEmpty &&
                pages.last == stage &&
                find.text('曲目A').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('曲目A'));
          await _until(tester, () => rig.audio.playing);
          await tester.runAsync(() async {
            if (change == '退出') {
              await auth.logout();
            } else {
              await auth.loginWithSession(
                const LoginSession(userId: '8', token: 'other', t1: 't1'),
              );
              await auth.playlistCache.write(_otherKey, {
                'complete': true,
                'songs': [_old.toCache()],
              });
              await auth.playlistCache.write('${_otherKey}_full', {
                'songs': [_old.toCache()],
              });
            }
          });
          Future<List<String?>> details() async => [
            await disk.readString(_otherKey),
            await disk.readString('${_otherKey}_full'),
          ];
          final before = await tester.runAsync(details);
          expect(before, everyElement(change == '退出' ? isNull : isNotNull));
          response.complete();
          await drain(tester);
          expect(auth.session?.userId, change == '退出' ? null : '8');
          expect(pages, ['1/200', '2/200', if (stage == '1/1') '1/1']);
          expect(await tester.runAsync(details), before);
          expect(await tester.runAsync(() => disk.readString(_key)), isNull);
          expect(
            await tester.runAsync(() => disk.readString('${_key}_full')),
            isNull,
          );
          expect(
            rig.player.queue.map((s) => s.hash),
            playlistOrder(11).take(200),
          );
          expect(rig.player.currentSong?.hash, 'A');
          expect(find.textContaining('重试'), findsNothing);
          expect(paths, isNot(contains('/playlist/similar')));
          await finish(tester);
        });
      }
    }
  }
  testWidgets('详情迟到时切号不回写上一账号的已复查列表', (tester) async {
    final gate = Completer<void>();
    detail = gate.future;
    await open(tester);
    await _until(tester, () => paths.contains('/playlist/similar'));
    await tester.runAsync(() async {
      await auth.loginWithSession(
        const LoginSession(userId: '8', token: 'other', t1: 't1'),
      );
      await auth.playlistCache.write(_otherKey, {
        'complete': true,
        'songs': [_old.toCache()],
      });
    });
    final before = await tester.runAsync(() => disk.readString(_otherKey));
    expect(before, isNotNull);
    gate.complete();
    await drain(tester);
    expect(await tester.runAsync(() => disk.readString(_otherKey)), before);
    expect(await tester.runAsync(() => disk.readString(_key)), isNull);
    await finish(tester);
  });

  for (final action in ['下拉', '离页', '切源']) {
    testWidgets('后续页、复查及详情独立挂起时可播放，复查中$action不重复取曲或抢回来源', (tester) async {
      final third = Completer<void>();
      final check = Completer<void>();
      final info = Completer<void>();
      detail = info.future;
      tracks = (uri) async {
        if (pages.last == '3/200') await third.future;
        if (pages.last == '1/1') await check.future;
        return playlistPage(uri, count: 401, everyPage: true);
      };
      final rig = await open(tester);
      await _until(
        tester,
        () =>
            pages.length == 3 &&
            find.text('曲目B').hitTestable().evaluate().isNotEmpty,
      );
      await tester.tap(find.text('曲目B'));
      await _until(tester, () => rig.audio.playing);
      expect(
        rig.player.queue.map((s) => s.hash),
        playlistOrder(12, 401).take(200),
      );
      third.complete();
      await _until(tester, () => pages.length == 4);
      expect(rig.player.queue, hasLength(200));
      switch (action) {
        case '离页':
          await tester.pumpWidget(const SizedBox());
        case '切源':
          const other = Song(id: 'X', hash: 'X', title: '其他', artist: '歌手');
          unawaited(rig.player.playSong(other, queue: [other]));
          await _until(
            tester,
            () =>
                rig.player.currentSong?.hash == 'X' &&
                rig.audio.playCallCount == 2,
          );
        case '下拉':
          final refresh = tester
              .widget<RefreshIndicator>(find.byType(RefreshIndicator))
              .onRefresh;
          unawaited(refresh());
          unawaited(refresh());
      }
      check.complete();
      await drain(tester);
      expect(rig.player.currentSong?.hash, action == '切源' ? 'X' : 'B');
      expect(
        rig.player.queue.map((s) => s.hash),
        action == '切源' ? ['X'] : playlistOrder(12, 401),
      );
      expect(await tester.runAsync(() => disk.readString(_key)), isNull);
      info.complete();
      await drain(tester);
      expect(pages, ['1/200', '2/200', '3/200', '1/1']);
      expect(
        await tester.runAsync(() => disk.readString(_key)),
        action == '离页' ? isNull : isNotNull,
      );
      await finish(tester);
    });
  }

  for (final mode in ['有效', '过期', '旧格式', '数量不符', '只有完整曲目', '无缓存']) {
    testWidgets('$mode，冲突后重建仍无混版，原入口恢复', (tester) async {
      final songs = [
        for (var i = 0; i < (mode == '数量不符' ? 1 : 201); i++)
          Song(
            id: 'old-$i',
            hash: 'old-$i',
            title: '旧曲$i',
            artist: '歌手',
          ).toCache(),
      ];
      if (mode != '无缓存') {
        await tester.runAsync(() async {
          if (mode != '只有完整曲目') {
            await disk.writeString(
              _key,
              jsonEncode({
                'savedAt': mode == '过期'
                    ? 1
                    : DateTime.now().millisecondsSinceEpoch,
                'payload': {
                  if (mode != '旧格式') 'complete': true,
                  'info': _list.toCache(),
                  'songs': songs,
                },
              }),
            );
          }
          if (mode == '只有完整曲目' || mode == '有效') {
            await auth.playlistCache.write('${_key}_full', {'songs': songs});
          }
        });
      }
      Future<List<String?>> details() async => [
        await disk.readString(_key),
        await disk.readString('${_key}_full'),
      ];
      final before = await tester.runAsync(details);
      tracks = mixed;
      final cached = mode != '无缓存' && mode != '只有完整曲目';
      for (var round = 0; round < 2; round++) {
        pages.clear();
        final rig = await open(tester);
        final first = find.text(cached ? '旧曲0' : '曲目A');
        await _until(tester, () => first.hitTestable().evaluate().isNotEmpty);
        if (mode == '有效') {
          expect(pages, isEmpty);
          await tester.drag(
            find.byType(CustomScrollView).first,
            const Offset(0, 520),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }
        await drain(tester);
        expect(await tester.runAsync(details), before);
        expect(pages, ['1/200', '2/200', '1/1']);
        expect(find.textContaining('重试').hitTestable(), findsOneWidget);
        await tester.tap(first);
        await _until(tester, () => rig.audio.playing);
        expect(rig.player.currentSong?.hash, cached ? 'old-0' : 'A');
        expect(rig.player.queue, hasLength(cached ? songs.length : 200));
        if (round == 0) {
          await tester.pumpWidget(const SizedBox());
          await rig.dispose();
          await tester.runAsync(prefs.reload);
          auth.dispose();
          rebuild();
        } else {
          tracks = playlistPage;
          await tester.tap(find.textContaining('重试'));
          await _until(tester, () => find.text('曲目B').evaluate().isNotEmpty);
          await drain(tester);
          expect(find.textContaining('重试'), findsNothing);
          final payload = jsonDecode(
            (await tester.runAsync<String?>(() => disk.readString(_key)))!,
          )['payload'];
          expect(payload['complete'], true);
          expect([
            for (final row in payload['songs']) row['hash'],
          ], playlistOrder(12));
          expect(pages, ['1/200', '2/200', '1/1', '1/200', '2/200', '1/1']);
        }
      }
      await finish(tester);
    });
  }

  test('从真实单曲来源快照两次恢复遇到冲突，第三次稳定时才补齐', () async {
    final store = PlaybackStateStore();
    expect(
      await store.writeQueue(
        mode: PlaybackMode.shuffle,
        song: _old,
        queue: [_old],
        origin: const QueueOrigin.playlist(id: 'G'),
      ),
      true,
    );
    tracks = mixed;
    for (var i = 0; i < 3; i++) {
      if (i == 2) tracks = playlistPage;
      pages.clear();
      await prefs.reload();
      final rig = PlaybackRig(api);
      try {
        await rig.player.settingsRestored;
        expect(await rig.player.restoreQueueState(), true);
        await Future.doWhile(() async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return pages.length < 2 || (i == 2 && rig.player.queue.length == 1);
        }).timeout(const Duration(seconds: 4));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(rig.player.currentSong?.hash, 'B');
        expect(rig.player.queueOrigin?.id, 'G');
        expect(
          rig.player.queue.map((s) => s.hash),
          i == 2 ? playlistOrder(12) : ['B'],
        );
        expect(pages, ['1/200', '2/200', '1/1']);
        if (i < 2) {
          final snapshot = await PlaybackStateStore().readQueue();
          expect(snapshot.fromFile, true);
          expect(snapshot.queue.map((s) => s.hash), ['B']);
        }
      } finally {
        await rig.dispose();
      }
    }
  });

  test('缺总数时只探空不重复复查单个数据页，多页和历史导出仍回查', () async {
    for (final count in [200, 400]) {
      tracks = (uri) => playlistPage(uri, count: count)..remove('count');
      pages.clear();
      expect(
        (await api.playlistSongs('G', fetchAll: true)).map((s) => s.hash),
        playlistOrder(12, count),
      );
      expect(pages, [
        '1/200',
        '2/200',
        if (count == 400) ...['3/200', '1/1'],
      ]);
      pages.clear();
      expect(
        (await api.playlistSongsForExport('G')).map((s) => s.hash),
        playlistOrder(12, count),
      );
      expect(pages, ['1/200', '2/200', if (count == 400) '3/200', '1/1']);
    }
  });

  test('普通全量最多 100 页，未读完不再取第 101 页或复查', () async {
    var count = 101;
    tracks = (uri) => {
      'count': count,
      'list_info': {'list_ver': 0},
      if (pages.last != '1/1')
        'songs': [
          {'hash': 'h${pages.length}'},
        ],
    };
    await expectLater(
      api.playlistSongs('G', fetchAll: true),
      throwsA(isA<ApiException>()),
    );
    expect(pages, hasLength(100));
    expect(pages.last, '100/200');
    pages.clear();
    count = 100;
    expect(await api.playlistSongs('G', fetchAll: true), hasLength(100));
    expect(pages, hasLength(101));
    expect(pages.last, '1/1');
  });

  testWidgets('复查时开始筛选排序和点歌，关闭搜索且离页按点击时条件补全', (tester) async {
    final gate = Completer<void>();
    tracks = (uri) async {
      if (pages.last == '1/1') await gate.future;
      final data = playlistPage(uri, count: 401);
      for (final row in data['songs'] ?? []) {
        if (['track-1', 'track-2', 'track-201', 'C'].contains(row['hash'])) {
          row['name'] = '精选${row['hash']}';
        }
      }
      return data;
    };
    final rig = await open(tester);
    await _until(
      tester,
      () => pages.length == 3 && find.text('曲目B').evaluate().isNotEmpty,
    );
    await tester.tap(find.byTooltip('排序：默认排序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按歌名').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('搜索'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), '精选');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('精选track-1'));
    await _until(tester, () => rig.audio.playing);
    expect(rig.player.queue.map((s) => s.hash), ['track-1', 'track-2']);
    expect(rig.player.queueOrigin, isNull);
    await tester.tap(find.byTooltip('关闭搜索'));
    await tester.pumpWidget(const SizedBox());
    gate.complete();
    await _until(tester, () => rig.player.queue.length == 4);
    expect(rig.player.queue.map((s) => s.hash), [
      'C',
      'track-1',
      'track-2',
      'track-201',
    ]);
    expect(rig.player.currentSong?.hash, 'track-1');
    expect(pages, ['1/200', '2/200', '3/200', '1/1']);
    await finish(tester);
  });

  for (final action in ['下载', '复制', '全选', '搜索', '全部播放']) {
    testWidgets('首批可用时$action，冲突不交付整单且只提示一次', (tester) async {
      final gate = Completer<void>();
      tracks = (uri) async {
        if (pages.last == '2/200') await gate.future;
        return mixed(uri);
      };
      final rig = await open(tester);
      final downloads = _Downloads();
      addTearDown(downloads.dispose);
      var copies = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') copies++;
          return null;
        },
      );
      await _until(
        tester,
        () => find.text('曲目A').hitTestable().evaluate().isNotEmpty,
      );
      switch (action) {
        case '下载':
          rig.player.downloadController = downloads;
          await tester.tap(find.byIcon(Icons.download_rounded).hitTestable());
        case '复制':
          await tester.tap(find.byIcon(Icons.share_rounded).hitTestable());
          await tester.pumpAndSettle();
          await tester.tap(find.text('复制歌单到剪贴板'));
          await tester.pumpAndSettle();
        case '全选':
          await tester.tap(find.byTooltip('批量选择'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('全选'));
        case '搜索':
          await tester.tap(find.byTooltip('搜索'));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.enterText(find.byType(TextField), '曲目C');
        case '全部播放':
          await tester.tap(find.text('201首歌曲'));
          await _until(tester, () => rig.audio.playing);
          expect(rig.player.currentSong?.hash, 'A');
      }
      await tester.pump();
      expect(downloads.submissions, isEmpty);
      expect(copies, 0);
      gate.complete();
      await drain(tester);
      expect(copies, 0);
      expect(downloads.submissions, isEmpty);
      if (action == '全选') {
        expect(find.text('已选择 200 首'), findsNWidgets(2));
      }
      if (action == '全部播放') {
        expect(
          rig.player.queue.map((s) => s.hash),
          playlistOrder(11).take(200),
        );
      }
      if (action == '搜索') {
        expect(find.text('搜索结果：0 首'), findsOneWidget);
        expect(find.text('曲目C', findRichText: false), findsOneWidget); // 仅输入框
      }
      expect(
        find.textContaining(RegExp('加载失败|未能完整加载')).hitTestable(),
        findsOneWidget,
      );
      expect(pages, ['1/200', '2/200', '1/1']);
      expect(await tester.runAsync(() => disk.readString(_key)), isNull);
      expect(
        await tester.runAsync(() => disk.readString('${_key}_full')),
        isNull,
      );
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 300));
      await finish(tester);
    });
  }

  testWidgets('TXT 分享逐页冲突时不生成备份，原入口重新导出只复查一次', (tester) async {
    final backups = <String>[];
    const channel = MethodChannel('kgka_music_hl/macos_system');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'saveFile') {
        backups.add(utf8.decode(call.arguments['bytes']));
      }
      return null;
    });
    await open(tester);
    await _until(tester, () => paths.contains('/playlist/similar'));
    pages.clear();
    Future<void> export() async {
      await tester.tap(find.byIcon(Icons.share_rounded).hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('导出完整歌单为 TXT'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await drain(tester);
    }

    tracks = (uri) => playlistPage(
      uri,
      version: pages.last == '2/200' ? 11 : 12,
      everyPage: true,
    );
    await export();
    expect(backups, isEmpty);
    expect(find.textContaining('导出失败'), findsOneWidget);
    expect(pages, ['1/200', '2/200']);
    pages.clear();
    tracks = playlistPage;
    await export();
    expect(pages, ['1/200', '2/200', '1/1']);
    expect(
      const LineSplitter()
          .convert(backups.single)
          .skip(1)
          .map((row) => row.split('\t')[1]),
      playlistOrder(12).map((key) => '曲目$key'),
    );
    expect(find.textContaining('导出失败'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 300));
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final newerFails in [true, false]) {
    testWidgets('同一歌单两次进入，新读取${newerFails ? "冲突" : "成功"}，旧复查迟到不能改写共享缓存', (
      tester,
    ) async {
      final gate = Completer<void>();
      final old = Completer<void>();
      var firstRead = true;
      tracks = (uri) async {
        final first = firstRead;
        final check = uri.queryParameters['pagesize'] == '1';
        if (first && check) {
          old.complete();
          await gate.future;
        }
        return playlistPage(
          uri,
          version: first || (newerFails && !check) ? 11 : 12,
        );
      };
      final rig = await open(tester);
      await _until(tester, () => old.isCompleted);
      firstRead = false;
      final navigator = Toast.navigatorKey.currentState!;
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => PlaylistDetailPage(
              auth: auth,
              api: api,
              player: rig.player,
              playlist: _list,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _until(tester, () => pages.length == 6);
      await drain(tester);
      expect(
        find.textContaining('重试'),
        newerFails ? findsOneWidget : findsNothing,
      );
      final before = await tester.runAsync(() => disk.readString(_key));
      expect(before, newerFails ? isNull : isNotNull);
      gate.complete();
      await drain(tester);
      expect(await tester.runAsync(() => disk.readString(_key)), before);
      expect(
        find.textContaining('重试'),
        newerFails ? findsOneWidget : findsNothing,
      );
      await finish(tester);
    });
  }

  testWidgets('只剩完整曲目文件，冲突后搜索仍按旧规则复用完整缓存', (tester) async {
    final keys = [for (var i = 0; i < 201; i++) '缓存$i'];
    await tester.runAsync(
      () => auth.playlistCache.write('${_key}_full', {
        'songs': [
          for (final key in keys)
            Song(id: key, hash: key, title: key, artist: '歌手').toCache(),
        ],
      }),
    );
    tracks = mixed;
    final rig = await open(tester);
    await _until(tester, () => find.textContaining('重试').evaluate().isNotEmpty);
    await tester.tap(find.byTooltip('搜索'));
    await _until(
      tester,
      () => find.text('缓存0').hitTestable().evaluate().isNotEmpty,
    );
    expect(find.textContaining('重试'), findsNothing);
    expect(pages, ['1/200', '2/200', '1/1']);
    await tester.tap(find.text('缓存0'));
    await _until(tester, () => rig.audio.playing);
    expect(rig.player.queue.map((s) => s.hash), keys);
    expect(await tester.runAsync(() => disk.readString(_key)), isNull);
    await finish(tester);
  });

  testWidgets('第二次全量尝试在复查失败时不写完整曲目文件，恢复后整单下载只接收稳定版本', (tester) async {
    tracks = mixed;
    final rig = await open(tester);
    final downloads = _Downloads();
    addTearDown(downloads.dispose);
    rig.player.downloadController = downloads;
    await _until(tester, () => find.textContaining('重试').evaluate().isNotEmpty);
    final button = find.byIcon(Icons.download_rounded).hitTestable();
    await tester.tap(button);
    await _until(
      tester,
      () =>
          pages.length == 6 &&
          find.textContaining('或选择已加载').evaluate().isNotEmpty,
    );
    expect(downloads.submissions, isEmpty);
    expect(
      await tester.runAsync(() => disk.readString('${_key}_full')),
      isNull,
    );
    tracks = playlistPage;
    await tester.tap(button);
    await _until(tester, () => downloads.submissions.isNotEmpty);
    expect(downloads.submissions.single.map((s) => s.hash), playlistOrder(12));
    expect(pages, [
      for (var i = 0; i < 3; i++) ...['1/200', '2/200', '1/1'],
    ]);
    expect(find.textContaining('重试'), findsNothing);
    final raw = await tester.runAsync(() => disk.readString('${_key}_full'));
    expect([
      for (final row in jsonDecode(raw!)['payload']['songs']) row['hash'],
    ], playlistOrder(12));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 300));
    await finish(tester);
  });

  testWidgets('复查等待期间确认删歌，迟到成功不复活曲目、不补写已失效缓存', (tester) async {
    final gate = Completer<void>();
    tracks = (uri) async {
      if (pages.last == '1/1') await gate.future;
      return playlistPage(uri);
    };
    auth.playlists = [
      const PlaylistSummary(
        id: 'G',
        title: '测试歌单',
        listId: '12',
        type: 0,
        sourceGlobalId: 'G',
      ),
    ];
    final rig = await open(tester);
    await _until(
      tester,
      () =>
          pages.length == 3 &&
          find.text('曲目B').hitTestable().evaluate().isNotEmpty,
    );
    await tester.tap(find.byTooltip('更多').at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从歌单删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await _until(tester, () => find.text('曲目B').evaluate().isEmpty);
    expect(paths.where((p) => p == '/playlist/tracks/del'), hasLength(1));
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('曲目track-1'));
    await _until(tester, () => rig.audio.playing);
    gate.complete();
    await _until(tester, () => paths.contains('/playlist/similar'));
    await drain(tester);
    expect(rig.player.currentSong?.hash, 'track-1');
    expect(rig.player.queue.map((s) => s.hash), playlistOrder(12).skip(1));
    expect(find.text('曲目B'), findsNothing);
    expect(await tester.runAsync(() => disk.readString(_key)), isNull);
    await finish(tester);
  });

  testWidgets('原页仅有不可播放曲目，冲突出现错误，原有下拉刷新稳定后恢复', (tester) async {
    tracks = (uri) {
      final data = mixed(uri);
      for (final row in data['songs'] ?? []) {
        row.remove('hash');
      }
      return data;
    };
    await open(tester);
    await _until(tester, () => find.text('重试').evaluate().isNotEmpty);
    expect(find.text('歌单未能完整加载，请重试'), findsOneWidget);
    expect(pages, ['1/200', '2/200', '1/1']);
    tracks = playlistPage;
    await tester.drag(
      find.byType(CustomScrollView).first,
      const Offset(0, 520),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await _until(tester, () => paths.contains('/playlist/similar'));
    await drain(tester);
    expect(pages, ['1/200', '2/200', '1/1', '1/200', '2/200', '1/1']);
    expect(find.text('曲目B').hitTestable(), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    await finish(tester);
  });
}
