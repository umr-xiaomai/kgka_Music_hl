import 'package:flutter/material.dart';

import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../design_tokens.dart';
import 'toast.dart';

extension PlaybackQualityText on PlayerController {
  String get playbackDetails {
    final format = currentActualFormat?.toUpperCase();
    final br = currentActualBr;
    final rate = br == null || br <= 0 ? null : (br >= 10000 ? br ~/ 1000 : br);
    return [
      if (isPlayingDownload)
        '已下载文件'
      else if (currentSong?.source == SongSource.kugou)
        '酷狗',
      ?format,
      if (rate != null) '$rate kbps',
      if (format == null && rate == null)
        '请求 ${displayAudioQuality.badge} · 格式未知',
    ].join(' · ');
  }

  String get _qualityOverride {
    if (!isPlayingDownload &&
        currentActualBr == null &&
        currentActualFormat?.toLowerCase() == 'mp3') {
      return 'MP3';
    }
    return currentActualQualityLabel;
  }

  bool get canRetryQuality =>
      isPlayingDownload ||
      displayAudioQuality != audioQuality ||
      currentActualQualityLabel.isNotEmpty;

  String get playbackQualityBadge {
    if (isLocalPlaybackFile) return '本地';
    final actual = _qualityOverride;
    return actual.isEmpty ? displayAudioQuality.badge : actual;
  }

  String get playbackQualityLabel {
    if (isLocalPlaybackFile) return '本地文件';
    final actual = _qualityOverride;
    return actual.isEmpty ? displayAudioQuality.label : actual;
  }
}

/// 底栏与播放页共用同一音源说明。下载优先时只更新后续在线播放的偏好。
Future<void> showPlaybackQualityPicker(
  BuildContext context,
  PlayerController player,
) async {
  if (player.isLocalPlaybackFile) {
    Toast.info('正在播放本地文件，无法切换音质');
    return;
  }
  final song = player.currentSong;
  final quality = await showAudioQualitySheet(
    context: context,
    selected: player.audioQuality,
    title: '切换音质',
    subtitle: player.isPlayingDownload
        ? '当前播放已下载文件，选择仅影响后续在线播放'
        : player.playbackDetails,
    retry: player.canRetryQuality
        ? () async {
            if (!identical(song, player.currentSong)) return;
            await player.retryOnlineQuality();
            if (!context.mounted || !identical(song, player.currentSong)) {
              return;
            }
            if (player.errorMessage != null) {
              Toast.error('未取得所选音质，已保留当前播放');
            } else {
              Toast.info('当前播放 ${player.playbackQualityBadge}');
            }
          }
        : null,
  );
  if (quality == null || !context.mounted) return;
  if (!identical(song, player.currentSong)) return;
  await player.setAudioQuality(quality, reloadCurrent: true);
  if (!context.mounted || !identical(song, player.currentSong)) return;
  if (player.isPlayingDownload) {
    Toast.info('在线播放已设为 ${quality.label}，当前仍播放已下载文件');
  } else if (song != null && player.errorMessage?.isNotEmpty == true) {
    Toast.error('切换到 ${quality.label} 失败，已保持当前音质，可重试');
  } else {
    if (song != null && player.playbackQualityBadge != quality.badge) {
      Toast.info('已选择 ${quality.label}，当前播放 ${player.playbackQualityBadge}');
    } else {
      Toast.success('已切换到 ${quality.label}');
    }
  }
}

Future<AudioQuality?> showAudioQualitySheet({
  required BuildContext context,
  required AudioQuality selected,
  String title = '选择音质',
  String? subtitle,
  Future<void> Function()? retry,
}) {
  return showModalBottomSheet<AudioQuality>(
    context: context,
    showDragHandle: true,
    // 矮屏 / 手表上内容可能超出半屏，允许弹层长高到 85% 屏高
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (sheetContext) {
      final colorScheme = Theme.of(sheetContext).colorScheme;
      return SafeArea(
        child: ConstrainedBox(
          // 限制最大高度，超出的部分靠滚动查看，不会把选项挤掉
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * .85,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: Theme.of(sheetContext).textTheme.bodyMedium
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
                if (retry != null)
                  TextButton.icon(
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('重新获取所选在线音质'),
                    onPressed: () {
                      Navigator.of(sheetContext).pop();
                      retry();
                    },
                  ),
                const SizedBox(height: 12),
                Material(
                  color: colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(AppRadius.lg),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (final quality in AudioQuality.values) ...[
                        ListTile(
                          onTap: () => Navigator.of(sheetContext).pop(quality),
                          leading: Icon(_iconForQuality(quality)),
                          title: Text(quality.label),
                          subtitle: Text(quality.badge),
                          trailing: selected == quality
                              ? Icon(
                                  Icons.check_rounded,
                                  color: colorScheme.primary,
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16,
                          ),
                        ),
                        if (quality != AudioQuality.values.last)
                          const Divider(height: 1, indent: 58),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

IconData _iconForQuality(AudioQuality quality) {
  return switch (quality) {
    AudioQuality.standard => Icons.music_note_rounded,
    AudioQuality.high => Icons.high_quality_rounded,
    AudioQuality.lossless => Icons.graphic_eq_rounded,
  };
}
