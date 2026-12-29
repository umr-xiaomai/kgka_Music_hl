import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_plaza_page.dart';
import 'package:kgka_music_hl/ui/pages/scene_music_page.dart';
import 'package:kgka_music_hl/ui/pages/singer_list_page.dart';
import 'package:kgka_music_hl/ui/widgets/retryable_network_image.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDownloads extends Fake implements DownloadController {}

class _FakeLocalMusic extends Fake implements LocalMusicController {}

class _HomePlayer extends ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );

  bool personalFmActive = false;
  bool playing = false;
  Song? activeSong;
  List<Song> queueSongs = const [];
  final playedSongs = <Song>[];

  @override
  Future<void> get settingsRestored async {}

  @override
  bool get autoPlayOnStartupEnabled => false;

  @override
  bool get canStartAutomatically => false;

  @override
  bool get isPlaying => playing;

  @override
  bool get isPersonalFmActive => personalFmActive;

  @override
  bool get isLoadingPersonalFm => false;

  @override
  Song? get currentSong => activeSong;

  @override
  List<Song> get queue => queueSongs;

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
    bool Function()? isStillValid,
  }) async {
    playedSongs.add(song);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HomeApi extends Fake implements MusicApi {
  @override
  final userId = ValueNotifier<String?>(null);

  @override
  Future<DailyRecommend> dailyRecommend() async =>
      const DailyRecommend(title: '每日推荐', songs: []);

  @override
  Future<List<PlaylistSummary>> recommendedPlaylists({
    int categoryId = 0,
    int page = 1,
  }) async => const [
    PlaylistSummary(id: 'pl-1', title: '推荐歌单甲', subtitle: '创建者', songCount: 12),
  ];

  @override
  Future<List<AlbumShopItem>> albumShop({
    int page = 1,
    int pageSize = 30,
  }) async => const [];

  @override
  Future<List<Song>> topSongs({int type = 21608, int page = 1}) async => const [
    Song(
      id: 's1',
      title: '新歌甲',
      artist: '歌手甲',
      hash: 'HASH_1',
      artists: [
        ArtistRef(
          id: '100',
          name: '歌手甲',
          avatarUrl: 'http://singerimg.kugou.com/uploadpic/softhead/480/a.jpg',
        ),
      ],
    ),
    Song(
      id: 's2',
      title: '新歌乙',
      artist: '歌手乙',
      hash: 'HASH_2',
      artists: [
        ArtistRef(
          id: '200',
          name: '歌手乙',
          avatarUrl: 'http://singerimg.kugou.com/uploadpic/softhead/480/b.jpg',
        ),
      ],
    ),
  ];

  @override
  Future<List<TopAlbumItem>> topAlbums({
    int page = 1,
    int pageSize = 30,
  }) async => const [];

  @override
  Future<List<RecommendedSongCard>> recommendedSongCards() async => const [];

  @override
  Future<List<SceneModule>> sceneModules() async => const [
    SceneModule(
      id: '595',
      label: '催眠/纯音/雨声',
      title: '助眠专区',
      pic: 'http://mobileservice.bssdl.kugou.com/p.jpg',
      tags: [SceneTag(tagId: '42907', name: '快速入睡')],
    ),
    SceneModule(
      id: '675',
      label: 'DJ/流行/嗨歌',
      title: '派对现场',
      tags: [SceneTag(tagId: '42903', name: 'DJ')],
    ),
  ];

  @override
  Future<List<Song>> fmSongs(
    FmStation station, {
    int offset = -1,
    int size = 20,
  }) async => const [];

  @override
  Future<List<Song>> sceneSongs({
    required String moduleId,
    required String tagId,
    int page = 1,
    int pageSize = 30,
  }) async => const [];

  @override
  Future<List<PlaylistTagCategory>> playlistTags() async => const [];

  @override
  Future<SingerListResult> singerList({
    int sextype = 0,
    int type = 0,
    int hotsize = 10,
  }) async => const SingerListResult();
}

void main() {
  testWidgets('首页以海报区展示场景音乐与热门歌手，并提供歌单广场入口', (tester) async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = null;
    final api = _HomeApi();
    final cache = CacheService();
    final auth = AuthController(api, cache)..isRestoring = false;
    final theme = ThemeController();
    final player = _HomePlayer();
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(player.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomePage(
            api: api,
            auth: auth,
            player: player,
            cache: cache,
            theme: theme,
            downloads: _FakeDownloads(),
            localMusic: _FakeLocalMusic(),
          ),
        ),
      ),
    );
    // 等待首页数据、场景模块与图片占位完成渲染。
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 场景音乐海报区：区标题、场景海报标题与说明、「查看全部」。
    expect(find.text('场景音乐'), findsOneWidget);
    expect(find.text('助眠专区'), findsOneWidget);
    expect(find.text('催眠/纯音/雨声'), findsOneWidget);
    expect(find.text('派对现场'), findsOneWidget);
    expect(find.text('查看全部'), findsOneWidget);
    // 热门歌手海报区：从新歌速递的带图歌手派生。
    expect(find.text('热门歌手'), findsOneWidget);
    expect(find.text('歌手甲'), findsWidgets);
    expect(find.text('歌手乙'), findsWidgets);
    expect(find.text('全部歌手'), findsOneWidget);
    // 推荐歌单区块标题栏的「歌单广场」入口。
    expect(find.text('推荐歌单'), findsOneWidget);
    expect(find.text('歌单广场'), findsOneWidget);
    expect(find.text('推荐歌单甲'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('首页海报入口可打开对应页面', (tester) async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = null;
    final api = _HomeApi();
    final cache = CacheService();
    final auth = AuthController(api, cache)..isRestoring = false;
    final theme = ThemeController();
    final player = _HomePlayer();
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(player.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomePage(
            api: api,
            auth: auth,
            player: player,
            cache: cache,
            theme: theme,
            downloads: _FakeDownloads(),
            localMusic: _FakeLocalMusic(),
          ),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 点击场景海报 → 场景音乐页并选中对应模块。
    await tester.ensureVisible(find.text('助眠专区'));
    await tester.pump();
    await tester.tap(find.text('助眠专区'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final scenePage = tester.widget<SceneMusicPage>(
      find.byType(SceneMusicPage),
    );
    expect(scenePage.initialModuleId, '595');

    // 返回首页，再点「全部歌手」。
    Navigator.of(tester.element(find.byType(SceneMusicPage))).pop();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(SceneMusicPage), findsNothing);
    await tester.ensureVisible(find.text('全部歌手'));
    await tester.pump();
    await tester.tap(find.text('全部歌手'));
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(SingerListPage), findsOneWidget);

    Navigator.of(tester.element(find.byType(SingerListPage))).pop();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(SingerListPage), findsNothing);
    // 「歌单广场」入口在推荐歌单区块标题栏。
    await tester.ensureVisible(find.text('歌单广场'));
    await tester.pump();
    await tester.tap(find.text('歌单广场'));
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(PlaylistPlazaPage), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('红心 Radio 曲终切歌后封面海报自动滚动到下一首', (tester) async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = null;
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _HomeApi();
    final cache = CacheService();
    final auth = AuthController(api, cache)..isRestoring = false;
    final theme = ThemeController();
    final player = _HomePlayer();
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(player.dispose);

    const heroSongs = [
      Song(id: 'f1', title: '晨光', artist: '歌手甲', hash: 'HF1'),
      Song(id: 'f2', title: '海湾', artist: '歌手乙', hash: 'HF2'),
      Song(id: 'f3', title: '晚风', artist: '歌手丙', hash: 'HF3'),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomePage(
            api: api,
            auth: auth,
            player: player,
            cache: cache,
            theme: theme,
            downloads: _FakeDownloads(),
            localMusic: _FakeLocalMusic(),
          ),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 启动红心 Radio：FM 会话队列就是海报列表，首曲为「晨光」。
    player
      ..personalFmActive = true
      ..playing = true
      ..queueSongs = heroSongs
      ..activeSong = heroSongs[0];
    player.notifyListeners();
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text('歌手甲 - 晨光'), findsOneWidget);
    final secondBefore = tester.getTopLeft(find.byTooltip('海湾 - 歌手乙')).dx;
    final firstBefore = tester.getTopLeft(find.byTooltip('晨光 - 歌手甲')).dx;
    expect(secondBefore - firstBefore, closeTo(162, 1));

    // 曲终自动切到下一首：海报应动画左移一格，且不触发重新点播。
    player.activeSong = heroSongs[1];
    player.notifyListeners();
    await tester.pump();
    // 滚动动画在首帧开始计时，再推进足够时长让它完整结束。
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump(const Duration(milliseconds: 50));

    final secondAfter = tester.getTopLeft(find.byTooltip('海湾 - 歌手乙')).dx;
    expect(secondBefore - secondAfter, closeTo(162, 1));
    expect(find.text('歌手乙 - 海湾'), findsOneWidget);
    expect(player.playedSongs, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('场景音乐卡片使用 184×120 横版海报、优先 bgPic 且不设 cacheHeight', (tester) async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = null;
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _ScenePosterHomeApi();
    final cache = CacheService();
    final auth = AuthController(api, cache)..isRestoring = false;
    final theme = ThemeController();
    final player = _HomePlayer();
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(player.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomePage(
            api: api,
            auth: auth,
            player: player,
            cache: cache,
            theme: theme,
            downloads: _FakeDownloads(),
            localMusic: _FakeLocalMusic(),
          ),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(tester.takeException(), isNull);

    final sceneImages = tester
        .widgetList<RetryableNetworkImage>(find.byType(RetryableNetworkImage))
        .where(
          (image) =>
              image.url.contains('scene_bg.jpg') ||
              image.url.contains('scene_icon.png') ||
              image.url.contains('scene_fallback_pic.jpg'),
        )
        .toList();

    expect(sceneImages, hasLength(2));

    // 模块一同时有 pic 和 bgPic：优先渲染 bgPic。
    final bgPoster = sceneImages.firstWhere(
      (image) =>
          image.url == 'http://mobileservice.bssdl.kugou.com/scene_bg.jpg',
    );
    expect(bgPoster.width, closeTo(184, 0.1));
    expect(bgPoster.height, closeTo(120, 0.1));
    expect(bgPoster.fit, BoxFit.cover);
    expect(bgPoster.cacheWidth, 368);
    expect(bgPoster.cacheHeight, isNull);

    // 模块二只有 pic：回退渲染 pic，同样保持 184×120 且省略 cacheHeight。
    final fallbackPoster = sceneImages.firstWhere(
      (image) =>
          image.url ==
          'http://mobileservice.bssdl.kugou.com/scene_fallback_pic.jpg',
    );
    expect(fallbackPoster.width, closeTo(184, 0.1));
    expect(fallbackPoster.height, closeTo(120, 0.1));
    expect(fallbackPoster.fit, BoxFit.cover);
    expect(fallbackPoster.cacheWidth, 368);
    expect(fallbackPoster.cacheHeight, isNull);

    // 模块三无图：使用兜底渐变 + 图标且尺寸为 184×120。
    expect(find.byIcon(Icons.wb_twilight_rounded), findsWidgets);
    final bgPosterSize = tester.getSize(find.byWidget(bgPoster));
    expect(bgPosterSize.width, closeTo(184, 0.1));
    expect(bgPosterSize.height, closeTo(120, 0.1));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}

class _ScenePosterHomeApi extends _HomeApi {
  @override
  Future<List<SceneModule>> sceneModules() async => const [
    SceneModule(
      id: '595',
      label: '催眠/纯音/雨声',
      title: '助眠专区',
      pic: 'http://mobileservice.bssdl.kugou.com/scene_icon.png',
      bgPic: 'http://mobileservice.bssdl.kugou.com/scene_bg.jpg',
      tags: [SceneTag(tagId: '42907', name: '快速入睡')],
    ),
    SceneModule(
      id: '601',
      label: '治愈/安静/抒情',
      title: '心情专区',
      pic: 'http://mobileservice.bssdl.kugou.com/scene_fallback_pic.jpg',
      tags: [SceneTag(tagId: '42908', name: '治愈')],
    ),
    SceneModule(
      id: '675',
      label: 'DJ/流行/嗨歌',
      title: '派对现场',
      tags: [SceneTag(tagId: '42903', name: 'DJ')],
    ),
  ];
}
