import "dart:convert";

import "package:flutter/foundation.dart";
import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:flutter_test/flutter_test.dart";
import "package:kgka_music_hl/controllers/player_controller.dart";
import "package:kgka_music_hl/core/api_client.dart";
import "package:kgka_music_hl/services/desktop_lyrics_service.dart";
import "package:kgka_music_hl/services/music_api.dart";
import "package:kgka_music_hl/services/music_audio_handler.dart";
import "package:kgka_music_hl/ui/pages/desktop_lyrics_settings_page.dart";
import "package:shared_preferences/shared_preferences.dart";

import 'support/silent_audio_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("com.ryanheise.just_audio.methods"),
          (call) async {
            if (call.method == "init") return {"id": "test_id"};
            if (call.method == "dispose") return {};
            return {};
          },
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("com.ryanheise.audio_service.client.methods"),
          (call) async => {},
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("com.ryanheise.audio_service.handler.methods"),
          (call) async => {},
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/audio_effects"),
          (call) async => null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/super_lyric"),
          (call) async => true,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/bluetooth_lyrics"),
          (call) async => null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/desktop_lyrics"),
          (call) async {
            if (call.method == "checkPermission") return true;
            return null;
          },
        );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("com.ryanheise.just_audio.methods"),
          null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("com.ryanheise.audio_service.client.methods"),
          null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/desktop_lyrics"),
          null,
        );
  });

  test("用户临时关闭桌面歌词悬浮窗不会清空持久化设置，点开软件切回前台自动恢复自启动", () async {
    SharedPreferences.setMockInitialValues({
      "settings.desktop_lyrics_enabled": true,
    });

    final api = MusicApi(ApiClient());
    final handler = MusicAudioHandler();
    final player = PlayerController(api, handler);

    await player.settingsRestored;
    expect(player.desktopLyricsEnabled, isTrue);
    expect(player.isDesktopLyricsUserDismissed, isFalse);

    // 模拟原生桌面歌词悬浮窗被用户点击关闭按钮（userClosed: true）
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          "kgka_music_hl/desktop_lyrics",
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall("onVisibilityChanged", {
              "visible": false,
              "userClosed": true,
            }),
          ),
          (data) {},
        );

    // 持久化开关依然开启，但标记为本次临时关闭
    expect(player.desktopLyricsEnabled, isTrue);
    expect(player.isDesktopLyricsUserDismissed, isTrue);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool("settings.desktop_lyrics_enabled"), isTrue);

    // 用户“点开软件”（应用切回前台）
    player.setAppForeground(true);

    // 临时关闭状态被自动重置，自启动恢复
    expect(player.isDesktopLyricsUserDismissed, isFalse);
    expect(player.desktopLyricsEnabled, isTrue);

    // 用户在设置中主动关闭
    await player.setDesktopLyricsEnabled(false);
    expect(player.desktopLyricsEnabled, isFalse);
    expect(prefs.getBool("settings.desktop_lyrics_enabled"), isFalse);

    // 用户在设置中再次开启
    await player.setDesktopLyricsEnabled(true);
    expect(player.desktopLyricsEnabled, isTrue);
    expect(player.isDesktopLyricsUserDismissed, isFalse);
    expect(prefs.getBool("settings.desktop_lyrics_enabled"), isTrue);
  });

  test("在设置预览桌面歌词时会重置临时关闭状态", () async {
    SharedPreferences.setMockInitialValues({
      "settings.desktop_lyrics_enabled": true,
    });

    final api = MusicApi(ApiClient());
    final handler = MusicAudioHandler();
    final player = PlayerController(api, handler);

    await player.settingsRestored;

    // 触发临时关闭
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          "kgka_music_hl/desktop_lyrics",
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall("onVisibilityChanged", {
              "visible": false,
              "userClosed": true,
            }),
          ),
          (data) {},
        );
    expect(player.isDesktopLyricsUserDismissed, isTrue);

    // 进入桌面歌词设置页开启预览
    await player.setDesktopLyricsPreviewVisible(true);
    expect(player.isDesktopLyricsUserDismissed, isFalse);
  });

  test("原生抛出 PlatformException（如 Android 后台启动受限）时所有桌面歌词方法均安全兜底", () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/desktop_lyrics"),
          (call) async => throw PlatformException(
            code: "service_start_blocked",
            message: "Not allowed to start service in background",
          ),
        );

    final service = DesktopLyricsService();
    expect(await service.checkPermission(), isFalse);
    await service.requestPermission();
    expect(await service.show(title: "歌名", artist: "歌手"), isFalse);
    await service.hide();
    await service.updateLyrics(current: "当前句", next: "下一句");
    await service.updatePlayState(isPlaying: true);
    await service.updateKaraokeProgress(
      progress: 0.5,
      lineDuration: const Duration(seconds: 3),
      isPlaying: true,
    );
    await service.updateSettings(const DesktopLyricsSettings());
    await service.setAppForeground(isForeground: false);
    expect(await service.isVisible(), isFalse);
  });

  testWidgets("Android 悬浮窗/通知栏解锁或锁定回调双向同步 PlayerController、持久化与设置页开关", (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({
      "settings.desktop_lyrics_enabled": true,
    });
    final api = MusicApi(ApiClient());
    final handler = MusicAudioHandler(player: SilentAudioPlayer());
    final player = PlayerController(api, handler);
    try {
      await player.settingsRestored;
      await tester.pumpWidget(
        MaterialApp(home: DesktopLyricsSettingsPage(player: player)),
      );
      await tester.pump();
      expect(player.desktopLyricsSettings.locked, isFalse);

      // 模拟原生通知栏或悬浮窗发送 onSettingsChanged（locked=true, passthrough=true）
      const codec = StandardMethodCodec();
      final lockCall = codec.encodeMethodCall(
        const MethodCall("onSettingsChanged", {
          "locked": true,
          "passthrough": true,
        }),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        "kgka_music_hl/desktop_lyrics",
        lockCall,
        (_) {},
      );
      await tester.pump();
      expect(player.desktopLyricsSettings.locked, isTrue);
      expect(player.desktopLyricsSettings.passthrough, isTrue);
      final prefs = await SharedPreferences.getInstance();
      final saved =
          jsonDecode(prefs.getString("settings.desktop_lyrics_settings")!)
              as Map<String, dynamic>;
      expect(saved["locked"], isTrue);
      expect(saved["passthrough"], isTrue);

      // 设置页同步显示“解锁悬浮窗”提示文案，且开关已切换为开。
      await tester.scrollUntilVisible(find.text('锁定位置'), 200);
      await tester.pump();
      expect(find.textContaining("解锁悬浮窗"), findsOneWidget);
      final lockSwitch = tester.widget<Switch>(find.byType(Switch).first);
      expect(lockSwitch.value, isTrue);

      // 用户拒绝通知时，设置页也必须能恢复悬浮窗的点击和拖动。
      await tester.ensureVisible(find.byType(Switch).first);
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(player.desktopLyricsSettings.locked, isFalse);
      expect(player.desktopLyricsSettings.passthrough, isFalse);
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(player.desktopLyricsSettings.locked, isTrue);
      expect(player.desktopLyricsSettings.passthrough, isTrue);

      // 模拟通知栏点击「解锁悬浮窗」发回 locked=false, passthrough=false
      final unlockCall = codec.encodeMethodCall(
        const MethodCall("onSettingsChanged", {
          "locked": false,
          "passthrough": false,
        }),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        "kgka_music_hl/desktop_lyrics",
        unlockCall,
        (_) {},
      );
      // 回调先保存偏好再通知设置页重建。
      await tester.pumpAndSettle();
      expect(player.desktopLyricsSettings.locked, isFalse);
      expect(player.desktopLyricsSettings.passthrough, isFalse);
      expect(tester.widget<Switch>(find.byType(Switch).first).value, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      player.dispose();
      await handler.close();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test("macOS 平台不向系统通道发送无意义的 updateKaraokeProgress", () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("kgka_music_hl/macos_system"),
          (call) async {
            calls.add(call.method);
            return null;
          },
        );
    try {
      final service = DesktopLyricsService();
      expect(DesktopLyricsService.supportsKaraokeProgress, isFalse);
      await service.updateKaraokeProgress(
        progress: 0.5,
        lineDuration: const Duration(seconds: 3),
        isPlaying: true,
      );
      expect(calls, isEmpty);
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel("kgka_music_hl/macos_system"),
            null,
          );
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
