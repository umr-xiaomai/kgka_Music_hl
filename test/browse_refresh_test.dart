import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/comment_models.dart';
import 'package:kgka_music_hl/services/kugou_comment_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/netease_comment_service.dart';
import 'package:kgka_music_hl/ui/pages/comment_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/pages/radio_page.dart';
import 'package:kgka_music_hl/ui/pages/rank_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/idle_player.dart';
import 'support/json_response.dart';
import 'support/no_disk_store.dart';

class _FakeRadioApi extends Fake implements MusicApi {
  bool shouldFail = true;
  int calls = 0;

  @override
  Future<List<FmStation>> fmRecommendedStations() async {
    calls++;
    if (shouldFail) {
      throw Exception('radio offline');
    }
    return const [
      FmStation(id: 'fm-1', name: '深夜电台', type: 1, description: '轻音乐'),
    ];
  }

  @override
  Future<List<FmClassGroup>> fmClassGroups() async {
    if (shouldFail) {
      throw Exception('radio offline');
    }
    return const [];
  }

  @override
  Future<Map<String, FmImage>> fmImages(List<String> ids) async => const {};
}

class _FakeRankApi extends Fake implements MusicApi {
  Completer<List<RankBoard>>? nextBoardsCompleter;
  bool failNextBoards = false;
  int boardCalls = 0;

  @override
  Future<List<RankBoard>> rankBoards() async {
    boardCalls++;
    if (nextBoardsCompleter != null) {
      final c = nextBoardsCompleter!;
      nextBoardsCompleter = null;
      return c.future;
    }
    if (failNextBoards) {
      throw Exception('refresh boom');
    }
    return const [
      RankBoard(id: 'b1', name: '飙升榜'),
      RankBoard(id: 'b2', name: '热歌榜'),
    ];
  }

  @override
  Future<RankSongPage> rankSongs(
    String rankId, {
    int page = 1,
    int pageSize = 100,
  }) async {
    return const RankSongPage(
      songs: [Song(id: '1', title: '榜一歌曲', artist: '歌手甲', hash: 'HASH1')],
      total: 1,
      rawItemCount: 1,
    );
  }
}

class _FakePlaylistDetailApi extends Fake implements MusicApi {
  int pageCalls = 0;

  @override
  Future<PlaylistSummary> playlistInfo(String id) async {
    throw Exception('offline');
  }

  @override
  Future<List<Song>> playlistSongs(
    String id, {
    int page = 1,
    int pageSize = 80,
    bool fetchAll = false,
    void Function(List<Song>)? onFirstBatch,
  }) async {
    throw Exception('offline');
  }

  @override
  Future<SongPage> playlistSongPage(
    String id, {
    int page = 1,
    int pageSize = 80,
  }) async {
    pageCalls++;
    throw Exception('offline page');
  }

  @override
  Future<List<PlaylistSummary>> similarPlaylists(String id) async => const [];
}

class _FakeCommentService implements MusicCommentService {
  final completers = <int, Completer<CommentPageData>>{};
  int calls = 0;

  @override
  List<CommentTab> get tabs => const [CommentTab(CommentKind.hot, '热门')];

  @override
  Future<CommentPageData> fetchComments({
    required CommentSubject subject,
    required CommentKind kind,
    required int page,
    required int pageSize,
  }) {
    calls++;
    final completer = Completer<CommentPageData>();
    completers[calls] = completer;
    return completer.future;
  }

  @override
  Future<List<CommentItem>> fetchReplies({
    required CommentSubject subject,
    required CommentItem comment,
    required int page,
    required int pageSize,
  }) async => const [];

  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    RadioPage.resetCacheForTest();
  });

  group('分页元数据、离线停翻、电台/榜单刷新与评论解析', () {
    test('CloudDriveResult 保留过滤前 rawItemCount', () async {
      final client = ApiClient(
        client: MockClient((_) async {
          return jsonResponse({
            'status': 1,
            'data': {
              'list_count': 60,
              'list': [
                {'name': '有效', 'hash': 'H1'},
                {'name': '脏数据', 'hash': ''},
              ],
            },
          });
        }),
      );
      addTearDown(client.close);

      final result = await MusicApi(client).cloudDrive(page: 1, pageSize: 2);
      expect(result.songs.length, 1);
      expect(result.itemCount, 2);
    });

    testWidgets('PlaylistDetailPage 离线缓存降级后不再滚动盲目请求分页', (tester) async {
      ThemeController();
      SharedPreferences.setMockInitialValues({
        'cache_playlist_p_offline': jsonEncode({
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'payload': {
            'complete': false,
            'songs': List.generate(
              20,
              (i) => Song(
                id: '$i',
                title: '曲$i',
                artist: '歌手',
                hash: 'H$i',
              ).toCache(),
            ),
          },
        }),
      });
      final cache = CacheService(store: NoDiskStore());

      final api = _FakePlaylistDetailApi();
      final auth = AuthController(api, cache);
      addTearDown(auth.dispose);
      final player = IdlePlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: const PlaylistSummary(
              id: 'p_offline',
              title: '离线歌单',
              songCount: 100,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 向下拖动到底部不应触发 playlistSongPage 分页请求
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -1500));
      await tester.pumpAndSettle();
      expect(api.pageCalls, 0);
    });

    testWidgets('RadioPage 不缓存失败 Future 且点击重试不抛未捕异常', (tester) async {
      ThemeController();
      final api = _FakeRadioApi();
      final player = IdlePlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RadioPage(api: api, player: player),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('暂时连接不上音乐服务'), findsOneWidget);

      // 重试仍失败时不抛未捕获异常
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 切离并重建页面且网络恢复后，应自动重新加载成功（未缓存旧失败 Future）
      api.shouldFail = false;
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RadioPage(api: api, player: player),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('深夜电台'), findsOneWidget);
    });

    testWidgets('RankPage 刷新时不闪白，失败时保留现有榜单与歌曲', (tester) async {
      ThemeController();
      final api = _FakeRankApi();
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = IdlePlayer();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RankPage(
              api: api,
              auth: auth,
              player: player,
              embedded: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('飙升榜'), findsWidgets);
      expect(find.text('榜一歌曲'), findsOneWidget);

      // 触发刷新且挂起，期间榜单与歌曲仍保持可见（不闪白）
      final pending = Completer<List<RankBoard>>();
      api.nextBoardsCompleter = pending;
      await tester.tap(find.byTooltip('刷新'));
      await tester.pump();
      expect(find.text('飙升榜'), findsWidgets);
      expect(find.text('榜一歌曲'), findsOneWidget);

      // 刷新失败后依然保留现有数据
      pending.completeError(Exception('network down'));
      await tester.pumpAndSettle();
      expect(find.text('飙升榜'), findsWidgets);
      expect(find.text('榜一歌曲'), findsOneWidget);
    });

    test('KugouCommentService 越界 HTML 数字实体不抛 RangeError', () async {
      final service = KugouCommentService(
        client: MockClient((_) async {
          return jsonResponse({
            'err_code': 0,
            'count': 1,
            'current_page': 1,
            'list': [
              {
                'id': 'c1',
                'content':
                    '正常&#65; 越界&#9999999; 十六进制&#x110000; 代理&#xD800; &amp;',
              },
            ],
          });
        }),
      );
      addTearDown(service.dispose);

      final page = await service.fetchComments(
        subject: CommentSubject.song(
          const Song(id: '1', title: 'S', artist: 'A', hash: 'H1'),
        ),
        kind: CommentKind.hot,
        page: 1,
        pageSize: 20,
      );
      expect(
        page.comments.single.content,
        '正常A 越界&#9999999; 十六进制&#x110000; 代理&#xD800; &',
      );
    });

    test('NeteaseCommentService 仅第一页空列表报错，尾页空列表正常返回', () async {
      final service = NeteaseCommentService(
        client: MockClient((_) async {
          return jsonResponse({'code': 200, 'total': 50, 'comments': const []});
        }),
      );
      addTearDown(service.dispose);
      const song = Song(
        id: '12345',
        title: 'S',
        artist: 'A',
        hash: 'ne_12345',
        source: SongSource.netease,
      );

      await expectLater(
        () => service.fetchComments(
          subject: CommentSubject.song(song),
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(isA<CommentException>()),
      );

      final tail = await service.fetchComments(
        subject: CommentSubject.song(song),
        kind: CommentKind.all,
        page: 3,
        pageSize: 20,
      );
      expect(tail.comments, isEmpty);
      expect(tail.total, 50);
    });

    testWidgets('CommentPage 快速刷新时旧响应不覆盖新响应', (tester) async {
      final service = _FakeCommentService();
      const song = Song(id: '1', title: 'S', artist: 'A', hash: 'H1');

      await tester.pumpWidget(
        MaterialApp(
          home: CommentPage(
            subject: CommentSubject.song(song),
            serviceOverride: service,
          ),
        ),
      );
      await tester.pump();
      expect(service.calls, 1);

      // 首次请求尚未返回时点击刷新发起第二次请求
      await tester.tap(find.byTooltip('刷新'));
      await tester.pump();
      expect(service.calls, 2);

      // 第二次请求先返回最新数据
      service.completers[2]!.complete(
        const CommentPageData(
          comments: [CommentItem(id: 'new', content: '最新评论内容')],
          total: 2,
          page: 1,
          pageSize: 20,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('最新评论内容'), findsOneWidget);

      // 第一次旧请求后返回：必须被请求序号丢弃，不能覆盖最新评论
      service.completers[1]!.complete(
        const CommentPageData(
          comments: [CommentItem(id: 'old', content: '陈旧评论内容')],
          total: 1,
          page: 1,
          pageSize: 20,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('最新评论内容'), findsOneWidget);
      expect(find.text('陈旧评论内容'), findsNothing);
    });
  });
}
