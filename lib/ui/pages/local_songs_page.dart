import 'dart:io';
import '../../services/platform_file_dialog.dart';
import 'package:flutter/material.dart';
import '../../models/music_models.dart';
import '../../services/macos_system_service.dart';
import '../widgets/liquid_glass_ui.dart';
import '../design_tokens.dart';
import '../adaptive_layout.dart';
import '../widgets/app_section.dart';
import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/local_music_controller.dart';
import '../widgets/toast.dart';
import '../widgets/artwork.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/status_bar_overlay.dart';

class LocalSongsPage extends StatefulWidget {
  const LocalSongsPage({
    super.key,
    required this.player,
    required this.localMusic,
    this.auth,
  });

  final PlayerController player;
  final LocalMusicController localMusic;
  final AuthController? auth;

  @override
  State<LocalSongsPage> createState() => _LocalSongsPageState();
}

class _LocalSongsPageState extends State<LocalSongsPage> {
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    setState(() {
      _searchQuery = _searchController.text.trim().toLowerCase();
    });
  }

  Future<void> _requestPermission() async {
    final downloads = widget.player.downloadController;
    final granted = await widget.localMusic.requestPermission();
    if (granted) await downloads?.rescanDownloads();
    if (!mounted) return;
    if (!granted) {
      Toast.error('未授予音频访问权限');
    } else if (widget.localMusic.scanFailed) {
      Toast.error('已授权，但未能读取本地音乐');
    } else {
      Toast.success('扫描完成');
    }
  }

  Future<void> _playLocalSong(Song song, List<Song> queue) async {
    final pending = widget.player.playSong(song, queue: queue);
    final attempt = widget.player.playAttemptSerial;
    await pending;
    if (!mounted ||
        attempt != widget.player.playAttemptSerial ||
        ModalRoute.of(context)?.isCurrent != true ||
        widget.player.errorMessage?.isNotEmpty != true) {
      return;
    }
    Toast.error('播放失败，本地音频文件可能已被移动、删除或损坏');
  }

  Future<void> _addDesktopFolder() async {
    final selected = await PlatformFileDialog.pickDirectory(
      dialogTitle: '选择本地音乐文件夹',
    );
    if (selected == null || selected.trim().isEmpty || !mounted) return;
    final ok = await widget.localMusic.addFolder(selected);
    if (!mounted) return;
    final unavailable = widget.localMusic.unavailableFolders.length;
    if (!ok) {
      Toast.error('扫描目录失败，请确认目录可读');
    } else if (unavailable > 0) {
      Toast.info('已添加目录，仍有 $unavailable 个目录暂不可访问');
    } else if (widget.localMusic.isPartialScan) {
      Toast.info('已添加目录，部分内容未能读取');
    } else {
      Toast.success('已添加目录并完成扫描');
    }
  }

  /// 打开「扫描目录设置」：桌面端可增删根目录，全平台支持勾选/排除子目录。
  void _showFolderFilterSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      isScrollControlled: true,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        return AnimatedBuilder(
          animation: widget.localMusic,
          builder: (context, _) {
            final folders = widget.localMusic.availableFolders;
            final customFolders = widget.localMusic.customFolders;
            final excludedCount = widget.localMusic.excludedFolders.length;
            final isDesktop = widget.localMusic.isDesktopMode;
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.72,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '扫描目录设置',
                              style: Theme.of(sheetContext).textTheme.titleLarge
                                  ?.copyWith(fontWeight: FontWeight.w900),
                            ),
                          ),
                          if (isDesktop)
                            TextButton.icon(
                              onPressed: () async {
                                Navigator.of(sheetContext).pop();
                                await _addDesktopFolder();
                              },
                              icon: const Icon(Icons.create_new_folder_rounded, size: 18),
                              label: const Text('添加目录'),
                            ),
                          if (excludedCount > 0)
                            TextButton(
                              onPressed: () =>
                                  widget.localMusic.clearExcludedFolders(),
                              child: const Text('恢复全部'),
                            ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          if (widget.localMusic.followsDownloads)
                            const ListTile(
                              leading: Icon(Icons.download_done_rounded),
                              title: Text('自动同步下载目录'),
                              subtitle: Text('更改下载目录后自动更新，无需重复添加。'),
                            ),
                          if (isDesktop && customFolders.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                              child: Text(
                                '已添加的音乐根目录（${customFolders.length}）',
                                style: Theme.of(sheetContext)
                                    .textTheme
                                    .labelMedium
                                    ?.copyWith(
                                      color: colorScheme.primary,
                                      fontWeight: FontWeight.w700,
                                    ),
                              ),
                            ),
                            for (final root in customFolders)
                              ListTile(
                                dense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                ),
                                leading: Icon(
                                  widget.localMusic.unavailableFolders.contains(
                                        root,
                                      )
                                      ? Icons.folder_off_rounded
                                      : Icons.library_music_rounded,
                                  size: 20,
                                  color: widget.localMusic.unavailableFolders
                                          .contains(root)
                                      ? colorScheme.error
                                      : colorScheme.primary,
                                ),
                                title: Text(
                                  _folderDisplayName(root),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  widget.localMusic.unavailableFolders.contains(
                                        root,
                                      )
                                      ? '$root（目录不可访问）'
                                      : root,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: widget.localMusic.unavailableFolders
                                          .contains(root)
                                      ? TextStyle(color: colorScheme.error)
                                      : null,
                                ),
                                trailing: IconButton(
                                  tooltip: '移除目录',
                                  icon: const Icon(
                                    Icons.close_rounded,
                                    size: 18,
                                  ),
                                  onPressed: () =>
                                      widget.localMusic.removeFolder(root),
                                ),
                              ),
                            const Divider(height: 12),
                          ],
                          Padding(
                            padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
                            child: Text(
                              '取消勾选的文件夹将从本地音乐中排除（例如录音文件夹），'
                              '其子目录中的音频也不会显示。',
                              style: Theme.of(sheetContext).textTheme.bodySmall
                                  ?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                            ),
                          ),
                          if (folders.isEmpty)
                            Padding(
                              padding: const EdgeInsets.all(24),
                              child: Center(
                                child: Text(
                                  '未扫描到任何音频文件夹',
                                  style: Theme.of(sheetContext)
                                      .textTheme
                                      .bodyMedium
                                      ?.copyWith(
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                ),
                              ),
                            )
                          else
                            for (var index = 0;
                                index < folders.length;
                                index++) ...[
                              if (index > 0)
                                Divider(
                                  height: 1,
                                  indent: 56,
                                  color: colorScheme.outlineVariant.withValues(
                                    alpha: .3,
                                  ),
                                ),
                                Builder(
                                  builder: (context) {
                                    final entry = folders[index];
                                    final folder = entry.folder;
                                    final directlyExcluded = widget.localMusic
                                        .isFolderExcludedDirectly(folder);
                                    final inheritedFrom = directlyExcluded
                                        ? null
                                        : widget.localMusic
                                              .excludedAncestorOf(folder);
                                    final excluded =
                                        directlyExcluded ||
                                        inheritedFrom != null;
                                    final subtitleText = inheritedFrom != null
                                        ? '已随上级目录「${_folderDisplayName(inheritedFrom)}」排除 · ${entry.count} 首'
                                        : '$folder · ${entry.count} 首';
                                    return CheckboxListTile(
                                      value: !excluded,
                                      onChanged: inheritedFrom != null
                                          ? null
                                          : (checked) => widget.localMusic
                                                .setFolderExcluded(
                                                  folder,
                                                  checked != true,
                                                ),
                                      controlAffinity:
                                          ListTileControlAffinity.leading,
                                      secondary: Icon(
                                        excluded
                                            ? Icons.folder_off_rounded
                                            : Icons.folder_rounded,
                                        color: excluded
                                            ? colorScheme.outline
                                            : colorScheme.primary.withValues(
                                                alpha: .8,
                                              ),
                                      ),
                                      title: Text(
                                        _folderDisplayName(folder),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontWeight: FontWeight.w700,
                                          color: excluded
                                              ? colorScheme.onSurfaceVariant
                                              : colorScheme.onSurface,
                                        ),
                                      ),
                                      subtitle: Text(
                                        subtitleText,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(sheetContext)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              color: colorScheme.onSurfaceVariant,
                                            ),
                                      ),
                                    );
                                  },
                                ),
                            ],
                        ],
                      ),
                    ),
                    if (excludedCount > 0)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 6, 20, 14),
                        child: Text(
                          '已排除 $excludedCount 个文件夹',
                          style: Theme.of(sheetContext).textTheme.bodySmall
                              ?.copyWith(color: colorScheme.primary),
                        ),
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

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return StatusBarOverlay(
      brightness: Theme.of(context).brightness,
      child: LiquidGlassBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            title: const Text('本地音乐'),
            actions: [
              AnimatedBuilder(
                animation: widget.localMusic,
                builder: (context, _) {
                  if (widget.localMusic.isScanning) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 16),
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    );
                  }
                  if (!widget.localMusic.isSupportedPlatform ||
                      (!widget.localMusic.isDesktopMode &&
                          !widget.localMusic.hasPermission)) {
                    return const SizedBox.shrink();
                  }
                  return Row(
                    children: [
                      if (widget.localMusic.isDesktopMode)
                        IconButton(
                          tooltip: '添加音乐文件夹',
                          onPressed: _addDesktopFolder,
                          icon: const Icon(Icons.create_new_folder_rounded),
                        ),
                      IconButton(
                        tooltip: '扫描目录设置',
                        onPressed: _showFolderFilterSheet,
                        icon: const Icon(Icons.rule_folder_rounded),
                      ),
                      IconButton(
                        tooltip: '重新扫描',
                        onPressed: () async {
                          final ok = await widget.localMusic.scanLocalMusic();
                          if (!mounted) return;
                          if (ok) {
                            Toast.success('扫描完成');
                          } else if (widget.localMusic.unavailableFolders
                              .isNotEmpty) {
                            Toast.error('部分或全部音乐目录不可访问，请检查目录路径或外接存储');
                          } else {
                            Toast.error('扫描失败，请检查目录权限后重试');
                          }
                        },
                        icon: const Icon(Icons.refresh_rounded),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
          body: AdaptiveContentPadding(
            child: AnimatedBuilder(
              animation: Listenable.merge([widget.localMusic, widget.player]),
              builder: (context, _) {
                // 非支持平台提示不支持
                if (!widget.localMusic.isSupportedPlatform) {
                  return _buildEmptyState(
                    context,
                    colorScheme,
                    icon: Icons.phone_android_rounded,
                    title: '当前平台暂不支持本地音乐',
                    subtitle: '可在 Android 与桌面端扫描本地音频文件',
                  );
                }

                // 桌面端尚未添加任何音乐目录
                if (widget.localMusic.isDesktopMode &&
                    widget.localMusic.customFolders.isEmpty &&
                    !widget.localMusic.followsDownloads) {
                  return _buildEmptyState(
                    context,
                    colorScheme,
                    icon: Icons.folder_open_rounded,
                    title: '添加本地音乐文件夹',
                    subtitle: '选择一个或多个包含 MP3 / FLAC / M4A 等音频的目录即可离线播放',
                    action: FilledButton.icon(
                      onPressed: _addDesktopFolder,
                      icon: const Icon(Icons.create_new_folder_rounded),
                      label: const Text('选择文件夹'),
                    ),
                  );
                }

                // Android 未授权状态
                if (!widget.localMusic.isDesktopMode &&
                    !widget.localMusic.hasPermission) {
                  return _buildEmptyState(
                    context,
                    colorScheme,
                    icon: Icons.lock_outline_rounded,
                    title: '需要音频访问权限',
                    subtitle: '授予音频访问权限后，即可扫描并播放设备上的本地音乐',
                    action: FilledButton.icon(
                      onPressed: _requestPermission,
                      icon: const Icon(Icons.security_rounded),
                      label: const Text('授予权限'),
                    ),
                  );
                }

                final allSongs = widget.localMusic.songs;
                final filteredSongs = allSongs.where((song) {
                  final titleMatch = song.title.toLowerCase().contains(
                    _searchQuery,
                  );
                  final artistMatch = song.artist.toLowerCase().contains(
                    _searchQuery,
                  );
                  return titleMatch || artistMatch;
                }).toList();

                return Column(
                  children: [
                    if (widget.localMusic.downloadScanIncomplete)
                      const ListTile(
                        leading: Icon(Icons.warning_amber_rounded),
                        title: Text('下载目录扫描不完整'),
                        subtitle: Text('请在「已下载」中检查文件与目录权限。'),
                      ),
                    if (widget.localMusic.unavailableFolders.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: Material(
                          color: colorScheme.errorContainer.withValues(
                            alpha: .72,
                          ),
                          borderRadius: BorderRadius.circular(AppRadius.md),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.warning_amber_rounded,
                                  size: 20,
                                  color: colorScheme.onErrorContainer,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '有 ${widget.localMusic.unavailableFolders.length} 个本地目录暂不可访问（可能已移动或外接设备断开）',
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(
                                          color: colorScheme.onErrorContainer,
                                        ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: _showFolderFilterSheet,
                                  child: const Text('管理'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    // 歌曲数显示
                    if (allSongs.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                        child: Row(
                          children: [
                            const Expanded(
                              child: AppSectionHeader(title: '本地歌曲'),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: colorScheme.primary.withValues(
                                  alpha: .1,
                                ),
                                borderRadius: BorderRadius.circular(
                                  AppRadius.pill,
                                ),
                              ),
                              child: Text(
                                '${allSongs.length} 首',
                                style: Theme.of(context).textTheme.labelMedium
                                    ?.copyWith(
                                      color: colorScheme.primary,
                                      fontWeight: FontWeight.w700,
                                    ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    // 搜索栏
                    if (allSongs.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                        child: AppPanel(
                          borderRadius: AppRadius.md,
                          padding: EdgeInsets.zero,
                          child: TextField(
                            controller: _searchController,
                            decoration: InputDecoration(
                              hintText: '检索本地音乐...',
                              prefixIcon: const Icon(Icons.search_rounded),
                              suffixIcon: _searchQuery.isNotEmpty
                                  ? IconButton(
                                      onPressed: () =>
                                          _searchController.clear(),
                                      icon: const Icon(Icons.clear_rounded),
                                    )
                                  : null,
                              filled: false,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 11,
                              ),
                            ),
                          ),
                        ),
                      ),
                    // 歌曲列表
                    Expanded(
                      child: widget.localMusic.isScanning
                          ? const Center(child: CircularProgressIndicator())
                          : filteredSongs.isEmpty
                          ? _buildEmptyState(
                              context,
                              colorScheme,
                              icon: Icons.library_music_rounded,
                              title: allSongs.isEmpty
                                  ? '未找到本地音乐'
                                  : '没有检索到匹配的歌曲',
                              subtitle: allSongs.isEmpty
                                  ? widget.localMusic.followsDownloads
                                      ? '下载的音乐会自动显示，也可以在右上角添加文件夹'
                                      : '设备上没有可播放的音频文件'
                                  : '尝试其他关键词搜索',
                            )
                          : ListView.separated(
                              padding: const EdgeInsets.fromLTRB(
                                12,
                                2,
                                12,
                                120,
                              ),
                              itemCount: filteredSongs.length,
                              separatorBuilder: (_, _) => Divider(
                                height: 1,
                                indent: 62,
                                endIndent: 4,
                                color: colorScheme.outlineVariant.withValues(
                                  alpha: .7,
                                ),
                              ),
                              itemBuilder: (context, index) {
                                final song = filteredSongs[index];
                                final isCurrent =
                                    widget.player.currentSong?.hash ==
                                    song.hash;
                                final isPlaying =
                                    isCurrent && widget.player.isPlaying;

                                return ListTile(
                                  key: ValueKey(song.id),
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  minVerticalPadding: 8,
                                  leading: SizedBox(
                                    width: 44,
                                    height: 44,
                                    child: Stack(
                                      children: [
                                        Artwork(url: song.coverUrl, size: 44),
                                        if (isCurrent)
                                          Container(
                                            decoration: BoxDecoration(
                                              color: Colors.black.withValues(
                                                alpha: 0.4,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(
                                                    AppRadius.sm,
                                                  ),
                                            ),
                                            child: Center(
                                              child: NowPlayingBadge(
                                                active: true,
                                                playing: isPlaying,
                                                color: Colors.white,
                                                size: 16,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  title: Text(
                                    song.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontWeight: isCurrent
                                          ? FontWeight.bold
                                          : FontWeight.normal,
                                      color: isCurrent
                                          ? colorScheme.primary
                                          : colorScheme.onSurface,
                                    ),
                                  ),
                                  subtitle: Text(
                                    song.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: isCurrent
                                          ? colorScheme.primary.withValues(
                                              alpha: .7,
                                            )
                                          : colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  trailing: Platform.isMacOS
                                      ? IconButton(
                                          tooltip: '在访达中显示',
                                          icon: const Icon(
                                            Icons.folder_open_rounded,
                                            size: 20,
                                          ),
                                          onPressed: () =>
                                              MacosSystemService.revealInFinder(
                                                song.id,
                                              ),
                                        )
                                      : null,
                                  onTap: () => _playLocalSong(
                                    song,
                                    filteredSongs,
                                  ),
                                );
                              },
                            ),
                    ),
                  ],
                );
              },
            ),
          ),
          bottomNavigationBar: widget.auth == null
              ? null
              : SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: MiniPlayer(
                      player: widget.player,
                      auth: widget.auth!,
                    ),
                  ),
                ),
          extendBody: true,
        ),
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    ColorScheme colorScheme, {
    required IconData icon,
    required String title,
    required String subtitle,
    Widget? action,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 72,
              color: colorScheme.onSurfaceVariant.withValues(alpha: .5),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (action != null) ...[const SizedBox(height: 24), action],
          ],
        ),
      ),
    );
  }
}

/// 取文件夹显示名：优先末级目录名，顶层存储目录（末级为 `0`）显示完整路径。
String _folderDisplayName(String folder) {
  final separator = folder.contains('\\') ? '\\' : '/';
  final segments = folder.split(separator).where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return folder;
  final last = segments.last;
  if (last == '0' || last == 'storage') return folder;
  return last;
}
