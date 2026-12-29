import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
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
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/silent_audio_player.dart';

MusicAudioHandler _silentHandler() =>
    MusicAudioHandler(player: SilentAudioPlayer());

const _kugouSong = Song(
  id: '101',
  title: '晴天',
  artist: '周杰伦',
  hash: 'HASH_QT_101',
  source: SongSource.kugou,
);

Future<({PlayerController player, ThemeController theme})> _pumpPlayer(
  WidgetTester tester, {
  required Song song,
  required Size size,
  bool carMode = false,
  TargetPlatform? platform,
}) async {
  SharedPreferences.setMockInitialValues({});
  if (platform != null) {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final theme = ThemeController();
  addTearDown(theme.dispose);
  if (carMode) {
    await theme.setCarModeEnabled(true);
  }

  final api = MusicApi(ApiClient());
  final auth = AuthController(api, CacheService(store: NoDiskStore()));
  addTearDown(auth.dispose);
  final player = PlayerController(api, _silentHandler());
  addTearDown(player.dispose);
  await player.settingsRestored;
  player.currentSong = song;

  await tester.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        key: ValueKey(song.id),
        player: player,
        auth: auth,
        onClose: () {},
      ),
    ),
  );
  await tester.pump();
  return (player: player, theme: theme);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Android 横屏 PlayerPage 恢复详细信息 / 评论 / 节奏游戏入口', () {
    testWidgets('非车机模式 Android 横屏恢复详细信息、查看评论、音乐游戏与右侧评论按钮', (tester) async {
      final env = await _pumpPlayer(
        tester,
        song: _kugouSong,
        size: const Size(960, 540),
        carMode: false,
        platform: TargetPlatform.android,
      );
      await env.player.setPlayerGameEnabled(true);
      await tester.pump();

      // 右侧栏直接展示评论与音乐游戏入口
      expect(find.byTooltip('查看评论'), findsOneWidget);
      expect(find.byTooltip('音乐游戏'), findsOneWidget);

      // 横屏更多菜单包含详细信息、查看评论、音乐游戏
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('详细信息'), findsOneWidget);
      expect(find.text('查看评论'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('进入音乐游戏'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('进入音乐游戏'), findsOneWidget);
      expect(find.text('播放页音乐游戏'), findsOneWidget);
    });

    testWidgets('车机模式 Android 横屏隐藏详细信息、评论与音乐游戏', (tester) async {
      await _pumpPlayer(
        tester,
        song: _kugouSong,
        size: const Size(960, 540),
        carMode: true,
        platform: TargetPlatform.android,
      );

      // 车机模式下右侧栏隐藏评论/游戏入口
      expect(find.byTooltip('查看评论'), findsNothing);
      expect(find.byTooltip('音乐游戏'), findsNothing);

      // 更多菜单隐藏详细信息、查看评论、音乐游戏
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('详细信息'), findsNothing);
      expect(find.text('查看评论'), findsNothing);
      expect(find.text('进入音乐游戏'), findsNothing);
      expect(find.text('播放页音乐游戏'), findsNothing);
    });

    testWidgets('极矮横屏布局（veryTight）保留空间保护并隐藏右侧评论按钮', (tester) async {
      await _pumpPlayer(
        tester,
        song: _kugouSong,
        size: const Size(960, 280),
        carMode: false,
        platform: TargetPlatform.android,
      );

      expect(find.byTooltip('查看评论'), findsNothing);
    });
  });
}
