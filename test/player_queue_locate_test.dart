import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/car_left_player_panel.dart';
import 'package:kgka_music_hl/ui/widgets/player_queue_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestPlayer extends PlayerController {
  _TestPlayer(MusicApi api) : super(api, MusicAudioHandler());

  void changeTrack(Song song) {
    currentSong = song;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channels = [
    'com.ryanheise.just_audio.methods',
    'com.ryanheise.audio_service.client.methods',
    'com.ryanheise.audio_service.handler.methods',
    'kgka_music_hl/audio_effects',
    'kgka_music_hl/super_lyric',
    'kgka_music_hl/bluetooth_lyrics',
    'kgka_music_hl/desktop_lyrics',
  ];
  final songs = List.generate(550, (index) {
    final label = index.toString().padLeft(3, '0');
    return Song(
      id: 'song-$index',
      hash: 'hash-$index',
      title: 'Track $label',
      artist: 'Artist',
    );
  });

  late MusicApi api;
  late AuthController auth;
  late _TestPlayer player;

  Future<void> initializePlayer() async {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        if (name == 'com.ryanheise.just_audio.methods') {
          return call.method == 'init' ? {'id': 'locate-test'} : {};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(MethodChannel(name), null),
      );
    }
    final theme = ThemeController();
    final client = ApiClient();
    api = MusicApi(client);
    auth = AuthController(api, CacheService());
    player = _TestPlayer(api);
    addTearDown(() {
      player.dispose();
      auth.dispose();
      client.close();
      theme.dispose();
    });
    await player.settingsRestored;
  }

  void setScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('车机清空待播保留当前暂停歌曲，不重新请求播放', (tester) async {
    setScreen(tester);
    tester.view.physicalSize = const Size(1152, 700);
    await initializePlayer();
    const current = Song(
      id: 'current',
      hash: '/missing/queue-test.mp3',
      title: '当前曲',
      artist: '歌手',
      source: SongSource.local,
    );
    player.restoreFromServerQueue([current, songs[1]]);
    await player.addToQueue(songs[2]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CarLeftPlayerPanel(
            player: player,
            auth: auth,
            onOpenPlayer: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final serial = player.playRequestSerial;
    await tester.tap(find.byIcon(Icons.queue_music_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清空'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    expect(player.playRequestSerial, serial);
    expect(player.isPlaying, isFalse);
    expect(player.currentSong, same(current));
    expect(player.queue, [current]);
    expect(player.pendingSongs, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('恢复私人 FM 时禁用模式切换，清空后恢复原模式', (tester) async {
    setScreen(tester);
    await initializePlayer();
    await tester.runAsync(() async {
      await PlaybackStateStore().writeQueue(
        mode: PlaybackMode.shuffle,
        song: songs.first,
        queue: [songs.first],
        origin: null,
        navigation: {'fm': true},
      );
      expect(await player.restoreQueueState(), isTrue);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(player: player, auth: auth),
      ),
    );
    await tester.pumpAndSettle();
    Finder mode(String label) => find.ancestor(
      of: find.byTooltip(label),
      matching: find.byType(IconButton),
    );
    expect(tester.widget<IconButton>(mode('私人 FM')).onPressed, isNull);
    await player.clearUpcoming();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(mode('随机播放')).onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('当前歌曲菜单不提供把自己设为下一首的操作', (tester) async {
    setScreen(tester);
    await initializePlayer();
    player.queue = [songs.first];
    player.changeTrack(songs.first);
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(player: player, auth: auth),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('倍速'), findsOneWidget);
    expect(find.text('下一首'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('窄屏可拖动待播顺序，分别移除待播和普通歌曲，不影响当前曲', (tester) async {
    setScreen(tester);
    tester.view.physicalSize = const Size(320, 600);
    await initializePlayer();
    player.restoreFromServerQueue(songs.take(3).toList());
    await player.addToQueue(songs[3]);
    await player.addToQueue(songs[4]);
    final serial = player.playRequestSerial;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlayerQueueView(player: player, auth: auth),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('待播 · 2 首'), findsOneWidget);
    final handles = find.byIcon(Icons.drag_handle_rounded);
    final start = tester.getCenter(handles.first);
    final end = tester.getCenter(handles.last);
    await tester.dragFrom(start, (end - start) * .8);
    await tester.pumpAndSettle();
    expect(player.pendingSongs, [songs[4], songs[3]]);
    Finder remove(Song song) => find.descendant(
      of: find.widgetWithText(ListTile, song.title),
      matching: find.byTooltip('移除'),
    );
    expect(remove(songs.first), findsNothing);
    await tester.tap(remove(songs[3]));
    await tester.pumpAndSettle();
    expect(player.pendingSongs, [songs[4]]);
    await tester.tap(remove(songs[1]));
    await tester.pumpAndSettle();
    expect(player.queue, [songs[0], songs[2]]);
    expect(player.pendingSongs, [songs[4]]);
    expect(player.currentSong, songs.first);
    await tester.pump(const Duration(milliseconds: 500));
    expect(player.playRequestSerial, serial);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('横屏队列中有待播时仍能定位到远处的当前曲', (tester) async {
    setScreen(tester);
    tester.view.physicalSize = const Size(780, 360);
    await initializePlayer();
    player.queue = songs;
    player.changeTrack(songs[480]);
    await player.addToQueue(songs[5]);
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(player: player, auth: auth),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('播放列表').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('待播 · 1 首').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('定位到当前歌曲'));
    await tester.pumpAndSettle();
    final row = find.widgetWithText(ListTile, songs[480].title);
    expect(row.hitTestable(), findsOneWidget);
    expect(tester.widget<ListTile>(row).selected, isTrue);
    await tester.tap(find.byTooltip('定位到待播歌曲'));
    await tester.pumpAndSettle();
    expect(find.text('待播 · 1 首').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'swipe opens lyrics then queue and locate jumps to a distant track',
    (tester) async {
      setScreen(tester);
      await initializePlayer();
      player.queue = List<Song>.of(songs);
      // An earlier copy of the track must not hide the actual queue position.
      player.queue[0] = Song(
        id: songs[480].id,
        hash: songs[480].hash,
        title: 'Earlier copy',
        artist: songs[480].artist,
      );
      player.changeTrack(songs[480]);
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(player: player, auth: auth),
        ),
      );
      await tester.pumpAndSettle();

      final pages = find.byType(PageView);
      // 页面顺序：封面 → 歌词 → 播放队列（已移除顶部三 tab 导航栏）。
      await tester.drag(pages, const Offset(-365, 0));
      await tester.pumpAndSettle();
      expect(find.text('暂无歌词').hitTestable(), findsOneWidget);
      await tester.drag(pages, const Offset(-365, 0));
      await tester.pumpAndSettle();
      final queue = find.byType(PlayerQueueView);
      final locateButton = find.descendant(
        of: queue,
        matching: find.byTooltip('定位到当前歌曲'),
      );
      final activeTitle = find.descendant(
        of: queue,
        matching: find.text(songs[480].title),
      );
      expect(locateButton.hitTestable(), findsOneWidget);
      expect(activeTitle, findsNothing);
      await tester.tap(locateButton);
      await tester.pumpAndSettle();
      expect(activeTitle.hitTestable(), findsOneWidget);
      expect(
        tester
            .widget<ListTile>(
              find.ancestor(of: activeTitle, matching: find.byType(ListTile)),
            )
            .selected,
        isTrue,
      );

      // 向左滑两次回到封面页。
      await tester.drag(pages, const Offset(365, 0));
      await tester.pumpAndSettle();
      await tester.drag(pages, const Offset(365, 0));
      await tester.pumpAndSettle();
      expect(find.byTooltip('播放列表').hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'playlist locate uses the sorted list and clears a hiding search',
    (tester) async {
      setScreen(tester);
      await initializePlayer();
      player.changeTrack(songs.last);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          builder: (context, child) => MediaQuery.withClampedTextScaling(
            minScaleFactor: 1.45,
            child: child!,
          ),
          home: PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: const PlaylistSummary(id: 'static', title: '测试歌单'),
            initialSongs: songs.reversed.toList(),
            readOnly: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('排序：默认排序').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('按歌名').last);
      await tester.pumpAndSettle();

      player.changeTrack(songs[480]);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('搜索'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), songs.first.title);
      await tester.pumpAndSettle();
      expect(find.text(songs[480].title), findsNothing);

      await tester.tap(find.byTooltip('定位到当前歌曲'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text(songs[480].title).hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
