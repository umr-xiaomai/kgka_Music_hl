import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/silent_audio_player.dart';

class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  Song? currentSong;
  @override
  bool get isPlaying => false;
  @override
  bool get autoPlayOnStartupEnabled => false;
  @override
  bool get isPersonalFmActive => false;
  @override
  bool get isLoadingPersonalFm => false;
  @override
  Future<void> get settingsRestored async {}
  @override
  final positionNotifier = ValueNotifier(Duration.zero);
  @override
  Duration get duration => Duration.zero;
}


class _SilentHandler extends Fake implements MusicAudioHandler {
  @override
  final AudioPlayer audioPlayer = SilentAudioPlayer();
  @override
  void attachTransportControls({
    Future<void> Function()? onNext,
    Future<void> Function()? onPrevious,
    void Function()? onPause,
    void Function()? onPlay,
    void Function()? onSystemPlayStarted,
    Future<void>? Function()? prepareSystemPlay,
    Future<void>? Function(Duration position)? onSeek,
    Future<void> Function(int index)? onSkipToQueueItem,
  }) {}
  @override
  void attachPlaybackGate(dynamic decide) {}
  @override
  void attachGateReady(Future<void> Function() ready) {}
  @override
  void setBluetoothLyricsTitleSync(bool enabled) {}
  @override
  void setStatusBarLyricsEnabled(bool enabled) {}
  @override
  void detachTransportControls() {}
  @override
  Future<void> pause({bool userInitiated = true}) async {}
  @override
  Future<void> close() async {}
}

class _FavoriteAuth extends Fake implements AuthController {
  final toggles = <Song>[];
  @override
  bool get isLoggedIn => true;

  @override
  Future<void> toggleLike(Song song) async {
    toggles.add(song);
  }
}

void main() {
  testWidgets('手机冷启动搜索等待登录，打开结果页只搜索一次，不自动播放', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final queries = <String?>[];
    final client = ApiClient(
      client: MockClient((r) async {
        if (r.url.path == '/search') {
          queries.add(r.url.queryParameters['keywords']);
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    final api = MusicApi(client);
    final player = _Player();
    final auth = AuthController(api, CacheService());
    final service = DownloadService();
    final downloads = DownloadController(service, api);
    final theme = ThemeController();
    addTearDown(service.dispose);
    addTearDown(downloads.dispose);
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(() => AppEvents.pendingSearch.value = null);
    await DeepLinkService.handleLink(
      'kgka://search?keyword=%20%E9%9B%A8%20',
      player: player,
      api: api,
      onOpenSearch: AppEvents.requestSearch,
    );
    expect(AppEvents.pendingSearch.value, '雨');
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(
          player: player,
          api: api,
          auth: auth,
          theme: theme,
          cache: CacheService(),
          downloads: downloads,
          localMusic: LocalMusicController(),
        ),
      ),
    );
    expect(find.byType(SearchPage), findsNothing);
    auth.session = const LoginSession(token: 'test');
    await auth.restore();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(find.byType(SearchPage), findsOneWidget);
    expect(find.text('雨'), findsWidgets);
    expect(queries, ['雨']);
    expect(AppEvents.pendingSearch.value, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('DeepLink URI parsing and structure validation', () {
    final playUri = Uri.parse(
      'kgka://play?keyword=%E5%91%A8%E6%9D%B0%E4%BC%A6',
    );
    expect(playUri.scheme, equals('kgka'));
    expect(playUri.host, equals('play'));
    expect(playUri.queryParameters['keyword'], equals('周杰伦'));

    final controlUri = Uri.parse('kgka://control?action=next');
    expect(controlUri.scheme, equals('kgka'));
    expect(controlUri.host, equals('control'));
    expect(controlUri.queryParameters['action'], equals('next'));
  });

  for (final platform in [TargetPlatform.macOS, TargetPlatform.android]) {
    test('$platform 外部 kgka://favorite 一律阻断，禁止绕过应用内收藏', () async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        final client = ApiClient(
          client: MockClient((_) async => http.Response('{}', 200)),
        );
        addTearDown(client.close);
        final auth = _FavoriteAuth();
        const song = Song(id: 'a', title: 'A', artist: '歌手', hash: 'hash-a');
        final player = _Player()..currentSong = song;
        addTearDown(player.dispose);
        await DeepLinkService.handleLink(
          'kgka://favorite',
          player: player,
          api: MusicApi(client),
          auth: auth,
        );
        expect(auth.toggles, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  Future<void> checkPlayerLink(
    WidgetTester tester, {
    required bool fromSearch,
  }) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final client = ApiClient(
        client: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(client.close);
      final api = MusicApi(client);
      const song = Song(id: 'p1', title: '播放页曲', artist: '歌手', hash: 'hash-p1');
      final player = PlayerController(api, _SilentHandler());
      await player.settingsRestored;
      final auth = AuthController(api, CacheService());
      auth.session = const LoginSession(token: 'test');
      await auth.restore();
      final service = DownloadService();
      final downloads = DownloadController(service, api);
      final theme = ThemeController();
      final restore = Completer<void>();
      addTearDown(service.dispose);
      addTearDown(downloads.dispose);
      addTearDown(auth.dispose);
      addTearDown(theme.dispose);
      addTearDown(player.dispose);
      addTearDown(AppEvents.consumePendingOpenPlayer);
      addTearDown(() => AppEvents.pendingSearch.value = null);

      await DeepLinkService.handleLink(
        'kgka://player',
        player: player,
        api: api,
        onOpenPlayer: AppEvents.requestOpenPlayer,
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          home: AppShell(
            player: player,
            api: api,
            auth: auth,
            theme: theme,
            cache: CacheService(),
            downloads: downloads,
            localMusic: LocalMusicController(),
            playbackRestored: restore.future,
          ),
        ),
      );
      await tester.pump();
      // 尚未完成 playbackRestored 时，不提前消费深链或误弹空播放页。
      expect(AppEvents.hasPendingOpenPlayer, isTrue);
      expect(find.byType(PlayerPage), findsNothing);

      if (fromSearch) {
        AppEvents.requestSearch('');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(SearchPage), findsOneWidget);
      }

      player.restoreFromServerQueue(const [song]);
      restore.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(AppEvents.hasPendingOpenPlayer, isFalse);
      expect(find.byType(PlayerPage), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 400));
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.byType(PlayerPage), findsNothing);
      if (fromSearch) {
        expect(find.byType(SearchPage), findsOneWidget);
      } else {
        expect(find.byType(AppShell), findsOneWidget);
        final route = ModalRoute.of(tester.element(find.byType(AppShell)))!;
        expect(route.popDisposition, RoutePopDisposition.bubble);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  testWidgets('Android kgka://player 等待队列恢复并在二级页之上打开播放页', (tester) async {
    await checkPlayerLink(tester, fromSearch: true);
  });

  testWidgets('Android 首页播放浮层拦截一次系统返回，收起后恢复首页返回规则', (tester) async {
    await checkPlayerLink(tester, fromSearch: false);
  });
}
