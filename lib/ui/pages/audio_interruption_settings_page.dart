import 'package:flutter/material.dart';
import '../design_tokens.dart';
import '../widgets/app_section.dart';
import '../widgets/state_selector.dart';
import 'package:flutter/services.dart';

import '../../controllers/player_controller.dart';

class AudioInterruptionSettingsPage extends StatelessWidget {
  const AudioInterruptionSettingsPage({super.key, required this.player});

  final PlayerController player;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: colorScheme.brightness == Brightness.dark
            ? Brightness.light
            : Brightness.dark,
        statusBarBrightness: colorScheme.brightness == Brightness.dark
            ? Brightness.dark
            : Brightness.light,
      ),
      child: Scaffold(
        appBar: AppBar(
          title: const Text('后台打断机制'),
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
          children: [
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: AppSectionHeader(title: '播放行为'),
            ),
            const SizedBox(height: 10),
            // Info banner
            AppPanel(
              padding: const EdgeInsets.all(14),
              color: colorScheme.primary.withValues(alpha: .055),
              borderColor: colorScheme.primary.withValues(alpha: .18),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.info_outline_rounded,
                    size: 20,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Text(
                      '当你在听歌时，其他 App（如短视频、游戏）可能会抢占音频焦点导致音乐暂停。'
                      '你可以在下方调整打断行为。',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            // Settings card
            AppPanel(
              padding: EdgeInsets.zero,
              borderRadius: AppRadius.lg,
              child: Column(
                children: [
                  ListenableSelector<bool>(
                    listenable: player,
                    selector: () => !player.audioInterruptionEnabled,
                    builder: (context, blocked, _) {
                      return _InterruptionTile(
                        value: blocked,
                        onChanged: (value) =>
                            player.setAudioInterruptionEnabled(!value),
                        icon: Icons.block_rounded,
                        title: const Text('阻止后台打断'),
                        subtitle: const Text(
                          '其他 App 播放音频时不会暂停当前音乐'
                          '（不影响耳机断开保护）',
                        ),
                      );
                    },
                  ),
                  const _SettingsDivider(),
                  ListenableSelector<bool>(
                    listenable: player,
                    selector: () => player.autoResumeAfterInterruption,
                    builder: (context, enabled, _) {
                      return _InterruptionTile(
                        value: enabled,
                        onChanged: player.setAutoResumeAfterInterruption,
                        icon: Icons.play_circle_outline_rounded,
                        title: const Text('自动恢复播放'),
                        subtitle: const Text('被打断后自动继续播放'),
                      );
                    },
                  ),
                  const _SettingsDivider(),
                  ListenableSelector<bool>(
                    listenable: player,
                    selector: () => player.autoPauseOnDeviceDisconnect,
                    builder: (context, enabled, _) {
                      return _InterruptionTile(
                        value: enabled,
                        onChanged: player.setAutoPauseOnDeviceDisconnect,
                        icon: Icons.headset_off_rounded,
                        title: const Text('耳机断开停止播放'),
                        subtitle: const Text(
                          '拔出耳机/断开蓝牙立即暂停，重连确认后自动继续；'
                          '该保护不受「阻止后台打断」影响，仅在移动端生效',
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            // Compatibility notice
            AppPanel(
              padding: const EdgeInsets.all(14),
              color: colorScheme.surfaceContainerLow,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.phonelink_setup_rounded,
                    size: 20,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Text(
                      '兼容性提示：vivo / iQOO 等 OriginOS 系统对安卓音频框架做了深度定制，'
                      '本功能在这些设备上可能无法正常生效。目前暂无适配方案，'
                      '如遇到问题建议在系统设置中关闭相关后台音频优化。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InterruptionTile extends StatelessWidget {
  const _InterruptionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final Widget title;
  final Widget subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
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
            child: DefaultTextStyle.merge(
              style: Theme.of(
                context,
              ).textTheme.bodyMedium!.copyWith(fontWeight: FontWeight.w700),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  title,
                  const SizedBox(height: 3),
                  DefaultTextStyle.merge(
                    style: Theme.of(context).textTheme.bodySmall!.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      height: 1.35,
                    ),
                    child: subtitle,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _SettingsDivider extends StatelessWidget {
  const _SettingsDivider();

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
