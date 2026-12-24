import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ThemeController 外观模式测试', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('默认主题模式为跟随系统', () {
      final controller = ThemeController();
      expect(controller.themeMode, ThemeMode.system);
      expect(controller.themeModeLabel, '跟随系统');
    });

    test('切换主题模式并持久化生效', () async {
      final controller = ThemeController();
      await controller.setThemeMode(ThemeMode.dark);
      expect(controller.themeMode, ThemeMode.dark);
      expect(controller.themeModeLabel, '深色模式');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('theme.mode'), 'dark');

      // 重新加载后应保持深色模式
      final reloadedController = ThemeController();
      await reloadedController.load();
      expect(reloadedController.themeMode, ThemeMode.dark);

      // 切换浅色模式
      await reloadedController.setThemeMode(ThemeMode.light);
      expect(reloadedController.themeMode, ThemeMode.light);
      expect(reloadedController.themeModeLabel, '浅色模式');
      expect(prefs.getString('theme.mode'), 'light');
    });
    test('液态玻璃开关默认开启并支持切换与持久化', () async {
      final controller = ThemeController();
      expect(controller.liquidGlassEnabled, isTrue);

      await controller.setLiquidGlassEnabled(false);
      expect(controller.liquidGlassEnabled, isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('theme.liquid_glass_enabled'), isFalse);

      final reloaded = ThemeController();
      await reloaded.load();
      expect(reloaded.liquidGlassEnabled, isFalse);
    });

    test('自定义主题色仍会进入全局 ColorScheme', () {
      const preset = Color(0xFFD63B4A);
      final light = AppTheme.light(seedColor: preset);
      final dark = AppTheme.dark(seedColor: preset);

      expect(light.colorScheme.primary, preset);
      expect(
        dark.colorScheme.primary,
        isNot(AppTheme.dark().colorScheme.primary),
      );
    });
  });

  group('播放器背景模糊设置', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('未配置时默认 30px（旧版视觉特效开启）', () async {
      final controller = ThemeController();
      await controller.load();
      expect(controller.playerBackgroundBlur, 30.0);
    });

    test('刻度间隔为 5px，范围 0~80', () {
      expect(ThemeController.playerBackgroundBlurStep, 5.0);
      expect(ThemeController.maxPlayerBackgroundBlur, 80.0);
      expect(ThemeController.defaultPlayerBackgroundBlur, 30.0);
    });

    test('升级兼容：未存过滑块且旧版视觉特效关闭时默认不模糊', () async {
      SharedPreferences.setMockInitialValues({
        'theme.liquid_glass_enabled': false,
      });
      final controller = ThemeController();
      await controller.load();
      expect(
        controller.playerBackgroundBlur,
        0.0,
        reason: '旧版关掉视觉特效的用户升级后不应突然多出模糊',
      );
    });

    test('升级兼容：已存过滑块值时以滑块值为准，不再跟随视觉特效', () async {
      SharedPreferences.setMockInitialValues({
        'theme.liquid_glass_enabled': false,
        'theme.player_bg_blur': 45.0,
      });
      final controller = ThemeController();
      await controller.load();
      expect(controller.playerBackgroundBlur, 45.0);
    });

    test('设置值会对齐到 5px 刻度并持久化', () async {
      final controller = ThemeController();
      await controller.setPlayerBackgroundBlur(23);
      expect(controller.playerBackgroundBlur, 25.0);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('theme.player_bg_blur'), 25.0);

      final reloaded = ThemeController();
      await reloaded.load();
      expect(reloaded.playerBackgroundBlur, 25.0);
    });

    test('超出范围的值被夹到 0~80', () async {
      final controller = ThemeController();
      await controller.setPlayerBackgroundBlur(-10);
      expect(controller.playerBackgroundBlur, 0.0);

      await controller.setPlayerBackgroundBlur(100);
      expect(controller.playerBackgroundBlur, 80.0);
    });

    test('加载时手写首选项里的非刻度值也会被对齐', () async {
      SharedPreferences.setMockInitialValues({
        'theme.player_bg_blur': 37.0,
      });
      final controller = ThemeController();
      await controller.load();
      expect(controller.playerBackgroundBlur, 35.0);
    });

    test('设置相同值不重复通知', () async {
      final controller = ThemeController();
      await controller.load();
      var notifications = 0;
      controller.addListener(() => notifications++);
      await controller.setPlayerBackgroundBlur(30);
      expect(notifications, 0);
      await controller.setPlayerBackgroundBlur(35);
      expect(notifications, 1);
    });
  });

  group('切歌封面过渡设置', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('默认开启', () async {
      final controller = ThemeController();
      await controller.load();
      expect(controller.coverCrossfadeEnabled, isTrue);
    });

    test('关闭后持久化，重新加载仍为关闭', () async {
      final controller = ThemeController();
      await controller.setCoverCrossfadeEnabled(false);
      expect(controller.coverCrossfadeEnabled, isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('theme.cover_crossfade_enabled'), isFalse);

      final reloaded = ThemeController();
      await reloaded.load();
      expect(reloaded.coverCrossfadeEnabled, isFalse);
    });
  });
}
