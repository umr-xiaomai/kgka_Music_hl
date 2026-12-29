import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/backend_comment_service.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/comment_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/comment_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/app_section.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

const _playlistSubject = CommentSubject.playlist(
  id: 'collection_3_2132029040_287_0',
  title: '学习歌单',
  subtitle: '酷乐推荐',
);

const _albumSubject = CommentSubject.album(
  id: 'al_123',
  title: '范特西',
  subtitle: '周杰伦',
);

MusicApi _apiWith(Future<http.Response> Function(http.Request) handler) {
  return MusicApi(ApiClient(client: MockClient(handler)));
}

/// 只实现评论接口的假后端，用于评论页与歌单详情页。
class _FakeCommentsApi extends Fake implements MusicApi {
  _FakeCommentsApi({
    this.playlistResponse = const MusicCommentResponse(
      count: 0,
      currentPage: 1,
      list: [],
    ),
    this.albumResponse = const MusicCommentResponse(
      count: 0,
      currentPage: 1,
      list: [],
    ),
  });

  final MusicCommentResponse playlistResponse;
  final MusicCommentResponse albumResponse;
  final playlistGids = <String>[];
  final albumIds = <String>[];

  @override
  Future<MusicCommentResponse> playlistComments(
    String gid, {
    int page = 1,
    int pageSize = 20,
  }) async {
    playlistGids.add(gid);
    return playlistResponse;
  }

  @override
  Future<MusicCommentResponse> albumComments(
    String albumId, {
    int page = 1,
    int pageSize = 20,
  }) async {
    albumIds.add(albumId);
    return albumResponse;
  }

  @override
  Future<List<Song>> albumSongs(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    return const [Song(id: 's1', title: '专辑曲目', artist: '周杰伦', hash: 'H1')];
  }

  @override
  Future<AlbumDetail> albumDetail(String id) async {
    return AlbumDetail(id: id, name: '范特西', authorName: '周杰伦');
  }

  @override
  Future<List<PlaylistSummary>> similarPlaylists(String id) async => const [];
}

/// 只提供歌单详情页需要的播放器能力，不接真实音频与下载队列。
class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );

  @override
  Song? get currentSong => null;

  @override
  String? get errorMessage => null;

  @override
  DownloadController? downloadController;

  @override
  AudioQuality get downloadQuality => AudioQuality.standard;

  @override
  int playRequestSerial = 0;

  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
    bool Function()? isStillValid,
  }) async {}

  @override
  Future<bool> replaceQueueIfMatches({
    required List<Song> expectedQueue,
    required List<Song> newQueue,
  }) async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('BackendCommentService', () {
    test('按歌单 gid 请求 /comment/playlist 并映射评论', () async {
      final requests = <Uri>[];
      final service = BackendCommentService(
        api: _apiWith((request) async {
          requests.add(request.url);
          return jsonResponse({
            'status': 1,
            'data': {
              'count': 42,
              'current_page': 2,
              'list': [
                {
                  'id': 987,
                  'content': '歌单评论 &amp; 正文',
                  'user_name': '听友甲',
                  'user_pic': 'https://imge.kugou.com/u.jpg',
                  'like': {'count': 12, 'likenum': 34},
                  'reply_num': 3,
                  'addtime': '2026-01-02 03:04:05',
                  'location': '广东',
                  'images': [
                    {'url': 'https://imge.kugou.com/c1.jpg'},
                    {'url': 'ftp://bad.example/c2.jpg'},
                    {'url': ''},
                  ],
                },
              ],
            },
          });
        }),
      );
      addTearDown(service.dispose);

      final data = await service.fetchComments(
        subject: _playlistSubject,
        kind: CommentKind.all,
        page: 2,
        pageSize: 20,
      );

      final request = requests.single;
      expect(request.path, endsWith('/comment/playlist'));
      expect(request.queryParameters['id'], _playlistSubject.id);
      expect(request.queryParameters['page'], '2');
      expect(request.queryParameters['pagesize'], '20');

      expect(data.total, 42);
      expect(data.page, 2);

      final comment = data.comments.single;
      expect(comment.id, '987');
      expect(comment.content, '歌单评论 & 正文');
      expect(comment.userName, '听友甲');
      expect(comment.avatar, endsWith('imge.kugou.com/u.jpg'));
      expect(comment.likedCount, 12);
      expect(comment.replyCount, 3);
      expect(comment.time, '2026-01-02 03:04:05');
      expect(comment.location, '广东');
      expect(comment.images, ['https://imge.kugou.com/c1.jpg']);
      // 后端没有楼层回复接口，不能留下 childrenId 让页面去拉回复。
      expect(comment.childrenId, isNull);
      expect(comment.canLoadMoreReplies, isFalse);
    });

    test('按专辑 id 请求 /comment/album 并映射评论', () async {
      final requests = <Uri>[];
      final service = BackendCommentService(
        api: _apiWith((request) async {
          requests.add(request.url);
          return jsonResponse({
            'status': 1,
            'data': {
              'count': 1,
              'current_page': 1,
              'list': [
                {
                  'id': 1,
                  'content': '专辑评论正文',
                  'user_name': '听友乙',
                  'like': {'likenum': 5},
                },
              ],
            },
          });
        }),
      );
      addTearDown(service.dispose);

      final data = await service.fetchComments(
        subject: _albumSubject,
        kind: CommentKind.all,
        page: 1,
        pageSize: 20,
      );

      final request = requests.single;
      expect(request.path, endsWith('/comment/album'));
      expect(request.queryParameters['id'], 'al_123');
      expect(request.queryParameters['page'], '1');
      expect(request.queryParameters['pagesize'], '20');

      expect(data.total, 1);
      final comment = data.comments.single;
      expect(comment.content, '专辑评论正文');
      expect(comment.userName, '听友乙');
      // like 只给 likenum 时也要显示点赞数。
      expect(comment.likedCount, 5);
      expect(comment.images, isEmpty);
      expect(comment.childrenId, isNull);
    });

    test('单页签、无楼层回复且 dispose 不关闭共享接口', () async {
      var calls = 0;
      final service = BackendCommentService(
        api: _apiWith((request) async {
          calls++;
          return jsonResponse({
            'status': 1,
            'data': {'count': 0, 'current_page': 1, 'list': const []},
          });
        }),
      );

      expect(service.tabs, hasLength(1));
      expect(service.tabs.single.kind, CommentKind.all);

      service.dispose();
      final data = await service.fetchComments(
        subject: _playlistSubject,
        kind: CommentKind.all,
        page: 1,
        pageSize: 20,
      );
      expect(data.comments, isEmpty);
      expect(data.total, 0);
      expect(calls, 1);

      expect(
        await service.fetchReplies(
          subject: _playlistSubject,
          comment: const CommentItem(id: '1', content: 'c'),
          page: 1,
          pageSize: 20,
        ),
        isEmpty,
      );
    });

    test('后端明确 0 条但没有 list 时按空评论返回', () async {
      final service = BackendCommentService(
        api: _apiWith((request) async {
          return jsonResponse({
            'status': 1,
            'data': {'count': 0},
          });
        }),
      );
      addTearDown(service.dispose);

      final data = await service.fetchComments(
        subject: _playlistSubject,
        kind: CommentKind.all,
        page: 1,
        pageSize: 20,
      );
      expect(data.comments, isEmpty);
      expect(data.total, 0);
    });

    test('结构非法（无 list 且不是 0 条）抛 CommentException', () async {
      final service = BackendCommentService(
        api: _apiWith((request) async {
          return jsonResponse({
            'status': 1,
            'data': {'count': 7},
          });
        }),
      );
      addTearDown(service.dispose);

      await expectLater(
        () => service.fetchComments(
          subject: _playlistSubject,
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(
          isA<CommentException>().having(
            (error) => error.message,
            'message',
            '评论列表格式异常',
          ),
        ),
      );
    });

    test('后端返回 status=0 抛 CommentException', () async {
      final service = BackendCommentService(
        api: _apiWith((request) async {
          return jsonResponse({'status': 0, 'error_code': 40001});
        }),
      );
      addTearDown(service.dispose);

      await expectLater(
        () => service.fetchComments(
          subject: _albumSubject,
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(
          isA<CommentException>().having(
            (error) => error.message,
            'message',
            '专辑评论暂时不可用',
          ),
        ),
      );
    });

    test('HTTP 异常抛 CommentException', () async {
      final service = BackendCommentService(
        api: _apiWith((request) async => http.Response('not found', 404)),
      );
      addTearDown(service.dispose);

      await expectLater(
        () => service.fetchComments(
          subject: _playlistSubject,
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(
          isA<CommentException>().having(
            (error) => error.message,
            'message',
            '请求失败（HTTP 404）',
          ),
        ),
      );
    });

    test('网络异常抛 CommentException', () async {
      final service = BackendCommentService(
        api: _apiWith((request) async {
          throw http.ClientException('connection reset', request.url);
        }),
      );
      addTearDown(service.dispose);

      await expectLater(
        () => service.fetchComments(
          subject: _playlistSubject,
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(
          isA<CommentException>().having(
            (error) => error.message,
            'message',
            startsWith('网络请求失败'),
          ),
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('歌单 / 专辑 id 为空时不发请求直接报错', () async {
      final service = BackendCommentService(
        api: _apiWith((request) async {
          fail('id 为空时不应该发请求');
        }),
      );
      addTearDown(service.dispose);

      await expectLater(
        () => service.fetchComments(
          subject: const CommentSubject.playlist(id: '  ', title: '空歌单'),
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(isA<CommentException>()),
      );
      await expectLater(
        () => service.fetchComments(
          subject: const CommentSubject.album(id: '', title: '空专辑'),
          kind: CommentKind.all,
          page: 1,
          pageSize: 20,
        ),
        throwsA(isA<CommentException>()),
      );
    });
  });

  group('CommentPage 歌单 / 专辑评论', () {
    testWidgets('渲染评论内容与总数，单页签不显示分段控件', (tester) async {
      final api = _FakeCommentsApi(
        playlistResponse: const MusicCommentResponse(
          count: 42,
          currentPage: 1,
          list: [
            MusicCommentItem(
              id: 1,
              content: '歌单评论正文',
              userName: '听友甲',
              addtime: '2026-01-02 03:04:05',
              like: CommentLikeInfo(count: 7),
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: CommentPage(subject: _playlistSubject, api: api),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('歌单评论正文'), findsOneWidget);
      expect(find.text('听友甲'), findsOneWidget);
      expect(find.text('共 42 条评论'), findsOneWidget);
      expect(find.text('酷乐推荐'), findsOneWidget);
      expect(find.text('学习歌单'), findsOneWidget);
      expect(find.byType(AppSegmentedControl<int>), findsNothing);
      expect(api.playlistGids, [_playlistSubject.id]);
      expect(api.albumIds, isEmpty);
    });

    testWidgets('专辑没有评论时显示空态', (tester) async {
      final api = _FakeCommentsApi();

      await tester.pumpWidget(
        MaterialApp(
          home: CommentPage(subject: _albumSubject, api: api),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('还没有评论'), findsOneWidget);
      expect(find.byType(AppSegmentedControl<int>), findsNothing);
      expect(api.albumIds, ['al_123']);
    });

    testWidgets('加载失败时给出可重试错误', (tester) async {
      var calls = 0;
      final api = _FailingCommentsApi(() => calls++);

      await tester.pumpWidget(
        MaterialApp(
          home: CommentPage(subject: _playlistSubject, api: api),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('全部评论加载失败，点击重试'), findsOneWidget);
      expect(find.text('还没有评论'), findsNothing);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(calls, 2);
    });
  });

  group('歌单 / 专辑详情的评论入口', () {
    testWidgets('歌单详情页点击评论入口进入歌单评论页', (tester) async {
      ThemeController();
      final api = _FakeCommentsApi(
        playlistResponse: const MusicCommentResponse(
          count: 1,
          currentPage: 1,
          list: [MusicCommentItem(id: 1, content: '来自歌单详情的评论', userName: '听友')],
        ),
      );
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _Player();
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: const PlaylistSummary(
              id: 'collection_3_2132029040_287_0',
              title: '学习歌单',
              sourceGlobalId: 'collection_3_2132029040_287_0',
              creatorName: '酷乐推荐',
            ),
            initialSongs: [
              const Song(id: 's1', title: '歌名', artist: '歌手', hash: 'H1'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('评论'), findsOneWidget);

      await tester.tap(find.byTooltip('评论'));
      await tester.pumpAndSettle();

      expect(find.text('来自歌单详情的评论'), findsOneWidget);
      expect(find.text('听友'), findsOneWidget);
      expect(api.playlistGids, ['collection_3_2132029040_287_0']);
    });

    testWidgets('收藏专辑详情页按专辑 id 请求专辑评论', (tester) async {
      ThemeController();
      final api = _FakeCommentsApi(
        albumResponse: const MusicCommentResponse(
          count: 1,
          currentPage: 1,
          list: [MusicCommentItem(id: 2, content: '来自专辑详情的评论')],
        ),
      );
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _Player();
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: const PlaylistSummary(
              id: 'list_for_album',
              title: '范特西',
              musiclibId: 'al_123',
              creatorName: '周杰伦',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('评论'), findsOneWidget);

      await tester.tap(find.byTooltip('评论'));
      await tester.pumpAndSettle();

      expect(find.text('来自专辑详情的评论'), findsOneWidget);
      expect(api.albumIds, ['al_123']);
      expect(api.playlistGids, isEmpty);
    });

    testWidgets('没有歌单来源 id 时不显示评论入口', (tester) async {
      ThemeController();
      final api = _FakeCommentsApi();
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final player = _Player();
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: const PlaylistSummary(id: 'local_list', title: '本地歌单'),
            initialSongs: [
              const Song(id: 's1', title: '歌名', artist: '歌手', hash: 'H1'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('评论'), findsNothing);
    });
  });
}

class _FailingCommentsApi extends Fake implements MusicApi {
  _FailingCommentsApi(this.onCall);

  final void Function() onCall;

  @override
  Future<MusicCommentResponse> playlistComments(
    String gid, {
    int page = 1,
    int pageSize = 20,
  }) async {
    onCall();
    throw CommentException('歌单评论暂时不可用');
  }
}
