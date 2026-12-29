import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

import '../adaptive_layout.dart';
import '../widgets/liquid_glass_ui.dart';
import '../widgets/settings_tiles.dart';
import '../widgets/state_selector.dart';
import '../widgets/status_bar_overlay.dart';

import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import 'personalization_settings_page.dart';

/// 外观设置页：主题配色、字体、横屏与车机、视觉特效。
class AppearanceSettingsPage extends StatelessWidget {
  const AppearanceSettingsPage({
    super.key,
    required this.theme,
    required this.player,
  });

  final ThemeController theme;
  final PlayerController player;

  String _fontScaleLabel(double scale) {
    if (scale >= 1.2) return '特大';
    if (scale >= 1.1) return '大';
    return '标准';
  }

  Future<void> _selectCarModeScale(BuildContext context) async {
    final scaleLabels = <double, String>{
      0.85: '0.85x（紧凑 / 较低 DPI）',
      1.0: '1.0x（标准）',
      1.15: '1.15x（适度放大 / 默认推荐）',
      1.3: '1.3x（大号 / 宽屏）',
      1.5: '1.5x（特大 / 远视距）',
    };

    final selected = await showModalBottomSheet<double>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '车机界面缩放',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                for (final scale in ThemeController.carModeScaleOptions) ...[
                  ListTile(
                    title: Text(scaleLabels[scale] ?? '${scale}x'),
                    trailing: theme.carModeScale == scale
                        ? Icon(
                            Icons.check_rounded,
                            color: Theme.of(sheetContext).colorScheme.primary,
                          )
                        : null,
                    onTap: () => Navigator.of(sheetContext).pop(scale),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );

    if (selected != null) {
      await theme.setCarModeScale(selected);
    }
  }

  Future<void> _selectFontScale(BuildContext context) async {
    final selected = await showModalBottomSheet<double>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '字体大小',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                for (final scale in ThemeController.fontScaleOptions) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      scale == theme.fontScale
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_off_rounded,
                      color: scale == theme.fontScale
                          ? colorScheme.primary
                          : colorScheme.onSurfaceVariant,
                    ),
                    title: Text(_fontScaleLabel(scale)),
                    subtitle: Text(
                      scale == 1.0
                          ? '默认大小'
                          : scale == 1.1
                          ? '整体放大 10%'
                          : '整体放大 20%',
                    ),
                    onTap: () => Navigator.of(sheetContext).pop(scale),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
    if (selected != null) {
      await theme.setFontScale(selected);
    }
  }

  Future<void> _selectThemeMode(BuildContext context) async {
    final colorScheme = Theme.of(context).colorScheme;
    final options = [
      (ThemeMode.system, '跟随系统', '自动匹配系统深浅色设置'),
      (ThemeMode.light, '浅色模式', '强制保持浅色外观'),
      (ThemeMode.dark, '深色模式', '强制保持夜间深色外观'),
    ];
    final selected = await showModalBottomSheet<ThemeMode>(
      context: context,
      showDragHandle: true,
      backgroundColor: colorScheme.surface,
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '外观模式',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                for (final item in options) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      item.$1 == theme.themeMode
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_off_rounded,
                      color: item.$1 == theme.themeMode
                          ? colorScheme.primary
                          : colorScheme.onSurfaceVariant,
                    ),
                    title: Text(item.$2),
                    subtitle: Text(item.$3),
                    onTap: () => Navigator.of(sheetContext).pop(item.$1),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
    if (selected != null) {
      await theme.setThemeMode(selected);
    }
  }

  /// 视觉特效总开关：同时控制液态玻璃动效与歌词景深模糊。
  Future<void> _setVisualEffects(bool enabled) async {
    await theme.setLiquidGlassEnabled(enabled);
    await player.setLyricBlurEnabled(enabled);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return StatusBarOverlay(
      brightness: colorScheme.brightness,
      child: LiquidGlassBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            title: const Text('外观'),
          ),
          body: AdaptiveContentPadding(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
              children: [
                const SettingsSectionHeader(title: '主题与配色'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    SettingsTile(
                      icon: Icons.palette_rounded,
                      title: '皮肤与背景',
                      subtitle: '配色方案与自定义全局背景图',
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => PersonalizationSettingsPage(
                            themeController: theme,
                          ),
                        ),
                      ),
                    ),
                    const SettingsDivider(),
                    ListenableSelector<String>(
                      listenable: theme,
                      selector: () => theme.themeModeLabel,
                      builder: (context, label, _) {
                        return SettingsTile(
                          icon: Icons.dark_mode_rounded,
                          title: '外观模式',
                          subtitle: label,
                          onTap: () => _selectThemeMode(context),
                        );
                      },
                    ),
                    const SettingsDivider(),
                    ListenableSelector<double>(
                      listenable: theme,
                      selector: () => theme.fontScale,
                      builder: (context, scale, _) {
                        return SettingsTile(
                          icon: Icons.text_fields_rounded,
                          title: '字体大小',
                          subtitle: _fontScaleLabel(scale),
                          onTap: () => _selectFontScale(context),
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                const SettingsSectionHeader(title: '屏幕与布局'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    if (kIsWeb ||
                        (defaultTargetPlatform != TargetPlatform.macOS &&
                            defaultTargetPlatform != TargetPlatform.windows &&
                            defaultTargetPlatform != TargetPlatform.linux)) ...[
                      ListenableSelector<bool>(
                        listenable: theme,
                        selector: () => theme.landscapeEnabled,
                        builder: (context, enabled, _) {
                          return SettingsSwitchTile(
                            icon: Icons.screen_rotation_rounded,
                            title: '横屏模式',
                            subtitle: '允许手机横屏时自动旋转（平板默认开启）',
                            value: enabled,
                            onChanged: (value) {
                              theme.setLandscapeEnabled(
                                value,
                                AdaptiveLayout.isTablet(context),
                              );
                            },
                          );
                        },
                      ),
                      const SettingsDivider(),
                    ],
                    ListenableSelector<({bool enabled, double scale})>(
                      listenable: theme,
                      selector: () => (
                        enabled: theme.carModeEnabled,
                        scale: theme.carModeScale,
                      ),
                      builder: (context, carMode, _) {
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SettingsSwitchTile(
                              icon: Icons.directions_car_rounded,
                              title: '车机模式',
                              subtitle: '横屏时使用左侧播放面板布局并放大文字',
                              value: carMode.enabled,
                              onChanged: (value) =>
                                  theme.setCarModeEnabled(value),
                            ),
                            if (carMode.enabled) ...[
                              const SettingsDivider(),
                              SettingsTile(
                                icon: Icons.aspect_ratio_rounded,
                                title: '车机界面缩放',
                                subtitle: '${carMode.scale}x',
                                onTap: () => _selectCarModeScale(context),
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                const SettingsSectionHeader(title: '视觉特效'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    ListenableSelector<bool>(
                      listenable: theme,
                      selector: () => theme.liquidGlassEnabled,
                      builder: (context, enabled, _) {
                        return SettingsSwitchTile(
                          icon: Icons.blur_linear_rounded,
                          title: '视觉特效',
                          subtitle: '全屏流体极光、悬浮磨砂质感与歌词景深模糊（若掉帧建议关闭）',
                          value: enabled,
                          onChanged: _setVisualEffects,
                        );
                      },
                    ),
                    const SettingsDivider(),
                    ListenableSelector<bool>(
                      listenable: theme,
                      selector: () => theme.coverCrossfadeEnabled,
                      builder: (context, enabled, _) {
                        return SettingsSwitchTile(
                          icon: Icons.gradient_rounded,
                          title: '切歌封面过渡动画',
                          subtitle: '切歌时封面与背景淡入淡出，可独立开启',
                          value: enabled,
                          onChanged: (value) =>
                              theme.setCoverCrossfadeEnabled(value),
                        );
                      },
                    ),
                    const SettingsDivider(),
                    ListenableSelector<double>(
                      listenable: theme,
                      selector: () => theme.playerBackgroundBlur,
                      builder: (context, blur, _) {
                        return SettingsSliderTile(
                          icon: Icons.blur_on_rounded,
                          title: '播放器背景模糊',
                          subtitle: '独立调节播放页背景，0 表示关闭模糊',
                          value: blur,
                          min: 0,
                          max: ThemeController.maxPlayerBackgroundBlur,
                          step: ThemeController.playerBackgroundBlurStep,
                          unit: 'px',
                          onChanged: (value) =>
                              theme.setPlayerBackgroundBlur(value),
                        );
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
