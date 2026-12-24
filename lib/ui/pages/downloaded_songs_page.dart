import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/download_controller.dart';
import '../../controllers/local_music_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/playback_queue.dart';
import '../../models/music_models.dart';
import '../../services/macos_system_service.dart';
import '../../services/music_api.dart';
import '../widgets/artwork.dart';
import '../adaptive_layout.dart';
import '../widgets/app_section.dart';
import '../widgets/liquid_glass_ui.dart';
import '../widgets/mini_player.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/state_selector.dart';
import '../widgets/status_bar_overlay.dart';
import '../widgets/toast.dart';

/// 已下载歌曲与播放缓存管理页。
class DownloadedSongsPage extends StatefulWidget {
  const DownloadedSongsPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.downloads,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final DownloadController downloads;

  @override
  State<DownloadedSongsPage> createState() => _DownloadedSongsPageState();
}

class _DownloadedSongsPageState extends State<DownloadedSongsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  bool _requesting = false;

  Future<void> _relink() async {
    final downloads = widget.downloads;
    final count = downloads.relinkableCount;
    final revision = downloads.scanRevision;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复下载关联？'),
        content: Text(
          '有 $count 首旧下载的路径、大小、修改时间和歌曲标签与记录一致。确认是原来的音乐后，可恢复歌单离线播放。不会改写文件，清空下载时仍保留这些文件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复关联'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    if (downloads != widget.downloads || revision != downloads.scanRevision) {
      Toast.info('扫描结果已更新，请重新确认');
      return;
    }
    setState(() => _requesting = true);
    try {
      final restored = await downloads.relinkLegacyDownloads();
      if (!mounted) return;
      if (restored == count) {
        Toast.success('已恢复 $restored 首下载关联');
      } else {
        Toast.info('已恢复 $restored 首，其余文件请重新扫描核对');
      }
    } catch (_) {
      if (mounted) Toast.error('未能保存关联，请重新扫描');
    } finally {
      if (mounted) setState(() => _requesting = false);
    }
  }

  Future<void> _rescan() async {
    final local = widget.player.localMusic;
    final downloads = widget.downloads;
    setState(() => _requesting = true);
    try {
      final denied =
          Platform.isAndroid &&
          local != null &&
          !local.hasPermission &&
          !await local.requestPermission();
      await downloads.rescanDownloads();
      if (!mounted) return;
      if (denied) {
        Toast.info('未授予音频权限，部分旧歌可能不可见');
      } else if (downloads.relinkableCount > 0) {
        Toast.info('有 ${downloads.relinkableCount} 首旧下载可核对');
      } else if (downloads.hasReplacedDownloads) {
        Toast.info('部分文件已变更，可在「目录中的音乐」中只读播放');
      } else if (downloads.partialScan) {
        Toast.info('部分文件无法读取，请检查目录和权限');
      } else {
        Toast.success('扫描完成，共 ${downloads.downloadedSongs.length} 首');
      }
    } finally {
      if (mounted) setState(() => _requesting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return StatusBarOverlay(
      brightness: Theme.of(context).brightness,
      child: LiquidGlassBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            title: const Text('已下载'),
            actions: [
              AnimatedBuilder(
                animation: Listenable.merge([_tabController, widget.downloads]),
                builder: (context, _) {
                  if (_tabController.index != 0) return const SizedBox.shrink();
                  final busy = _requesting || widget.downloads.scanning;
                  return IconButton(
                    tooltip: '重新扫描下载目录',
                    onPressed: busy ? null : _rescan,
                    icon: busy
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh_rounded),
                  );
                },
              ),
            ],
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(58),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: AnimatedBuilder(
                  animation: _tabController,
                  builder: (context, _) {
                    return AppSegmentedControl<int>(
                      values: const [0, 1],
                      selected: _tabController.index,
                      labelBuilder: (index) => index == 0 ? '已下载' : '播放缓存',
                      onSelected: (index) => _tabController.animateTo(index),
                    );
                  },
                ),
              ),
            ),
          ),
          extendBody: true,
          body: AdaptiveContentPadding(
            child: TabBarView(
              controller: _tabController,
              children: [
                _DownloadedList(
                  onRescan: _requesting ? null : _rescan,
                  onRelink: _relink,
                  api: widget.api,
                  auth: widget.auth,
                  player: widget.player,
                  downloads: widget.downloads,
                ),
                _PlayCacheList(downloads: widget.downloads),
              ],
            ),
          ),
          bottomNavigationBar: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: MiniPlayer(player: widget.player, auth: widget.auth),
            ),
          ),
        ),
      ),
    );
  }
}

/// 已下载列表。
class _DownloadedList extends StatelessWidget {
  final VoidCallback? onRescan;
  final VoidCallback onRelink;

  const _DownloadedList({
    required this.onRescan,
    required this.onRelink,
    required this.api,
    required this.auth,
    required this.player,
    required this.downloads,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final DownloadController downloads;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: downloads,
      builder: (context, _) {
        final colorScheme = Theme.of(context).colorScheme;
        final entries = downloads.downloadEntries;
        final completed = entries
            .where(
              (e) => !e.discovered && e.status == DownloadStatus.downloaded,
            )
            .toList();
        final found = entries.where((e) => e.discovered).toList();
        final downloading = entries
            .where((e) => e.status == DownloadStatus.downloading)
            .toList();
        final failed = entries
            .where((e) => e.status == DownloadStatus.failed)
            .toList();

        if (entries.isEmpty) {
          if (downloads.scanning) {
            return const Center(child: CircularProgressIndicator());
          }
          return _emptyState(
            context,
            '还没有已下载歌曲',
            Platform.isAndroid && player.localMusic?.hasPermission == false
                ? '点右上角授权访问音乐，找回旧下载'
                : downloads.partialScan
                ? '部分文件无法读取，请检查目录和权限后重新扫描'
                : '已有旧歌曲？点右上角重新扫描下载目录',
          );
        }

        Widget divider(BuildContext context, int index) => Divider(
          height: 1,
          indent: 76,
          endIndent: 12,
          color: colorScheme.outlineVariant.withValues(alpha: .7),
        );

        return CustomScrollView(
          slivers: [
            if (downloads.relinkableCount > 0)
              SliverToBoxAdapter(
                child: ListTile(
                  leading: const Icon(Icons.link_rounded),
                  title: Text('${downloads.relinkableCount} 首旧下载可核对'),
                  subtitle: Text(
                    downloads.scanning ? '正在校验文件…' : '恢复关联后可从原歌单离线播放',
                  ),
                  trailing: TextButton(
                    onPressed: downloads.scanning ? null : onRelink,
                    child: const Text('恢复关联'),
                  ),
                ),
              )
            else if (downloads.partialScan)
              SliverToBoxAdapter(
                child: ListTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: Text(
                    downloads.hasReplacedDownloads
                        ? '扫描不完整，部分文件与下载记录不一致'
                        : '扫描不完整，部分歌曲可能未显示',
                  ),
                  subtitle: Text(
                    downloads.hasReplacedDownloads
                        ? '已保留原记录和文件，未确认的音乐可只读播放'
                        : '请检查下载目录和音频权限',
                  ),
                  trailing: TextButton(
                    onPressed: downloads.scanning ? null : onRescan,
                    child: const Text('重新扫描'),
                  ),
                ),
              ),
            if (completed.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 8, 18, 2),
                  child: AppSectionHeader(
                    title: '已下载',
                    subtitle: '${completed.length} 首',
                    action: TextButton(
                      onPressed: () => _confirmClearAll(context),
                      child: const Text('清空下载'),
                    ),
                  ),
                ),
              ),
              SliverList.separated(
                itemCount: completed.length,
                separatorBuilder: divider,
                itemBuilder: (context, index) => _DownloadedSongRow(
                  entry: completed[index],
                  group: completed,
                  api: api,
                  auth: auth,
                  player: player,
                  downloads: downloads,
                ),
              ),
            ],
            if (downloading.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 20, 18, 2),
                  child: AppSectionHeader(
                    title: '下载中',
                    subtitle: '${downloading.length} 首',
                  ),
                ),
              ),
              SliverList.separated(
                itemCount: downloading.length,
                separatorBuilder: divider,
                itemBuilder: (context, index) => _DownloadingRow(
                  entry: downloading[index],
                  downloads: downloads,
                ),
              ),
            ],
            if (failed.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 20, 18, 2),
                  child: AppSectionHeader(
                    title: '下载失败',
                    subtitle: '${failed.length} 首',
                  ),
                ),
              ),
              SliverList.separated(
                itemCount: failed.length,
                separatorBuilder: divider,
                itemBuilder: (context, index) => _FailedRow(
                  entry: failed[index],
                  downloads: downloads,
                ),
              ),
            ],
            if (found.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 8, 18, 2),
                  child: AppSectionHeader(
                    title: '目录中的音乐',
                    subtitle: '${found.length} 首 · 只读，清空下载时保留',
                  ),
                ),
              ),
              SliverList.builder(
                itemCount: found.length,
                itemBuilder: (context, index) => _DownloadedSongRow(
                  entry: found[index],
                  group: found,
                  api: api,
                  auth: auth,
                  player: player,
                  downloads: downloads,
                ),
              ),
            ],
            SliverToBoxAdapter(
              child: SizedBox(height: MediaQuery.paddingOf(context).bottom),
            ),
          ],
        );
      },
    );
  }

  void _confirmClearAll(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空下载'),
        content: const Text(
          '旧版下载只移除记录，保留文件。新版下载会删除经核对未改动的音频和歌词，删除后无法撤销。只读音乐和进行中的任务不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                final retained = await downloads.clearAllDownloads();
                if (retained > 0) Toast.info('已清空下载记录，保留 $retained 首本地音乐');
              } catch (_) {
                Toast.error('未能清空所有下载，请检查文件权限后重试');
              }
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('清空'),
          ),
        ],
      ),
    );
  }
}

/// 已下载歌曲行。
class _DownloadedSongRow extends StatelessWidget {
  const _DownloadedSongRow({
    required this.entry,
    required this.group,
    required this.api,
    required this.auth,
    required this.player,
    required this.downloads,
  });

  final DownloadEntry entry;
  final List<DownloadEntry> group;
  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final DownloadController downloads;

  @override
  Widget build(BuildContext context) {
    final song = entry.song;
    Future<void> play() async {
      final pending = player.playSong(
        song,
        queue: group.map((item) => item.song).toList(),
      );
      final attempt = player.playAttemptSerial;
      await pending;
      if (!context.mounted ||
          attempt != player.playAttemptSerial ||
          ModalRoute.of(context)?.isCurrent != true ||
          player.errorMessage?.isNotEmpty != true) {
        return;
      }
      Toast.error(song.source == SongSource.local
          ? '播放失败，请检查文件和音频权限后重新扫描'
          : '播放失败，请检查下载文件或网络连接');
    }

    final colorScheme = Theme.of(context).colorScheme;
    final key = trackKey(song);
    final leading = Artwork(url: song.coverUrl, size: 48, borderRadius: 8);

    return ListenableSelector<bool>(
      listenable: player.playbackTrackNotifier,
      selector: () => player.playbackTrackNotifier.value.key == key,
      child: leading,
      builder: (context, isCurrent, cachedLeading) {
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapUp: (details) {
            final actions = _buildContextActions(context, song, play);
            if (actions.isNotEmpty) {
              showDesktopSongContextMenu(
                context: context,
                globalPosition: details.globalPosition,
                song: song,
                actions: actions,
              );
            }
          },
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 3,
            ),
            minVerticalPadding: 8,
            leading: cachedLeading,
            title: Text(
              song.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: isCurrent
                  ? TextStyle(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    )
                  : null,
            ),
            subtitle: Text(
              song.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.play_circle_fill_rounded),
                  color: colorScheme.primary,
                  onPressed: play,
                ),
                IconButton(
                  icon: const Icon(Icons.more_vert_rounded),
                  onPressed: () => _showActions(context),
                ),
              ],
            ),
            onTap: play,
          ),
        );
      },
    );
  }

  List<SongSheetAction> _buildContextActions(
    BuildContext context,
    Song song,
    Future<void> Function() onPlay,
  ) {
    final filePath = entry.filePath;
    return [
      SongSheetAction(
        icon: Icons.play_arrow_rounded,
        title: '立即播放',
        onTap: onPlay,
      ),
      if (filePath != null && filePath.isNotEmpty) ...[
        SongSheetAction(
          icon: Icons.folder_open_rounded,
          title: Platform.isMacOS ? '在访达中显示' : '打开文件夹',
          onTap: () => _openContainingFolder(filePath),
        ),
        SongSheetAction(
          icon: Icons.copy_rounded,
          title: '复制文件路径',
          onTap: () {
            Clipboard.setData(ClipboardData(text: filePath));
            Toast.success('路径已复制到剪贴板');
          },
        ),
      ],
      ..._removalActions(context),
    ];
  }

  List<SongSheetAction> _removalActions(BuildContext context) {
    if (entry.discovered) return const [];
    return [
      SongSheetAction(
        icon: Icons.playlist_remove_rounded,
        title: '移除下载记录',
        subtitle: '保留音频和歌词',
        onTap: () async {
          try {
            await downloads.removeDownloadRecord(entry);
            Toast.info('已保留本地文件');
          } catch (_) {
            Toast.error('移除记录失败，请重试');
          }
        },
      ),
      if (entry.filePath?.isNotEmpty == true)
        SongSheetAction(
          icon: Icons.delete_outline_rounded,
          title: '删除本地文件',
          danger: true,
          onTap: () => _confirmDeleteFile(context),
        ),
    ];
  }

  Future<void> _confirmDeleteFile(BuildContext context) async {
    try {
      final deleted = await downloads.deleteSelectedFile(
        entry,
        confirm: (path) async {
          if (!context.mounted) return false;
          final lyrics = entry.ownership?.lyrics == null
              ? '同名歌词会保留。'
              : '同时删除本次下载保存且未改动的歌词。';
          return await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  scrollable: true,
                  title: const Text('删除本地文件？'),
                  content: Text(
                    '将删除《${entry.song.title}》的音频和下载记录。$lyrics'
                    '删除后无法撤销。\n\n$path',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('取消'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      style: TextButton.styleFrom(
                        foregroundColor: Theme.of(ctx).colorScheme.error,
                      ),
                      child: const Text('删除文件'),
                    ),
                  ],
                ),
              ) ??
              false;
        },
      );
      if (deleted) Toast.success('已删除本地文件');
    } on StateError {
      Toast.error('文件或记录已变化，请重新扫描后再试');
    } catch (_) {
      Toast.error('删除失败，请检查文件权限后重试');
    }
  }

  void _showActions(BuildContext context) {
    final filePath = entry.filePath;

    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final action in _removalActions(context))
              ListTile(
                leading: Icon(action.icon),
                title: Text(action.title),
                subtitle: action.subtitle == null
                    ? null
                    : Text(action.subtitle!),
                textColor: action.danger
                    ? Theme.of(ctx).colorScheme.error
                    : null,
                iconColor: action.danger
                    ? Theme.of(ctx).colorScheme.error
                    : null,
                onTap: () {
                  Navigator.pop(ctx);
                  action.onTap();
                },
              ),
            if (filePath != null && filePath.isNotEmpty) ...[
              ListTile(
                leading: const Icon(Icons.folder_open_rounded),
                title: Text(Platform.isMacOS ? '在访达中显示' : '打开文件夹'),
                onTap: () {
                  Navigator.pop(ctx);
                  _openContainingFolder(filePath);
                },
              ),
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: const Text('查看文件路径'),
                subtitle: Text(
                  filePath,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  Clipboard.setData(ClipboardData(text: filePath));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('路径已复制到剪贴板'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _openContainingFolder(String filePath) async {
    final file = File(filePath);
    final dir = file.parent.path;

    if (Platform.isWindows) {
      await Process.run('explorer', ['/select,', filePath]);
    } else if (Platform.isMacOS) {
      final ok = await MacosSystemService.revealInFinder(filePath);
      if (!ok) {
        await Process.run('open', ['-R', filePath]);
      }
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', [dir]);
    } else if (Platform.isAndroid) {
      if (!await LocalMusicController.openAndroidFolder(dir)) {
        await Clipboard.setData(ClipboardData(text: dir));
        Toast.info('无法直接打开文件管理器，已复制目录路径');
      }
    }
  }
}

/// 下载中行（显示进度）。
class _DownloadingRow extends StatelessWidget {
  const _DownloadingRow({required this.entry, required this.downloads});

  final DownloadController downloads;

  final DownloadEntry entry;

  @override
  Widget build(BuildContext context) {
    final song = entry.song;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      minVerticalPadding: 8,
      leading: Artwork(url: song.coverUrl, size: 48, borderRadius: 8),
      title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        song.artist,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 28,
            height: 28,
            child: ValueListenableBuilder<double>(
              valueListenable: downloads.progressListenableFor(
                song,
                initial: entry.progress,
              ),
              builder: (context, progress, _) {
                return Stack(
                  alignment: Alignment.center,
                  children: [
                    CircularProgressIndicator(
                      value: progress > 0 ? progress : null,
                      strokeWidth: 2.5,
                    ),
                    if (progress > 0)
                      Text(
                        '${(progress * 100).round()}',
                        style: const TextStyle(fontSize: 9),
                      ),
                  ],
                );
              },
            ),
          ),
          IconButton(
            tooltip: '取消下载',
            onPressed: () => downloads.cancelDownload(song),
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }
}

/// 下载失败行（可重试或移除）。
class _FailedRow extends StatelessWidget {
  const _FailedRow({required this.entry, required this.downloads});

  final DownloadEntry entry;
  final DownloadController downloads;

  @override
  Widget build(BuildContext context) {
    final song = entry.song;
    final colorScheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      minVerticalPadding: 8,
      leading: Artwork(url: song.coverUrl, size: 48, borderRadius: 8),
      title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        entry.error ?? '下载失败',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: colorScheme.error.withValues(alpha: .85)),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '重新下载',
            icon: const Icon(Icons.refresh_rounded),
            color: colorScheme.primary,
            onPressed: () => downloads.download(song, entry.quality),
          ),
          IconButton(
            tooltip: '移除',
            icon: const Icon(Icons.close_rounded),
            onPressed: () => downloads.removeFailed(song),
          ),
        ],
      ),
    );
  }
}

/// 播放缓存列表。
class _PlayCacheList extends StatelessWidget {
  const _PlayCacheList({required this.downloads});

  final DownloadController downloads;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: downloads,
      builder: (context, _) {
        final entries = downloads.playCacheEntries;
        if (entries.isEmpty) {
          return _emptyState(context, '还没有播放缓存', '播放歌曲后会自动缓存');
        }

        final totalBytes = entries.fold<int>(0, (sum, e) => sum + e.size);
        final dividerColor = Theme.of(
          context,
        ).colorScheme.outlineVariant.withValues(alpha: .7);

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 2),
                child: AppSectionHeader(
                  title: '播放缓存',
                  subtitle: '${entries.length} 首 · ${_formatBytes(totalBytes)}',
                  action: TextButton(
                    onPressed: () => _confirmClearCache(context),
                    child: const Text('清空缓存'),
                  ),
                ),
              ),
            ),
            SliverList.separated(
              itemCount: entries.length,
              separatorBuilder: (_, _) => Divider(
                height: 1,
                indent: 76,
                endIndent: 12,
                color: dividerColor,
              ),
              itemBuilder: (context, index) {
                final entry = entries[index];
                return ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 3,
                  ),
                  minVerticalPadding: 8,
                  leading: Artwork(
                    url: entry.song.coverUrl,
                    size: 48,
                    borderRadius: 8,
                  ),
                  title: Text(
                    entry.song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${entry.song.artist} · ${_formatBytes(entry.size)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline_rounded),
                    onPressed: () async {
                      try {
                        await downloads.deletePlayCache(
                          entry.song,
                          entry.quality,
                        );
                      } catch (_) {
                        Toast.error('未能删除播放缓存');
                      }
                    },
                  ),
                );
              },
            ),
            SliverToBoxAdapter(
              child: SizedBox(height: MediaQuery.paddingOf(context).bottom),
            ),
          ],
        );
      },
    );
  }

  void _confirmClearCache(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空播放缓存'),
        content: const Text('确定要清空所有播放缓存吗？下次播放需要重新加载。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await downloads.clearPlayCache();
              } catch (_) {
                Toast.error('未能清空播放缓存');
              }
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('清空'),
          ),
        ],
      ),
    );
  }
}

Widget _emptyState(BuildContext context, String title, String subtitle) {
  final colorScheme = Theme.of(context).colorScheme;
  return Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.download_done_rounded,
            size: 64,
            color: colorScheme.outline,
          ),
          const SizedBox(height: 16),
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    ),
  );
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
