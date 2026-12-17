import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../widgets/liquid_glass_ui.dart';
import '../design_tokens.dart';
import '../widgets/app_section.dart';
import '../widgets/status_bar_overlay.dart';

import '../../config/app_config.dart';
import '../../controllers/auth_controller.dart';
import '../../controllers/download_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../controllers/local_music_controller.dart';
import '../../services/app_update_service.dart';
import '../../services/cache_service.dart';
import '../../services/music_api.dart';
import '../../services/search_ui_settings.dart';
import '../widgets/audio_effects_sheet.dart';
import '../widgets/audio_quality_sheet.dart';
import '../widgets/toast.dart';
import 'about_page.dart';
import 'log_viewer_page.dart';
import 'audio_interruption_settings_page.dart';
import 'desktop_lyrics_settings_page.dart';
import 'personalization_settings_page.dart';
import 'vip_info_page.dart';
import 'playback_history_page.dart';
import 'playback_stats_page.dart';
import '../adaptive_layout.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.theme,
    this.localMusic,
    this.cache,
    this.downloads,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final ThemeController theme;
  final LocalMusicController? localMusic;
  final CacheService? cache;
  final DownloadController? downloads;

  String _fontScaleLabel(double scale) {
    if (scale >= 1.2) return '特大';
    if (scale >= 1.1) return '大';
    return '标准';
  }

  Future<void> _selectCarModeScale(
    BuildContext context,
    ThemeController theme,
  ) async {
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

  Future<void> _selectFontScale(
    BuildContext context,
    ThemeController theme,
  ) async {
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

  Future<void> _selectThemeMode(
    BuildContext context,
    ThemeController theme,
  ) async {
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

  void _openVipInfo(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => VipInfoPage(api: api, auth: auth),
      ),
    );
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
            title: const Text('设置'),
          ),
          body: AnimatedBuilder(
            animation: Listenable.merge([
              auth,
              auth.vipClaim,
              player,
              ?localMusic,
              ?downloads,
              theme,
            ]),
            builder: (context, _) {
              return AdaptiveContentPadding(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
                  children: [
                    // Account section
                    _SectionHeader(title: '账号'),
                    const SizedBox(height: 8),
                    _SettingsCard(
                      children: [
                        _SettingsTile(
                          icon: Icons.sync_rounded,
                          iconColor: colorScheme.primary,
                          title: '同步个人信息',
                          subtitle: '刷新头像、昵称和歌单数据',
                          loading: auth.isLoading,
                          onTap: auth.isLoading
                              ? null
                              : () => auth.refreshProfile(),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.workspace_premium_rounded,
                          iconColor: const Color(0xFFE8A33D),
                          title: '我的 VIP',
                          subtitle: auth.vipInfo?.hasActiveVip == true
                              ? '${auth.vipInfo!.displayLabel}${auth.vipInfo!.primaryEndTime != null ? ' · ${auth.vipInfo!.primaryEndTime} 到期' : ''}'
                              : 'VIP 状态与每日福利',
                          onTap: () => _openVipInfo(context),
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.card_giftcard_rounded,
                          iconColor: const Color(0xFFE8A33D),
                          title: '自动签到领取 VIP',
                          subtitle:
                              auth.vipClaim.lastMessage ??
                              '每日打开应用自动签到并升级概念版 VIP',
                          value: auth.vipClaim.autoEnabled,
                          onChanged: (enabled) => auth.vipClaim.setAutoEnabled(
                            enabled,
                            session: auth.session,
                          ),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.logout_rounded,
                          iconColor: colorScheme.error,
                          title: '退出登录',
                          titleColor: colorScheme.error,
                          onTap: auth.isLoading
                              ? null
                              : () => _confirmLogout(context),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    // Playback section
                    _SectionHeader(title: '播放'),
                    const SizedBox(height: 8),
                    _SettingsCard(
                      children: [
                        _SettingsTile(
                          icon: Icons.high_quality_rounded,
                          iconColor: colorScheme.primary,
                          title: '默认音质',
                          subtitle: player.audioQuality.label,
                          onTap: () => _selectDefaultAudioQuality(context),
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.auto_awesome_rounded,
                          iconColor: colorScheme.primary,
                          title: '智能音质',
                          subtitle: '播放失败时自动降级音质重试',
                          value: player.smartQualityEnabled,
                          onChanged: player.setSmartQualityEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.power_settings_new_rounded,
                          iconColor: colorScheme.primary,
                          title: '开机自启播放',
                          subtitle: '打开应用时自动加载并播放推荐歌单',
                          value: player.autoPlayOnStartupEnabled,
                          onChanged: player.setAutoPlayOnStartupEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.history_rounded,
                          iconColor: colorScheme.primary,
                          title: '恢复上次播放列表',
                          subtitle: '打开应用时自动加载并播放上一次播放的列表（与开机自启播放互斥）',
                          value: player.resumeLastPlaylistOnStartupEnabled,
                          onChanged:
                              player.setResumeLastPlaylistOnStartupEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.bluetooth_audio_rounded,
                          iconColor: colorScheme.primary,
                          title: '连接新音频设备自动播放',
                          subtitle: '连接蓝牙或耳机时自动恢复播放',
                          value: player.autoPlayOnDeviceConnected,
                          onChanged: player.setAutoPlayOnDeviceConnected,
                        ),
                        if (player.isBluetoothLyricsSupported) ...[
                          _SettingsDivider(),
                          _SettingsSwitchTile(
                            icon: Icons.directions_car_rounded,
                            iconColor: colorScheme.primary,
                            title: '车载蓝牙歌词',
                            subtitle: '通过蓝牙媒体标题同步实时歌词，也支持车载歌词 App',
                            value: player.bluetoothLyricsEnabled,
                            onChanged: player.setBluetoothLyricsEnabled,
                          ),
                          if (player.bluetoothLyricsEnabled) ...[
                            _SettingsDivider(),
                            _SettingsSwitchTile(
                              icon: Icons.watch_rounded,
                              iconColor: colorScheme.primary,
                              title: '蓝牙标题显示歌词',
                              subtitle: '普通车机、手环需开启；关闭后媒体标题显示歌名',
                              value: player.bluetoothLyricsTitleSyncEnabled,
                              onChanged:
                                  player.setBluetoothLyricsTitleSyncEnabled,
                            ),
                          ],
                        ],
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.volume_up_rounded,
                          iconColor: colorScheme.primary,
                          title: '音量均衡',
                          subtitle: '降低各首歌曲音量差异，自动控制音量',
                          value: player.volumeNormalizationEnabled,
                          onChanged: player.setVolumeNormalizationEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.graphic_eq_rounded,
                          iconColor: colorScheme.primary,
                          title: '音效',
                          subtitle: player.audioEffectsLabel,
                          onTap: () => showAudioEffectsSheet(
                            context: context,
                            player: player,
                          ),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.bar_chart_rounded,
                          iconColor: colorScheme.primary,
                          title: '播放统计',
                          subtitle: '听歌时长、最常听歌手等',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => PlaybackStatsPage(player: player),
                            ),
                          ),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.history_rounded,
                          iconColor: colorScheme.primary,
                          title: '播放历史',
                          subtitle: '最近播放的歌曲',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => PlaybackHistoryPage(
                                api: api,
                                auth: auth,
                                player: player,
                              ),
                            ),
                          ),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.block_rounded,
                          title: '后台打断机制',
                          subtitle: _audioInterruptionSummary(player),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) =>
                                  AudioInterruptionSettingsPage(player: player),
                            ),
                          ),
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.bar_chart_rounded,
                          iconColor: colorScheme.primary,
                          title: '增加听歌时长',
                          subtitle: '每播放 30 分钟自动同步一次',
                          value: player.addListeningTimeEnabled,
                          onChanged: player.setAddListeningTimeEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.stay_current_portrait_rounded,
                          iconColor: colorScheme.primary,
                          title: '播放页面保持屏幕常亮',
                          subtitle: '开启后全屏播放页保持常亮，关闭后跟随系统自动休眠',
                          value: player.keepScreenOnEnabled,
                          onChanged: player.setKeepScreenOnEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.blur_on_rounded,
                          iconColor: colorScheme.primary,
                          title: '歌词非高亮行高斯模糊',
                          subtitle: '全屏歌词非当前行呈现景深模糊效果（默认关闭，若卡顿建议关闭）',
                          value: player.lyricBlurEnabled,
                          onChanged: player.setLyricBlurEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.sports_esports_rounded,
                          iconColor: colorScheme.primary,
                          title: '播放页音乐游戏',
                          subtitle: '在播放页右下角显示节奏小游戏入口（关闭后可防误触）',
                          value: player.playerGameEnabled,
                          onChanged: player.setPlayerGameEnabled,
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.timer_outlined,
                          iconColor: colorScheme.primary,
                          title: '歌词延迟',
                          subtitle: _lyricOffsetLabel(player.lyricOffsetMs),
                          onTap: () => _selectLyricOffset(context, player),
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.favorite_outline_rounded,
                          iconColor: colorScheme.primary,
                          title: '底部播放器收藏角标',
                          subtitle: '关闭后底部悬浮播放器不再显示收藏按钮，避免误触',
                          value: player.showMiniPlayerFavorite,
                          onChanged: player.setShowMiniPlayerFavorite,
                        ),
                        if (downloads != null) ...[
                          _SettingsDivider(),
                          _SettingsTile(
                            icon: Icons.drive_file_rename_outline_rounded,
                            iconColor: colorScheme.primary,
                            title: '下载文件名格式',
                            subtitle: downloads!.downloadTitleFirst
                                ? '歌曲名 - 歌手'
                                : '歌手 - 歌曲名',
                            onTap: () => _selectDownloadNameOrder(context),
                          ),
                        ],
                        if (player.isDesktopLyricsSupported) ...[
                          _SettingsDivider(),
                          _SettingsSwitchTile(
                            icon: Icons.lyrics_rounded,
                            iconColor: colorScheme.primary,
                            title: '桌面歌词',
                            subtitle: '在其他应用上方显示歌词悬浮窗',
                            value: player.desktopLyricsEnabled,
                            onChanged: (value) async {
                              await player.setDesktopLyricsEnabled(value);
                              if (!player.desktopLyricsEnabled && value) {
                                Toast.error('需要悬浮窗权限才能使用桌面歌词');
                              }
                            },
                          ),
                          if (player.desktopLyricsEnabled) ...[
                            _SettingsDivider(),
                            _SettingsTile(
                              icon: Icons.tune_rounded,
                              iconColor: colorScheme.primary,
                              title: '歌词设置',
                              subtitle: '透明度、颜色、锁定位置等',
                              onTap: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) =>
                                      DesktopLyricsSettingsPage(player: player),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ],
                    ),
                    const SizedBox(height: 24),
                    // Network section
                    _SectionHeader(title: '网络'),
                    const SizedBox(height: 8),
                    _SettingsCard(
                      children: [
                        _SettingsTile(
                          icon: Icons.dns_rounded,
                          iconColor: colorScheme.primary,
                          title: 'API 服务器地址',
                          subtitle: AppConfig.hasCustomBaseUrl
                              ? AppConfig.customBaseUrl
                              : '默认：${AppConfig.defaultApiBaseUrl}',
                          onTap: () => _editApiBaseUrl(context),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    // Cache section
                    _SectionHeader(title: '缓存'),
                    const SizedBox(height: 8),
                    _SettingsCard(
                      children: [
                        _SettingsTile(
                          icon: Icons.storage_rounded,
                          iconColor: colorScheme.primary,
                          title: '缓存管理',
                          subtitle: '查看和清理缓存',
                          onTap: () => _showCacheManagement(context),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    // Personalization section
                    _SectionHeader(title: '个性化'),
                    const SizedBox(height: 8),
                    _SettingsCard(
                      children: [
                        _SettingsTile(
                          icon: Icons.palette_rounded,
                          iconColor: colorScheme.primary,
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
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.dark_mode_rounded,
                          iconColor: colorScheme.primary,
                          title: '外观模式',
                          subtitle: theme.themeModeLabel,
                          onTap: () => _selectThemeMode(context, theme),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.text_fields_rounded,
                          iconColor: colorScheme.primary,
                          title: '字体大小',
                          subtitle: _fontScaleLabel(theme.fontScale),
                          onTap: () => _selectFontScale(context, theme),
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.screen_rotation_rounded,
                          iconColor: colorScheme.primary,
                          title: '横屏模式',
                          subtitle: '允许手机横屏时自动旋转（平板默认开启）',
                          value: theme.landscapeEnabled,
                          onChanged: (value) {
                            theme.setLandscapeEnabled(
                              value,
                              AdaptiveLayout.isTablet(context),
                            );
                          },
                        ),
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.directions_car_rounded,
                          iconColor: colorScheme.primary,
                          title: '车机模式',
                          subtitle: '横屏时使用左侧播放面板布局并放大文字',
                          value: theme.carModeEnabled,
                          onChanged: (value) => theme.setCarModeEnabled(value),
                        ),
                        if (theme.carModeEnabled) ...[
                          _SettingsDivider(),
                          _SettingsTile(
                            icon: Icons.aspect_ratio_rounded,
                            iconColor: colorScheme.primary,
                            title: '车机界面缩放',
                            subtitle: '${theme.carModeScale}x',
                            onTap: () => _selectCarModeScale(context, theme),
                          ),
                        ],
                        _SettingsDivider(),
                        _SettingsSwitchTile(
                          icon: Icons.blur_linear_rounded,
                          iconColor: colorScheme.primary,
                          title: '液态玻璃动效',
                          subtitle: '全屏流体极光与悬浮磨砂质感（若翻动歌词或界面掉帧建议关闭）',
                          value: theme.liquidGlassEnabled,
                          onChanged: (value) =>
                              theme.setLiquidGlassEnabled(value),
                        ),
                        _SettingsDivider(),
                        ValueListenableBuilder<bool>(
                          valueListenable:
                              SearchUiSettings.instance.showHotSearch,
                          builder: (context, showHotSearch, _) {
                            return _SettingsSwitchTile(
                              icon: Icons.local_fire_department_rounded,
                              iconColor: colorScheme.primary,
                              title: '搜索页显示热搜',
                              subtitle: '关闭后搜索页保持干净，仅显示搜索历史',
                              value: showHotSearch,
                              onChanged: (value) => SearchUiSettings.instance
                                  .setShowHotSearch(value),
                            );
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    // App section
                    _SectionHeader(title: '应用'),
                    const SizedBox(height: 8),
                    _SettingsCard(
                      children: [
                        _SettingsTile(
                          icon: Icons.receipt_long_rounded,
                          iconColor: colorScheme.primary,
                          title: '运行日志与诊断',
                          subtitle: '查看实时日志、排查异常及导出日志文件',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const LogViewerPage(),
                            ),
                          ),
                        ),
                        _SettingsDivider(),
                        _SettingsTile(
                          icon: Icons.info_outline_rounded,
                          iconColor: colorScheme.primary,
                          title: '关于',
                          subtitle: AppUpdateService.isSupportedPlatform
                              ? '版本、更新日志与检查更新'
                              : '版本与更新日志',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => AboutPage(api: api),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  String _audioInterruptionSummary(PlayerController player) {
    final parts = <String>[];
    if (!player.audioInterruptionEnabled) parts.add('已阻止打断');
    if (player.autoResumeAfterInterruption) parts.add('自动恢复');
    return parts.isEmpty ? '未开启' : parts.join(' · ');
  }

  Future<void> _selectDefaultAudioQuality(BuildContext context) async {
    final quality = await showAudioQualitySheet(
      context: context,
      selected: player.audioQuality,
      title: '默认音质',
      subtitle: '新播放的歌曲会使用这个音质',
    );
    if (quality == null) return;
    await player.setAudioQuality(quality);
  }

  String _lyricOffsetLabel(int offsetMs) {
    if (offsetMs == 0) return '不偏移';
    final sign = offsetMs > 0 ? '延后' : '提前';
    final seconds = (offsetMs.abs() / 1000).toStringAsFixed(1);
    return '$sign ${seconds}s（${offsetMs > 0 ? '+' : ''}$offsetMs ms）';
  }

  /// 歌词延迟补偿：蓝牙/车机等链路有固定延迟时手动微调（issue #205）。
  Future<void> _selectLyricOffset(
    BuildContext context,
    PlayerController player,
  ) async {
    var value = player.lyricOffsetMs;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '歌词延迟',
                      style: Theme.of(sheetContext).textTheme.titleLarge
                          ?.copyWith(fontWeight: FontWeight.w900),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '歌词比声音慢时调大（延后），比声音快时调小（提前）。',
                      style: Theme.of(sheetContext).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    Center(
                      child: Text(
                        _lyricOffsetLabel(value),
                        style: Theme.of(sheetContext).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w800),
                      ),
                    ),
                    Slider(
                      value: value.toDouble().clamp(-2000, 2000),
                      min: -2000,
                      max: 2000,
                      divisions: 40,
                      label: '${value}ms',
                      onChanged: (v) =>
                          setSheetState(() => value = v.round()),
                    ),
                    Row(
                      children: [
                        TextButton(
                          onPressed: () => setSheetState(() => value = 0),
                          child: const Text('重置'),
                        ),
                        const Spacer(),
                        FilledButton(
                          onPressed: () {
                            player.setLyricOffsetMs(value);
                            Navigator.of(sheetContext).pop();
                          },
                          child: const Text('保存'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// 下载文件名顺序：歌手-歌曲名 / 歌曲名-歌手（issue #195）。
  Future<void> _selectDownloadNameOrder(BuildContext context) async {
    final downloads = this.downloads;
    if (downloads == null) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final selected = downloads.downloadTitleFirst;
        Widget option(bool titleFirst, String title, String sample) {
          final checked = titleFirst == selected;
          return ListTile(
            leading: Icon(
              checked
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_off_rounded,
            ),
            title: Text(title),
            subtitle: Text(sample),
            onTap: () async {
              await downloads.setDownloadTitleFirst(titleFirst);
              if (sheetContext.mounted) Navigator.of(sheetContext).pop();
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '下载文件名格式',
                    style: Theme.of(sheetContext).textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w900),
                  ),
                ),
              ),
              option(false, '歌手 - 歌曲名', '周杰伦-晴天[高品]-KG_HASH.mp3'),
              option(true, '歌曲名 - 歌手', '晴天-周杰伦[高品]-KG_HASH.mp3'),
              const SizedBox(height: 12),
            ],
          ),
        );
      },
    );
  }

  /// 打开缓存管理 BottomSheet。
  Future<void> _showCacheManagement(BuildContext context) async {
    final cache = this.cache;
    final downloads = this.downloads;

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        return _CacheManagementSheet(cache: cache, downloads: downloads);
      },
    );
  }

  Future<void> _editApiBaseUrl(BuildContext context) async {
    final controller = TextEditingController(
      text: AppConfig.customBaseUrl ?? '',
    );

    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('API 服务器地址'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '留空则使用默认地址',
                style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(
                  color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '默认：${AppConfig.defaultApiBaseUrl}',
                style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(
                  color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                autofocus: true,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  hintText: 'https://example.com/api',
                  labelText: 'Base URL',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            if (AppConfig.hasCustomBaseUrl)
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(''),
                child: Text(
                  '恢复默认',
                  style: TextStyle(
                    color: Theme.of(dialogContext).colorScheme.error,
                  ),
                ),
              ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(controller.text),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (result == null || !context.mounted) return;

    await AppConfig.saveCustomBaseUrl(result);
    if (!context.mounted) return;

    Toast.success(
      AppConfig.hasCustomBaseUrl
          ? '已切换到 ${AppConfig.customBaseUrl}，重启后生效'
          : '已恢复默认 API 地址，重启后生效',
    );
  }

  Future<void> _confirmLogout(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('退出登录'),
          content: const Text('确定要退出当前账号吗？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('退出登录'),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !context.mounted) return;
    await auth.logout();
    if (!context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
  }
}

// --- Shared widgets ---

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: AppSectionHeader(title: title),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(AppRadius.lg);
    return AppPanel(
      borderRadius: AppRadius.lg,
      padding: EdgeInsets.zero,
      child: ClipRRect(
        borderRadius: radius,
        child: Column(children: children),
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    required this.icon,
    required this.title,
    this.iconColor,
    this.titleColor,
    this.subtitle,
    this.loading = false,
    this.onTap,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final Color? titleColor;
  final String? subtitle;
  final bool loading;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final effectiveIconColor = iconColor ?? colorScheme.primary;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 59),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            child: Row(
              children: [
                _SettingsIcon(
                  icon: icon,
                  color: effectiveIconColor,
                  loading: loading,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: titleColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 3),
                        Text(
                          subtitle!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                height: 1.35,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (onTap != null) ...[
                  const SizedBox(width: 8),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colorScheme.outline,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingsSwitchTile extends StatelessWidget {
  const _SettingsSwitchTile({
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
    this.iconColor,
    this.subtitle,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 59),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: Row(
          children: [
            _SettingsIcon(icon: icon, color: iconColor ?? colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Switch(value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

class _SettingsIcon extends StatelessWidget {
  const _SettingsIcon({
    required this.icon,
    required this.color,
    this.loading = false,
  });

  final IconData icon;
  final Color color;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: color.withValues(alpha: .10),
        borderRadius: BorderRadius.circular(11),
      ),
      alignment: Alignment.center,
      child: loading
          ? SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2.1, color: color),
            )
          : Icon(icon, size: 19, color: color),
    );
  }
}

class _SettingsDivider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      indent: 62,
      endIndent: 14,
      color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: .7),
    );
  }
}

/// 缓存管理 BottomSheet。
class _CacheManagementSheet extends StatefulWidget {
  const _CacheManagementSheet({this.cache, this.downloads});

  final CacheService? cache;
  final DownloadController? downloads;

  @override
  State<_CacheManagementSheet> createState() => _CacheManagementSheetState();
}

class _CacheManagementSheetState extends State<_CacheManagementSheet> {
  int? _dataCacheSize;
  int? _downloadSize;
  int? _playCacheSize;
  String? _downloadDirPath;
  String? _customDownloadDir;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    _loadSizes();
  }

  Future<void> _loadSizes() async {
    int? dataCache, download, playCache;
    if (widget.cache != null) {
      try {
        dataCache = await widget.cache!.getCacheSize();
      } catch (_) {}
    }
    String? dirPath, customDir;
    if (widget.downloads != null) {
      try {
        download = await widget.downloads!.getDownloadDirSize();
      } catch (_) {}
      try {
        playCache = await widget.downloads!.getPlayCacheDirSize();
      } catch (_) {}
      try {
        dirPath = await widget.downloads!.getDownloadDirPath();
        customDir = await widget.downloads!.getCustomDownloadDir();
      } catch (_) {}
    }
    if (mounted) {
      setState(() {
        _dataCacheSize = dataCache;
        _downloadSize = download;
        _playCacheSize = playCache;
        _downloadDirPath = dirPath;
        _customDownloadDir = customDir;
      });
    }
  }

  String _formatSize(int? bytes) {
    if (bytes == null) return '计算中…';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  String _formatLimit(int? bytes) {
    if (bytes == null) return '300 MB';
    if (bytes < 0) return '无限制';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).round()} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).round()} GB';
  }

  Future<void> _selectCacheLimit(BuildContext context) async {
    final downloads = widget.downloads;
    if (downloads == null) return;

    final currentLimit = downloads.playCacheLimit;
    final options = [
      (label: '100 MB', value: 100 * 1024 * 1024),
      (label: '300 MB', value: 300 * 1024 * 1024),
      (label: '500 MB', value: 500 * 1024 * 1024),
      (label: '1 GB', value: 1024 * 1024 * 1024),
      (label: '2 GB', value: 2 * 1024 * 1024 * 1024),
      (label: '5 GB', value: 5 * 1024 * 1024 * 1024),
      (label: '无限制', value: -1),
    ];

    final selected = await showDialog<int>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('设置播放缓存上限'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: options.map((opt) {
                return RadioListTile<int>(
                  title: Text(opt.label),
                  value: opt.value,
                  // ignore: deprecated_member_use
                  groupValue: currentLimit,
                  // ignore: deprecated_member_use
                  onChanged: (val) {
                    Navigator.of(dialogContext).pop(val);
                  },
                );
              }).toList(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
          ],
        );
      },
    );

    if (selected != null && mounted) {
      setState(() => _clearing = true);
      try {
        await downloads.setPlayCacheLimit(selected);
        await _loadSizes();
        Toast.success('已修改缓存上限');
      } catch (_) {
        Toast.error('修改失败');
      }
      if (mounted) {
        setState(() => _clearing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '缓存管理',
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 16),
            _CacheItem(
              icon: Icons.storage_rounded,
              title: '数据缓存',
              size: _formatSize(_dataCacheSize),
              onClear:
                  widget.cache != null &&
                      _dataCacheSize != null &&
                      _dataCacheSize! > 0
                  ? () async {
                      setState(() => _clearing = true);
                      try {
                        await widget.cache!.clearAllCache();
                        await _loadSizes();
                        if (mounted) {
                          Toast.success('数据缓存已清理');
                        }
                      } catch (_) {
                        if (mounted) {
                          Toast.error('清理失败');
                        }
                      }
                      if (mounted) {
                        setState(() => _clearing = false);
                      }
                    }
                  : null,
            ),
            const SizedBox(height: 10),
            _CacheItem(
              icon: Icons.download_rounded,
              title: '下载文件',
              size: _formatSize(_downloadSize),
              onClear: null, // 下载文件用户主动管理，不提供一键清理
            ),
            if (widget.downloads != null)
              SwitchListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                title: const Text('同时保存 LRC 歌词'),
                subtitle: const Text('下载时保留独立歌词文件；内嵌失败时会自动保存'),
                value: widget.downloads!.saveLyricsFile,
                onChanged: (enabled) async {
                  await widget.downloads!.setSaveLyricsFile(enabled);
                  if (mounted) setState(() {});
                },
              ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: Theme.of(
                  context,
                ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.folder_outlined,
                        size: 20,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '下载存储目录',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const Spacer(),
                      if (_customDownloadDir != null)
                        TextButton(
                          onPressed: () async {
                            await widget.downloads?.setCustomDownloadDir(null);
                            await _loadSizes();
                            Toast.success('已恢复默认下载目录');
                          },
                          child: const Text(
                            '恢复默认',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      TextButton(
                        onPressed: () async {
                          final selected = await FilePicker.getDirectoryPath();
                          if (selected != null && selected.isNotEmpty) {
                            await widget.downloads?.setCustomDownloadDir(
                              selected,
                            );
                            await _loadSizes();
                            Toast.success('已更改下载目录');
                          }
                        },
                        child: const Text(
                          '更改目录',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _downloadDirPath ?? '正在获取路径…',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            _CacheItem(
              icon: Icons.cached_rounded,
              title: '播放缓存',
              size: _formatSize(_playCacheSize),
              onClear:
                  widget.downloads != null &&
                      _playCacheSize != null &&
                      _playCacheSize! > 0
                  ? () async {
                      setState(() => _clearing = true);
                      try {
                        await widget.downloads!.clearPlayCache();
                        await _loadSizes();
                        if (mounted) {
                          Toast.success('播放缓存已清理');
                        }
                      } catch (_) {
                        if (mounted) {
                          Toast.error('清理失败');
                        }
                      }
                      if (mounted) {
                        setState(() => _clearing = false);
                      }
                    }
                  : null,
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainer,
                borderRadius: BorderRadius.circular(AppRadius.md),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.rule_rounded,
                    size: 22,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '播放缓存上限',
                          style: Theme.of(context).textTheme.bodyLarge
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        Text(
                          _formatLimit(widget.downloads?.playCacheLimit),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: () => _selectCacheLimit(context),
                    child: const Text('修改'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            if (_clearing) const Center(child: CircularProgressIndicator()),
          ],
        ),
      ),
    );
  }
}

/// 缓存管理中的单项条目。
class _CacheItem extends StatelessWidget {
  const _CacheItem({
    required this.icon,
    required this.title,
    required this.size,
    this.onClear,
  });

  final IconData icon;
  final String title;
  final String size;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: colorScheme.primary.withValues(alpha: .10),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(icon, size: 19, color: colorScheme.primary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  size,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (onClear != null)
            TextButton(
              onPressed: onClear,
              child: Text('清理', style: TextStyle(color: colorScheme.error)),
            ),
        ],
      ),
    );
  }
}
