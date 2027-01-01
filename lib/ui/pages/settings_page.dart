import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:permission_handler/permission_handler.dart';
import '../../services/platform_file_dialog.dart';
import '../widgets/liquid_glass_ui.dart';
import '../design_tokens.dart';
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
import '../adaptive_layout.dart';
import '../widgets/settings_tiles.dart';
import '../widgets/state_selector.dart';
import '../widgets/audio_effects_sheet.dart';
import '../widgets/audio_quality_sheet.dart';
import '../widgets/toast.dart';
import 'about_page.dart';
import 'appearance_settings_page.dart';
import 'log_viewer_page.dart';
import 'audio_interruption_settings_page.dart';
import 'desktop_lyrics_settings_page.dart';
import 'vip_info_page.dart';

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
          body: AdaptiveContentPadding(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
              children: [
                // 账号
                const SettingsSectionHeader(title: '账号'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    ListenableSelector<
                      ({bool hasActiveVip, String? label, String? endTime})
                    >(
                      listenable: auth,
                      selector: () => (
                        hasActiveVip: auth.vipInfo?.hasActiveVip == true,
                        label: auth.vipInfo?.displayLabel,
                        endTime: auth.vipInfo?.primaryEndTime,
                      ),
                      builder: (context, vip, _) {
                        return SettingsTile(
                          icon: Icons.workspace_premium_rounded,
                          iconColor: const Color(0xFFE8A33D),
                          title: '我的 VIP',
                          subtitle: vip.hasActiveVip
                              ? '${vip.label}${vip.endTime != null ? ' · ${vip.endTime} 到期' : ''}'
                              : 'VIP 状态与每日福利',
                          onTap: () => _openVipInfo(context),
                        );
                      },
                    ),
                    const SettingsDivider(),
                    ListenableSelector<bool>(
                      listenable: auth,
                      selector: () => auth.isLoading,
                      builder: (context, isLoading, _) {
                        return SettingsTile(
                          icon: Icons.logout_rounded,
                          iconColor: colorScheme.error,
                          title: '退出登录',
                          titleColor: colorScheme.error,
                          onTap: isLoading
                              ? null
                              : () => _confirmLogout(context),
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                // 播放
                const SettingsSectionHeader(title: '播放'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    ListenableSelector<String>(
                      listenable: player,
                      selector: () => player.audioQuality.label,
                      builder: (context, label, _) {
                        return SettingsTile(
                          icon: Icons.high_quality_rounded,
                          title: '音质',
                          subtitle: label,
                          onTap: () => _selectDefaultAudioQuality(context),
                        );
                      },
                    ),
                    const SettingsDivider(),
                    ListenableSelector<bool>(
                      listenable: player,
                      selector: () => player.smartQualityEnabled,
                      builder: (context, enabled, _) {
                        return SettingsSwitchTile(
                          icon: Icons.auto_awesome_rounded,
                          title: '智能音质',
                          subtitle: '所选音质不可用时尝试较低档位',
                          value: enabled,
                          onChanged: player.setSmartQualityEnabled,
                        );
                      },
                    ),
                    if (player.isAudioSessionControlsSupported) ...[
                      const SettingsDivider(),
                      ListenableSelector<bool>(
                        listenable: player,
                        selector: () => player.adaptiveQualityEnabled,
                        builder: (context, enabled, _) {
                          return SettingsSwitchTile(
                            icon: Icons.network_check_rounded,
                            title: '移动网络节省流量',
                            subtitle: '使用移动网络时，在线音质最高 320K',
                            value: enabled,
                            onChanged: player.setAdaptiveQualityEnabled,
                          );
                        },
                      ),
                      const SettingsDivider(),
                      ListenableSelector<bool>(
                        listenable: player,
                        selector: () => !player.allowLosslessOnBluetooth,
                        builder: (context, limitLossless, _) {
                          return SettingsSwitchTile(
                            icon: Icons.bluetooth_rounded,
                            title: '限制蓝牙音质',
                            subtitle: '使用蓝牙输出时，在线音质最高 320K',
                            value: limitLossless,
                            onChanged: (limit) =>
                                player.setAllowLosslessOnBluetooth(!limit),
                          );
                        },
                      ),
                    ],
                    const SettingsDivider(),
                    ListenableSelector<String>(
                      listenable: player,
                      selector: () => _startupBehaviorLabel(player),
                      builder: (context, label, _) {
                        return SettingsTile(
                          icon: Icons.power_settings_new_rounded,
                          title: '启动时',
                          subtitle: label,
                          onTap: () => _selectStartupBehavior(context),
                        );
                      },
                    ),
                    if (player.isAudioSessionControlsSupported) ...[
                      const SettingsDivider(),
                      ListenableSelector<bool>(
                        listenable: player,
                        selector: () => player.autoPlayOnDeviceConnected,
                        builder: (context, enabled, _) {
                          return SettingsSwitchTile(
                            icon: Icons.bluetooth_audio_rounded,
                            title: '连接新音频设备自动播放',
                            subtitle: '连接蓝牙或耳机时自动恢复播放',
                            value: enabled,
                            onChanged: player.setAutoPlayOnDeviceConnected,
                          );
                        },
                      ),
                    ],
                    if (player.isBluetoothLyricsSupported) ...[
                      const SettingsDivider(),
                      ListenableSelector<({bool enabled, bool titleSync})>(
                        listenable: player,
                        selector: () => (
                          enabled: player.bluetoothLyricsEnabled,
                          titleSync: player.bluetoothLyricsTitleSyncEnabled,
                        ),
                        builder: (context, bt, _) {
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SettingsSwitchTile(
                                icon: Icons.directions_car_rounded,
                                title: '车载蓝牙歌词',
                                subtitle: '通过蓝牙媒体标题同步实时歌词，也支持车载歌词 App',
                                value: bt.enabled,
                                onChanged: player.setBluetoothLyricsEnabled,
                              ),
                              if (bt.enabled) ...[
                                const SettingsDivider(),
                                SettingsSwitchTile(
                                  icon: Icons.watch_rounded,
                                  title: '蓝牙标题显示歌词',
                                  subtitle: '普通车机、手环需开启；关闭后媒体标题显示歌名',
                                  value: bt.titleSync,
                                  onChanged:
                                      player.setBluetoothLyricsTitleSyncEnabled,
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                    ],
                    if (player.isAudioEffectsSupported) ...[
                      const SettingsDivider(),
                      ListenableSelector<String>(
                        listenable: player,
                        selector: () => player.audioEffectsLabel,
                        builder: (context, label, _) {
                          return SettingsTile(
                            icon: Icons.graphic_eq_rounded,
                            title: '音效',
                            subtitle: label,
                            onTap: () => showAudioEffectsSheet(
                              context: context,
                              player: player,
                            ),
                          );
                        },
                      ),
                      const SettingsDivider(),
                      ListenableSelector<bool>(
                        listenable: player,
                        selector: () => player.volumeNormalizationEnabled,
                        builder: (context, enabled, _) {
                          return SettingsSwitchTile(
                            icon: Icons.volume_up_rounded,
                            title: '音量均衡',
                            subtitle: '降低各首歌曲音量差异，自动控制音量',
                            value: enabled,
                            onChanged: (value) async {
                              final ok = await player
                                  .setVolumeNormalizationEnabled(value);
                              if (!ok && value && context.mounted) {
                                Toast.info('当前设备或系统版本暂不支持音量均衡');
                              }
                            },
                          );
                        },
                      ),
                    ],
                    if (player.isKeepScreenOnSupported) ...[
                      const SettingsDivider(),
                      ListenableSelector<bool>(
                        listenable: player,
                        selector: () => player.keepScreenOnEnabled,
                        builder: (context, enabled, _) {
                          return SettingsSwitchTile(
                            icon: Icons.stay_current_portrait_rounded,
                            title: defaultTargetPlatform == TargetPlatform.macOS
                                ? '播放页面阻止屏幕休眠'
                                : '播放页面保持屏幕常亮',
                            subtitle:
                                defaultTargetPlatform == TargetPlatform.macOS
                                ? '开启后打开全屏播放页时阻止显示器自动休眠'
                                : '开启后全屏播放页保持常亮，关闭后跟随系统自动休眠',
                            value: enabled,
                            onChanged: player.setKeepScreenOnEnabled,
                          );
                        },
                      ),
                    ],
                    const SettingsDivider(),
                    ListenableSelector<bool>(
                      listenable: player,
                      selector: () => player.addListeningTimeEnabled,
                      builder: (context, enabled, _) {
                        return SettingsSwitchTile(
                          icon: Icons.bar_chart_rounded,
                          title: '增加听歌时长',
                          subtitle:
                              '每播放 ${PlayerController.listenTimeReportInterval.inMinutes} 分钟自动同步一次',
                          value: enabled,
                          onChanged: player.setAddListeningTimeEnabled,
                        );
                      },
                    ),
                    if (player.isAudioSessionControlsSupported) ...[
                      const SettingsDivider(),
                      ListenableSelector<String>(
                        listenable: player,
                        selector: () => _audioInterruptionSummary(player),
                        builder: (context, summary, _) {
                          return SettingsTile(
                            icon: Icons.block_rounded,
                            title: '与其他应用同时播放',
                            subtitle: summary,
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => AudioInterruptionSettingsPage(
                                  player: player,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                    const SettingsDivider(),
                    ListenableSelector<bool>(
                      listenable: player,
                      selector: () => player.playerGameEnabled,
                      builder: (context, enabled, _) {
                        return SettingsSwitchTile(
                          icon: Icons.sports_esports_rounded,
                          title: '播放页音乐游戏',
                          subtitle: '在播放页右下角显示节奏小游戏入口（关闭后可防误触）',
                          value: enabled,
                          onChanged: player.setPlayerGameEnabled,
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                // 歌词
                const SettingsSectionHeader(title: '歌词'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    if (player.isDesktopLyricsSupported) ...[
                      ListenableSelector<bool>(
                        listenable: player,
                        selector: () => player.desktopLyricsEnabled,
                        builder: (context, enabled, _) {
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SettingsSwitchTile(
                                icon: Icons.lyrics_rounded,
                                title:
                                    defaultTargetPlatform ==
                                        TargetPlatform.macOS
                                    ? '状态栏歌词'
                                    : '桌面歌词',
                                subtitle:
                                    defaultTargetPlatform ==
                                        TargetPlatform.macOS
                                    ? '在系统顶部菜单栏实时显示当前歌词与快捷播控'
                                    : '在其他应用上方显示歌词悬浮窗',
                                value: enabled,
                                onChanged: (value) async {
                                  await player.setDesktopLyricsEnabled(value);
                                  if (!value || !context.mounted) return;
                                  if (!player.desktopLyricsEnabled) {
                                    Toast.error('需要悬浮窗权限才能使用桌面歌词');
                                    return;
                                  }
                                  // 仅在用户主动开启悬浮歌词后申请解锁通知。拒绝也可从设置解锁。
                                  if (defaultTargetPlatform ==
                                      TargetPlatform.android) {
                                    try {
                                      await Permission.notification.request();
                                    } on PlatformException catch (error) {
                                      debugPrint('桌面歌词通知授权未完成: ${error.code}');
                                    }
                                  }
                                },
                              ),
                              if (enabled &&
                                  player.isDesktopLyricsStyleSupported) ...[
                                const SettingsDivider(),
                                SettingsTile(
                                  icon: Icons.tune_rounded,
                                  title: '歌词设置',
                                  subtitle: '透明度、颜色、锁定位置等',
                                  onTap: () => Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => DesktopLyricsSettingsPage(
                                        player: player,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                      const SettingsDivider(),
                    ],
                    ListenableSelector<int>(
                      listenable: player,
                      selector: () => player.lyricOffsetMs,
                      builder: (context, offsetMs, _) {
                        return SettingsTile(
                          icon: Icons.timer_outlined,
                          title: '歌词延迟',
                          subtitle: _lyricOffsetLabel(offsetMs),
                          onTap: () => _selectLyricOffset(context, player),
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                // 外观
                const SettingsSectionHeader(title: '外观'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    SettingsTile(
                      icon: Icons.palette_rounded,
                      title: '主题、字体与特效',
                      subtitle: '皮肤背景、外观模式、字体大小、横屏车机与视觉特效',
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => AppearanceSettingsPage(
                            theme: theme,
                            player: player,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                // 存储与高级
                const SettingsSectionHeader(title: '存储与高级'),
                const SizedBox(height: 8),
                SettingsCard(
                  children: [
                    if (!kIsWeb)
                      SettingsTile(
                        icon: Icons.storage_rounded,
                        title: '缓存管理',
                        subtitle: '缓存上限、下载目录、文件名格式与歌词文件',
                        onTap: () => _showCacheManagement(context),
                      ),
                    if (!kIsWeb) const SettingsDivider(),
                    SettingsTile(
                      icon: Icons.dns_rounded,
                      title: 'API 服务器地址',
                      subtitle: AppConfig.hasCustomBaseUrl
                          ? AppConfig.customBaseUrl
                          : '默认：${AppConfig.defaultApiBaseUrl}',
                      onTap: () => _editApiBaseUrl(context),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      icon: Icons.receipt_long_rounded,
                      title: '运行日志与诊断',
                      subtitle: kIsWeb ? '查看和复制当前运行日志' : '查看实时日志、排查异常及导出日志文件',
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const LogViewerPage(),
                        ),
                      ),
                    ),
                    const SettingsDivider(),
                    SettingsTile(
                      icon: Icons.info_outline_rounded,
                      title: '关于',
                      subtitle: AppUpdateService.isSupportedPlatform
                          ? '版本、更新日志与检查更新'
                          : '版本与更新日志',
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => AboutPage(api: api)),
                      ),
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

  String _startupBehaviorLabel(PlayerController player) {
    if (player.resumeLastPlaylistOnStartupEnabled) return '恢复上次播放列表';
    if (player.autoPlayOnStartupEnabled) return '播放推荐歌单';
    return '不自动播放';
  }

  /// 启动行为三选一：不自动播放 / 恢复上次播放列表 / 播放推荐歌单。
  Future<void> _selectStartupBehavior(BuildContext context) async {
    final current = player.resumeLastPlaylistOnStartupEnabled
        ? 1
        : player.autoPlayOnStartupEnabled
        ? 2
        : 0;
    final options = [
      (0, '不自动播放', '打开应用后停留在首页，由你手动选择播放'),
      (1, '恢复上次播放列表', '自动加载并播放上一次播放的列表'),
      (2, '播放推荐歌单', '自动加载并播放推荐歌单'),
    ];
    final selected = await showModalBottomSheet<int>(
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
                  '启动时',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                for (final item in options) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      item.$1 == current
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_off_rounded,
                      color: item.$1 == current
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
    if (selected == null) return;
    if (selected == 0) {
      await player.setAutoPlayOnStartupEnabled(false);
      await player.setResumeLastPlaylistOnStartupEnabled(false);
    } else if (selected == 1) {
      await player.setResumeLastPlaylistOnStartupEnabled(true);
    } else {
      await player.setAutoPlayOnStartupEnabled(true);
    }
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
                      '歌词比声音慢时向左调（提前），比声音快时向右调（延后）。',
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
                      onChanged: (v) => setSheetState(() => value = v.round()),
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
    String? errorText;

    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            title: const Text('API 服务器地址'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '仅用于酷狗主站，留空使用默认地址，保存后立即生效。网易云使用独立代理。',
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
                  onChanged: (_) {
                    if (errorText != null) {
                      setDialogState(() => errorText = null);
                    }
                  },
                  decoration: InputDecoration(
                    hintText: 'https://example.com/api',
                    labelText: 'Base URL',
                    errorText: errorText,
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
                onPressed: () {
                  final validationError = AppConfig.validateCustomBaseUrl(
                    controller.text,
                  );
                  if (validationError != null) {
                    setDialogState(() => errorText = validationError);
                    return;
                  }
                  Navigator.of(dialogContext).pop(controller.text);
                },
                child: const Text('保存'),
              ),
            ],
          ),
        );
      },
    );
    controller.dispose();

    if (result == null || !context.mounted) return;

    try {
      await AppConfig.saveCustomBaseUrl(result);
    } on FormatException catch (error) {
      if (context.mounted) Toast.error(error.message);
      return;
    }
    if (!context.mounted) return;

    Toast.success(
      AppConfig.hasCustomBaseUrl
          ? '已切换到 ${AppConfig.customBaseUrl}，已立即生效'
          : '已恢复默认 API 地址，已立即生效',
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

  Future<void> _changeDownloadDir(String? path) async {
    final downloads = widget.downloads;
    if (downloads == null) return;
    try {
      await downloads.setCustomDownloadDir(path);
      await _loadSizes();
      if (!mounted) return;
      if (downloads.partialScan) {
        Toast.info('目录已保存，部分文件无法读取');
      } else {
        Toast.success(path == null ? '已恢复默认下载目录' : '已更改下载目录');
      }
    } catch (_) {
      if (mounted) Toast.error('未能保存下载目录');
    }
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

  Future<void> _selectFileNameOrder(BuildContext context) async {
    final downloads = widget.downloads;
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
              if (mounted) setState(() {});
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

  Future<void> _confirmClearDownloads(BuildContext context) async {
    final downloads = widget.downloads;
    if (_clearing || downloads == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清理下载文件'),
        content: const Text(
          '将删除全部应用托管的下载音频及同名 .lrc 歌词，并清空下载记录。仅保留用户手动放入目录的外部文件，删除后无法撤销。进行中的任务不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _clearing) return;
    setState(() => _clearing = true);
    try {
      final retained = await downloads.clearAllDownloads();
      await _loadSizes();
      if (mounted) {
        Toast.success(retained == 0 ? '下载文件已清理' : '已清理下载文件，保留 $retained 首');
      }
    } catch (_) {
      if (mounted) Toast.error('清理失败');
    } finally {
      if (mounted) setState(() => _clearing = false);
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
                  (!_clearing &&
                      widget.cache != null &&
                      _dataCacheSize != null &&
                      _dataCacheSize! > 0)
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
              onClear:
                  (!_clearing &&
                      widget.downloads != null &&
                      _downloadSize != null &&
                      _downloadSize! > 0)
                  ? () => _confirmClearDownloads(context)
                  : null,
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
            if (widget.downloads != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.drive_file_rename_outline_rounded,
                      size: 22,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '下载文件名格式',
                            style: Theme.of(context).textTheme.bodyLarge
                                ?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          Text(
                            widget.downloads!.downloadTitleFirst
                                ? '歌曲名 - 歌手'
                                : '歌手 - 歌曲名',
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
                      onPressed: () => _selectFileNameOrder(context),
                      child: const Text('修改'),
                    ),
                  ],
                ),
              ),
            ],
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
                            await _changeDownloadDir(null);
                          },
                          child: const Text(
                            '恢复默认',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      TextButton(
                        onPressed: () async {
                          final selected =
                              await PlatformFileDialog.pickDirectory(
                                dialogTitle: '选择下载目录',
                              );
                          if (selected != null && selected.isNotEmpty) {
                            await _changeDownloadDir(selected);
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
                  (!_clearing &&
                      widget.downloads != null &&
                      _playCacheSize != null &&
                      _playCacheSize! > 0)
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
