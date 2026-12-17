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
}
