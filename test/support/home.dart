import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'json_response.dart';
import 'no_disk_store.dart';
import 'playback.dart';

http.Response dailySongs(String title) => jsonResponse({
  'song_list': [
    {'hash': 'H$title', 'songname': title, 'author_name': '歌手'},
  ],
});

http.Response fmSongs(String title) => jsonResponse([
  {
    'songs': [
      {'hash': 'H$title', 'audio_name': title, 'author_name': '歌手'},
    ],
  },
]);

http.Response shopPage(int id) => jsonResponse({
  'album_list': [
    {
      'album_name': '专辑$id',
      'media_id': id,
      'pic': 'https://image.invalid/$id.jpg',
    },
  ],
});

http.Response denied() => jsonResponse({}, statusCode: 403);

const restoredSong = Song(id: 'HR', hash: 'HR', title: '上次播放', artist: '歌手');

/// 只替代网络、设备和存储介质。每次挂载仍经 AppShell 创建首页。
class HomeCase {
  HomeCase(this.tester, this.user);
  final WidgetTester tester;
  final String user;
  late final PlaybackRig rig;
  late final SharedPreferences prefs;
  late final AuthController auth;
  late final MusicApi api;
  late final Widget Function(PlaybackRig) app;
  Completer<http.Response>? renewal;
  Future<void>? playbackRestored;
  int checks = 0;
  final dailyResponses = <int, FutureOr<http.Response>>{};
  final albumResponses = <int, FutureOr<http.Response>>{};
  final personalFmResponses = <int, FutureOr<http.Response>>{};
  final shortVideoFmResponses = <int, FutureOr<http.Response>>{};
  final urlResponses = <String, FutureOr<http.Response>>{};
  http.Response? newReleasesResponse;
  final pages = <String?>[];
  final cards = <String?>[];
  final urls = <String?>[];
  bool rejectCard = false;
  int daily = 0;
  int get albums => pages.length;
  int newReleases = 0;
  int personalFm = 0;
  int shortVideoFm = 0;
  int playlists = 0;
  int topSongs = 0;
  final releaseSizes = <String?>[];

  String snapshot(DateTime savedAt, {String? account, bool playable = true}) =>
      jsonEncode({
        'savedAt': savedAt.millisecondsSinceEpoch,
        'payload': {
          'userId': account ?? user,
          'daily': DailyRecommend(
            title: '旧推荐',
            songs: playable ? [restoredSong] : [],
          ).toCache(),
          'albums': [
            {
              'albumName': '旧专辑',
              'mediaId': 7,
              'pic': 'https://image.invalid/7.jpg',
            },
          ],
        },
      });

  String get oldCache => snapshot(DateTime(2020), playable: false);
  String? get cache => prefs.getString('cache_home');
  Map<String, dynamic> get payload {
    expect(cache, isNotNull, reason: '完整首页应写入 cache_home');
    return jsonDecode(cache!)['payload'];
  }

  Future<http.Response> respond(http.Request request) async {
    final query = request.url.queryParameters;
    switch (request.url.path) {
      case '/login/token':
        checks++;
        return renewal!.future;
      case '/recommend/songs':
        return dailyResponses[++daily] ?? dailySongs('A');
      case '/album/shop':
        pages.add(query['page']);
        return albumResponses[albums] ?? shopPage(42);
      case '/top/card':
        cards.add(query['card_id']);
        if (rejectCard && query['card_id'] == '2') return denied();
        return jsonResponse({'song_list': []});
      case '/top/playlist':
        playlists++;
        return jsonResponse({'special_list': []});
      case '/top/song':
        topSongs++;
        return jsonResponse({'song_list': []});
      case '/personal/fm':
        return personalFmResponses[++personalFm] ??
            jsonResponse({'song_list': []});
      case '/top/album':
        newReleases++;
        releaseSizes.add(query['pagesize']);
        return newReleasesResponse ??
            jsonResponse({
              'chn': [
                {'albumid': '18', 'albumname': '独立新碟'},
              ],
            });
      case '/fm/songs':
        return shortVideoFmResponses[++shortVideoFm] ?? jsonResponse([]);
      case '/user/playlist':
        return jsonResponse({'info': []});
      case '/song/url':
        final hash = query['hash'];
        urls.add(hash);
        return urlResponses[hash] ??
            jsonResponse({
              'url': ['https://audio.invalid/$hash.flac'],
            });
      default:
        return jsonResponse({});
    }
  }

  Future<void> mount([PlaybackRig? player]) =>
      tester.pumpWidget(app(player ?? rig));
  Future<void> unmount() => tester.pumpWidget(const SizedBox.shrink());

  Future<void> pumpUntil(bool Function() ready) async {
    await tester.pump();
    for (var i = 0; i < 20 && !ready(); i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      ready(),
      isTrue,
      reason: '等待首页状态未达成，daily=$daily，album=$albums，取链=$urls',
    );
  }

  Future<void> refresh() async {
    final count = daily;
    final scroll = find.descendant(
      of: find.byType(HomePage),
      matching: find.byType(RefreshIndicator),
    );
    await tester.drag(scroll, const Offset(0, 420));
    await pumpUntil(() => daily == count + 1);
  }

  Future<void> retry({bool twice = false}) async {
    final count = albums;
    final retry = find.text('重试专辑商店');
    await pumpUntil(() => retry.evaluate().isNotEmpty);
    await tester.tap(retry);
    if (twice) await tester.tap(retry);
    await pumpUntil(() => albums > count);
    expect(albums, count + 1);
  }

  Future<void> playDaily() async {
    final play = find.byTooltip('播放全部');
    await pumpUntil(() => play.evaluate().isNotEmpty);
    expect((daily, albums), (1, 1));
    expect((playlists, topSongs), (1, 1));
    expect(releaseSizes, ['10']);
    expect(cards, unorderedEquals(['1', '2', '3', '4', '5', '6']));
    expect(rig.audio.playCallCount, 0);
    expect(play, findsOneWidget, reason: '每日推荐 HA 已返回，专辑商店不应阻断点播');
    await tester.tap(play);
    await pumpUntil(() => rig.audio.playCallCount > 0);
    await tester.pump(const Duration(milliseconds: 100));
    expectPlayback();
  }

  void expectPlayback({
    String hash = 'HA',
    bool playing = true,
    int calls = 1,
  }) {
    expect(urls, [hash]);
    expect(rig.player.currentSong?.hash, hash);
    expect(rig.player.queue.map((song) => song.hash), [hash]);
    expect(rig.handler.publishedSong?.hash, hash);
    expect(rig.handler.mediaItem.value?.id, hash);
    expect(rig.handler.queue.value.map((item) => item.id), [hash]);
    expect(rig.audio.playCallCount, calls);
    expect(rig.audio.playing, playing);
  }

  void expectSilent({List<String> requested = const []}) {
    expect(urls, requested);
    expect(rig.handler.publishedSong, isNull);
    expect(rig.handler.queue.value, isEmpty);
    expect(rig.audio.loadAttempts, isEmpty);
    expect(rig.audio.playCallCount, 0);
    expect(rig.audio.playing, isFalse);
  }
}

// 只挂起介质回执，保留 CacheService 实际编码和首页读写顺序。
class HomeDisk extends NoDiskStore {
  String? raw;
  Completer<void>? profileRead;
  final writes = <String>[];
  final first = Completer<void>();
  @override
  Future<bool> ensureReady() async => true;
  @override
  Future<String?> readString(String key) async {
    if (key.startsWith('cache_user_')) await profileRead?.future;
    return key == 'cache_home' ? raw : null;
  }

  @override
  Future<void> remove(String key) async {
    if (key == 'cache_home') raw = null;
  }

  @override
  Future<int> removeWhere(bool Function(String key) test) async {
    if (raw == null || !test('cache_home')) return 0;
    raw = null;
    return 1;
  }

  @override
  Future<bool> writeString(
    String key,
    String value, {
    bool flush = false,
  }) async {
    if (key != 'cache_home') return false;
    writes.add(value);
    if (writes.length == 1) await first.future;
    raw = value;
    return true;
  }
}

int _nextAccount = 1300;

void homeTest(
  String name,
  Future<void> Function(HomeCase home) run, {
  bool car = false,
  bool autoPlay = false,
  NoDiskStore Function()? store,
  void Function(HomeCase)? beforePlayer,
}) {
  testWidgets(name, (tester) async {
    HomePage.resetAutoPlayForTest();
    final home = HomeCase(tester, '${++_nextAccount}');
    SharedPreferences.setMockInitialValues({
      'settings.auto_play_on_startup': autoPlay,
      'settings.auto_claim_vip_enabled': false,
    });
    home.prefs = await SharedPreferences.getInstance();
    tester.view.physicalSize = car
        ? const Size(1280, 800)
        : const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ApiClient(client: MockClient(home.respond));
    addTearDown(client.close);
    final login = LoginSession(token: 'test-only', userId: home.user);
    final api = home.api = MusicApi(client)..setSession(login);
    final cache = CacheService(store: store?.call() ?? NoDiskStore());
    final auth = home.auth = AuthController(api, cache)
      ..session = login
      ..isRestoring = false;
    final theme = ThemeController();
    final service = DownloadService();
    final downloads = DownloadController(service, api);
    final localMusic = LocalMusicController(autoInit: false);
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(service.dispose);
    addTearDown(downloads.dispose);
    addTearDown(localMusic.dispose);
    await theme.setCarModeEnabled(car);

    beforePlayer?.call(home);
    final rig = home.rig = PlaybackRig(api);
    try {
      home.app = (rig) => MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: AppShell(
          playbackRestored: home.playbackRestored,
          player: rig.player,
          api: api,
          auth: auth,
          theme: theme,
          cache: cache,
          downloads: downloads,
          localMusic: localMusic,
        ),
      );
      await run(home);
    } finally {
      await home.unmount();
      await rig.dispose();
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
