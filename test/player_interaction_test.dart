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
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AudioHandler extends MusicAudioHandler {
  @override
  Future<void> seek(Duration position) async {}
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

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    for (final name in channels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), (call) async {
            if (name == 'com.ryanheise.just_audio.methods') {
              return call.method == 'init'
                  ? {'id': 'player-interaction-test'}
                  : {};
            }
            if (call.method == 'checkPermission') return true;
            if (name == 'kgka_music_hl/super_lyric') return true;
            return null;
          });
    }
  });

  tearDown(() {
    for (final name in channels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), null);
    }
  });

  Future<PlayerController> openPlayer(
    WidgetTester tester, {
    Size size = const Size(412, 915),
    VoidCallback? onClose,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final theme = ThemeController();
    await theme.setCarModeEnabled(false);
    final client = ApiClient();
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService());
    final player = PlayerController(api, _AudioHandler());
    await player.settingsRestored;
    player.currentSong = Song(
      id: 'song',
      title: '测试',
      artist: '歌手',
      hash: 'test',
    );
    player.duration = const Duration(minutes: 3);
    player.lyrics = List.generate(
      60,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Line $i',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(player: player, auth: auth, onClose: onClose),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() {
      player.dispose();
      auth.dispose();
      theme.dispose();
      client.close();
    });
    return player;
  }

  Future<void> swipe(WidgetTester tester, double dx) async {
    await tester.drag(find.byType(PageView).first, Offset(dx, 0));
    await tester.pumpAndSettle();
  }

  final view = find.byType(BlurredLyricView);
  testWidgets('暂停时切页、跳转和返回封面都同步当前歌词', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.activeIndexNotifiter.value, 20);
    await player.seek(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(controller.activeIndexNotifiter.value, 10);
    await swipe(tester, 340);
    expect(find.text('Line 10', findRichText: true), findsOneWidget);
    expect(player.isPlaying, isFalse);
  });
  testWidgets('暂停浏览不回弹，点击选中时间立即跳转并保持暂停', (tester) async {
    final player = await openPlayer(tester);
    await player.setLyricOffsetMs(500);
    await player.seek(const Duration(seconds: 61));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    await tester.drag(view, const Offset(0, -210));
    await tester.pumpAndSettle();
    final selected = controller.selectedIndexNotifier.value;
    expect(selected, greaterThan(20));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(controller.selectedIndexNotifier.value, selected);
    expect(controller.activeIndexNotifiter.value, 20);
    expect(player.position, const Duration(seconds: 61));
    expect(find.byTooltip('继续播放'), findsOneWidget);
    final jump = find.textContaining('  Line $selected');
    await tester.tap(jump);
    await tester.pumpAndSettle();
    expect(controller.isSelectingNotifier.value, isFalse);
    expect(controller.activeIndexNotifiter.value, selected);
    expect(player.position, Duration(seconds: selected * 3, milliseconds: 500));
    expect(player.isPlaying, isFalse);
  });

  testWidgets('直接点歌词行只跳转一次，回到当前只移动视口', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(seconds: 60));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    await tester.drag(view, const Offset(0, 220));
    await tester.pumpAndSettle();
    final revision = player.seekRevision;
    await tester.tap(find.byTooltip('回到当前歌词'));
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(controller.isSelectingNotifier.value, isFalse);
    await tester.drag(view, const Offset(0, -180));
    await tester.pumpAndSettle();
    final target = controller.selectedIndexNotifier.value;
    final rect = tester.getRect(view);
    await tester.tapAt(Offset(rect.center.dx, rect.top + rect.height * 0.43));
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision + 1);
    expect(player.position, Duration(seconds: target * 3));
    expect(controller.isSelectingNotifier.value, isFalse);
  });

  testWidgets('播放中浏览继续更新当前行，停止浏览后恢复跟随', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(seconds: 60));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    player.isPlaying = true;
    await player.seek(const Duration(seconds: 60));
    await tester.pump();
    await tester.drag(view, const Offset(0, 230));
    await tester.pump(const Duration(milliseconds: 500));
    player.position = const Duration(seconds: 66);
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.isSelectingNotifier.value, isTrue);
    expect(controller.activeIndexNotifiter.value, 22);
    expect(controller.selectedIndexNotifier.value, isNot(22));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 1));
    expect(controller.isSelectingNotifier.value, isFalse);
    expect(controller.selectedIndexNotifier.value, 22);
    player.isPlaying = false;
    await player.seek(const Duration(seconds: 66));
    await tester.pumpAndSettle();
  });
}
