import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/widgets/clickable_artist_text.dart';
import 'package:kgka_music_hl/ui/widgets/song_action_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/idle_player.dart';
import 'support/json_response.dart';
import 'support/no_disk_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test('删除最后一个歌单后，较早的刷新不能恢复内存或任一份缓存', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path == '/user/playlist') {
          entered.complete();
          await release.future;
          return jsonResponse({
            'info': [
              {
                'name': '已删除',
                'listid': '10',
                'list_create_gid': 'G',
                'type': 0,
              },
            ],
          });
        }
        expect(request.url.path, '/playlist/del');
        return jsonResponse({'status': 1});
      }),
    );
    addTearDown(client.close);
    const playlist = PlaylistSummary(id: 'G', title: '已删除', listId: '10');
    final cache = CacheService(store: NoDiskStore());
    final auth = AuthController(MusicApi(client), cache)
      ..session = const LoginSession(token: 'test', userId: '7')
      ..playlists = [playlist];
    addTearDown(auth.dispose);
    final refresh = auth.refreshLibrary();
    await entered.future;
    await auth.deleteOrUncollectPlaylist(playlist);
    expect(auth.playlists, isEmpty);
    release.complete();
    await refresh;
    expect(auth.playlists, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString('ka_music_cached_playlists_7')!),
      isEmpty,
    );
    final saved = await cache.read<List>(
      'cache_user_playlists_7',
      decode: (data) => data['playlists'] as List,
      ttl: const Duration(days: 1),
    );
    expect(saved!.data, isEmpty);
  });

  testWidgets('歌单写入成功后列表刷新持续返回 503，四种操作均不重复提交或误报失败', (tester) async {
    var refreshes = 0;
    final writes = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.method == 'POST') writes.add(request.url.path);
        switch (request.url.path) {
          case '/playlist/create':
          case '/playlist/add':
          case '/playlist/tracks/add':
          case '/playlist/tracks/del':
            return jsonResponse({'status': 1});
          case '/user/playlist':
            refreshes++;
            return jsonResponse({
              'status': 0,
              'error': 'temporarily unavailable',
            }, statusCode: 503);
          default:
            fail('未预期的请求 ${request.url.path}');
        }
      }),
    );
    addTearDown(client.close);
    final auth = AuthController(
      MusicApi(client),
      CacheService(store: NoDiskStore()),
    )..session = const LoginSession(token: 'tok', userId: '1');
    addTearDown(auth.dispose);

    const playlist = PlaylistSummary(id: 'pl-1', title: '自建', listId: '10');
    const song = Song(id: '123', title: '歌', artist: '人', hash: 'H1');

    for (final submit in <Future<void> Function()>[
      () => auth.createPlaylist('新歌单'),
      () => auth.collectPlaylist(playlist),
      () => auth.addSongToPlaylist(playlist, song),
      () => auth.removeSongFromPlaylist(playlist, song),
    ]) {
      final before = refreshes;
      var done = false;
      final operation = submit().whenComplete(() => done = true);
      // 让真实 ApiClient 走完 5xx 退避重试，不需要让测试进程实际睡眠。
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(done, isTrue);
      await operation;
      expect(refreshes, greaterThan(before));
      expect(auth.errorMessage, isNull);
    }
    expect(writes, [
      '/playlist/create',
      '/playlist/add',
      '/playlist/tracks/add',
      '/playlist/tracks/del',
    ]);
  });

  group('非酷狗边界、playlistSongs(fetchAll) 与歌单导入/收藏计数同步', () {
    test('AuthController.addSongToPlaylist 拦截网易云与本地歌曲', () async {
      final client = ApiClient(
        client: MockClient((_) async => fail('不应向酷狗发请求')),
      );
      addTearDown(client.close);
      final auth = AuthController(
        MusicApi(client),
        CacheService(store: NoDiskStore()),
      )..session = const LoginSession(token: 'tok', userId: '1');
      addTearDown(auth.dispose);

      const playlist = PlaylistSummary(id: 'pl-1', title: '自建', listId: '10');
      const neteaseSong = Song(
        id: 'ne_1',
        title: '网易歌',
        artist: '歌手',
        hash: 'ne_1',
        source: SongSource.netease,
      );
      const localSong = Song(
        id: 'loc_1',
        title: '本地歌',
        artist: '歌手',
        hash: 'local_1',
        source: SongSource.local,
      );

      await expectLater(
        () => auth.addSongToPlaylist(playlist, neteaseSong),
        throwsA(isA<ApiException>()),
      );
      await expectLater(
        () => auth.addSongToPlaylist(playlist, localSong),
        throwsA(isA<ApiException>()),
      );
    });

    testWidgets('openArtistDetail 与 showAddToPlaylistSheet 拦截非酷狗曲目', (
      tester,
    ) async {
      final client = ApiClient(
        client: MockClient((_) async => fail('不应请求酷狗接口')),
      );
      addTearDown(client.close);
      final api = MusicApi(client);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = IdlePlayer();

      const neteaseSong = Song(
        id: 'ne_1',
        title: '网易歌',
        artist: '歌手A',
        hash: 'ne_1',
        source: SongSource.netease,
      );

      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return const Scaffold(body: SizedBox());
            },
          ),
        ),
      );

      await openArtistDetail(
        context: ctx,
        api: api,
        auth: auth,
        player: player,
        song: neteaseSong,
      );
      await showAddToPlaylistSheet(context: ctx, auth: auth, song: neteaseSong);
      await tester.pump();
      expect(find.text('添加到歌单'), findsNothing);
    });

    test('playlistSongs(fetchAll) 不因单页过滤为空提前截断，且遇到重复页自动熔断', () async {
      final requestedPages = <int>[];
      final client = ApiClient(
        client: MockClient((request) async {
          expect(request.url.path, '/playlist/track/all');
          final page = int.parse(request.url.queryParameters['page']!);
          requestedPages.add(page);
          if (page == 1) {
            // 200 条全是空 hash（过滤后 songs 为空，但 rawItemCount == 200）
            return jsonResponse({
              'status': 1,
              'data': {
                'songs': List.generate(
                  200,
                  (i) => {'name': 'bad-$i', 'hash': ''},
                ),
              },
            });
          }
          // 第 2、3 页返回完全相同的 200 条（模拟异常服务端忽略 page 参数）
          return jsonResponse({
            'status': 1,
            'data': {
              'songs': List.generate(
                200,
                (i) => {'name': 'ok-$i', 'hash': 'H$i', 'fileid': 'F$i'},
              ),
            },
          });
        }),
      );
      addTearDown(client.close);

      await expectLater(
        MusicApi(client).playlistSongs('p1', fetchAll: true),
        throwsA(isA<ApiException>()),
      );
      expect(requestedPages, [1, 2, 3]);
    });

    test('导入后同步我喜欢，后续不完整响应保留已确认的收藏', () async {
      var incomplete = false;
      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/playlist/tracks/add':
              return jsonResponse({'status': 1});
            case '/user/playlist':
              return jsonResponse({
                'status': 1,
                'data': {
                  'info': [
                    {
                      'name': '我喜欢',
                      'listid': '42',
                      'global_collection_id': 'liked-g',
                      'count': 2,
                      'is_def': 2,
                    },
                  ],
                },
              });
            case '/playlist/track/all':
              if (incomplete) {
                return jsonResponse({
                  'status': 1,
                  'data': {'songs': [], 'count': 2},
                });
              }
              return jsonResponse({
                'status': 1,
                'data': {
                  'songs': [
                    {'name': 'A', 'hash': 'h1', 'fileid': '1'},
                    {'name': 'B', 'hash': 'h2', 'fileid': '2'},
                  ],
                },
              });
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);
      const likedPl = PlaylistSummary(
        id: 'liked-g',
        title: '我喜欢',
        listId: '42',
        songCount: 0,
        isDefault: 2,
      );
      final auth =
          AuthController(MusicApi(client), CacheService(store: NoDiskStore()))
            ..session = const LoginSession(token: 'tok', userId: '1')
            ..playlists = [likedPl];
      addTearDown(auth.dispose);

      await auth.toggleLike(
        const Song(id: '1', title: 'A', artist: 'X', hash: 'H1'),
      );
      expect(auth.likedCount, 1);
      expect(auth.likedPlaylist?.songCount, 1);

      await auth.refreshImportedPlaylist(likedPl);
      expect(auth.likedCount, 2);
      const b = Song(id: '2', title: 'B', artist: 'Y', hash: 'H2');
      expect(auth.isLiked(b), isTrue);
      incomplete = true;
      await auth.refreshImportedPlaylist(likedPl);
      expect(auth.isLiked(b), isTrue);
      expect(auth.likedCount, 2);
    });
  });
}
