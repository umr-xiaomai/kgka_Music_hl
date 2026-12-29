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

  Future<void> _rescan() async {
    final local = widget.player.localMusic;
    final downloads = widget.downloads;
    setState(() => _requesting = true);
    try {
      var allFilesDenied = false;
      if (await downloads.needsAllFilesAccessForRescan()) {
        allFilesDenied = !await downloads.requestPublicStoragePermission();
      }
      final audioDenied =
          !allFilesDenied &&
          Platform.isAndroid &&
          local != null &&
          !local.hasPermission &&
          !await local.requestPermission();
      await downloads.rescanDownloads();
      if (!mounted) return;
      if (allFilesDenied) {
        Toast.info('未授予「所有文件访问权限」，可能无法读取公共下载目录中的文件');
      } else if (audioDenied) {
        Toast.info('未授予音频权限，部分旧歌可能不可见');
      } else if (downloads.partialScan) {
        Toast.info('部分文件无法读取，请检查目录和权限');
      } else if (downloads.hasMissingDownloads) {
        Toast.info(
          '扫描完成，共 ${downloads.downloadedSongs.length} 首，另有 ${downloads.missingDownloadCount} 首文件已缺失',
        );
      } else {
        Toast.success('扫描完成，共 ${downloads.downloadedSongs.length} 首');
      }
    } finally {
      if (mounted) setState(() => _requesting = false);
    }
  }

  Future<void> _pruneMissingDownloads() async {
    try {
      final removed = await widget.downloads.pruneUnavailableDownloads();
      if (!mounted) return;
      if (removed > 0) {
        Toast.success('已清理 $removed 条失效记录');
      }
    } catch (_) {
      if (mounted) Toast.error('清理失效记录失败，请稍后重试');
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
              ListenableSelector<({int tabIndex, bool scanning})>(
                listenable: Listenable.merge([
                  _tabController,
                  widget.downloads.downloadsRevisionNotifier,
                ]),
                selector: () => (
                  tabIndex: _tabController.index,
                  scanning: widget.downloads.scanning,
                ),
                builder: (context, state, _) {
                  if (state.tabIndex != 0) return const SizedBox.shrink();
                  final busy = _requesting || state.scanning;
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
                  builder: (context, _) => AppSegmentedControl<int>(
                    values: const [0, 1],
                    selected: _tabController.index,
                    positionAnimation: _tabController.animation,
                    labelBuilder: (index) => index == 0 ? '已下载' : '播放缓存',
                    onSelected: (index) => _tabController.animateTo(index),
                  ),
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
                  onPruneMissing: _requesting ? null : _pruneMissingDownloads,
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
class _DownloadedList extends StatefulWidget {
  final VoidCallback? onRescan;
  final VoidCallback? onPruneMissing;

  const _DownloadedList({
    required this.onRescan,
    required this.onPruneMissing,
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
  State<_DownloadedList> createState() => _DownloadedListState();
}

class _DownloadedListState extends State<_DownloadedList> {
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _foundSectionKey = GlobalKey();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _scrollToFoundSection() async {
    final ctx = _foundSectionKey.currentContext;
    if (ctx != null) {
      await Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
        alignment: 0.0,
      );
      return;
    }
    if (!_scrollController.hasClients) return;
    _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    await WidgetsBinding.instance.endOfFrame;
    final afterCtx = _foundSectionKey.currentContext;
    if (afterCtx != null && afterCtx.mounted) {
      await Scrollable.ensureVisible(
        afterCtx,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        alignment: 0.0,
      );
    }
  }

  Widget _buildMissingBanner() {
    final count = widget.downloads.missingDownloadCount;
    return ListTile(
      leading: const Icon(Icons.warning_amber_rounded),
      title: Text('有 $count 首下载文件已缺失'),
      subtitle: const Text('文件可能已被移动或删除，可清理失效记录'),
      trailing: TextButton(
        onPressed: widget.downloads.scanning ? null : widget.onPruneMissing,
        child: const Text('清理失效记录'),
      ),
    );
  }

  Widget _buildPartialScanBanner() {
    return ListTile(
      leading: const Icon(Icons.info_outline_rounded),
      title: const Text('部分下载文件无法读取'),
      subtitle: const Text('请检查下载目录和文件权限后重新扫描'),
      trailing: TextButton(
        onPressed: widget.downloads.scanning ? null : widget.onRescan,
        child: const Text('重新扫描'),
      ),
    );
  }

  Widget _buildDiscoveredJumpBanner(BuildContext context, int foundCount) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
      child: Material(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _scrollToFoundSection,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(
                  Icons.folder_outlined,
                  size: 18,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '另有 $foundCount 首目录中的音乐',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurface,
                    ),
                  ),
                ),
                Text(
                  '查看',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: colorScheme.primary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final downloads = widget.downloads;
    return ListenableSelector<
      ({
        int revision,
        bool scanning,
        bool partial,
        bool hasMissing,
        int missingCount,
      })
    >(
      listenable: downloads.downloadsRevisionNotifier,
      selector: () => (
        revision: downloads.downloadsRevisionNotifier.value,
        scanning: downloads.scanning,
        partial: downloads.partialScan,
        hasMissing: downloads.hasMissingDownloads,
        missingCount: downloads.missingDownloadCount,
      ),
      builder: (context, state, _) {
        final entries = downloads.downloadEntries;
        if (entries.isEmpty) {
          if (state.scanning) {
            return const Center(child: CircularProgressIndicator());
          }
          final empty = _emptyState(
            context,
            '还没有已下载歌曲',
            Platform.isAndroid &&
                    widget.player.localMusic?.hasPermission == false
                ? '点右上角授权访问音乐，找回旧下载'
                : state.partial
                ? '部分文件无法读取，请检查目录和权限后重新扫描'
                : '已有旧歌曲？点右上角重新扫描下载目录',
          );
          if (!state.hasMissing && !state.partial) {
            return empty;
          }
          return Column(
            children: [
              if (state.partial)
                _buildPartialScanBanner()
              else if (state.hasMissing)
                _buildMissingBanner(),
              Expanded(child: empty),
            ],
          );
        }

        final completed = <DownloadEntry>[];
        final downloading = <DownloadEntry>[];
        final failed = <DownloadEntry>[];
        final found = <DownloadEntry>[];
        for (final entry in entries) {
          switch (entry.status) {
            case DownloadStatus.downloaded:
              (entry.discovered ? found : completed).add(entry);
            case DownloadStatus.downloading:
              downloading.add(entry);
            case DownloadStatus.failed:
              failed.add(entry);
            case DownloadStatus.notDownloaded:
              break;
          }
        }

        final completedSubtitle = found.isNotEmpty
            ? '共 ${completed.length + found.length} 首（已下载 ${completed.length} 首 · 目录中 ${found.length} 首）'
            : '${completed.length} 首';

        return CustomScrollView(
          controller: _scrollController,
          slivers: [
            if (state.partial)
              SliverToBoxAdapter(child: _buildPartialScanBanner())
            else if (state.hasMissing)
              SliverToBoxAdapter(child: _buildMissingBanner()),
            if (completed.isNotEmpty && found.isNotEmpty)
              SliverToBoxAdapter(
                child: _buildDiscoveredJumpBanner(context, found.length),
              ),
            if (completed.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 8, 18, 1),
                  child: AppSectionHeader(
                    title: '已下载',
                    subtitle: completedSubtitle,
                    action: TextButton(
                      onPressed: () => _confirmClearAll(context),
                      child: const Text('清空下载'),
                    ),
                  ),
                ),
              ),
              _songList(
                context,
                itemCount: completed.length,
                itemBuilder: (context, index) => _DownloadedSongRow(
                  entry: completed[index],
                  group: completed,
                  api: widget.api,
                  auth: widget.auth,
                  player: widget.player,
                  downloads: downloads,
                ),
              ),
            ],
            if (downloading.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 20, 18, 1),
                  child: AppSectionHeader(
                    title: '下载中',
                    subtitle: '${downloading.length} 首',
                  ),
                ),
              ),
              _songList(
                context,
                itemCount: downloading.length,
                itemBuilder: (context, index) => _DownloadingRow(
                  entry: downloading[index],
                  downloads: downloads,
                ),
              ),
            ],
            if (failed.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 20, 18, 1),
                  child: AppSectionHeader(
                    title: '下载失败',
                    subtitle: '${failed.length} 首',
                  ),
                ),
              ),
              _songList(
                context,
                itemCount: failed.length,
                errorSubtitle: true,
                itemBuilder: (context, index) =>
                    _FailedRow(entry: failed[index], downloads: downloads),
              ),
            ],
            if (found.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  key: _foundSectionKey,
                  padding: const EdgeInsets.fromLTRB(18, 8, 18, 2),
                  child: AppSectionHeader(
                    title: '目录中的音乐',
                    subtitle: '${found.length} 首 · 只读，清空下载时保留',
                  ),
                ),
              ),
              _songList(
                context,
                itemCount: found.length,
                separated: false,
                itemBuilder: (context, index) => _DownloadedSongRow(
                  entry: found[index],
                  group: found,
                  api: widget.api,
                  auth: widget.auth,
                  player: widget.player,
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
          '将清空全部已下载记录，并删除应用托管下载目录中对应的已下载音频文件。目录内其他个人文件不会删除，删除后无法撤销。只读音乐和进行中的任务不受影响。',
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
                final retained = await widget.downloads.clearAllDownloads();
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

const _songPadding = EdgeInsets.symmetric(horizontal: 14, vertical: 3);
const _songMinVerticalPadding = 8.0;

// 用同款两行 ListTile 跟随主题、字体和系统缩放测一次高度，不在原型中加载封面。
Widget _songList(
  BuildContext context, {
  required int itemCount,
  required IndexedWidgetBuilder itemBuilder,
  bool separated = true,
  bool errorSubtitle = false,
}) {
  final theme = Theme.of(context);
  final divider = separated
      ? Divider(
          height: 1,
          indent: 76,
          endIndent: 12,
          color: theme.colorScheme.outlineVariant.withValues(alpha: .7),
        )
      : null;
  return SliverPrototypeExtentList.builder(
    prototypeItem: Padding(
      padding: EdgeInsets.only(top: divider?.height ?? 0),
      child: ListTile(
        contentPadding: _songPadding,
        minVerticalPadding: _songMinVerticalPadding,
        title: const Text('曲名', maxLines: 1),
        subtitle: Text(
          '艺人',
          maxLines: 1,
          style: errorSubtitle ? null : theme.textTheme.bodySmall,
        ),
      ),
    ),
    itemCount: itemCount,
    itemBuilder: (context, index) {
      final row = itemBuilder(context, index);
      if (divider == null) return row;
      // 每条分隔线随下一行布局。首行借用组标题下的 1dp，末行不多留空隙。
      return Column(
        children: [
          index == 0 ? SizedBox(height: divider.height) : divider,
          Expanded(child: row),
        ],
      );
    },
  );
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
      Toast.error(
        song.source == SongSource.local
            ? '播放失败，请检查文件和音频权限后重新扫描'
            : '播放失败，请检查下载文件或网络连接',
      );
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
            contentPadding: _songPadding,
            minVerticalPadding: _songMinVerticalPadding,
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
    if (entry.discovered || entry.filePath?.isNotEmpty != true) return const [];
    return [
      SongSheetAction(
        icon: Icons.delete_outline_rounded,
        title: '删除已下载文件',
        danger: true,
        onTap: () => _confirmDeleteFile(context),
      ),
    ];
  }

  Future<void> _confirmDeleteFile(BuildContext context) async {
    final path = entry.filePath;
    if (path == null || path.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('删除已下载文件？'),
        content: Text(
          '将删除《${entry.song.title}》的音频、同名歌词及下载记录。删除后无法撤销。\\n\\n$path',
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
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      final deleted = await downloads.deleteDownload(
        entry.song,
        expected: entry,
      );
      if (deleted) {
        Toast.success('已删除已下载文件');
      } else {
        Toast.error('文件受保护或已变化，请重新扫描后再试');
      }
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
      contentPadding: _songPadding,
      minVerticalPadding: _songMinVerticalPadding,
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
      contentPadding: _songPadding,
      minVerticalPadding: _songMinVerticalPadding,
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
    return ListenableSelector<int>(
      listenable: downloads.playCacheRevisionNotifier,
      selector: () => downloads.playCacheRevisionNotifier.value,
      builder: (context, _, _) {
        final entries = downloads.playCacheEntries;
        if (entries.isEmpty) {
          return _emptyState(context, '还没有播放缓存', '播放歌曲后会自动缓存');
        }

        final totalBytes = entries.fold<int>(0, (sum, e) => sum + e.size);

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 1),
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
            _songList(
              context,
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                return ListTile(
                  contentPadding: _songPadding,
                  minVerticalPadding: _songMinVerticalPadding,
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
