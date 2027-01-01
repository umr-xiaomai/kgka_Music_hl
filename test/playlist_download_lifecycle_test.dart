import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/library_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';

class _Api extends Fake implements MusicApi {
  final resolve = Completer<void>();
  final resolving = Completer<void>();
  bool deleteFails = true;
  bool unknown = false;
  @override
  Future<void> deletePlaylist(String listId) async {
    if (unknown) throw PlaylistWriteUnconfirmed();
    if (deleteFails && listId == '12') throw Exception('服务端拒绝');
  }

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    if (!resolving.isCompleted) resolving.complete();
    await resolve.future;
    return PlayUrl(url: 'https://example.invalid/${song.id}', hash: song.hash);
  }
}

// 只替换外部传输和磁盘。任务保持传输中，以便再次点下载时验证去重。
class _Transfers extends DownloadService {
  final started = <String>[];
  final sources = <String, (AudioQuality, String)>{};
  final pending = Completer<String>();

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: <Song>[], partial: false);

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) {
    started.add(song.id);
    sources[song.hash] = (quality, url);
    return pending.future;
  }
}

class _Player extends Fake with ChangeNotifier implements PlayerController {
  _Player(
    this.downloadController, {
    this.downloadQuality = AudioQuality.standard,
  });
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  @override
  final DownloadController downloadController;
  @override
  AudioQuality get audioQuality => AudioQuality.standard;
  @override
  final AudioQuality downloadQuality;
  @override
  Song? get currentSong => null;
}

void main() {
  const songs = [
    Song(id: 'a', hash: 'a', title: '第一首', artist: '歌手'),
    Song(id: 'b', hash: 'b', title: '第二首', artist: '歌手'),
  ];
  testWidgets('删除失败留在详情，重试成功只返回一层', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final theme = ThemeController();
    final api = _Api();
    const playlist = PlaylistSummary(
      id: 'G',
      listId: '12',
      title: '测试歌单',
      sourceGlobalId: 'G',
      type: 0,
    );
    const userId = '7';
    const cacheKey = 'cache_user_playlists_$userId';
    final cache = CacheService(store: NoDiskStore());
    await cache.write(cacheKey, {
      'playlists': [playlist.toCache()],
    });
    final auth = AuthController(api, cache)
      ..session = const LoginSession(userId: userId, token: 'test-token')
      ..playlists = [playlist];
    final transfers = _Transfers();
    final downloads = DownloadController(transfers, api);
    final player = _Player(downloads);
    addTearDown(() {
      player.dispose();
      downloads.dispose();
      transfers.dispose();
      auth.dispose();
      theme.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: const Scaffold(body: Text('歌单列表')),
      ),
    );
    unawaited(
      Toast.navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: playlist,
            initialSongs: songs,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> remove() async {
      await tester.tap(find.byTooltip('更多').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除歌单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
    }

    await remove();
    expect(find.byType(PlaylistDetailPage), findsOneWidget);
    expect(find.textContaining('服务端拒绝'), findsOneWidget);
    api.unknown = true;
    await remove();
    expect(find.textContaining('请先刷新歌单'), findsOneWidget);
    expect(find.textContaining('操作失败'), findsNothing);
    expect(auth.playlists, isNotEmpty);
    api.unknown = false;
    api.deleteFails = false;
    await remove();
    expect(find.text('歌单列表'), findsOneWidget);
    expect(auth.playlists, isEmpty);
    final saved = await cache.read<List>(
      cacheKey,
      decode: (data) => data['playlists'] as List,
    );
    expect(saved!.data, isEmpty);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('我的歌单批量删除首项失败、末项成功，逐项统计并保留失败歌单', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(430, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = ThemeController();
    final api = _Api();
    final auth = AuthController(api, CacheService(store: NoDiskStore()))
      ..session = const LoginSession(userId: '7', token: 'test-token')
      ..playlists = [
        for (final id in ['12', '13'])
          PlaylistSummary(
            id: 'G$id',
            listId: id,
            title: '自建$id',
            sourceGlobalId: 'G$id',
            type: 0,
          ),
      ];
    final transfers = _Transfers();
    final downloads = DownloadController(transfers, api);
    final player = _Player(downloads);
    final local = LocalMusicController();
    addTearDown(() {
      local.dispose();
      player.dispose();
      downloads.dispose();
      transfers.dispose();
      auth.dispose();
      theme.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: Scaffold(
          body: LibraryPage(
            api: api,
            auth: auth,
            player: player,
            theme: theme,
            downloads: downloads,
            localMusic: local,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.text('自建12'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自建13'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('已删除 1 个歌单，另有 1 个未确认删除'), findsOneWidget);
    expect(find.text('自建12'), findsOneWidget);
    expect(find.text('自建13'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  for (final fail in [false, true]) {
    test('DL-01 取消后解析${fail ? "异常" : "成功"}，取消有独立计数且不重传', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _Api();
      final transfers = _Transfers();
      final downloads = DownloadController(transfers, api);
      addTearDown(transfers.dispose);
      addTearDown(downloads.dispose);
      await downloads.initialize();
      final result = downloads.enqueueBatch([
        songs.first,
        songs.first,
      ], AudioQuality.standard);
      await api.resolving.future;
      await downloads.cancelDownload(songs.first);
      if (fail) {
        api.resolve.completeError(StateError('已取消'));
      } else {
        api.resolve.complete();
      }
      final batch = await result;
      expect(batch.total, 2);
      expect(batch.skipped, 1);
      expect(batch.cancelled, 1);
      expect(batch.enqueued, 0);
      expect(batch.failed, 0);
      expect(transfers.started, isEmpty);
      expect(downloads.downloadEntries, isEmpty);
    });
  }

  testWidgets('整单下载无损时逐首选源，原 Hash 只返回标准音质时优先取高品资源', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        final query = request.url.queryParameters;
        final hash = query['hash'];
        http.Response json(Object data) => http.Response(
          jsonEncode(data),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
        switch (request.url.path) {
          case '/playlist/track/all':
            return json({
              'songs': [
                {'name': '有无损', 'hash': 'a'},
                {'name': '有高品', 'hash': 'b', 'fileid': 12},
                {'name': '仅标准', 'hash': 'c'},
              ],
            });
          case '/privilege/lite':
            return json([
              {
                'hash': hash,
                'relate_goods': [
                  if (hash == 'b') {'quality': '320', 'hash': 'hq'},
                ],
              },
            ]);
          case '/song/url':
            calls.add("$hash:${query['quality']}");
            final ext = hash == 'a' ? 'flac' : 'mp3';
            return json({
              'url': ['https://example.invalid/$hash.$ext'],
              'hash': hash,
              'br': hash == 'hq' ? 320000 : 128000,
            });
          default:
            throw StateError('意外请求 ${request.url}');
        }
      }),
    );
    final api = MusicApi(client);
    final tracks = await api.playlistSongs('list');
    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    final transfers = _Transfers();
    final downloads = DownloadController(transfers, api);
    final player = _Player(downloads, downloadQuality: AudioQuality.lossless);
    final theme = ThemeController();
    addTearDown(() {
      player.dispose();
      downloads.dispose();
      transfers.dispose();
      auth.dispose();
      theme.dispose();
      client.close();
    });
    await downloads.initialize();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: PlaylistDetailPage(
          api: api,
          auth: auth,
          player: player,
          playlist: const PlaylistSummary(id: 'list', title: '测试歌单'),
          initialSongs: tracks,
          readOnly: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.download_rounded).hitTestable());
    await tester.pumpAndSettle();
    expect(transfers.sources, {
      'a': (AudioQuality.lossless, 'https://example.invalid/a.flac'),
      'b': (AudioQuality.high, 'https://example.invalid/hq.mp3'),
      'c': (AudioQuality.standard, 'https://example.invalid/c.mp3'),
    });
    expect(calls, containsAllInOrder(['b:flac', 'hq:320']));
    expect(calls, isNot(contains('b:128')));
    expect(downloads.entryFor(tracks[1])?.song.id, '12');
    expect(find.text('已加入下载队列 3 首'), findsOneWidget);
    transfers.pending.completeError(StateError('结束模拟传输'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  for (final select in [false, true]) {
    final scenario = select ? '多选下载在后台完成入队' : '整单入队提示显示后切后台';
    Future<void> exercise(WidgetTester tester, {required bool fail}) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final lifecycle = tester.binding.handleAppLifecycleStateChanged;
      lifecycle(AppLifecycleState.resumed);
      final theme = ThemeController();
      final api = _Api();
      final auth = AuthController(api, CacheService());
      final transfers = _Transfers();
      final downloads = DownloadController(transfers, api);
      final player = _Player(downloads);
      addTearDown(() {
        player.dispose();
        downloads.dispose();
        transfers.dispose();
        auth.dispose();
        theme.dispose();
      });
      await downloads.initialize();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          home: PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: const PlaylistSummary(id: 'list', title: '测试歌单'),
            initialSongs: songs,
            readOnly: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final expected = select ? ['b'] : ['a', 'b'];
      Future<void> submit() async {
        if (select) {
          await tester.tap(find.byTooltip('批量选择'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('第二首').hitTestable());
          await tester.pumpAndSettle();
          await tester.tap(find.text('下载(1)'));
        } else {
          await tester.tap(find.byIcon(Icons.download_rounded).hitTestable());
        }
        await tester.pump();
      }

      await submit();
      expect(downloads.downloadEntries, hasLength(expected.length));
      expect(transfers.started, isEmpty);
      final message = find.textContaining('已加入下载队列');
      if (fail) {
        api.resolve.completeError(StateError('解析失败'));
        await tester.pumpAndSettle();
        expect(find.textContaining('失败 ${expected.length} 首'), findsOneWidget);
        expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
        expect(message, findsNothing);
        expect(transfers.started, isEmpty);
      } else {
        if (!select) {
          api.resolve.complete();
          await tester.pumpAndSettle();
          expect(find.text('已加入下载队列 2 首'), findsOneWidget);
        }
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
        if (select) api.resolve.complete();
        await tester.pump(const Duration(milliseconds: 300));
        expect(transfers.started, unorderedEquals(expected));
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        expect(message, findsNothing);
        await submit();
        await tester.pumpAndSettle();
        expect(find.textContaining('已跳过 ${expected.length} 首'), findsOneWidget);
        expect(transfers.started, unorderedEquals(expected));
        transfers.pending.completeError(StateError('结束模拟传输'));
      }
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(message, findsNothing);
    }

    testWidgets(
      'DL-01 $scenario，恢复后无旧提示且重复点击不重传',
      (tester) => exercise(tester, fail: false),
    );
    testWidgets(
      'DL-01 ${select ? "多选" : "整单"}全部解析失败显示错误提示',
      (tester) => exercise(tester, fail: true),
    );
  }
}
