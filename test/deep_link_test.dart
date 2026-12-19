import 'package:flutter/foundation.dart';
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
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
    test('$platform 登录且有当前曲时，仅 Android 小部件可以切换收藏', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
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
      expect(
        auth.toggles,
        platform == TargetPlatform.android ? [song] : isEmpty,
      );
    });
  }
}
