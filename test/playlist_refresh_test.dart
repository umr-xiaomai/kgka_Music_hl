import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/library_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/song_action_sheets.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/playlist_pages.dart';
import 'support/silent_audio_player.dart';

const _user = LoginSession(userId: '7', token: 'test-only');
const _song = Song(id: '55', title: '原曲', artist: '歌手', hash: 'old');
const _new = Song(id: '66', title: '新曲', artist: '歌手', hash: 'new');
const _list = {
  'name': '目标歌单',
  'type': 0,
  'list_create_gid': 'global',
  'listid': '10',
  'count': 1,
};
const _empty = {'info': []};
const _refusal = {'status': 0, 'error_code': 42};
const _denied = {
  ..._refusal,
  'data': {'count': 0, 'songs': []},
};
const _file = 'cache_user_playlists_7';
const _legacy = 'ka_music_cached_playlists_7';
const _likes = 'ka_music_liked_hashes';
const _count = 'ka_music_playlist_empty_count_7';
const _detail = 'cache_playlist_7_global';
const _otherDetail = 'cache_playlist_8_global';
const _summaries = 'GET /user/playlist';
const _tracks = 'GET /playlist/track/all';

Object _liked(int count) => {
  'info': [
    {..._list, 'name': '我喜欢', 'is_def': 2, 'count': count},
  ],
};
Object _rows(List<Song> songs) => {
  'count': songs.length,
  'songs': [
    for (final s in songs) {'fileid': s.id, 'hash': s.hash, 'name': s.title},
  ],
};

Future<void> _until(
  WidgetTester tester,
  bool Function() done, {
  bool settle = true,
}) async {
  final timer = Stopwatch()..start();
  while (!done()) {
    if (timer.elapsed > const Duration(seconds: 5)) fail('等待回环请求完成超时');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  if (settle) await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late Directory dir;
  late FileCacheStore disk;
  late AuthController auth;
  late ApiClient client;
  late MusicApi api;
  late List<String> calls;
  late Map<String, Object> replies;

  setUp(() async {
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prior);
    SharedPreferences.setMockInitialValues({
      'ka_music_user_id': '7',
      'ka_music_token': 'test-only',
      'settings.auto_claim_vip_enabled': false,
    });
    prefs = await SharedPreferences.getInstance();
    dir = await Directory.systemTemp.createTemp('ka-refresh-');
    addTearDown(() => dir.delete(recursive: true));
    disk = FileCacheStore(directory: dir);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('http://127.0.0.1:${server.port}');
    calls = [];
    replies = {
      _summaries: _liked(1),
      _tracks: _rows([_song]),
      'POST /login/token': {'userid': '7', 'token': 'renewed'},
      'POST /login/logout': {'status': 1},
      'GET /register/dev': true,
      'GET /user/detail': {'nickname': '隔离账号'},
      'GET /user/vip/detail': {},
      for (final path in ['create', 'add', 'tracks/add', 'tracks/del'])
        'POST /playlist/$path': {'status': 1},
    };
    server.listen((request) async {
      await request.drain<void>();
      final route = '${request.method} ${request.uri.path}';
      calls.add(route);
      final reply = replies[route] ?? fail('意外请求 $route');
      final result = reply is FutureOr<Object> Function(Uri)
          ? reply(request.uri)
          : reply;
      final body = result is Future<Object> ? await result : result;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    client = ApiClient();
    addTearDown(client.close);
    api = MusicApi(client)..setSession(_user);
    auth = AuthController(api, CacheService(store: disk))
      ..session = _user
      ..isRestoring = false;
    addTearDown(() => auth.dispose());
  });

  Future<void> seed() async {
    await auth.refreshLibrary();
    final songs = [_song.toCache()];
    await auth.playlistCache.write(_detail, {
      'complete': true,
      'info': auth.playlists.single.toCache(),
      'songs': songs,
    });
    await auth.playlistCache.write('${_detail}_full', {'songs': songs});
    calls.clear();
  }

  Future<List<String?>> details([String key = _detail]) async => [
    await disk.readString(key),
    await disk.readString('${key}_full'),
  ];
  Future<List<Object?>> snapshot() async => [
    prefs.getString(_likes),
    prefs.getInt(_count),
    await disk.readString(_file),
    ...await details(),
    ...await details(_otherDetail),
  ];
  Future<void> rebuild() async {
    auth.dispose();
    await prefs.reload();
    disk = FileCacheStore(directory: dir);
    api = MusicApi(client);
    auth = AuthController(api, CacheService(store: disk));
    await auth.restore();
    await prefs.reload();
    expect(auth.session?.token, 'renewed');
  }

  Future<void> openPage(WidgetTester tester, {bool collect = false}) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final player = PlayerController(
      api,
      MusicAudioHandler(player: SilentAudioPlayer()),
    );
    addTearDown(player.dispose);
    final service = DownloadService();
    addTearDown(service.dispose);
    final downloads = DownloadController(service, api);
    addTearDown(downloads.dispose);
    final local = LocalMusicController(autoInit: false);
    addTearDown(local.dispose);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: Scaffold(
          body: collect
              ? PlaylistDetailPage(
                  api: api,
                  auth: auth,
                  player: player,
                  playlist: const PlaylistSummary(id: 'other', title: '外部歌单'),
                  initialSongs: const [_song],
                )
              : LibraryPage(
                  api: api,
                  auth: auth,
                  player: player,
                  downloads: downloads,
                  localMusic: local,
                  theme: theme,
                ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> pull(WidgetTester tester) async {
    final before = calls.length;
    await tester.drag(
      find.byType(CustomScrollView).first,
      const Offset(0, 400),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await _until(tester, () => calls.length > before && !auth.isLoading);
  }

  for (final count in [1, 3]) {
    testWidgets('下拉时摘要 $count 首、喜欢被拒，只提示一次，保留收藏并可原路恢复', (tester) async {
      await tester.runAsync(seed);
      final before = await tester.runAsync(details);
      expect(before, everyElement(isNotNull));
      expect(auth.isLiked(_song), isTrue);
      expect(auth.likedCount, 1);
      expect(auth.likedPlaylist?.songCount, 1);
      expect(prefs.getString(_likes), '["old"]');
      await openPage(tester);
      replies[_summaries] = _liked(count);
      replies[_tracks] = _denied;
      await pull(tester);
      expect(calls, [_summaries, _tracks]);
      expect(auth.likedCount, count);
      expect(auth.likedPlaylist?.songCount, count);
      expect(find.text('$count 首'), findsOneWidget);
      expect(auth.isLiked(_song), isTrue);
      expect(prefs.getString(_likes), '["old"]');
      expect(await tester.runAsync(details), before);
      expect(find.textContaining('喜欢未能同步'), findsOneWidget);
      replies[_summaries] = _liked(1);
      replies[_tracks] = _rows([_new]);
      await pull(tester);
      expect(find.textContaining('未能同步'), findsNothing);
      expect(auth.isLiked(_new), isTrue);
      expect(auth.isLiked(_song), isFalse);
      expect(prefs.getString(_likes), '["new"]');
      expect(await tester.runAsync(details), everyElement(isNull));
      client.close();
      await tester.pump();
    });
  }

  Map<String, dynamic> conflict(Uri uri) => playlistPage(
    uri,
    version:
        uri.queryParameters['page'] == '1' &&
            uri.queryParameters['pagesize'] == '200'
        ? 11
        : 12,
  );

  for (final count in [1, 201]) {
    testWidgets('喜欢跨页冲突，保留 $count 首摘要与原红心，下拉可恢复', (tester) async {
      await tester.runAsync(seed);
      final before = await tester.runAsync(details);
      await openPage(tester);
      replies[_summaries] = _liked(count);
      replies[_tracks] = conflict;
      await pull(tester);
      expect(auth.isLiked(_song), true);
      expect(prefs.getString(_likes), '["old"]');
      expect(auth.likedCount, count);
      expect(find.text('$count 首'), findsOneWidget);
      expect(find.textContaining('喜欢未能同步'), findsOneWidget);
      expect(auth.errorMessage, isNull);
      expect(await tester.runAsync(details), before);
      expect(calls, [_summaries, _tracks, _tracks, _tracks]);
      replies[_summaries] = _liked(201);
      replies[_tracks] = playlistPage;
      await pull(tester);
      expect(find.textContaining('喜欢未能同步'), findsNothing);
      expect(auth.isLiked(_song), false);
      expect(
        jsonDecode(prefs.getString(_likes)!),
        playlistOrder(12).map((key) => key.toLowerCase()),
      );
      expect(await tester.runAsync(details), everyElement(isNull));
      client.close();
      await tester.pump();
    });
  }

  test('跨页冲突且所有行不可播，不能把过滤后的空集合写入喜欢', () async {
    await seed();
    final before = await details();
    replies[_tracks] = (Uri uri) {
      final data = conflict(uri);
      for (final row in data['songs'] ?? []) {
        row.remove('hash');
      }
      return data;
    };
    expect(await auth.refreshLibrary(), LibraryRefreshIssue.likes);
    await prefs.reload();
    expect(auth.isLiked(_song), true);
    expect(prefs.getString(_likes), '["old"]');
    expect(await details(), before);
    calls.clear();
    await auth.toggleLike(_song);
    expect(calls, ['POST /playlist/tracks/del']);
    expect(auth.isLiked(_song), false);
  });

  test('摘要变化、复查失败，重新加载偏好与缓存并 restore 后仍保留，再同步完整新版本', () async {
    await seed();
    final before = await details();
    replies[_summaries] = _liked(201);
    replies[_tracks] = conflict;
    expect(await auth.refreshLibrary(), LibraryRefreshIssue.likes);
    expect(await details(), before);
    calls.clear();
    await rebuild();
    expect(calls.where((r) => r == _tracks), hasLength(3));
    expect(calls, isNot(contains(_summaries)));
    expect(auth.isLiked(_song), true);
    expect(auth.likedCount, 201);
    expect(prefs.getString(_likes), '["old"]');
    expect(await details(), before);
    replies[_tracks] = playlistPage;
    expect(await auth.refreshLibrary(), isNull);
    await prefs.reload();
    expect(
      jsonDecode(prefs.getString(_likes)!),
      playlistOrder(12).map((key) => key.toLowerCase()),
    );
    expect(await details(), everyElement(isNull));
  });

  for (final newer in ['同步成功', '同步冲突', '喜欢', '取消喜欢']) {
    test('复查期间$newer，旧成功或冲突迟到不再写入或提示', () async {
      await seed();
      final pending = Completer<Object>();
      final checking = Completer<void>();
      replies[_tracks] = (Uri uri) async {
        if (uri.queryParameters['pagesize'] == '1') {
          checking.complete();
          return pending.future;
        }
        return playlistPage(uri, version: 11);
      };
      final old = auth.refreshLibrary();
      await checking.future.timeout(const Duration(seconds: 3));
      if (newer.startsWith('同步')) {
        replies[_tracks] = newer == '同步成功' ? playlistPage : conflict;
        expect(
          await auth.refreshLibrary(),
          newer == '同步成功' ? null : LibraryRefreshIssue.likes,
        );
      } else {
        await auth.toggleLike(newer == '喜欢' ? _new : _song);
        expect(calls.where((r) => r.startsWith('POST')), [
          'POST /playlist/tracks/${newer == '喜欢' ? 'add' : 'del'}',
        ]);
      }
      final before = await snapshot();
      final callsBefore = List.of(calls);
      pending.complete({
        'count': 201,
        'list_info': {'list_ver': newer == '同步成功' ? 12 : 11},
      });
      expect(await old, isNull);
      await prefs.reload();
      expect(await snapshot(), before);
      expect(calls, callsBefore);
      expect(auth.isLiked(_song), newer == '同步冲突' || newer == '喜欢');
      expect(auth.isLiked(_new), newer == '喜欢');
      expect(
        auth.likedCount,
        {'同步成功': 201, '同步冲突': 1, '喜欢': 2, '取消喜欢': 0}[newer],
      );
    });
  }

  test('取消喜欢缺 fileid，复查期间切号不再以新账号尝试另一个歌单 ID', () async {
    await seed();
    await rebuild();
    expect(auth.isLiked(_song), true);
    calls.clear();
    final gate = Completer<Object>();
    final checking = Completer<void>();
    replies[_tracks] = (Uri uri) async {
      if (uri.queryParameters['pagesize'] == '1') {
        checking.complete();
        return gate.future;
      }
      return playlistPage(uri);
    };
    final removing = auth.toggleLike(_song);
    await checking.future.timeout(const Duration(seconds: 3));
    replies[_tracks] = _rows([_new]);
    await auth.loginWithSession(
      const LoginSession(userId: '8', token: 'other', t1: 't1'),
    );
    expect(auth.isLiked(_new), true);
    final before = List.of(calls);
    gate.complete({
      'list_info': {'list_ver': 11},
    });
    await removing;
    expect(calls, before);
    expect(auth.isLiked(_new), true);
    expect(prefs.getString(_likes), '["new"]');
  });

  testWidgets('连续下拉两次拒绝摘要，每次只出现一个提示，恢复非空列表后消失', (tester) async {
    replies[_summaries] = {
      'info': [_list],
    };
    await tester.runAsync(seed);
    final before = await tester.runAsync(snapshot);
    expect(auth.playlists.single.songCount, 1);
    expect(await tester.runAsync(details), everyElement(isNotNull));
    replies[_summaries] = _refusal;
    await openPage(tester);
    for (var i = 0; i < 2; i++) {
      await pull(tester);
      expect(await tester.runAsync(snapshot), before);
      expect(find.text('目标歌单'), findsOneWidget);
      expect(auth.playlists.single.songCount, 1);
      expect(find.textContaining('歌单刷新失败'), findsOneWidget);
    }
    replies[_summaries] = {
      'info': [
        {..._list, 'name': '已恢复'},
      ],
    };
    await pull(tester);
    expect(calls, [_summaries, _summaries, _summaries]);
    expect(find.text('已恢复'), findsOneWidget);
    expect(find.textContaining('歌单刷新失败'), findsNothing);
    expect(prefs.containsKey(_legacy), isFalse);
    expect(
      await tester.runAsync(() => disk.readString(_file)),
      contains('已恢复'),
    );
    client.close();
    await tester.pump();
  });

  for (final write in ['create', 'add', 'tracks/add']) {
    testWidgets('$write 确认后摘要被拒，只发一次写请求并同时说明成功和未刷新', (tester) async {
      replies[_summaries] = {
        'info': [_list],
      };
      await tester.runAsync(seed);
      await openPage(tester, collect: write == 'add');
      replies[_summaries] = _refusal;
      switch (write) {
        case 'create':
          await tester.tap(find.byTooltip('创建歌单'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField), '新歌单');
          await tester.tap(find.text('创建'));
        case 'add':
          await tester.tap(find.byTooltip('收藏歌单'));
        default:
          unawaited(
            showAddToPlaylistSheet(
              context: tester.element(find.byType(LibraryPage)),
              auth: auth,
              song: _new,
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('目标歌单').last);
      }
      await _until(tester, () => calls.contains(_summaries) && !auth.isLoading);
      client.close();
      await tester.pump();
      expect(calls, ['POST /playlist/$write', _summaries]);
      expect(auth.errorMessage, isNull);
      final success = {
        'create': '已创建',
        'add': '已收藏',
        'tracks/add': '已添加',
      }[write]!;
      expect(find.textContaining(success), findsOneWidget);
      expect(find.textContaining('歌单刷新失败'), findsOneWidget);
      expect(find.textContaining('操作失败'), findsNothing);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });
  }

  // 先让服务器收到请求，再替换后续请求的响应，分别控制两次完成顺序。
  Future<void> waitFor(String route) async {
    final timer = Stopwatch()..start();
    while (!calls.contains(route)) {
      if (timer.elapsed > const Duration(seconds: 5)) fail('未收到 $route');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  for (final first in [_summaries, _tracks]) {
    for (final lateFailure in [false, true]) {
      testWidgets('$first 迟到${lateFailure ? "失败" : "成功"}，不覆盖后一次下拉的内容和提示', (
        tester,
      ) async {
        await tester.runAsync(seed);
        await openPage(tester);
        final pending = Completer<Object>();
        replies[first] = pending.future;
        final refresh = tester
            .widget<RefreshIndicator>(find.byType(RefreshIndicator))
            .onRefresh;
        late Future<void> old;
        await tester.runAsync(() async {
          old = refresh();
          await waitFor(first);
        });
        replies[_summaries] = _liked(1);
        replies[_tracks] = lateFailure ? _rows([_new]) : _denied;
        await tester.runAsync(refresh);
        await tester.pumpAndSettle();
        final before = await tester.runAsync(snapshot);
        final previousCalls = List.of(calls);
        await tester.runAsync(() async {
          pending.complete(
            lateFailure
                ? _denied
                : first == _tracks
                ? _rows([_new])
                : _empty,
          );
          await old;
        });
        await tester.pumpAndSettle();
        client.close();
        await tester.pump();
        expect(calls, previousCalls);
        expect(await tester.runAsync(snapshot), before);
        expect(auth.isLiked(_new), lateFailure);
        expect(auth.isLiked(_song), !lateFailure);
        expect(prefs.getInt(_count), 0);
        expect(
          find.textContaining('喜欢未能同步'),
          lateFailure ? findsNothing : findsOneWidget,
        );
        expect(find.textContaining('歌单刷新失败'), findsNothing);
      });
    }
  }

  test('旧喜欢页成功晚于较新的完整同步，不回写喜欢或废弃新详情', () async {
    await seed();
    final pending = Completer<Object>();
    replies[_tracks] = pending.future;
    final first = auth.refreshLibrary();
    await waitFor(_tracks);
    replies[_tracks] = _rows([_new]);
    await auth.refreshLibrary();
    await auth.playlistCache.write(_detail, {
      'complete': true,
      'songs': [_new.toCache()],
    });
    final before = await snapshot();
    pending.complete(_rows([_song]));
    await first;
    expect(auth.isLiked(_new), isTrue);
    expect(auth.isLiked(_song), isFalse);
    expect(await snapshot(), before);
  });

  for (final route in [_summaries, _tracks]) {
    for (final like in [true, false]) {
      test('$route 在途时${like ? "喜欢" : "取消喜欢"}已确认，旧刷新不得还原数量与红心', () async {
        await seed();
        final pending = Completer<Object>();
        replies[route] = pending.future;
        final old = auth.refreshLibrary();
        await waitFor(route);
        await auth.toggleLike(like ? _new : _song);
        final before = await snapshot();
        pending.complete(route == _tracks ? _rows([_song]) : _liked(1));
        await old;
        expect(auth.likedCount, like ? 2 : 0);
        expect(auth.isLiked(_new), like);
        expect(auth.isLiked(_song), like);
        expect(await snapshot(), before);
        expect(calls.where((s) => s.startsWith('POST')), [
          'POST /playlist/tracks/${like ? "add" : "del"}',
        ]);
      });
    }
  }

  for (final logout in [true, false]) {
    for (final failure in [true, false]) {
      testWidgets(
        '${logout ? "退出" : "切号"}后旧账号迟到${failure ? "拒绝" : "成功"}不污染当前页面、缓存和提示',
        (tester) async {
          await tester.runAsync(seed);
          await openPage(tester);
          final pending = (await tester.runAsync(
            () async => Completer<Object>(),
          ))!;
          replies[_tracks] = pending.future;
          final refresh = tester
              .widget<RefreshIndicator>(find.byType(RefreshIndicator))
              .onRefresh;
          await tester.runAsync(() async {
            final old = refresh();
            await waitFor(_tracks);
            if (logout) {
              await auth.logout();
            } else {
              replies[_tracks] = _rows([_new]);
              await auth.loginWithSession(
                const LoginSession(
                  userId: '8',
                  token: 'other',
                  t1: 't1',
                  nickname: '另一账号',
                ),
              );
              await auth.playlistCache.write(_otherDetail, {
                'complete': true,
                'songs': [_new.toCache()],
              });
            }
            final before = await snapshot();
            final other = await disk.readString('cache_user_playlists_8');
            pending.complete(failure ? _denied : _rows([_song]));
            await old;
            await prefs.reload();
            expect(await snapshot(), before);
            expect(await disk.readString('cache_user_playlists_8'), other);
            if (!logout) {
              expect(other, isNotNull);
              expect(prefs.getInt('ka_music_playlist_empty_count_8'), 0);
            }
          });
          await tester.pumpAndSettle();
          client.close();
          await tester.pump();
          expect(auth.session?.userId, logout ? null : '8');
          expect(auth.errorMessage, isNull);
          expect(auth.isLiked(_song), isFalse);
          expect(auth.isLiked(_new), !logout);
          expect(prefs.getString(_likes), logout ? null : '["new"]');
          expect(
            calls.where((s) => s.startsWith('POST')),
            logout ? ['POST /login/logout'] : isEmpty,
          );
          expect(find.textContaining('未能同步'), findsNothing);
          expect(find.textContaining('刷新失败'), findsNothing);
        },
      );
    }
  }

  testWidgets('离开我的后摘要才被拒，其他页面不出现提示', (tester) async {
    await tester.runAsync(seed);
    await openPage(tester);
    final pending = (await tester.runAsync(() async => Completer<Object>()))!;
    replies[_summaries] = pending.future;
    final refresh = tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh;
    late Future<void> old;
    await tester.runAsync(() async {
      old = refresh();
      await waitFor(_summaries);
    });
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: const Scaffold(body: Text('其他页面')),
      ),
    );
    await tester.runAsync(() async {
      pending.complete(_refusal);
      await old;
    });
    await tester.pumpAndSettle();
    client.close();
    await tester.pump();
    expect(find.text('其他页面'), findsOneWidget);
    expect(find.textContaining('失败'), findsNothing);
  });

  test('仅旧格式时按账号迁移一次，刷新失败仍可从新缓存恢复', () async {
    final old = const PlaylistSummary(id: 'old', title: '历史歌单').toCache();
    await prefs.setString(_legacy, jsonEncode([old]));
    replies[_summaries] = _refusal;
    await rebuild();
    expect(auth.playlists.single.id, 'old');
    expect(calls.where((c) => c == _summaries), hasLength(1));
    expect(prefs.containsKey(_legacy), isFalse);
    final saved = await disk.readString(_file);
    expect(jsonDecode(saved!)['payload']['playlists'], [old]);

    await prefs.setString(_legacy, '[]');
    await rebuild();
    expect(auth.playlists.single.id, 'old');
    expect(await disk.readString(_file), saved);
    expect(prefs.containsKey(_legacy), isFalse);
  });

  for (final mode in ['正常', '过期', '首次启动']) {
    test('$mode 摘要缓存遇拒，重载偏好与文件再 restore，拒绝后可刷新恢复及确认空列表', () async {
      if (mode != '首次启动') {
        await seed();
        if (mode == '过期') {
          final data = jsonDecode((await disk.readString(_file))!);
          data['savedAt'] = DateTime.now()
              .subtract(const Duration(hours: 1))
              .millisecondsSinceEpoch;
          await disk.writeString(_file, jsonEncode(data));
        }
      }
      final before = await snapshot();
      replies[_summaries] = _refusal;
      await auth.refreshLibrary();
      expect(await snapshot(), before);
      calls.clear();
      await rebuild();
      expect(calls.where((c) => c == _summaries).length, mode == '正常' ? 0 : 1);
      expect(auth.isLiked(_song), mode != '首次启动');
      expect(auth.playlists.length, mode == '首次启动' ? 0 : 1);
      await auth.refreshLibrary();
      expect(await snapshot(), before);
      expect(calls, isNot(contains(_tracks)));
      replies[_summaries] = _liked(1);
      replies[_tracks] = _rows([_new]);
      await auth.refreshLibrary();
      expect(auth.errorMessage, isNull);
      expect(auth.isLiked(_new), isTrue);
      expect(prefs.getString(_likes), '["new"]');
      expect(await disk.readString(_file), contains('我喜欢'));
      expect(await details(), everyElement(isNull));
      replies[_summaries] = _empty;
      await auth.refreshLibrary();
      expect(prefs.getInt(_count), 1);
      final once = await snapshot();
      replies[_summaries] = _refusal;
      await auth.refreshLibrary();
      expect(await snapshot(), once);
      expect(auth.playlists.single.id, 'global');
      replies[_summaries] = _empty;
      await auth.refreshLibrary();
      expect(auth.playlists, isEmpty);
      expect(prefs.getInt(_count), 2);
      expect(await disk.readString(_file), isNull);
    });
  }

  test('摘要曲数变化后喜欢读取持续失败，restore 再同步仍保留原记录，确认空曲目才清空', () async {
    await seed();
    final before = await details();
    replies[_summaries] = _liked(3);
    replies[_tracks] = _denied;
    await auth.refreshLibrary();
    calls.clear();
    await rebuild();
    expect(calls.where((s) => s == _tracks || s == _summaries), [_tracks]);
    expect(auth.likedCount, 3);
    expect(auth.isLiked(_song), isTrue);
    expect(prefs.getString(_likes), '["old"]');
    expect(await details(), before);
    replies[_tracks] = _rows([]);
    replies[_summaries] = _liked(0);
    await auth.refreshLibrary();
    expect(auth.isLiked(_song), isFalse);
    expect(prefs.getString(_likes), '[]');
    expect(await details(), everyElement(isNull));
  });
  test('导入后的旧摘要拒绝不能盖过新刷新成功，旧成功也不能清掉新的读取错误', () async {
    await seed();
    for (final staleFailure in [true, false]) {
      calls.clear();
      final gate = Completer<Object>();
      replies[_summaries] = gate.future;
      final old = auth.refreshImportedPlaylist(auth.likedPlaylist!);
      await waitFor(_summaries);
      replies[_summaries] = staleFailure ? _liked(1) : _refusal;
      await auth.refreshLibrary();
      final before = await snapshot();
      gate.complete(staleFailure ? _refusal : _liked(2));
      await old;
      expect(auth.errorMessage, staleFailure ? isNull : isNotNull);
      expect(await snapshot(), before);
      expect(calls, [_summaries, _summaries, if (staleFailure) _tracks]);
    }
  });

  test('后台恢复的摘要拒绝晚于用户刷新成功，不写回旧错误', () async {
    auth.dispose();
    auth = AuthController(api, CacheService(store: disk));
    final pending = Completer<Object>();
    replies[_summaries] = pending.future;
    final restoring = auth.restore();
    await waitFor(_summaries);
    replies[_summaries] = _liked(1);
    await auth.refreshLibrary();
    final before = await snapshot();
    pending.complete(_refusal);
    await restoring;
    expect(auth.errorMessage, isNull);
    expect(await snapshot(), before);
  });
  test('创建后的摘要在途时确认喜欢，仍要展示新增歌单并保留刚确认的喜欢', () async {
    await seed();
    final gate = Completer<Object>();
    replies[_summaries] = gate.future;
    final creation = auth.createPlaylist('新建');
    await waitFor(_summaries);
    await auth.toggleLike(_new);
    gate.complete({
      'info': [
        {..._list, 'name': '我喜欢', 'is_def': 2},
        {..._list, 'name': '新建', 'list_create_gid': 'created', 'listid': '20'},
      ],
    });
    await creation;
    expect(auth.playlists.map((p) => p.id), contains('created'));
    expect(auth.isLiked(_new), isTrue);
    expect(auth.likedCount, 2);
    expect(prefs.getString(_likes), '["old","new"]');
    expect(await disk.readString(_file), contains('created'));
  });

  test('独立歌单写入只刷新摘要，不吞掉同一喜欢歌单仍有效的同步', () async {
    await seed();
    final gate = Completer<Object>();
    replies[_tracks] = gate.future;
    final syncing = auth.refreshLibrary();
    await waitFor(_tracks);
    await auth.createPlaylist('新建');
    gate.complete(_rows([_new]));
    await syncing;
    expect(auth.isLiked(_new), isTrue);
    expect(prefs.getString(_likes), '["new"]');
    expect(calls, [_summaries, _tracks, 'POST /playlist/create', _summaries]);
  });

  for (final write in ['已确认', '被拒', '待确认']) {
    testWidgets('创建$write，独立下拉读取结果不能替代写入回执', (tester) async {
      await tester.runAsync(seed);
      await openPage(tester);
      final gate = (await tester.runAsync(() async => Completer<Object>()))!;
      replies['POST /playlist/create'] = gate.future;
      await tester.tap(find.byTooltip('创建歌单'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '新歌单');
      await tester.tap(find.text('创建'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await _until(
        tester,
        () => calls.contains('POST /playlist/create'),
        settle: false,
      );
      await tester.runAsync(() async {
        if (write == '已确认') replies[_summaries] = _refusal;
        await auth.refreshLibrary();
        replies[_summaries] = _liked(1);
        gate.complete(switch (write) {
          '被拒' => _refusal,
          '待确认' => <String, Object>{},
          _ => {'status': 1},
        });
      });
      await _until(
        tester,
        () =>
            find.byIcon(Icons.error_outline_rounded).evaluate().isNotEmpty ||
            find.byIcon(Icons.check_circle_rounded).evaluate().isNotEmpty,
      );
      client.close();
      await tester.pump();
      expect(calls.where((r) => r.startsWith('POST')), [
        'POST /playlist/create',
      ]);
      expect(
        find.textContaining(switch (write) {
          '已确认' => '歌单已创建',
          '被拒' => '歌单操作失败',
          _ => '未能确认歌单操作结果',
        }),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });
  }
  testWidgets('无缓存歌单首次读取被拒，展示业务提示并可在原页重试', (tester) async {
    replies[_summaries] = {
      'info': [_list],
    };
    await tester.runAsync(auth.refreshLibrary);
    replies[_tracks] = _denied;
    replies['GET /playlist/detail'] = {
      'name': '目标歌单',
      'global_collection_id': 'global',
      'count': 1,
    };
    replies['GET /playlist/similar'] = {'data': []};
    await openPage(tester);
    await tester.tap(find.text('目标歌单'));
    await _until(tester, () => find.text('重试').evaluate().isNotEmpty);
    expect(find.textContaining('歌单读取失败'), findsOneWidget);
    expect(find.textContaining('ApiException'), findsNothing);
    replies[_tracks] = _rows([_new]);
    await tester.ensureVisible(find.text('重试'));
    await tester.tap(find.text('重试'));
    await _until(
      tester,
      () =>
          calls.contains('GET /playlist/similar') &&
          find.text('新曲').evaluate().isNotEmpty,
    );
    expect(find.text('重试'), findsNothing);
    expect(calls.where((c) => c == _tracks), hasLength(2));
    client.close();
    await tester.pump();
  });

  test('登录的后台刷新晚于主动读取失败，不能覆盖当前错误', () async {
    final pending = Completer<Object>();
    replies[_summaries] = pending.future;
    final login = auth.loginWithSession(
      const LoginSession(userId: '8', token: 'new', t1: 't1'),
    );
    await waitFor(_summaries);
    replies[_summaries] = _refusal;
    await auth.refreshLibrary();
    expect(auth.errorMessage, contains('歌单读取失败'));
    pending.complete(_liked(1));
    await login;
    expect(auth.errorMessage, contains('歌单读取失败'));
    expect(auth.playlists, isEmpty);
    expect(calls, isNot(contains(_tracks)));
  });

  for (final adding in [true, false]) {
    test('普通歌单${adding ? "加歌" : "删曲"}回执晚于切号，不清 B 同编号详情或撤销在途读取', () async {
      replies[_summaries] = {
        'info': [_list],
      };
      await seed();
      final target = auth.playlists.single;
      expect(target.isLikedPlaylist, isFalse);
      final route = adding
          ? 'POST /playlist/tracks/add'
          : 'POST /playlist/tracks/del';
      final write = Completer<Object>();
      replies[route] = write.future;
      final request = adding
          ? auth.addSongToPlaylist(target, _new)
          : auth.removeSongFromPlaylistWithReceipt(target, _song);
      await waitFor(route);

      replies[_summaries] = {
        'info': [
          {..._list, 'name': 'B 歌单'},
        ],
      };
      await auth.loginWithSession(
        const LoginSession(userId: '8', token: 'new', t1: 't1'),
      );
      final b = auth.playlists.single;
      expect((b.id, b.listId), (target.id, target.listId));
      for (final key in [_otherDetail, '${_otherDetail}_full']) {
        await auth.playlistCache.write(key, {
          'complete': true,
          'info': b.toCache(),
          'songs': [_new.toCache()],
        });
      }
      calls.clear();
      await auth.refreshPlaylistCache(b.id, (canWriteGlobal) async {
        await auth.refreshPlaylistCache(b.listId!, (canWriteLocal) async {
          write.complete({'status': 1});
          final result = await request;
          if (!adding) {
            expect(result, (
              outcome: PlaylistSongRemovalOutcome.sessionChanged,
              error: null,
            ));
          }
          expect(canWriteGlobal(), isTrue);
          expect(canWriteLocal(), isTrue);
        });
      });
      expect(await details(_otherDetail), everyElement(contains('B 歌单')));
      expect(calls, isEmpty);
    });
  }

  test('确认框打开期间切号，旧代数不能提交增删曲或清除 B 的错误', () async {
    replies[_summaries] = {
      'info': [_list],
    };
    await seed();
    final target = auth.playlists.single;
    final generation = auth.accountGeneration;
    await auth.loginWithSession(
      const LoginSession(userId: '8', token: 'new', t1: 't1'),
    );
    replies[_summaries] = _refusal;
    expect(await auth.refreshLibrary(), LibraryRefreshIssue.playlists);
    calls.clear();
    await auth.addSongToPlaylist(
      target,
      _new,
      expectedAccountGeneration: generation,
    );
    final receipt = await auth.removeSongFromPlaylistWithReceipt(
      target,
      _song,
      expectedAccountGeneration: generation,
    );
    expect(receipt.outcome, PlaylistSongRemovalOutcome.sessionChanged);
    expect(receipt.error, isNull);
    expect(calls, isEmpty);
    expect(auth.errorMessage, contains('歌单读取失败'));
  });

  for (final (outcome, response, message) in [
    (PlaylistSongRemovalOutcome.confirmed, {'status': 1}, null),
    (PlaylistSongRemovalOutcome.rejected, _refusal, '歌单操作失败'),
    (PlaylistSongRemovalOutcome.unconfirmed, <String, Object>{}, '未能确认歌单操作结果'),
  ]) {
    test('普通歌单删曲 $outcome，回执独立于另一首加歌的全局错误状态', () async {
      replies[_summaries] = {
        'info': [_list],
      };
      await seed();
      final write = Completer<Object>();
      replies['POST /playlist/tracks/del'] = write.future;
      final removal = auth.removeSongFromPlaylistWithReceipt(
        auth.playlists.single,
        _song,
        expectedAccountGeneration: auth.accountGeneration,
      );
      await waitFor('POST /playlist/tracks/del');

      if (outcome == PlaylistSongRemovalOutcome.confirmed) {
        replies['POST /playlist/tracks/add'] = _refusal;
        replies[_summaries] = _refusal;
      }
      await auth.addSongToPlaylist(auth.playlists.single, _new);
      final otherError = auth.errorMessage;
      expect(otherError, message == null ? contains('歌单操作失败') : isNull);
      write.complete(response);
      final receipt = await removal;
      expect(receipt.outcome, outcome);
      expect(receipt.error, message == null ? isNull : contains(message));
      expect(auth.errorMessage, otherError);
      expect(calls.where((r) => r.startsWith('POST')), [
        'POST /playlist/tracks/del',
        'POST /playlist/tracks/add',
      ]);
    });
  }

  testWidgets('创建挂起时下拉先完成，创建回执采纳的歌单立即出现在我的列表', (tester) async {
    replies[_summaries] = {
      'info': [_list],
    };
    await tester.runAsync(seed);
    await openPage(tester);
    final write = (await tester.runAsync(() async => Completer<Object>()))!;
    replies['POST /playlist/create'] = write.future;
    late Future<PlaylistWriteResult> creation;
    await tester.runAsync(() async {
      creation = auth.createPlaylistWithResult('新建');
      await waitFor('POST /playlist/create');
    });
    await pull(tester);
    expect(find.text('目标歌单'), findsOneWidget);
    expect(find.text('新建'), findsNothing);
    replies[_summaries] = {
      'info': [
        _list,
        {..._list, 'name': '新建', 'list_create_gid': 'created', 'listid': '20'},
      ],
    };
    await tester.runAsync(() async {
      write.complete({'status': 1, 'listid': 20});
      expect((await creation).createdId, '20');
    });
    await tester.pumpAndSettle();
    expect(calls, ['POST /playlist/create', _summaries, _summaries]);
    expect(find.text('新建'), findsOneWidget);
    expect(find.text('目标歌单'), findsOneWidget);
    client.close();
    await tester.pump();
  });

  test('无 UID 切号首个空摘要不串读，空计数只在本代生效，补齐 UID 后按账号保存', () async {
    const shared = 'cache_user_playlists_default';
    const legacy = 'ka_music_cached_playlists_default';
    const count = 'ka_music_playlist_empty_count_default';
    final old = [const PlaylistSummary(id: 'old', title: '旧账号').toCache()];
    await auth.playlistCache.write(shared, {'playlists': old});
    final original = await disk.readString(shared);
    await prefs.setString(legacy, jsonEncode(old));
    await prefs.setInt(count, 0);

    replies[_summaries] = {
      'info': [_list],
    };
    await auth.loginWithSession(const LoginSession(token: 'A', t1: 't1'));
    expect(auth.playlists.single.title, '目标歌单');
    replies[_summaries] = _empty;
    await auth.loginWithSession(
      const LoginSession(userId: '0', token: 'B', t1: 't1'),
    );
    expect(auth.playlists, isEmpty);
    expect(auth.errorMessage, isNull);

    replies[_summaries] = {
      'info': [
        {..._list, 'name': 'B 歌单'},
      ],
    };
    expect(await auth.refreshLibrary(), isNull);
    replies[_summaries] = _empty;
    expect(await auth.refreshLibrary(), isNull);
    expect(auth.playlists.single.title, 'B 歌单');
    expect(await auth.refreshLibrary(), isNull);
    expect(auth.playlists, isEmpty);
    expect(await disk.readString(shared), original);
    expect(prefs.getString(legacy), jsonEncode(old));
    expect(prefs.getInt(count), 0);
    expect(await disk.readString('cache_user_default'), isNull);
    expect(await disk.readString('cache_vip_default'), isNull);

    replies[_summaries] = {
      'info': [
        {..._list, 'name': 'B 歌单'},
      ],
    };
    expect(await auth.refreshLibrary(), isNull);
    replies[_summaries] = _empty;
    expect(await auth.refreshLibrary(), isNull);
    replies['GET /user/vip/detail'] = {'userid': '8'};
    await auth.refreshVipInfo();
    expect(auth.session?.userId, '8');
    expect(await disk.readString('cache_user_playlists_8'), contains('B 歌单'));
    expect(prefs.containsKey('ka_music_cached_playlists_8'), isFalse);
    expect(prefs.getInt('ka_music_playlist_empty_count_8'), 1);
    expect(await auth.refreshLibrary(), isNull);
    expect(auth.playlists, isEmpty);
  });

  for (final lateReply in [_empty, _refusal]) {
    test(
      'API 会话切换后旧摘要${lateReply == _empty ? "成功" : "被拒"}，控制器静默丢弃失效刷新',
      () async {
        await seed();
        final before = await snapshot();
        final pending = Completer<Object>();
        replies[_summaries] = pending.future;
        final refresh = auth.refreshLibrary();
        await waitFor(_summaries);

        api.setSession(const LoginSession(userId: '8', token: 'new', t1: 't1'));
        pending.complete(lateReply);
        expect(await refresh, isNull);
        expect(auth.errorMessage, isNull);
        expect(auth.playlists.single.title, '我喜欢');
        expect(await snapshot(), before);
        expect(calls, [_summaries]);
      },
    );
  }

  test('切号时 A 摘要迟到抛出的会话异常不能作废 B 的在途摘要', () async {
    final old = Completer<Object>();
    replies[_summaries] = old.future;
    final refresh = auth.refreshLibrary();
    await waitFor(_summaries);
    calls.clear();
    final next = Completer<Object>();
    replies[_summaries] = next.future;
    final login = auth.loginWithSession(
      const LoginSession(userId: '8', token: 'new', t1: 't1'),
    );
    await waitFor(_summaries);
    old.complete(_liked(1));
    expect(await refresh, isNull);
    expect(auth.errorMessage, isNull);
    next.complete({
      'info': [
        {..._list, 'name': 'B 歌单'},
      ],
    });
    await login;
    expect(auth.playlists.single.title, 'B 歌单');
    expect(await disk.readString('cache_user_playlists_8'), contains('B 歌单'));
    expect(auth.errorMessage, isNull);
    expect(calls, isNot(contains(_tracks)));
  });
}
