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
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/ui/pages/library_page.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/silent_audio_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('AuthController.deleteOrUncollectPlaylist 拦截删除「我喜欢」且不发请求', () async {
    final calls = <String>[];
    final client = ApiClient(
      client: MockClient((req) async {
        calls.add(req.url.path);
        return http.Response(jsonEncode({'status': 1}), 200);
      }),
    );
    addTearDown(client.close);
    final auth = AuthController(
      MusicApi(client),
      CacheService(store: NoDiskStore()),
    );
    addTearDown(auth.dispose);

    const liked = PlaylistSummary(
      id: 'gcid_liked',
      title: '我喜欢',
      isDefault: 2,
      type: 0,
      listId: '2',
      sourceGlobalId: 'gcid_liked',
    );
    auth.playlists = const [liked];

    await expectLater(
      auth.deleteOrUncollectPlaylist(liked),
      throwsA(
        isA<ApiException>().having(
          (e) => e.message,
          'message',
          contains('我喜欢'),
        ),
      ),
    );
    expect(calls, isEmpty);
  });

  testWidgets('LibraryPage 多选按稳定歌单 ID 删除且禁止勾选「我喜欢」', (tester) async {
    final deletedListIds = <String>[];
    final client = ApiClient(
      client: MockClient((req) async {
        if (req.url.path == '/playlist/del') {
          deletedListIds.add(req.url.queryParameters['listid'] ?? '');
          return http.Response(jsonEncode({'status': 1}), 200);
        }
        return http.Response(jsonEncode({'status': 1, 'data': {}}), 200);
      }),
    );
    addTearDown(client.close);

    final api = MusicApi(client);
    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    addTearDown(auth.dispose);
    final handler = MusicAudioHandler(player: SilentAudioPlayer());
    final player = PlayerController(api, handler);
    addTearDown(player.dispose);
    final downloadService = DownloadService();
    addTearDown(downloadService.dispose);
    final downloads = DownloadController(downloadService, api);
    addTearDown(downloads.dispose);
    final localMusic = LocalMusicController(autoInit: false);
    addTearDown(localMusic.dispose);
    final theme = ThemeController();
    addTearDown(theme.dispose);

    const liked = PlaylistSummary(
      id: 'gcid_liked',
      title: '我喜欢',
      isDefault: 2,
      type: 0,
      listId: '2',
      sourceGlobalId: 'gcid_liked',
    );
    const playlistA = PlaylistSummary(
      id: 'gcid_a',
      title: '不要删的歌单A',
      type: 0,
      listId: '101',
      sourceGlobalId: 'gcid_a',
    );
    const playlistB = PlaylistSummary(
      id: 'gcid_b',
      title: '准备删除的歌单B',
      type: 0,
      listId: '202',
      sourceGlobalId: 'gcid_b',
    );

    auth.session = const LoginSession(userId: '7', token: 'tok');
    auth.playlists = const [liked, playlistB, playlistA];

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: Scaffold(
          body: LibraryPage(
            api: api,
            auth: auth,
            player: player,
            downloads: downloads,
            theme: theme,
            localMusic: localMusic,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 长按「我喜欢」不能进入多选。
    await tester.longPress(find.text('我喜欢'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选中'), findsNothing);

    // 长按「准备删除的歌单B」进入多选。
    await tester.longPress(find.text('准备删除的歌单B'));
    await tester.pumpAndSettle();
    expect(find.text('已选中 1 项'), findsOneWidget);

    // 模拟后台刷新重排歌单顺序，把歌单A挪到原歌单B所在索引位。
    auth.playlists = const [liked, playlistA, playlistB];
    auth.notifyListeners();
    await tester.pumpAndSettle();

    // 多选态尝试点击「我喜欢」也不得被选中。
    await tester.tap(find.text('我喜欢'));
    await tester.pumpAndSettle();
    expect(find.text('已选中 1 项'), findsOneWidget);

    // 点击删除，确认弹窗必须展示目标歌单名称而非误删歌单A。
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('「准备删除的歌单B」'), findsOneWidget);
    expect(find.textContaining('「不要删的歌单A」'), findsNothing);

    // 确认删除：仅删除 listid=202（歌单B）。
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('删除')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 3));
    expect(deletedListIds, ['202']);

    // 确认框仍在时会话结束，后续账号即使拥有同一编号也不能执行旧确认。
    await tester.longPress(find.text('不要删的歌单A'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('「不要删的歌单A」'), findsOneWidget);
    await auth.logout();
    auth.session = const LoginSession(userId: '8', token: 'new');
    auth.playlists = const [playlistA];
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('删除')),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    expect(deletedListIds, ['202']);
  });

  Future<(PlayerController, _LibraryDownloads)> openLibrary(
    WidgetTester tester,
  ) async {
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(client.close);
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    addTearDown(auth.dispose);
    final handler = MusicAudioHandler(player: SilentAudioPlayer());
    final player = PlayerController(api, handler);
    addTearDown(player.dispose);
    final downloadService = DownloadService();
    addTearDown(downloadService.dispose);
    final downloads = _LibraryDownloads(downloadService, api);
    addTearDown(downloads.dispose);
    final localMusic = LocalMusicController(autoInit: false);
    addTearDown(localMusic.dispose);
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
            theme: theme,
            localMusic: localMusic,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    return (player, downloads);
  }

  testWidgets('已下载卡片始终取第一首已下载歌曲的封面，首曲无图时保留占位', (tester) async {
    final (_, downloads) = await openLibrary(tester);
    const url = 'https://cover.invalid/second.jpg';
    const first = DownloadEntry(
      song: Song(id: '1', title: '无封面', artist: '歌手', hash: 'A'),
      quality: AudioQuality.standard,
      status: DownloadStatus.downloaded,
    );
    const second = DownloadEntry(
      song: Song(id: '2', title: '有封面', artist: '歌手', hash: 'B', coverUrl: url),
      quality: AudioQuality.standard,
      status: DownloadStatus.downloaded,
    );
    final cover = find.byWidgetPredicate((w) => w is Artwork && w.url == url);
    downloads.show([first, second]);
    await tester.pumpAndSettle();
    expect(find.text('2 首'), findsOneWidget);
    expect(cover, findsNothing);
    downloads.show([second, first]);
    await tester.pumpAndSettle();
    expect(cover, findsOneWidget);
  });

  testWidgets('LibraryPage 最近卡片封面以真实播放历史为准，点播失败不提前覆盖', (tester) async {
    const playedSong = Song(
      id: 'h1',
      hash: 'HIST_A',
      title: '历史已播曲',
      artist: '歌手A',
      coverUrl: 'https://cover.invalid/history_a.jpg',
    );
    const failedSong = Song(
      id: 'f1',
      hash: 'FAIL_B',
      title: '点播失败曲',
      artist: '歌手B',
      coverUrl: 'https://cover.invalid/failed_b.jpg',
    );
    await PlaybackHistoryService().record(playedSong);

    final (player, _) = await openLibrary(tester);

    expect(
      find.byWidgetPredicate(
        (w) => w is Artwork && w.url == playedSong.coverUrl,
      ),
      findsOneWidget,
    );

    // 模拟点播失败：currentSong 切换为 failedSong，但播放历史并未写入 failedSong
    player.currentSong = failedSong;
    player.notifyListeners();
    await tester.pumpAndSettle();

    expect(
      find.byWidgetPredicate(
        (w) => w is Artwork && w.url == playedSong.coverUrl,
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is Artwork && w.url == failedSong.coverUrl,
      ),
      findsNothing,
    );

    // 模拟真实起播成功写入历史：最近卡片封面立即跟随更新为新歌，不滞后一首
    const nextPlayedSong = Song(
      id: 'h2',
      hash: 'HIST_C',
      title: '新播成功曲',
      artist: '歌手C',
      coverUrl: 'https://cover.invalid/history_c.jpg',
    );
    await PlaybackHistoryService().record(nextPlayedSong);
    await tester.pumpAndSettle();

    expect(
      find.byWidgetPredicate(
        (w) => w is Artwork && w.url == nextPlayedSong.coverUrl,
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is Artwork && w.url == playedSong.coverUrl,
      ),
      findsNothing,
    );

    // 清空播放历史后，最近卡片封面同步清空
    await PlaybackHistoryService().clear();
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate(
        (w) => w is Artwork && w.url == nextPlayedSong.coverUrl,
      ),
      findsNothing,
    );
  });
}

class _LibraryDownloads extends DownloadController {
  _LibraryDownloads(super.service, super.api);

  @override
  List<DownloadEntry> downloadEntries = const [];

  void show(List<DownloadEntry> entries) {
    downloadEntries = entries;
    notifyListeners();
  }
}
