import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../design_tokens.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/download_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import 'artwork.dart';
import 'settings_tiles.dart';
import 'song_artwork.dart';
import 'toast.dart';
import 'playlist_feedback.dart';

class SongSheetAction {
  const SongSheetAction({
    required this.icon,
    required this.title,
    this.subtitle,
    this.danger = false,
    this.isGrid = false,
    this.enabled = true,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool danger;
  final bool isGrid;
  final bool enabled;
  final FutureOr<void> Function() onTap;

  Color _color(BuildContext context, Color normal) {
    if (!enabled) return Theme.of(context).disabledColor;
    return danger ? Theme.of(context).colorScheme.error : normal;
  }
}

bool _isDownloadingSong(DownloadController downloads, Song song) {
  try {
    return downloads.entryFor(song)?.status == DownloadStatus.downloading;
  } on UnimplementedError {
    return false;
  }
}

SongSheetAction buildSongDownloadAction({
  required BuildContext context,
  required Song song,
  required DownloadController downloads,
  required AudioQuality quality,
  bool isGrid = false,
}) {
  final downloaded = downloads.isDownloaded(song);
  final downloading = !downloaded && _isDownloadingSong(downloads, song);
  return SongSheetAction(
    icon: downloaded
        ? Icons.download_done_rounded
        : downloading
        ? Icons.downloading_rounded
        : Icons.download_rounded,
    title: downloaded
        ? '已下载'
        : downloading
        ? '下载中'
        : '下载',
    enabled: !downloading,
    isGrid: isGrid,
    onTap: () => handleSongDownloadTap(
      context: context,
      song: song,
      downloads: downloads,
      quality: quality,
    ),
  );
}

Future<void> handleSongDownloadTap({
  required BuildContext context,
  required Song song,
  required DownloadController downloads,
  required AudioQuality quality,
}) async {
  if (song.source == SongSource.local) return;
  if (_isDownloadingSong(downloads, song)) return;
  if (!downloads.isDownloaded(song)) {
    downloads.download(song, quality);
    return;
  }
  final existing = downloads.entryFor(song);
  final existingQualityLabel = existing?.quality.label;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('重新下载？'),
      content: Text(
        existingQualityLabel != null
            ? '《${song.title}》已下载（当前音质：$existingQualityLabel）。确认后将以「${quality.label}」重新下载并替换原文件。'
            : '《${song.title}》已下载。确认后将以「${quality.label}」重新下载并替换原文件。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('重新下载'),
        ),
      ],
    ),
  );
  if (confirmed == true) {
    downloads.download(song, quality, force: true);
  }
}

Future<void> showDesktopSongContextMenu({
  required BuildContext context,
  required Offset globalPosition,
  required Song song,
  required List<SongSheetAction> actions,
}) async {
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  if (overlay == null || actions.isEmpty) return;
  final colorScheme = Theme.of(context).colorScheme;
  final selected = await showMenu<SongSheetAction>(
    context: context,
    position: RelativeRect.fromRect(
      Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1),
      Offset.zero & overlay.size,
    ),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.md),
    ),
    items: [
      PopupMenuItem<SongSheetAction>(
        enabled: false,
        height: 36,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              song.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: colorScheme.onSurface,
              ),
            ),
            Text(
              song.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      const PopupMenuDivider(height: 8),
      for (final action in actions)
        PopupMenuItem<SongSheetAction>(
          value: action,
          enabled: action.enabled,
          height: 38,
          child: Tooltip(
            message: action.enabled ? '' : action.subtitle ?? '',
            child: Row(
              children: [
                Icon(
                  action.icon,
                  size: 18,
                  color: action._color(context, colorScheme.onSurfaceVariant),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    action.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: action.danger ? colorScheme.error : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
    ],
  );
  if (selected != null && context.mounted) {
    await selected.onTap();
  }
}

Future<void> showSongActionSheet({
  required BuildContext context,
  required Song song,
  required List<SongSheetAction> actions,
  bool showShare = true,
}) async {
  final isLandscape =
      MediaQuery.sizeOf(context).width > MediaQuery.sizeOf(context).height;
  // 左侧滑入弹窗是车机专属交互，普通横屏用标准底部弹窗。
  final isCarMode = isLandscape && ThemeController.instance.carModeEnabled;

  final SongSheetAction? selected;
  if (isCarMode) {
    selected = await showGeneralDialog<SongSheetAction>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Dismiss',
      barrierColor: Colors.black.withValues(alpha: 0.5),
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (context, animation, secondaryAnimation) {
        return Align(
          alignment: Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.only(left: 24, top: 24, bottom: 24),
            width: 320,
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(AppRadius.lg),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.2),
                  blurRadius: 15,
                  offset: const Offset(5, 5),
                ),
              ],
            ),
            child: _buildCarActionDialogContent(context, song, actions),
          ),
        );
      },
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        return SlideTransition(
          position:
              Tween<Offset>(
                begin: const Offset(-1.0, 0.0),
                end: Offset.zero,
              ).animate(
                CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
              ),
          child: child,
        );
      },
    );
  } else {
    final gridActions = actions.where((a) => a.isGrid).toList();
    final listActions = actions.where((a) => !a.isGrid).toList();

    selected = await showModalBottomSheet<SongSheetAction>(
      context: context,
      showDragHandle: true,
      // 矮屏 / 手表或操作项较多时允许弹层长高并滚动，避免底部条目被裁掉。
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        final textTheme = Theme.of(sheetContext).textTheme;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * .85,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 歌曲信息：封面、歌名与歌手、复制分享
                  Row(
                    children: [
                      SongArtwork(song: song, size: 56, borderRadius: 12),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              song.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              song.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodyMedium?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (showShare) ...[
                        const SizedBox(width: 8),
                        IconButton(
                          tooltip: '分享歌曲',
                          style: IconButton.styleFrom(
                            backgroundColor: colorScheme.surfaceContainer,
                            foregroundColor: colorScheme.onSurfaceVariant,
                          ),
                          icon: const Icon(Icons.share_outlined, size: 20),
                          onPressed: () {
                            Navigator.of(sheetContext).pop();
                            final shareText =
                                '🎵 推荐歌曲：《${song.title}》 - ${song.artist}'
                                '${song.albumName != null && song.albumName!.isNotEmpty ? '（专辑：${song.albumName}）' : ''}\n'
                                '来自 KA Music';
                            Clipboard.setData(ClipboardData(text: shareText));
                            Toast.success('已复制歌曲分享信息到剪贴板');
                          },
                        ),
                      ],
                    ],
                  ),
                  // 网格操作：每项一张 neutral 卡片，图标与列表操作共用 SettingsIcon 样式。
                  if (gridActions.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    for (var row = 0; row * 3 < gridActions.length; row++) ...[
                      if (row > 0) const SizedBox(height: 10),
                      IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var col = 0; col < 3; col++) ...[
                              if (col > 0) const SizedBox(width: 10),
                              Expanded(
                                child: row * 3 + col < gridActions.length
                                    ? _GridItem(
                                        action: gridActions[row * 3 + col],
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                  // 列表操作：与设置页相同的卡片 + 条目 + 分隔线。
                  if (listActions.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    SettingsCard(
                      children: [
                        for (
                          var index = 0;
                          index < listActions.length;
                          index++
                        ) ...[
                          if (index > 0) const SettingsDivider(),
                          SettingsTile(
                            icon: listActions[index].icon,
                            iconColor: listActions[index]._color(
                              sheetContext,
                              colorScheme.primary,
                            ),
                            titleColor: listActions[index]._color(
                              sheetContext,
                              colorScheme.onSurface,
                            ),
                            title: listActions[index].title,
                            subtitle: listActions[index].subtitle,
                            onTap: listActions[index].enabled
                                ? () => Navigator.of(
                                    sheetContext,
                                  ).pop(listActions[index])
                                : null,
                          ),
                        ],
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  if (selected != null && context.mounted) {
    await selected.onTap();
  }
}

class _GridItem extends StatelessWidget {
  const _GridItem({required this.action});

  final SongSheetAction action;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final iconColor = action._color(context, colorScheme.primary);
    final textColor = action._color(context, colorScheme.onSurface);

    return Material(
      color: colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(AppRadius.lg),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: action.enabled ? () => Navigator.of(context).pop(action) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SettingsIcon(icon: action.icon, color: iconColor),
              const SizedBox(height: 8),
              Text(
                action.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: textColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (action.subtitle != null) ...[
                const SizedBox(height: 2),
                Text(
                  action.subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> showAddToPlaylistSheet({
  required BuildContext context,
  required AuthController auth,
  required Song song,
}) async {
  if (song.source != SongSource.kugou) {
    Toast.info(
      song.source == SongSource.local ? '本地歌曲暂不支持添加到歌单' : '其他平台歌曲暂不支持添加到歌单',
    );
    return;
  }
  final account = auth.accountGeneration;
  final playlists = auth.createdPlaylists
      .where((playlist) => playlist.listId?.isNotEmpty == true)
      .toList();
  final picked = await showModalBottomSheet<PlaylistSummary>(
    context: context,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (sheetContext) {
      final colorScheme = Theme.of(sheetContext).colorScheme;
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '添加到歌单',
                style: Theme.of(
                  sheetContext,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 12),
              if (playlists.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    '还没有可添加的歌单',
                    style: Theme.of(sheetContext).textTheme.bodyMedium
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                )
              else
                Flexible(
                  child: Material(
                    color: Colors.transparent,
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: playlists.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (context, index) {
                        final playlist = playlists[index];
                        return ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(AppRadius.lg),
                          ),
                          leading: Artwork(
                            url: playlist.coverUrl,
                            size: 46,
                            borderRadius: 9,
                          ),
                          title: Text(
                            playlist.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('${playlist.songCount ?? 0} 首歌'),
                          onTap: () => Navigator.of(context).pop(playlist),
                        );
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );

  if (picked == null || !context.mounted || account != auth.accountGeneration) {
    return;
  }

  try {
    final result = await auth.addSongToPlaylist(picked, song);
    if (!context.mounted || account != auth.accountGeneration) return;
    showPlaylistWriteFeedback(result, '已添加到 ${picked.title}');
  } catch (error) {
    if (!context.mounted || account != auth.accountGeneration) return;
    Toast.error('添加失败：$error');
  }
}

Future<void> addSongToQueueWithFeedback({
  required BuildContext context,
  required PlayerController player,
  required Song song,
}) async {
  try {
    final wasEmpty = player.currentSong == null;
    final alreadyQueued = player.isQueuedNext(song);
    final added = await player.addToQueue(song);
    if (!added) {
      Toast.info(alreadyQueued ? '已在待播列表中' : '已是当前歌曲');
    } else {
      Toast.success(wasEmpty ? '已加入播放队列，点击播放即可收听' : '已加入待播列表');
    }
  } catch (error) {
    Toast.error('添加失败：$error');
  }
}

Widget _buildCarActionDialogContent(
  BuildContext context,
  Song song,
  List<SongSheetAction> actions,
) {
  final colorScheme = Theme.of(context).colorScheme;
  return Material(
    color: Colors.transparent,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded),
                style: IconButton.styleFrom(
                  backgroundColor: colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.5),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      song.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    Text(
                      song.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Flexible(
            child: GridView.builder(
              shrinkWrap: true,
              itemCount: actions.length,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.35,
              ),
              itemBuilder: (context, index) {
                final action = actions[index];
                return _CarGridActionItem(action: action);
              },
            ),
          ),
        ],
      ),
    ),
  );
}

class _CarGridActionItem extends StatelessWidget {
  const _CarGridActionItem({required this.action});

  final SongSheetAction action;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final color = action._color(context, colorScheme.onSurface);

    return Material(
      color: colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(AppRadius.lg),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: action.enabled ? () => Navigator.of(context).pop(action) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(action.icon, color: color, size: 22),
              const SizedBox(height: 6),
              Text(
                action.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w700,
                  fontSize: 12,
                ),
              ),
              if (action.subtitle != null)
                Text(
                  action.subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontSize: 9,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
