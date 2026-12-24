import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/desktop_lyrics_settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/silent_audio_player.dart';

const _channel = MethodChannel('kgka_music_hl/desktop_lyrics');

void main() {
  void lyricsTest(
    TargetPlatform platform,
    String name,
    Future<void> Function(WidgetTester, PlayerController, List<MethodCall>) run,
  ) {
    testWidgets(name, (tester) async {
      SharedPreferences.setMockInitialValues({
        'settings.desktop_lyrics_enabled': true,
      });
      final calls = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call);
        return call.method == 'checkPermission' ? true : null;
      });
      debugDefaultTargetPlatformOverride = platform;
      final client = ApiClient();
      final player = PlayerController(
        MusicApi(client),
        MusicAudioHandler(player: SilentAudioPlayer()),
      );
      try {
        await player.settingsRestored;
        await run(tester, player, calls);
      } finally {
        player.dispose();
        client.close();
        messenger.setMockMethodCallHandler(_channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  lyricsTest(TargetPlatform.macOS, 'macOS 空队列加入首曲后状态栏显示曲名', (
    tester,
    player,
    calls,
  ) async {
    const song = Song(id: '1', title: '稻香', artist: '周杰伦', hash: 'DX1');
    final added = await player.addToQueue(song);
    expect(added, isTrue);
    await tester.pump();

    final showCall = calls.where((c) => c.method == 'show').lastOrNull;
    expect(showCall, isNotNull);
    expect((showCall!.arguments as Map)['title'], '稻香');
  });
  lyricsTest(TargetPlatform.android, 'Android 空队列预览首屏、后台返回、窗口就绪和离开设置页', (
    tester,
    player,
    calls,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: DesktopLyricsSettingsPage(player: player)),
    );
    await tester.pumpAndSettle();

    final initial = calls.singleWhere((c) => c.method == 'show');
    expect((initial.arguments as Map)['current'], 'KA Music 桌面歌词样式预览');
    expect((initial.arguments as Map)['next'], '调整字体、颜色与透明度实时生效');
    expect((initial.arguments as Map)['isPlaying'], isFalse);
    player.setAppForeground(false);
    await tester.pump();
    calls.clear();
    player.setAppForeground(true);
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'show'), hasLength(1));
    expect(calls.where((c) => c.method == 'hide'), isEmpty);

    // 冷启动期间丢弃首批更新，原生窗口就绪后仍要收到完整内容。
    calls.clear();
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onVisibilityChanged', {'visible': true}),
      ),
      (_) {},
    );
    await tester.pump();
    final update = calls.singleWhere((c) => c.method == 'updateLyrics');
    expect((update.arguments as Map)['current'], 'KA Music 桌面歌词样式预览');
    calls.clear();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(calls.where((c) => c.method == 'hide'), hasLength(1));
  });
}
