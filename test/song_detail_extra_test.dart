import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/similar_songs_page.dart';
import 'package:kgka_music_hl/ui/pages/song_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

const _kugouId = '39612569';

/// 完整的酷狗歌曲：字段齐全，详情页不会再发 `/song/detail` 补取请求。
Song _kugouSong() => Song(
  id: _kugouId,
  title: '晴天',
  artist: '周杰伦',
  hash: 'HASH_QINGTIAN',
  albumAudioId: _kugouId,
  albumName: '叶惠美',
  releaseDate: DateTime(2003, 7, 31),
  duration: const Duration(minutes: 4, seconds: 29),
);

class _RecordingPlayer extends Fake implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );

  final played = <({Song song, List<Song>? queue})>[];
  Song? _currentSong;

  @override
  Song? get currentSong => _currentSong;

  @override
  bool get isPlaying => _currentSong != null;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}

  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
    bool Function()? isStillValid,
  }) async {
    played.add((song: song, queue: queue));
    _currentSong = song;
    playbackTrackNotifier.value = (key: song.hash, isPlaying: true);
  }
}

/// 歌曲信息页依赖的三个接口（收藏数 / 成绩单 / 相似推荐）的模拟后端。
MusicApi _detailApi({
  bool fail = false,
  List<String>? requests,
  List<Map<String, Object?>> recommend = const [],
}) {
  return MusicApi(
    ApiClient(
      client: MockClient((request) async {
        final path = request.url.path;
        requests?.add(path);
        if (path.endsWith('/favorite/count')) {
          if (fail) return _failure();
          expect(request.url.queryParameters['mixsongids'], _kugouId);
          return jsonResponse({
            'errcode': 0,
            'status': 1,
            'data': {
              'list': [
                {'mixsongid': 39612569, 'count': 49013219},
              ],
            },
          });
        }
        if (path.endsWith('/song/ranking')) {
          if (fail) return _failure();
          expect(request.url.queryParameters['album_audio_id'], _kugouId);
          return jsonResponse({
            'errcode': 0,
            'status': 1,
            'data': {
              'info': [
                {
                  'platform': 1,
                  'platform_name': '酷狗音乐',
                  'platform_logo': 'https://cdn.kugou.com/logo.png',
                  'last_time': '2026-12-27',
                  'ranking_num': 10,
                  'ranking_times': 6903,
                },
                {
                  'platform': 2,
                  'platform_name': 'QQ音乐',
                  'ranking_num': 3,
                  'ranking_times': 120,
                },
              ],
              'platform_num': 2,
              'platform_total': 17,
              'title1': '已上榜 2/17',
            },
          });
        }
        if (path.endsWith('/ai/recommend')) {
          if (fail) return _failure();
          expect(request.url.queryParameters['album_audio_id'], _kugouId);
          return jsonResponse({
            'status': 1,
            'error_code': 0,
            'data': {'song_list': recommend},
          });
        }
        return jsonResponse({
          'status': 0,
          'error_code': 404,
          'error_msg': '未预期的接口请求：$path',
        });
      }),
    ),
  );
}

http.Response _failure() =>
    jsonResponse({'status': 0, 'error_code': 20028, 'error_msg': '服务繁忙'});

const _recommendSongs = <Map<String, Object?>>[
  {
    'mixsongid': 106894223,
    'hash': 'HASH_AI_1',
    'songname': '倘若无我',
    'author_name': '封茗囧菌',
    'time_length': 243,
  },
  {
    'mixsongid': 106894224,
    'hash': 'HASH_AI_2',
    'songname': '第二首推荐',
    'author_name': '某歌手',
    'time_length': 180,
  },
];

void _useTallSurface(WidgetTester tester, {double height = 2400}) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = Size(900, height);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ThemeController();
  });

  group('SongDetailPage 扩展信息', () {
    testWidgets('展示收藏数、跨平台成绩单与相似歌曲入口', (tester) async {
      _useTallSurface(tester);
      final api = _detailApi();
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: SongDetailPage(
            song: _kugouSong(),
            api: api,
            auth: auth,
            player: player,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // 收藏数 49013219 → 4901.3 万
      expect(find.text('收藏数'), findsOneWidget);
      expect(find.text('4901.3 万'), findsOneWidget);

      // 成绩单区块：概览标题 + 各平台行
      expect(find.text('歌曲成绩单'), findsOneWidget);
      expect(find.text('已上榜 2/17'), findsOneWidget);
      expect(find.text('第 10 名 · 上榜 6903 次'), findsOneWidget);
      expect(find.text('最近上榜 2026-12-27'), findsOneWidget);
      expect(find.text('QQ音乐'), findsOneWidget);
      // 「酷狗音乐」既是音源信息也会出现在成绩单里
      expect(find.text('酷狗音乐'), findsNWidgets(2));
      // 没有 last_time 的平台行不渲染日期副行
      expect(find.text('最近上榜 null'), findsNothing);

      // 相似歌曲入口
      expect(find.text('相似歌曲'), findsOneWidget);
      expect(find.text('AI 相似推荐'), findsOneWidget);
    });

    testWidgets('点击相似歌曲入口打开 SimilarSongsPage', (tester) async {
      _useTallSurface(tester);
      final api = _detailApi(recommend: _recommendSongs);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: SongDetailPage(
            song: _kugouSong(),
            api: api,
            auth: auth,
            player: player,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('AI 相似推荐'));
      await tester.pumpAndSettle();

      expect(find.byType(SimilarSongsPage), findsOneWidget);
      expect(find.text('倘若无我'), findsOneWidget);
      expect(find.text('第二首推荐'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('扩展接口失败时仍渲染基本信息且不抛异常', (tester) async {
      _useTallSurface(tester);
      final requests = <String>[];
      final api = _detailApi(fail: true, requests: requests);

      await tester.pumpWidget(
        MaterialApp(
          home: SongDetailPage(song: _kugouSong(), api: api),
        ),
      );
      await tester.pumpAndSettle();

      // 两个接口都尝试过，但失败后不显示对应区块
      expect(
        requests.where((path) => path.endsWith('/favorite/count')),
        hasLength(1),
      );
      expect(
        requests.where((path) => path.endsWith('/song/ranking')),
        hasLength(1),
      );
      expect(find.text('收藏数'), findsNothing);
      expect(find.text('歌曲成绩单'), findsNothing);
      // 未传 player / auth 时不显示相似歌曲入口
      expect(find.text('AI 相似推荐'), findsNothing);
      // 基本信息照常展示
      expect(find.text('晴天'), findsWidgets);
      expect(find.text('叶惠美'), findsOneWidget);
      expect(find.text('2003-07-31'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('非酷狗与无数字 ID 的歌曲不请求扩展接口', (tester) async {
      _useTallSurface(tester);
      final requests = <String>[];
      final api = _detailApi(requests: requests);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      final songs = <Song>[
        const Song(
          id: '12345',
          title: '网易云歌曲',
          artist: '某歌手',
          hash: 'ne_12345',
          source: SongSource.netease,
        ),
        const Song(
          id: 'local-1',
          title: '本地歌曲',
          artist: '本地歌手',
          hash: '',
          source: SongSource.local,
        ),
        // 字段齐全，避免触发既有的 /song/detail 补取，专注验证扩展接口
        Song(
          id: 'HASH_FAKE_ID',
          title: '无数字 ID 的酷狗歌曲',
          artist: '某歌手',
          hash: 'HASH_FAKE',
          albumAudioId: 'HASH_FAKE_ID',
          albumName: '专辑',
          releaseDate: DateTime(2020, 1, 1),
          duration: const Duration(minutes: 3),
        ),
      ];

      for (final song in songs) {
        await tester.pumpWidget(
          MaterialApp(
            home: SongDetailPage(
              key: ValueKey(song.id),
              song: song,
              api: api,
              auth: auth,
              player: player,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text(song.title), findsWidgets);
        expect(find.text('收藏数'), findsNothing);
        expect(find.text('歌曲成绩单'), findsNothing);
        expect(find.text('AI 相似推荐'), findsNothing);
      }
      expect(requests, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('SimilarSongsPage', () {
    testWidgets('渲染推荐歌曲，点击行以整页为队列播放', (tester) async {
      _useTallSurface(tester, height: 1600);
      final api = _detailApi(recommend: _recommendSongs);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: SimilarSongsPage(
            api: api,
            auth: auth,
            player: player,
            song: _kugouSong(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // AppBar 标题 + 页面抬头
      expect(find.text('相似歌曲'), findsNWidgets(2));
      expect(find.text('倘若无我'), findsOneWidget);
      expect(find.text('封茗囧菌'), findsOneWidget);
      expect(find.text('第二首推荐'), findsOneWidget);
      expect(find.text('04:03'), findsOneWidget);
      expect(find.text('播放全部'), findsOneWidget);

      await tester.tap(find.text('倘若无我'));
      await tester.pump();

      expect(player.played, hasLength(1));
      expect(player.played.single.song.title, '倘若无我');
      expect(player.played.single.queue?.map((song) => song.title), [
        '倘若无我',
        '第二首推荐',
      ]);
      expect(player.currentSong?.title, '倘若无我');
      expect(tester.takeException(), isNull);
    });

    testWidgets('播放全部从第一首开始并带上整表队列', (tester) async {
      _useTallSurface(tester, height: 1600);
      final api = _detailApi(recommend: _recommendSongs);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: SimilarSongsPage(
            api: api,
            auth: auth,
            player: player,
            song: _kugouSong(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('播放全部'));
      await tester.pump();

      expect(player.played, hasLength(1));
      expect(player.played.single.song.title, '倘若无我');
      expect(player.played.single.queue, hasLength(2));
    });

    testWidgets('空列表显示空态', (tester) async {
      _useTallSurface(tester, height: 1600);
      final api = _detailApi(recommend: const []);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: SimilarSongsPage(
            api: api,
            auth: auth,
            player: player,
            song: _kugouSong(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('暂无相似歌曲'), findsOneWidget);
      expect(find.text('播放全部'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('失败显示可重试错误，重试成功后展示歌曲', (tester) async {
      _useTallSurface(tester, height: 1600);
      var fail = true;
      final api = MusicApi(
        ApiClient(
          client: MockClient((request) async {
            expect(request.url.path, endsWith('/ai/recommend'));
            if (fail) return _failure();
            return jsonResponse({
              'status': 1,
              'error_code': 0,
              'data': {'song_list': _recommendSongs},
            });
          }),
        ),
      );
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: SimilarSongsPage(
            api: api,
            auth: auth,
            player: player,
            song: _kugouSong(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('相似歌曲加载失败'), findsOneWidget);
      expect(find.text('相似歌曲暂时不可用'), findsOneWidget);
      expect(find.text('倘若无我'), findsNothing);

      fail = false;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(find.text('相似歌曲加载失败'), findsNothing);
      expect(find.text('倘若无我'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('非酷狗或无数字 ID 的歌曲直接空态且不发请求', (tester) async {
      _useTallSurface(tester, height: 1600);
      final requests = <String>[];
      final api = MusicApi(
        ApiClient(
          client: MockClient((request) async {
            requests.add(request.url.path);
            return jsonResponse({
              'status': 0,
              'error_code': 404,
              'error_msg': '不应发起请求',
            });
          }),
        ),
      );
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _RecordingPlayer();

      final songs = <Song>[
        const Song(
          id: '12345',
          title: '网易云歌曲',
          artist: '某歌手',
          hash: 'ne_12345',
          source: SongSource.netease,
        ),
        const Song(
          id: 'HASH_FAKE_ID',
          title: '无数字 ID 的酷狗歌曲',
          artist: '某歌手',
          hash: 'HASH_FAKE',
          albumAudioId: 'HASH_FAKE_ID',
        ),
      ];

      for (final song in songs) {
        await tester.pumpWidget(
          MaterialApp(
            home: SimilarSongsPage(
              key: ValueKey(song.id),
              api: api,
              auth: auth,
              player: player,
              song: song,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('这首歌暂不支持相似推荐'), findsOneWidget);
        expect(find.text('播放全部'), findsNothing);
      }
      expect(requests, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });
}
