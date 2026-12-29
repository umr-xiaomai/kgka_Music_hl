import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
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

class _StubDownloads extends Fake implements DownloadController {
  final downloadedHashes = <String>{};
  final downloadingHashes = <String>{};
  final downloadCalls = <(Song, AudioQuality, bool)>[];

  @override
  bool isDownloaded(Song song) => downloadedHashes.contains(song.hash);

  @override
  DownloadEntry? entryFor(Song song) {
    if (downloadedHashes.contains(song.hash)) {
      return DownloadEntry(
        song: song,
        quality: AudioQuality.high,
        status: DownloadStatus.downloaded,
        filePath: '/tmp/${song.hash}.mp3',
      );
    }
    if (downloadingHashes.contains(song.hash)) {
      return DownloadEntry(
        song: song,
        quality: AudioQuality.high,
        status: DownloadStatus.downloading,
        progress: 0.4,
      );
    }
    return null;
  }

  @override
  Future<void> download(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) async {
    downloadCalls.add((song, quality, force));
  }
}

MusicAudioHandler _silentHandler() =>
    MusicAudioHandler(player: SilentAudioPlayer());

const _kugouSong = Song(
  id: '101',
  title: '晴天',
  artist: '周杰伦',
  hash: 'HASH_QT_101',
  source: SongSource.kugou,
);

const _localSong = Song(
  id: '/music/local.mp3',
  title: '本地歌曲',
  artist: '本地歌手',
  hash: '/music/local.mp3',
  source: SongSource.local,
);

Future<
  ({PlayerController player, _StubDownloads downloads, ThemeController theme})
>
_pumpPlayer(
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
  final downloads = _StubDownloads();
  final player = PlayerController(api, _silentHandler())
    ..downloadController = downloads;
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
  return (player: player, downloads: downloads, theme: theme);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlayerPage 下载入口（竖屏 / 横屏 / 封面快捷菜单）', () {
    testWidgets('竖屏更多菜单展示下载/已下载/下载中，本地歌曲不展示下载', (tester) async {
      final env = await _pumpPlayer(
        tester,
        song: _kugouSong,
        size: const Size(390, 844),
      );

      // 未下载 -> 点击下载触发 DownloadController.download
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('下载'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('下载'), findsOneWidget);
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(env.downloads.downloadCalls, hasLength(1));
      expect(env.downloads.downloadCalls.single.$1.hash, _kugouSong.hash);

      // 下载中 -> 显示「下载中」且不可点击
      env.downloads.downloadingHashes.add(_kugouSong.hash);
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('下载中'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('下载中'), findsOneWidget);
      await tester.tap(find.text('下载中'));
      await tester.pump();
      expect(env.downloads.downloadCalls, hasLength(1));
      Navigator.of(tester.element(find.text('下载中'))).pop();
      await tester.pumpAndSettle();

      // 已下载 -> 显示「已下载」
      env.downloads.downloadingHashes.clear();
      env.downloads.downloadedHashes.add(_kugouSong.hash);
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('已下载'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('已下载'), findsOneWidget);
      Navigator.of(tester.element(find.text('已下载'))).pop();
      await tester.pumpAndSettle();

      // 本地歌曲 -> 不显示下载入口
      await _pumpPlayer(tester, song: _localSong, size: const Size(390, 844));
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('下载'), findsNothing);
      expect(find.text('已下载'), findsNothing);
    });

    testWidgets('封面快捷菜单包含下载入口，本地歌曲不展示下载', (tester) async {
      final env = await _pumpPlayer(
        tester,
        song: _kugouSong,
        size: const Size(390, 844),
      );

      // 点击封面区域打开快捷菜单
      await tester.tap(find.byType(AspectRatio).first);
      await tester.pumpAndSettle();
      expect(find.text('定时关闭'), findsOneWidget);
      expect(find.text('下载'), findsOneWidget);
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(env.downloads.downloadCalls, hasLength(1));

      // 本地歌曲打开封面快捷菜单无下载按钮
      await _pumpPlayer(tester, song: _localSong, size: const Size(390, 844));
      await tester.tap(find.byType(AspectRatio).first);
      await tester.pumpAndSettle();
      expect(find.text('定时关闭'), findsOneWidget);
      expect(find.text('下载'), findsNothing);
    });
  });

  group('Android 横屏 PlayerPage 恢复详细信息 / 评论 / 节奏游戏入口', () {
    testWidgets('非车机模式 Android 横屏恢复详细信息、查看评论、音乐游戏、下载与右侧评论按钮', (tester) async {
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

      // 横屏更多菜单包含详细信息、查看评论、下载、音乐游戏
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('详细信息'), findsOneWidget);
      expect(find.text('查看评论'), findsOneWidget);
      expect(find.text('下载'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('进入音乐游戏'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('进入音乐游戏'), findsOneWidget);
      expect(find.text('播放页音乐游戏'), findsOneWidget);

      // 点击下载仍能正常入队
      await tester.scrollUntilVisible(
        find.text('下载'),
        -150,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(env.downloads.downloadCalls, hasLength(1));
    });

    testWidgets('车机模式 Android 横屏隐藏详细信息、评论与音乐游戏，但保留下载入口', (tester) async {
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

      // 更多菜单隐藏详细信息、查看评论、音乐游戏，但保留下载
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('详细信息'), findsNothing);
      expect(find.text('查看评论'), findsNothing);
      expect(find.text('进入音乐游戏'), findsNothing);
      expect(find.text('播放页音乐游戏'), findsNothing);
      expect(find.text('下载'), findsOneWidget);
    });
  });
}
