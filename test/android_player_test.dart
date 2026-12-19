import 'package:flutter/foundation.dart';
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
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/car_left_player_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/silent_audio_player.dart';

MusicAudioHandler _silentHandler() =>
    MusicAudioHandler(player: SilentAudioPlayer());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  group('Android 常亮路由校验、蓝牙广播时长回退与车机矮屏布局', () {
    testWidgets('Android PlayerPage 在被路由覆盖或退后台时释放常亮', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        ThemeController();

        final screenCalls = <bool>[];
        const screenChannel = MethodChannel('kgka_music_hl/screen');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(screenChannel, (call) async {
              if (call.method == 'setKeepScreenOn') {
                screenCalls.add(call.arguments as bool);
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(screenChannel, null);
        });

        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService(store: NoDiskStore()));
        addTearDown(auth.dispose);
        final player = PlayerController(api, _silentHandler());
        addTearDown(player.dispose);
        await player.settingsRestored;
        await player.setKeepScreenOnEnabled(true);
        player.currentSong = const Song(
          id: 'a1',
          title: '晴天',
          artist: '周杰伦',
          hash: 'QT1',
        );

        await tester.pumpWidget(
          MaterialApp(
            home: PlayerPage(player: player, auth: auth, onClose: () {}),
          ),
        );
        await tester.pump();
        expect(screenCalls, [true]);

        // 被二级页覆盖后必须释放常亮
        Navigator.of(tester.element(find.byType(PlayerPage))).push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('覆盖页')),
          ),
        );
        await tester.pumpAndSettle();
        expect(screenCalls, [true, false]);

        // 返回播放页恢复常亮
        Navigator.of(tester.element(find.text('覆盖页'))).pop();
        await tester.pumpAndSettle();
        expect(screenCalls, [true, false, true]);

        // 退后台释放常亮
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(screenCalls, [true, false, true, false]);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('蓝牙广播在 song.duration 为空时回退到播放器当前 duration', (tester) async {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;

        final btCalls = <MethodCall>[];
        const btChannel = MethodChannel('kgka_music_hl/bluetooth_lyrics');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(btChannel, (call) async {
              btCalls.add(call);
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(btChannel, null);
        });

        final api = MusicApi(ApiClient());
        final player = PlayerController(api, _silentHandler());
        addTearDown(player.dispose);
        await player.settingsRestored;
        player.currentSong = const Song(
          id: 'bt1',
          title: '无元数据时长',
          artist: '歌手',
          hash: 'BT1',
          duration: null,
        );
        player.duration = const Duration(minutes: 4, seconds: 12);

        await player.setBluetoothLyricsEnabled(true);
        await tester.pump();

        final metaCall = btCalls
            .where((c) => c.method == 'broadcastMetaChanged')
            .lastOrNull;
        expect(metaCall, isNotNull);
        expect((metaCall!.arguments as Map)['durationMs'], 252000);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('CarLeftPlayerPanel 在矮屏（800x340、1.3x 缩放）无 RenderFlex 溢出', (
      tester,
    ) async {
      final theme = ThemeController();
      await theme.setCarModeScale(1.3);
      tester.view.physicalSize = const Size(800, 340);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final api = MusicApi(ApiClient());
      final player = PlayerController(api, _silentHandler());
      addTearDown(player.dispose);
      await player.settingsRestored;
      player.currentSong = const Song(
        id: 'c1',
        title: '车载矮屏测试歌曲',
        artist: '测试歌手',
        hash: 'C1',
      );
      player.duration = const Duration(minutes: 3, seconds: 30);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);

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
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}
