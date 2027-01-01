import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/library_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/silent_audio_player.dart';

const _ok = {'status': 1};
const _denied = {'status': 0, 'msg': '删除被拒'};
const _innerDenied = {'status': 1, 'data': _denied};

class _IsolatedDownloads extends DownloadService {
  _IsolatedDownloads(this.directory);
  final Directory directory;

  @override
  Future<Directory> downloadDir() async => directory;

  @override
  Future<Directory> playCacheDir() async => directory;

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: <Song>[], partial: false);
}

class _DownloadMusicApi extends MusicApi {
  _DownloadMusicApi(super.client, this.port);

  final int port;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(
    url: 'http://127.0.0.1:$port/download-audio.mp3',
    hash: song.hash,
    actualBr: 320,
    actualFormat: 'mp3',
  );

  @override
  Future<Song?> songDetail(Song song) async => null;

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [
    LyricLine(time: Duration.zero, text: '重下歌词'),
  ];
}

class _ObservedDownloads extends DownloadController {
  _ObservedDownloads(super.service, super.api);

  var enqueueCalls = 0;

  @override
  Future<BatchDownloadResult> enqueueBatch(
    List<Song> songs,
    AudioQuality quality,
  ) async {
    enqueueCalls++;
    return BatchDownloadResult(enqueued: songs.length, skipped: 0, failed: 0);
  }
}

// 让真实的第一份详情文件删完后暂缓返回，控制切号发生在两次清理之间。
class _DetailStore extends FileCacheStore {
  _DetailStore({required super.directory});

  Completer<void>? pause;
  bool removedFirst = false;
  Completer<void>? writePause;
  final writeStarted = Completer<void>();
  bool failPausedWrite = false;

  @override
  Future<bool> writeString(
    String key,
    String value, {
    bool flush = false,
  }) async {
    if ((key == 'cache_user_playlists_7' ||
            key == 'cache_user_playlists_default') &&
        writePause != null) {
      final paused = writePause!;
      writePause = null;
      // 同一个键由 FileCacheStore 串行写入，只暂缓向调用方返回结果。
      final write = failPausedWrite
          ? Future.value(false)
          : super.writeString(key, value, flush: flush);
      writeStarted.complete();
      await paused.future;
      return write;
    }
    return super.writeString(key, value, flush: flush);
  }

  @override
  Future<void> remove(String key) async {
    await super.remove(key);
    if (key == 'cache_playlist_7_G10' && pause != null) {
      removedFirst = true;
      await pause!.future;
    }
  }
}

// 切号或退页后界面已经没有进度条，仍要等原请求和缓存处理结束再检查。
class _ObservedAuth extends AuthController {
  _ObservedAuth(super.api, super.cacheService);

  int completed = 0;
  int songRemovalsCompleted = 0;
  final songRemovalGenerations = <int?>[];
  final songAdditionGenerations = <int?>[];

  @override
  Future<PlaylistWriteResult> addSongToPlaylist(
    PlaylistSummary playlist,
    Song song, {
    int? expectedAccountGeneration,
  }) {
    songAdditionGenerations.add(expectedAccountGeneration);
    return super.addSongToPlaylist(
      playlist,
      song,
      expectedAccountGeneration: expectedAccountGeneration,
    );
  }

  @override
  Future<PlaylistSongRemovalReceipt> removeSongFromPlaylistWithReceipt(
    PlaylistSummary playlist,
    Song song, {
    int? expectedAccountGeneration,
  }) {
    songRemovalGenerations.add(expectedAccountGeneration);
    return super
        .removeSongFromPlaylistWithReceipt(
          playlist,
          song,
          expectedAccountGeneration: expectedAccountGeneration,
        )
        .whenComplete(() => songRemovalsCompleted++);
  }

  @override
  deleteOrUncollectPlaylist(PlaylistSummary playlist) =>
      super.deleteOrUncollectPlaylist(playlist).whenComplete(() => completed++);
}

Future<void> _reply(HttpResponse response, Object? body) async {
  if (body == null) {
    final socket = await response.detachSocket(writeHeaders: false);
    socket.destroy();
    return;
  }
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(body));
  await response.close();
}

Directory _createIsolatedDirectory(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _ObservedAuth auth;
  late MusicApi api;
  late _DetailStore disk;
  late SharedPreferences prefs;
  late List<String> posts;
  late List<HttpResponse> pending;
  late List<String> trackPosts;
  late List<HttpResponse> trackPending;
  late List<String> addPosts;
  late List<String> reads;
  late List<String> ids;
  late int songCount;
  late bool collected;
  HttpResponse? refresh;
  late bool holdRefresh;

  Object summaries(String who) => {
    'info': [
      for (final id in ids)
        {
          'name': '$who 歌单$id',
          'list_create_gid': 'G$id',
          'listid': id,
          'type': collected ? 1 : 0,
          'count': songCount,
        },
    ],
  };

  setUp(() async {
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prior);
    SharedPreferences.setMockInitialValues({
      'settings.auto_claim_vip_enabled': false,
      'settings.download_save_lyrics_file': true,
    });
    prefs = await SharedPreferences.getInstance();
    final dir = _createIsolatedDirectory('ka-delete-');
    disk = _DetailStore(directory: dir);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('http://127.0.0.1:${server.port}');
    ids = ['10'];
    songCount = 1;
    collected = holdRefresh = false;
    refresh = null;
    posts = [];
    pending = [];
    trackPosts = [];
    trackPending = [];
    addPosts = [];
    reads = [];
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response..persistentConnection = false;
      if (request.method == 'GET' &&
          request.uri.path == '/download-audio.mp3') {
        final bytes = await File('test/fixtures/lyrics.mp3').readAsBytes();
        response.headers.contentType = ContentType('audio', 'mpeg');
        response.contentLength = bytes.length;
        response.add(bytes);
        await response.close();
        return;
      }
      final who = request.headers.value('X-Kg-Session-Id')!;
      switch ('${request.method} ${request.uri.path}') {
        case 'POST /playlist/del':
          posts.add('$who/${request.uri.queryParameters["listid"]}');
          pending.add(response);
        case 'POST /playlist/tracks/del':
          trackPosts.add(
            '$who/${request.uri.queryParameters["listid"]}/${request.uri.queryParameters["fileids"]}',
          );
          trackPending.add(response);
        case 'POST /playlist/tracks/add':
          final add = jsonDecode(body);
          addPosts.add('$who/${add["listId"]}/${add["songs"].single["hash"]}');
          await _reply(response, _ok);
        case 'GET /user/playlist':
          reads.add(who);
          if (holdRefresh) {
            refresh = response;
          } else {
            await _reply(response, summaries(who));
          }
        case 'GET /playlist/similar':
          await _reply(response, {
            'data': {
              'data': [
                {
                  'collection_list': [
                    {'global_collection_id': 'other', 'collection_name': '相似项'},
                  ],
                },
              ],
            },
          });
        case 'GET /register/dev':
          await _reply(response, true);
        case 'GET /user/detail':
        case 'GET /user/vip/detail':
          await _reply(response, {});
        default:
          fail('意外请求 ${request.uri}');
      }
    });
    const user = LoginSession(userId: '7', token: 'A');
    final client = ApiClient();
    addTearDown(client.close);
    api = _DownloadMusicApi(client, server.port)..setSession(user);
    auth = _ObservedAuth(api, CacheService(store: disk))
      ..session = user
      ..isRestoring = false;
    addTearDown(auth.dispose);
  });

  Iterable<String> detailKeys(String id) => [
    for (final key in ['G$id', id])
      for (final suffix in ['', '_full'])
        'cache_playlist_${auth.cacheUserId}_$key$suffix',
  ];

  Future<void> seedDetails([
    List<Song> songs = const [
      Song(id: '53', hash: 'h', title: '缓存曲目', artist: '歌手'),
    ],
  ]) async {
    for (final p in auth.playlists) {
      for (final key in detailKeys(p.listId!)) {
        await auth.playlistCache.write(key, {
          'complete': true,
          'info': p.toCache(),
          'songs': [for (final song in songs) song.toCache()],
        });
      }
    }
  }

  Future<void> checkLibrary(
    WidgetTester tester,
    List<String> kept, {
    String who = 'A',
  }) async {
    final expected = [for (final id in kept) '$who 歌单$id'];
    expect(auth.playlists.map((p) => p.title), expected);
    await tester.runAsync(() async {
      final uid = who == 'A' ? '7' : '8';
      await prefs.reload();
      expect(prefs.containsKey('ka_music_cached_playlists_$uid'), isFalse);
      final file = jsonDecode(
        (await disk.readString('cache_user_playlists_$uid'))!,
      );
      expect([
        for (final p in file['payload']['playlists']) p['title'],
      ], expected);
      for (final id in ids) {
        for (final key in detailKeys(id)) {
          final raw = await disk.readString(key);
          expect(
            raw,
            kept.contains(id) ? contains('$who 歌单$id') : isNull,
            reason: key,
          );
        }
      }
    });
  }

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      expect(await auth.refreshLibrary(), isNull);
      await seedDetails();
      reads.clear();
    });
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
          body: LibraryPage(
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

  Future<void> until(WidgetTester tester, bool Function() done) async {
    final timer = Stopwatch()..start();
    while (!done()) {
      if (timer.elapsed > const Duration(seconds: 5)) {
        fail('等待超时，删除 $posts，刷新 $reads');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Future<void> waitUntil(bool Function() done) async {
    final timer = Stopwatch()..start();
    while (!done()) {
      if (timer.elapsed > const Duration(seconds: 5)) fail('等待回环请求超时');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  bool shows(String text) => find.textContaining(text).evaluate().isNotEmpty;
  Future<void> dismiss(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  }

  Future<void> startBatch(WidgetTester tester) async {
    await tester.longPress(find.text('A 歌单10'));
    await tester.pumpAndSettle();
    for (final id in ids.skip(1)) {
      await tester.tap(find.text('A 歌单$id'));
      await tester.pumpAndSettle();
    }
    expect(find.text('已选中 ${ids.length} 项'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await until(tester, () => pending.isNotEmpty);
    expect(find.text('删除中'), findsOneWidget);
  }

  Future<void> pull(WidgetTester tester) async {
    holdRefresh = true;
    await tester.drag(
      find.byType(CustomScrollView).first,
      const Offset(0, 450),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await until(tester, () => refresh != null);
  }

  Future<void> finishRefresh(WidgetTester tester, {bool denied = false}) async {
    await tester.runAsync(
      () => _reply(refresh!, denied ? _denied : summaries('A')),
    );
    await until(tester, () => !auth.isLoading);
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> respond(WidgetTester tester, Object? body) async {
    await until(tester, () => pending.isNotEmpty);
    final count = auth.completed;
    await tester.runAsync(() => _reply(pending.removeAt(0), body));
    await until(tester, () => auth.completed > count);
  }

  for (final order in ['不刷新', '刷新先结束', '删除先结束']) {
    testWidgets('我的，$order，明确拒绝只显示已删除 0 个，保留原项可重试', (tester) async {
      await open(tester);
      await startBatch(tester);
      if (order != '不刷新') await pull(tester);
      if (order == '刷新先结束') await finishRefresh(tester);
      await respond(tester, _innerDenied);
      await until(tester, () => shows('已删除'));
      if (order == '删除先结束') await finishRefresh(tester);
      expect(posts, ['A/10']);
      expect(reads, order == '不刷新' ? isEmpty : ['A']);
      await checkLibrary(tester, ['10']);
      expect(find.text('A 歌单10'), findsOneWidget);
      expect(find.textContaining('已选中'), findsNothing);
      expect(
        tester.widget<Text>(find.textContaining('已删除')).data,
        startsWith('已删除 0 个歌单'),
      );
      await dismiss(tester);
      await startBatch(tester);
      await respond(tester, _ok);
      await until(tester, () => shows('已删除 1 个歌单'));
      expect(posts, ['A/10', 'A/10']);
      await checkLibrary(tester, []);
      expect(find.text('A 歌单10'), findsNothing);
      await dismiss(tester);
    });
  }

  testWidgets('批量逐项区分外层拒绝、断流和确认，不重复提交', (tester) async {
    ids = ['10', '20', '30'];
    await open(tester);
    await startBatch(tester);
    await pull(tester);
    await finishRefresh(tester);
    await respond(tester, {'status': 0, 'data': _ok});
    await respond(tester, null);
    await respond(tester, _ok);
    await until(tester, () => shows('已删除'));
    expect(posts, ['A/10', 'A/20', 'A/30']);
    expect(reads, ['A']);
    await checkLibrary(tester, ['10', '20']);
    expect(find.text('A 歌单10'), findsOneWidget);
    expect(find.text('A 歌单20'), findsOneWidget);
    expect(find.text('A 歌单30'), findsNothing);
    expect(find.textContaining('已删除 1 个歌单'), findsOneWidget);
    expect(find.textContaining('1 个删除失败'), findsOneWidget);
    expect(find.textContaining('1 个未确认删除'), findsOneWidget);
    expect(find.textContaining('刷新核对'), findsOneWidget);
    await dismiss(tester);
  });

  for (final failedRead in [false, true]) {
    testWidgets('最后一项确认成功，${failedRead ? "另一次刷新被拒" : "旧列表迟到"}不影响成功数或缓存摘要', (
      tester,
    ) async {
      await open(tester);
      await startBatch(tester);
      await pull(tester);
      if (failedRead) await finishRefresh(tester, denied: true);
      await respond(tester, _ok);
      await until(tester, () => shows('已删除'));
      if (!failedRead) await finishRefresh(tester);
      await checkLibrary(tester, []);
      expect(posts, ['A/10']);
      expect(reads, ['A']);
      expect(find.text('A 歌单10'), findsNothing);
      expect(find.text('已删除 1 个歌单'), findsOneWidget);
      if (failedRead) expect(find.textContaining('歌单刷新失败'), findsOneWidget);
      await dismiss(tester);
    });
  }

  Future<void> openDetail(WidgetTester tester) async {
    await open(tester);
    await tester.tap(find.text('A 歌单10'));
    await until(tester, () => shows('缓存曲目') && shows('相似歌单'));
    await tester.pumpAndSettle();
  }

  Future<void> askDetail(WidgetTester tester) async {
    if (collected) {
      await tester.tap(find.byTooltip('取消收藏歌单'));
    } else {
      await tester.tap(find.byTooltip('更多').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除歌单'));
    }
    await tester.pumpAndSettle();
  }

  Future<void> confirmDetail(WidgetTester tester) async {
    await tester.tap(find.text('确定'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await until(tester, () => pending.isNotEmpty);
  }

  for (final collect in [false, true]) {
    testWidgets('详情${collect ? "取消收藏" : "删除"}与刷新交错，拒绝、断流留页，确认后仅返回列表', (
      tester,
    ) async {
      collected = collect;
      await openDetail(tester);
      for (final reply in [_innerDenied, null]) {
        await askDetail(tester);
        await confirmDetail(tester);
        // 详情页自己不允许在写入期间下拉，另一次资料库刷新共用同一控制器。
        await tester.runAsync(auth.refreshLibrary);
        await respond(tester, reply);
        await until(
          tester,
          () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await checkLibrary(tester, ['10']);
        expect(find.byType(PlaylistDetailPage), findsOneWidget);
        expect(
          find.textContaining(reply == null ? '请先刷新歌单' : '删除被拒'),
          findsOneWidget,
        );
        expect(find.text('操作完成'), findsNothing);
        await dismiss(tester);
      }
      await askDetail(tester);
      await confirmDetail(tester);
      holdRefresh = true;
      final attempt = auth.refreshLibrary();
      await until(tester, () => refresh != null);
      await finishRefresh(tester, denied: true);
      expect(await attempt, LibraryRefreshIssue.playlists);
      await respond(tester, _ok);
      await until(
        tester,
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();
      expect(find.byType(PlaylistDetailPage), findsNothing);
      expect(find.byType(LibraryPage), findsOneWidget);
      expect(Toast.navigatorKey.currentState!.canPop(), isFalse);
      expect(find.text('我的'), findsOneWidget);
      expect(find.text('操作完成'), findsOneWidget);
      expect(find.text('A 歌单10'), findsNothing);
      expect(posts, ['A/10', 'A/10', 'A/10']);
      expect(reads, ['A', 'A', 'A']);
      await checkLibrary(tester, []);
      await dismiss(tester);
    });
  }

  testWidgets('详情删除后先返回我的并下拉刷新，迟到的成功回执更新可见列表', (tester) async {
    await openDetail(tester);
    await askDetail(tester);
    await confirmDetail(tester);
    await tester.binding.handlePopRoute();
    await until(
      tester,
      () => find.byType(PlaylistDetailPage).evaluate().isEmpty,
    );
    await pull(tester);
    await finishRefresh(tester);
    await tester.pumpAndSettle();
    expect(find.text('A 歌单10'), findsOneWidget);
    await respond(tester, _ok);
    await tester.pumpAndSettle();
    expect(posts, ['A/10']);
    expect(reads, ['A']);
    await checkLibrary(tester, []);
    expect(find.text('A 歌单10'), findsNothing);
    expect(find.text('操作完成'), findsNothing);
    expect(find.text('我的'), findsOneWidget);
  });

  Future<void> switchUser(WidgetTester tester) async {
    await tester.runAsync(() async {
      await auth.loginWithSession(
        const LoginSession(userId: '8', token: 'B', t1: 't1'),
      );
      expect(auth.session!.userId, '8');
      await seedDetails();
    });
    await tester.pump();
  }

  testWidgets('详情页切号后收藏、整单下载、播放和复制入口均拦停', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = _createIsolatedDirectory('ka-stale-detail-');
    final service = _IsolatedDownloads(dir);
    addTearDown(service.dispose);
    final staleDownloads = _ObservedDownloads(service, api);
    addTearDown(staleDownloads.dispose);
    final player = PlayerController(
      api,
      MusicAudioHandler(player: SilentAudioPlayer()),
    )..downloadController = staleDownloads;
    addTearDown(player.dispose);
    const staleFirst = Song(
      id: 'stale-53',
      hash: 'stale-h',
      title: '旧曲一',
      artist: '歌手',
    );
    const staleSecond = Song(
      id: 'stale-54',
      hash: 'stale-h2',
      title: '旧曲二',
      artist: '歌手',
    );
    const external = PlaylistSummary(
      id: 'foreign',
      title: '外部歌单',
      songCount: 2,
      sourceGlobalId: 'foreign-source',
      type: 1,
    );
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: PlaylistDetailPage(
          api: api,
          auth: auth,
          player: player,
          playlist: external,
          initialSongs: const [staleFirst, staleSecond],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final requestSerial = player.playRequestSerial;
    await switchUser(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('收藏歌单'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.download_rounded).hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('2首歌曲'));
    await tester.pumpAndSettle();

    final writes = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') writes.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byIcon(Icons.share_rounded).hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制歌单到剪贴板'));
    await tester.pumpAndSettle();

    expect(posts, isEmpty);
    expect(staleDownloads.enqueueCalls, 0);
    expect(player.playRequestSerial, requestSerial);
    expect(writes, isEmpty);
  });

  testWidgets('批量首项等待中切号，不发下一项，不向新账号显示结果或清除同编号缓存', (tester) async {
    ids = ['10', '20'];
    await open(tester);
    await startBatch(tester);
    await switchUser(tester);
    await respond(tester, _ok);
    await until(tester, () => !shows('删除中'));
    await tester.pumpAndSettle();
    expect(posts, ['A/10']);
    await checkLibrary(tester, ids, who: 'B');
    expect(find.text('B 歌单10'), findsOneWidget);
    expect(find.textContaining('已删除'), findsNothing);
    expect(find.textContaining('已选中'), findsNothing);
  });

  testWidgets('首项已确认，清理详情期间切号，停止剩余删除并保留新账号的同编号缓存', (tester) async {
    ids = ['10', '20'];
    await open(tester);
    await startBatch(tester);
    final resume = disk.pause = Completer<void>();
    try {
      await tester.runAsync(() => _reply(pending.removeAt(0), _ok));
      await until(tester, () => disk.removedFirst);
      await switchUser(tester);
    } finally {
      resume.complete();
    }
    await until(tester, () => auth.completed == 1);
    await tester.pumpAndSettle();
    expect(posts, ['A/10']);
    await checkLibrary(tester, ids, who: 'B');
    expect(find.text('B 歌单10'), findsOneWidget);
    expect(find.textContaining('已删除'), findsNothing);
    expect(find.textContaining('已选中'), findsNothing);
  });

  testWidgets('确认弹窗内切号，旧详情的确定不能删除新账号同编号歌单', (tester) async {
    await openDetail(tester);
    await askDetail(tester);
    await switchUser(tester);
    await tester.tap(find.text('确定'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // 等待旧确认处理完。若发出了请求，放行以便核对实际接收账号。
    if (auth.isLoading) await respond(tester, _ok);
    await until(tester, () => !auth.isLoading);
    await tester.pumpAndSettle();
    expect(posts, isEmpty);
    await checkLibrary(tester, ids, who: 'B');
    expect(find.byType(PlaylistDetailPage), findsOneWidget);
    expect(find.text('操作完成'), findsNothing);
  });

  testWidgets('详情取消收藏等待中切号，旧回执不退页、不发提示、不清新缓存', (tester) async {
    collected = true;
    await openDetail(tester);
    await askDetail(tester);
    await confirmDetail(tester);
    await switchUser(tester);
    await respond(tester, _ok);
    await until(
      tester,
      () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await tester.pumpAndSettle();
    expect(posts, ['A/10']);
    await checkLibrary(tester, ids, who: 'B');
    expect(find.byType(PlaylistDetailPage), findsOneWidget);
    expect(find.text('操作完成'), findsNothing);
  });

  Future<void> whileSavingDeletion(
    Future<void> Function() action, {
    PlaylistRemoval expected = PlaylistRemoval.confirmed,
  }) async {
    expect(await auth.refreshLibrary(), isNull);
    final release = disk.writePause = Completer<void>();
    final deleting = auth.deleteOrUncollectPlaylist(
      auth.playlists.singleWhere((p) => p.listId == '10'),
    );
    try {
      await waitUntil(() => pending.isNotEmpty);
      await _reply(pending.removeAt(0), _ok);
      await disk.writeStarted.future.timeout(const Duration(seconds: 5));
      expect(auth.playlists.map((p) => p.listId), isNot(contains('10')));
      await action();
    } finally {
      release.complete();
    }
    expect((await deleting).outcome, expected);
    expect(posts, ['A/10']);
  }

  test('删除已确认而缓存写入未返回时，下拉空结果不能从旧镜像复活已删歌单', () async {
    await prefs.setString(
      'ka_music_cached_playlists_7',
      jsonEncode([
        const PlaylistSummary(
          id: 'G10',
          listId: '10',
          title: 'A 歌单10',
        ).toCache(),
      ]),
    );
    late Future<LibraryRefreshIssue?> refreshing;
    await whileSavingDeletion(() async {
      ids = [];
      refreshing = auth.refreshLibrary();
      await waitUntil(
        () => prefs.getInt('ka_music_playlist_empty_count_7') == 1,
      );
      expect(auth.playlists, isEmpty);
    });

    expect(await refreshing, isNull);
    await prefs.reload();
    expect(auth.playlists, isEmpty);
    expect(prefs.containsKey('ka_music_cached_playlists_7'), isFalse);
    final main = await disk.readString('cache_user_playlists_7');
    expect(
      main == null ? const [] : jsonDecode(main)['payload']['playlists'],
      isEmpty,
    );
  });

  test('已确认删除后下拉失败且文件写入失败，从偏好缓存只恢复未删项', () async {
    ids = ['10', '20'];
    disk.failPausedWrite = true;
    await whileSavingDeletion(() async {
      await disk.remove('cache_user_playlists_7');
      holdRefresh = true;
      final refreshing = auth.refreshLibrary();
      await waitUntil(() => refresh != null);
      await _reply(refresh!, _denied);
      expect(await refreshing, LibraryRefreshIssue.playlists);
    });
    await prefs.reload();
    expect(prefs.containsKey('ka_music_cached_playlists_7'), isFalse);
    final saved = jsonDecode(prefs.getString('cache_user_playlists_7')!);
    expect(
      [for (final p in saved['payload']['playlists']) p['title']],
      ['A 歌单20'],
    );

    holdRefresh = false;
    ids = [];
    expect(await auth.refreshLibrary(), isNull);
    expect(auth.playlists.single.title, 'A 歌单20');
  });

  test('删除缓存写入未返回时同账号采纳新摘要，最终保存新摘要', () async {
    ids = ['10', '20'];
    late Future<LibraryRefreshIssue?> refreshing;
    await whileSavingDeletion(() async {
      ids = ['30'];
      refreshing = auth.refreshLibrary();
      await waitUntil(() => auth.playlists.single.listId == '30');
    });
    expect(await refreshing, isNull);
    await prefs.reload();
    expect(prefs.containsKey('ka_music_cached_playlists_7'), isFalse);
    final file = jsonDecode((await disk.readString('cache_user_playlists_7'))!);
    expect(
      [for (final p in file['payload']['playlists']) p['title']],
      ['A 歌单30'],
    );
  });

  test('A 删除缓存写入未返回时 B 登录独立完成并保存同编号歌单', () async {
    await whileSavingDeletion(() async {
      await auth
          .loginWithSession(
            const LoginSession(userId: '8', token: 'B', t1: 't1'),
          )
          .timeout(const Duration(seconds: 5));
      expect(auth.playlists.single.title, 'B 歌单10');
      await prefs.reload();
      expect(prefs.containsKey('ka_music_cached_playlists_8'), isFalse);
      expect(
        await disk.readString('cache_user_playlists_8'),
        contains('B 歌单10'),
      );
    }, expected: PlaylistRemoval.sessionChanged);
    expect(auth.playlists.single.title, 'B 歌单10');
    expect(reads, ['A', 'B']);
  });

  test('无 UID 直接切号，A 的默认摘要写入即使挂起也不能阻塞 B', () async {
    final release = disk.writePause = Completer<void>();
    final loginA = auth.loginWithSession(
      const LoginSession(token: 'A', t1: 't1'),
    );
    try {
      await Future.any([loginA, disk.writeStarted.future]);
      expect(auth.playlists.single.title, 'A 歌单10');
      await auth
          .loginWithSession(const LoginSession(token: 'B', t1: 't1'))
          .timeout(const Duration(seconds: 5));
      expect(auth.playlists.single.title, 'B 歌单10');
      expect(reads, ['A', 'B']);
      expect(disk.writeStarted.isCompleted, isFalse);
    } finally {
      release.complete();
      await loginA;
    }
    expect(await disk.readString('cache_user_playlists_default'), isNull);
    expect(prefs.getString('ka_music_cached_playlists_default'), isNull);
    expect(prefs.getInt('ka_music_playlist_empty_count_default'), isNull);
  });

  Future<void> openSongDetail(
    WidgetTester tester, {
    required List<Song> songs,
    DownloadController? downloads,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      expect(await auth.refreshLibrary(), isNull);
      await seedDetails(songs);
      reads.clear();
    });
    final player = PlayerController(
      api,
      MusicAudioHandler(player: SilentAudioPlayer()),
    )..downloadController = downloads;
    addTearDown(player.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: PlaylistDetailPage(
          api: api,
          auth: auth,
          player: player,
          playlist: auth.playlists.single,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await until(tester, () => shows(songs.first.title) && shows('相似歌单'));
  }

  const first = Song(id: '53', hash: 'h', title: '缓存曲目', artist: '歌手');
  const second = Song(id: '54', hash: 'h2', title: '另一曲', artist: '歌手');
  late File audio;
  late File lyrics;
  late DownloadController downloads;

  Future<void> prepareDownload(
    WidgetTester tester, {
    bool legacy = false,
  }) async {
    await tester.runAsync(() async {
      final dir = _createIsolatedDirectory('ka-playlist-delete-');
      audio = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${dir.path}/song.mp3');
      lyrics = await File('${dir.path}/song.lrc').writeAsString('hello');
      final service = _IsolatedDownloads(dir);
      addTearDown(service.dispose);
      await prefs.setString(
        'ka_music_downloads_index',
        jsonEncode([
          {
            'song': first.toCache(),
            'quality': AudioQuality.standard.apiValue,
            'filePath': audio.path,
            if (!legacy)
              'playbackStamp': await service.downloadStamp(audio.path),
          },
        ]),
      );
      downloads = DownloadController(service, api);
      addTearDown(downloads.dispose);
      await downloads.initialize();
      expect(downloads.isDownloaded(first), isTrue);
      expect(downloads.entryFor(first)!.filePath, audio.path);
    });
  }

  void expectDownloadKept() {
    expect(downloads.isDownloaded(first), isTrue);
    expect(
      audio.readAsBytesSync(),
      File('test/fixtures/lyrics.mp3').readAsBytesSync(),
    );
    expect(lyrics.readAsStringSync(), 'hello');
  }

  Future<void> askSongRemoval(WidgetTester tester) async {
    await tester.tap(find.byTooltip('更多').at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从歌单删除'));
    await tester.pumpAndSettle();
  }

  testWidgets('普通删曲返回我的并完成下拉，迟到的摘要立即更新可见曲数', (tester) async {
    await openDetail(tester);
    await askSongRemoval(tester);
    await tester.tap(find.text('确定'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await until(tester, () => trackPending.isNotEmpty);
    await tester.binding.handlePopRoute();
    await until(
      tester,
      () => find.byType(PlaylistDetailPage).evaluate().isEmpty,
    );
    await pull(tester);
    await finishRefresh(tester);
    await tester.pumpAndSettle();
    expect(find.text('1 首歌'), findsOneWidget);

    holdRefresh = false;
    songCount = 0;
    await tester.runAsync(() => _reply(trackPending.removeAt(0), _ok));
    await until(tester, () => auth.songRemovalsCompleted == 1);
    await tester.pumpAndSettle();
    expect(trackPosts, ['A/10/53']);
    expect(reads, ['A', 'A']);
    expect(auth.playlists.single.songCount, 0);
    expect(find.text('0 首歌'), findsOneWidget);
    expect(find.text('1 首歌'), findsNothing);
  });

  for (final withDownload in [false, true]) {
    final confirm = withDownload ? '同时删除' : '确定';
    testWidgets('M6-UI 详情删曲弹窗内切号，点「$confirm」不删除 B 的同编号曲目或文件', (tester) async {
      if (withDownload) await prepareDownload(tester);
      await openSongDetail(
        tester,
        songs: const [first],
        downloads: withDownload ? downloads : null,
      );
      await askSongRemoval(tester);
      expect(find.text(confirm), findsOneWidget);
      await switchUser(tester);
      await tester.tap(find.text(confirm));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(auth.songRemovalGenerations, isEmpty);
      expect(trackPosts, isEmpty);
      await checkLibrary(tester, ['10'], who: 'B');
      expect(find.text(first.title), findsOneWidget);
      expect(find.textContaining('已从歌单删除'), findsNothing);
      if (withDownload) expectDownloadKept();
    });
  }

  Future<void> startSongRemoval(
    WidgetTester tester,
    List<Song> songs, {
    bool legacy = false,
  }) async {
    songCount = songs.length;
    await prepareDownload(tester, legacy: legacy);
    await openSongDetail(tester, songs: songs, downloads: downloads);
    await askSongRemoval(tester);
    await tester.tap(find.text('同时删除'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await until(tester, () => trackPending.isNotEmpty);
    expect(trackPosts, ['A/10/53']);
  }

  testWidgets('M6-UI 同时删除提交后切号，A 的迟到确认不删除本地文件、不提示', (tester) async {
    final generation = auth.accountGeneration;
    await startSongRemoval(tester, const [first]);
    await switchUser(tester);
    await tester.runAsync(() => _reply(trackPending.removeAt(0), _ok));
    await until(
      tester,
      () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await tester.pumpAndSettle();
    expect(auth.songRemovalGenerations, [generation]);
    expect(trackPosts, ['A/10/53']);
    await checkLibrary(tester, ['10'], who: 'B');
    expect(find.text(first.title), findsOneWidget);
    expectDownloadKept();
    expect(find.textContaining('已从歌单删除'), findsNothing);
    expect(find.textContaining('核对删除结果'), findsNothing);
  });

  testWidgets('M6-UI 旧受管下载选择同时删除，确认前保留、确认后删除音频和歌词', (tester) async {
    await startSongRemoval(tester, const [first], legacy: true);
    expectDownloadKept();
    await tester.runAsync(() => _reply(trackPending.removeAt(0), _ok));
    await until(tester, () => shows('已从歌单删除，并删除本地文件'));
    expect(downloads.isDownloaded(first), isFalse);
    expect(audio.existsSync(), isFalse);
    expect(lyrics.existsSync(), isFalse);
    expect(find.text(first.title), findsNothing);
    await dismiss(tester);
  });

  testWidgets('M6-UI 仅从歌单删除时保留受管音频和歌词', (tester) async {
    await prepareDownload(tester);
    await openSongDetail(tester, songs: const [first], downloads: downloads);
    await askSongRemoval(tester);
    await tester.tap(find.text('仅从歌单删除'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await until(tester, () => trackPending.isNotEmpty);
    await tester.runAsync(() => _reply(trackPending.removeAt(0), _ok));
    await until(tester, () => shows('已从歌单删除'));
    expectDownloadKept();
    expect(find.text(first.title), findsNothing);
    expect(find.textContaining('并删除本地文件'), findsNothing);
    await dismiss(tester);
  });

  testWidgets('M6-UI 删曲回执等待期间重下同曲，确认后不删除新音频和歌词', (tester) async {
    await startSongRemoval(tester, const [first]);
    final oldEntry = downloads.entryFor(first)!;
    await tester.runAsync(() async {
      expect(await downloads.deleteDownload(first, expected: oldEntry), isTrue);
      expect(downloads.isDownloaded(first), isFalse);
      await downloads.download(first, AudioQuality.standard);
    });
    expect(downloads.isDownloaded(first), isTrue);
    final replacement = downloads.entryFor(first)!;
    expect(identical(replacement, oldEntry), isFalse);
    final replacementAudio = File(replacement.filePath!);
    final replacementLyrics = File(
      DownloadMetadataWriter.lyricsFilePath(replacementAudio.path),
    );
    final newBytes = replacementAudio.readAsBytesSync();
    final newLyrics = replacementLyrics.readAsStringSync();
    expect(newBytes, isNotEmpty);
    expect(newLyrics, contains('重下歌词'));

    await tester.runAsync(() => _reply(trackPending.removeAt(0), _ok));
    await until(tester, () => shows('保留本地文件'));
    expect(downloads.isDownloaded(first), isTrue);
    expect(downloads.entryFor(first), same(replacement));
    expect(replacementAudio.readAsBytesSync(), newBytes);
    expect(replacementLyrics.readAsStringSync(), newLyrics);
    expect(find.text(first.title), findsNothing);
    await dismiss(tester);
  });

  Future<void> openAddSheet(WidgetTester tester) async {
    // 并行删曲时进度条持续动画，单独等两个面板打开。
    await tester.tap(find.byTooltip('更多').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('添加到歌单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('M6-UI 加歌面板内切号，选择旧目标不能写入 B 的同编号歌单', (tester) async {
    await openSongDetail(tester, songs: const [first]);
    await openAddSheet(tester);
    await switchUser(tester);
    await tester.tap(find.widgetWithText(ListTile, 'A 歌单10'));
    await tester.pumpAndSettle();
    expect(auth.songAdditionGenerations, isEmpty);
    expect(addPosts, isEmpty);
    await checkLibrary(tester, ['10'], who: 'B');
    expect(find.textContaining('已添加到'), findsNothing);
  });

  for (final (reply, message) in [
    (_innerDenied, '删除被拒'),
    (<String, Object>{}, '未能确认歌单操作结果'),
  ]) {
    testWidgets('M10-UI 加歌成功后删曲返回「$message」，保留歌曲、音频和歌词', (tester) async {
      await startSongRemoval(tester, const [first, second]);
      await openAddSheet(tester);
      await tester.tap(find.widgetWithText(ListTile, 'A 歌单10'));
      await tester.pump();
      await until(tester, () => shows('已添加到 A 歌单10'));
      expect(addPosts, ['A/10/h2']);
      expect(auth.errorMessage, isNull);

      await tester.runAsync(() => _reply(trackPending.removeAt(0), reply));
      await until(
        tester,
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();
      expect(auth.errorMessage, isNull);
      expect(find.text(first.title), findsOneWidget);
      expectDownloadKept();
      expect(find.textContaining(message), findsOneWidget);
      expect(auth.songRemovalGenerations, [auth.accountGeneration]);
      expect(auth.songAdditionGenerations, [auth.accountGeneration]);
      await dismiss(tester);
    });
  }

  testWidgets('M10-UI 同时删除仅返回 listid 空数组，保留歌曲、音频和歌词', (tester) async {
    await startSongRemoval(tester, const [first]);
    await tester.runAsync(
      () => _reply(trackPending.removeAt(0), {'listid': []}),
    );
    await until(tester, () => shows('未能确认歌单操作结果') || shows('已从歌单删除'));
    expectDownloadKept();
    expect(find.text(first.title), findsOneWidget);
    expect(find.textContaining('未能确认歌单操作结果'), findsOneWidget);
    expect(reads, isEmpty);
    await dismiss(tester);
  });

  testWidgets('M10-UI 删曲 confirmed 后从页面移除并联动删除音频和歌词', (tester) async {
    await startSongRemoval(tester, const [first]);
    await tester.runAsync(() => _reply(trackPending.removeAt(0), _ok));
    await until(tester, () => shows('已从歌单删除，并删除本地文件'));
    expect(find.text(first.title), findsNothing);
    expect(downloads.isDownloaded(first), isFalse);
    expect(audio.existsSync(), isFalse);
    expect(lyrics.existsSync(), isFalse);
    expect(auth.songRemovalGenerations, [auth.accountGeneration]);
    await dismiss(tester);
  });
}
