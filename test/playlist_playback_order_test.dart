import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _playlist = PlaylistSummary(
  id: 'G',
  listId: '12',
  title: '测试歌单',
  sourceGlobalId: 'G',
  type: 0,
);
const _a = Song(id: 'a', hash: 'a', title: 'Alpha', artist: '组合');
const _b = Song(id: 'b', hash: 'b', title: 'Bravo', artist: '其他');
const _c = Song(id: 'c', hash: 'c', title: 'Charlie', artist: '组合');

class _Api extends Fake implements MusicApi {
  final refresh = Completer<List<Song>>();
  int fetches = 0;

  @override
  Future<PlaylistSummary> playlistInfo(String id) async => _playlist;
  @override
  Future<List<Song>> playlistSongs(
    String id, {
    int page = 1,
    int pageSize = 80,
    bool fetchAll = false,
  }) {
    fetches++;
    return refresh.future;
  }

  @override
  Future<void> removeFromPlaylist(String listId, Song song) async {}
  @override
  Future<List<PlaylistSummary>> userPlaylistsAll({
    int pageSize = 100,
    int maxPages = 10,
  }) async => [_playlist];
  @override
  Future<List<PlaylistSummary>> similarPlaylists(String id) async => [];
}

// 观察页面交给播放器的列表和来源，不依赖真实账号、磁盘或音频引擎。
class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  List<Song> requested = [];
  QueueOrigin? requestedOrigin;
  @override
  int playRequestSerial = 0;
  @override
  Song? get currentSong => null;
  @override
  String? get errorMessage => null;
  @override
  DownloadController? get downloadController => null;
  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
  }) async {
    playRequestSerial++;
    requested = queue!;
    requestedOrigin = origin;
  }

  @override
  Future<bool> replaceQueueIfMatches({
    required List<Song> expectedQueue,
    required List<Song> newQueue,
  }) async {
    if (!identical(requested, expectedQueue)) return false;
    requested = newQueue;
    return true;
  }
}

void main() {
  late _Api api;
  late _Player player;
  Future<void> open(
    WidgetTester tester, {
    bool complete = false,
    int? count,
  }) async {
    tester.view.physicalSize = const Size(420, 940);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => null,
    );
    SharedPreferences.setMockInitialValues({});
    final cache = CacheService();
    await cache.write('cache_playlist_G', {
      'songs': [_b.toCache(), _a.toCache()],
      if (complete) 'complete': true,
      if (complete) 'info': _playlist.toCache(),
    });
    final theme = ThemeController();
    api = _Api();
    final auth = AuthController(api, cache)..playlists = [_playlist];
    player = _Player();
    addTearDown(theme.dispose);
    addTearDown(auth.dispose);
    addTearDown(player.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: PlaylistDetailPage(
          api: api,
          auth: auth,
          player: player,
          playlist: count == null
              ? _playlist
              : PlaylistSummary(
                  id: 'G',
                  title: '测试歌单',
                  songCount: count,
                  sourceGlobalId: 'G',
                ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> removeBravo(WidgetTester tester) async {
    await tester.tap(find.byTooltip('更多').at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从歌单删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Bravo'), findsNothing);
  }

  testWidgets('完整且未过期的歌单直接用于播放，下拉时仍可刷新', (tester) async {
    await open(tester, complete: true);
    expect(api.fetches, 0);
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    expect(player.requested.map((song) => song.hash), ['b', 'a']);
    api.refresh.complete([_a, _b, _c]);
    await tester.drag(
      find.byType(CustomScrollView).first,
      const Offset(0, 550),
    );
    await tester.pumpAndSettle();
    expect(api.fetches, 1);
    expect(find.text('Charlie'), findsOneWidget);
  });

  testWidgets('歌单摘要曲数变化时忽略有效期并补齐新歌', (tester) async {
    await open(tester, complete: true, count: 3);
    expect(api.fetches, 1);
    api.refresh.complete([_a, _b, _c]);
    await tester.pumpAndSettle();
    expect(find.text('Charlie'), findsOneWidget);
  });

  testWidgets('按歌名播放缓存，切换排序后仍以点歌时的排序补全', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('排序：默认排序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按歌名').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    expect(player.requested.map((s) => s.id), ['a', 'b']);
    await tester.tap(find.byTooltip('排序：按歌名'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('默认排序').last);
    await tester.pumpAndSettle();
    api.refresh.complete([_b, _c, _a]);
    await tester.pumpAndSettle();
    expect(player.requested.map((s) => s.id), ['a', 'b', 'c']);
    expect(api.fetches, 1);
  });

  testWidgets('单首筛选结果退出搜索后补全仍按原条件，重启不能误拉整个歌单', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('搜索'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), '组合');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Alpha'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(player.requested.map((s) => s.id), ['a']);
    await tester.tap(find.byTooltip('关闭搜索'));
    await tester.pump(const Duration(milliseconds: 300));
    api.refresh.complete([_b, _c, _a]);
    await tester.pumpAndSettle();
    expect(player.requested.map((s) => s.id), ['c', 'a']);
    expect(player.requestedOrigin, isNull);
    expect(api.fetches, 1);
  });

  for (final lateRefresh in [false, true]) {
    testWidgets('刷新在删除${lateRefresh ? '后' : '前'}完成，点歌不得复活已删曲目', (tester) async {
      await open(tester);
      if (!lateRefresh) {
        api.refresh.complete([_b, _a, _c]);
        await tester.pumpAndSettle();
      }
      await removeBravo(tester);
      await tester.tap(find.text('Alpha'));
      await tester.pumpAndSettle();
      if (lateRefresh) {
        api.refresh.complete([_b, _a, _c]);
        await tester.pumpAndSettle();
      }
      expect(player.requested.map((s) => s.id), ['a', 'c']);
      expect(find.text('Bravo'), findsNothing);
      expect(player.requestedOrigin?.id, 'G');
      expect(api.fetches, 1);
    });
  }
}
