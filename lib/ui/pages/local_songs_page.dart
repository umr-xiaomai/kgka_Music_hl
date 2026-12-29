import 'dart:io';
import '../../services/platform_file_dialog.dart';
import 'package:flutter/material.dart';
import '../../core/playback_queue.dart';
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
import '../widgets/song_action_sheets.dart';
import '../widgets/state_selector.dart';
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

const _fmHint = '私人 FM 模式不支持加入队尾';

enum _LocalAction {
  play(Icons.play_arrow_rounded, '播放所选'),
  next(Icons.queue_music_rounded, '下一首播放'),
  append(Icons.playlist_add_rounded, '加入队尾'),
  hide(Icons.visibility_off_outlined, '隐藏');

  const _LocalAction(this.icon, this.label);
  final IconData icon;
  final String label;
}

class _LocalSongsPageState extends State<LocalSongsPage> {
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  late List<Song> _visibleSongs;
  Set<String>? _selection;
  bool _submitting = false;
  // 车机 AppShell 直接 pop 内层 Navigator，会跳过 PopScope 的 canPop。
  late final _selectionHistory = LocalHistoryEntry(
    impliesAppBarDismissal: false,
    onRemove: () {
      if (_selection == null) return;
      setState(() {
        _selection = null;
        _submitting = false;
      });
    },
  );

  void _syncVisibleSongs() {
    final songs = widget.localMusic.songs;
    _visibleSongs = _searchQuery.isEmpty
        ? songs
        : songs
              .where((song) {
                return song.title.toLowerCase().contains(_searchQuery) ||
                    song.artist.toLowerCase().contains(_searchQuery);
              })
              .toList(growable: false);
    _selection?.retainAll(_visibleSongs.map(trackKey));
  }

  void _onLibraryChanged() => setState(_syncVisibleSongs);

  @override
  void initState() {
    super.initState();
    _syncVisibleSongs();
    widget.localMusic.addListener(_onLibraryChanged);
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void didUpdateWidget(LocalSongsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.localMusic != widget.localMusic) {
      oldWidget.localMusic.removeListener(_onLibraryChanged);
      widget.localMusic.addListener(_onLibraryChanged);
      _syncVisibleSongs();
    }
  }

  @override
  void dispose() {
    if (_selection != null) {
      _selection = null;
      _selectionHistory.remove();
    }
    widget.localMusic.removeListener(_onLibraryChanged);
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final query = _searchController.text.trim().toLowerCase();
    if (query == _searchQuery) return;
    setState(() {
      _searchQuery = query;
      _syncVisibleSongs();
    });
  }

  void _startSelection([Song? song]) {
    if (_selection != null) return;
    FocusScope.of(context).unfocus();
    ModalRoute.of(context)!.addLocalHistoryEntry(_selectionHistory);
    setState(() => _selection = {if (song != null) trackKey(song)});
  }

  void _exitSelection() => _selectionHistory.remove();

  void _toggleSelection(Song song) {
    final key = trackKey(song);
    setState(() {
      if (!_selection!.add(key)) _selection!.remove(key);
    });
  }

  Future<void> _runAction(_LocalAction action, {Song? song}) async {
    final selection = _selection;
    if (_submitting || (song == null && selection == null)) return;
    final songs = song != null
        ? [song]
        : [
            for (final item in _visibleSongs)
              if (selection!.contains(trackKey(item))) item,
          ];
    if (songs.isEmpty) return;
    final player = widget.player;
    if (action == _LocalAction.play) {
      if (song == null) _exitSelection();
      await _playLocalSong(songs.first, song == null ? songs : _visibleSongs);
      return;
    }
    if (action == _LocalAction.next && song != null) {
      await addSongToQueueWithFeedback(
        context: context,
        player: player,
        song: song,
      );
      return;
    }
    if (action == _LocalAction.append && !player.canAppendToQueue) {
      Toast.info(_fmHint);
      return;
    }
    if (selection != null) setState(() => _submitting = true);
    try {
      if (action == _LocalAction.hide) {
        final count = await widget.localMusic.hideTracks(songs);
        if (!mounted) return;
        Toast.success('已隐藏 $count 首本地歌曲（不删原文件）');
      } else {
        final wasEmpty = player.currentSong == null;
        final next = action == _LocalAction.next;
        final count = next
            ? await player.playNextSongs(songs)
            : song == null
            ? await player.appendToQueue(songs)
            : await player.appendSongToQueue(song);
        if (!mounted) return;
        if (count == 0) {
          Toast.info(next ? '已是当前歌曲或已在待播列表中' : '已在播放队列中');
        } else if (wasEmpty) {
          Toast.success('已加入播放队列 $count 首，点击播放即可收听');
        } else {
          Toast.success(next ? '已加入待播列表 $count 首' : '已加入队尾 $count 首');
        }
      }
      if (selection != null && identical(selection, _selection)) {
        _exitSelection();
      }
    } catch (_) {
      if (!mounted) return;
      if (selection != null && identical(selection, _selection)) {
        setState(() => _submitting = false);
      }
      Toast.error(action == _LocalAction.hide ? '隐藏失败，请重试' : '加入队列失败，请重试');
    }
  }

  void _showSongActions(Song song, Offset position) {
    FocusScope.of(context).unfocus();
    final actions = [
      for (final action in _LocalAction.values)
        SongSheetAction(
          icon: action.icon,
          title: switch (action) {
            _LocalAction.play => '播放',
            _LocalAction.hide => '从本地列表隐藏',
            _ => action.label,
          },
          enabled:
              action != _LocalAction.append || widget.player.canAppendToQueue,
          subtitle:
              action == _LocalAction.append && !widget.player.canAppendToQueue
              ? _fmHint
              : null,
          onTap: () => _runAction(action, song: song),
        ),
      if (widget.localMusic.isDesktopMode && Platform.isMacOS)
        SongSheetAction(
          icon: Icons.folder_open_rounded,
          title: '在访达中显示',
          onTap: () => MacosSystemService.revealInFinder(song.id),
        ),
    ];
    if (widget.localMusic.isDesktopMode) {
      showDesktopSongContextMenu(
        context: context,
        globalPosition: position,
        song: song,
        actions: actions,
      );
    } else {
      showSongActionSheet(
        context: context,
        song: song,
        actions: actions,
        showShare: false,
      );
    }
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
        return ListenableSelector<
          ({
            int foldersCount,
            int foldersHash,
            int customCount,
            int customHash,
            int excludedCount,
            int excludedHash,
            int unavailableCount,
            int unavailableHash,
            bool isDesktop,
            bool followsDownloads,
          })
        >(
          listenable: widget.localMusic,
          selector: () {
            final folders = widget.localMusic.availableFolders;
            final customFolders = widget.localMusic.customFolders;
            final excludedFolders = widget.localMusic.excludedFolders;
            final unavailableFolders = widget.localMusic.unavailableFolders;
            return (
              foldersCount: folders.length,
              foldersHash: Object.hashAll(
                folders.map((e) => Object.hash(e.folder, e.count)),
              ),
              customCount: customFolders.length,
              customHash: Object.hashAll(customFolders),
              excludedCount: excludedFolders.length,
              excludedHash: Object.hashAllUnordered(excludedFolders),
              unavailableCount: unavailableFolders.length,
              unavailableHash: Object.hashAllUnordered(unavailableFolders),
              isDesktop: widget.localMusic.isDesktopMode,
              followsDownloads: widget.localMusic.followsDownloads,
            );
          },
          builder: (context, _, _) {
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
                              icon: const Icon(
                                Icons.create_new_folder_rounded,
                                size: 18,
                              ),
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
                                  color:
                                      widget.localMusic.unavailableFolders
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
                                  style:
                                      widget.localMusic.unavailableFolders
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
                            for (
                              var index = 0;
                              index < folders.length;
                              index++
                            ) ...[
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
                                      : widget.localMusic.excludedAncestorOf(
                                          folder,
                                        );
                                  final excluded =
                                      directlyExcluded || inheritedFrom != null;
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

  void _showHiddenSongs() {
    FocusScope.of(context).unfocus();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (_) => _HiddenSongsSheet(localMusic: widget.localMusic),
    );
  }

  @override
  Widget build(BuildContext context) {
    final selection = _selection;
    final music = widget.localMusic;
    final hasHidden =
        music.hiddenTrackCount > 0 || music.hiddenTrackPaths.isNotEmpty;
    final canSelect =
        _visibleSongs.isNotEmpty && !music.isScanning && !_submitting;
    return PopScope(
      canPop: selection == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selection != null) _exitSelection();
      },
      child: StatusBarOverlay(
        brightness: Theme.of(context).brightness,
        child: LiquidGlassBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              automaticallyImplyLeading: selection == null,
              title: selection == null
                  ? const Text('本地音乐')
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('已选 ${selection.length} 首'),
                    ),
              actions: [
                if (selection == null)
                  _buildScanActions()
                else ...[
                  TextButton(
                    onPressed: canSelect
                        ? () => setState(() {
                            selection.addAll(_visibleSongs.map(trackKey));
                          })
                        : null,
                    child: const Text('全选'),
                  ),
                  TextButton(
                    onPressed: canSelect
                        ? () => setState(() {
                            final inverse = _visibleSongs
                                .map(trackKey)
                                .toSet()
                                .difference(selection);
                            selection
                              ..clear()
                              ..addAll(inverse);
                          })
                        : null,
                    child: const Text('反选'),
                  ),
                  TextButton(
                    onPressed: _exitSelection,
                    child: const Text('取消'),
                  ),
                ],
              ],
            ),
            body: AdaptiveContentPadding(
              child: Column(
                children: [
                  if (music.songs.isNotEmpty || hasHidden || selection != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 8, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '本地歌曲 · ${music.songs.length} 首',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w800),
                            ),
                          ),
                          if (selection != null)
                            _buildScanActions()
                          else ...[
                            if (hasHidden)
                              TextButton(
                                onPressed: _showHiddenSongs,
                                child: Text(
                                  music.hiddenTrackCount == 0
                                      ? '管理隐藏规则'
                                      : '已隐藏 ${music.hiddenTrackCount} 首',
                                ),
                              ),
                            if (music.songs.isNotEmpty)
                              TextButton.icon(
                                icon: const Icon(
                                  Icons.checklist_rounded,
                                  size: 19,
                                ),
                                label: const Text('多选'),
                                onPressed: canSelect ? _startSelection : null,
                              ),
                          ],
                        ],
                      ),
                    ),
                  Expanded(child: _buildContent(context)),
                ],
              ),
            ),
            bottomNavigationBar: selection != null
                ? Padding(
                    padding: EdgeInsets.only(
                      bottom: MediaQuery.viewInsetsOf(context).bottom,
                    ),
                    child: _SelectionBar(
                      player: widget.player,
                      onAction:
                          selection.isEmpty || _submitting || music.isScanning
                          ? null
                          : _runAction,
                    ),
                  )
                : widget.auth == null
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
            extendBody: selection == null,
          ),
        ),
      ),
    );
  }

  Widget _buildScanActions() {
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
            } else if (widget.localMusic.unavailableFolders.isNotEmpty) {
              Toast.error('部分或全部音乐目录不可访问，请检查目录路径或外接存储');
            } else {
              Toast.error('扫描失败，请检查目录权限后重试');
            }
          },
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
    );
  }

  Widget _buildContent(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selection = _selection;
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
    if (!widget.localMusic.isDesktopMode && !widget.localMusic.hasPermission) {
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
    final filteredSongs = _visibleSongs;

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
              color: colorScheme.errorContainer.withValues(alpha: .72),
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
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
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
                          onPressed: () => _searchController.clear(),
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
                  title: allSongs.isEmpty ? '未找到本地音乐' : '没有检索到匹配的歌曲',
                  subtitle: allSongs.isEmpty
                      ? widget.localMusic.followsDownloads
                            ? '下载的音乐会自动显示，也可以在右上角添加文件夹'
                            : '设备上没有可播放的音频文件'
                      : '尝试其他关键词搜索',
                )
              : ListView.separated(
                  padding: EdgeInsets.fromLTRB(
                    12,
                    2,
                    12,
                    selection == null ? 120 : 8,
                  ),
                  itemCount: filteredSongs.length,
                  separatorBuilder: (_, _) => Divider(
                    height: 1,
                    indent: 62,
                    endIndent: 4,
                    color: colorScheme.outlineVariant.withValues(alpha: .7),
                  ),
                  itemBuilder: (context, index) {
                    final song = filteredSongs[index];
                    return _LocalSongTile(
                      key: ValueKey(song.id),
                      song: song,
                      player: widget.player,
                      selected: selection?.contains(trackKey(song)),
                      onTap: selection == null
                          ? () => _playLocalSong(song, filteredSongs)
                          : _submitting
                          ? null
                          : () => _toggleSelection(song),
                      onLongPress: selection == null
                          ? () => _startSelection(song)
                          : null,
                      onMore: (position) => _showSongActions(song, position),
                    );
                  },
                ),
        ),
      ],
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
      child: SingleChildScrollView(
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

class _LocalSongTile extends StatelessWidget {
  const _LocalSongTile({
    super.key,
    required this.song,
    required this.player,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onMore,
  });

  final Song song;
  final PlayerController player;
  final bool? selected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final ValueChanged<Offset> onMore;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final key = trackKey(song);
    final selecting = selected != null;
    final artwork = Artwork(url: song.coverUrl, size: 44);
    return ListenableSelector<({bool isCurrent, bool isPlaying})>(
      listenable: player.playbackTrackNotifier,
      selector: () {
        final track = player.playbackTrackNotifier.value;
        final isCurrent = track.key == key;
        return (isCurrent: isCurrent, isPlaying: isCurrent && track.isPlaying);
      },
      child: artwork,
      builder: (context, state, cachedArtwork) {
        final isCurrent = state.isCurrent;
        final isPlaying = state.isPlaying;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapUp: selecting
              ? null
              : (details) => onMore(details.globalPosition),
          child: ListTile(
            selected: selected == true,
            selectedTileColor: colorScheme.primary.withValues(alpha: .08),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 8,
              vertical: 3,
            ),
            minVerticalPadding: 8,
            leading: selecting
                ? Checkbox(
                    value: selected,
                    onChanged: onTap == null ? null : (_) => onTap!(),
                  )
                : SizedBox(
                    width: 44,
                    height: 44,
                    child: Stack(
                      children: [
                        cachedArtwork!,
                        if (isCurrent)
                          Container(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.4),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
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
                fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal,
                color: isCurrent ? colorScheme.primary : colorScheme.onSurface,
              ),
            ),
            subtitle: Text(
              song.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: isCurrent
                    ? colorScheme.primary.withValues(alpha: .7)
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            trailing: selecting
                ? null
                : Builder(
                    builder: (context) => IconButton(
                      tooltip: '更多',
                      icon: const Icon(Icons.more_vert_rounded, size: 20),
                      onPressed: () {
                        final box = context.findRenderObject()! as RenderBox;
                        onMore(
                          box.localToGlobal(box.size.bottomCenter(Offset.zero)),
                        );
                      },
                    ),
                  ),
            onTap: onTap,
            onLongPress: onLongPress,
          ),
        );
      },
    );
  }
}

class _SelectionBar extends StatelessWidget {
  const _SelectionBar({required this.player, required this.onAction});

  final PlayerController player;
  final ValueChanged<_LocalAction>? onAction;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Align(
        heightFactor: 1,
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: AppPanel(
            margin: const EdgeInsets.fromLTRB(12, 4, 12, 10),
            padding: const EdgeInsets.all(4),
            child: ListenableSelector<bool>(
              listenable: player,
              selector: () => player.canAppendToQueue,
              builder: (context, canAppend, _) => Row(
                children: [
                  for (final action in _LocalAction.values)
                    Expanded(child: _button(action, canAppend)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _button(_LocalAction action, bool canAppend) {
    final blocked = action == _LocalAction.append && !canAppend;
    final button = TextButton(
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
      ),
      onPressed: blocked || onAction == null ? null : () => onAction!(action),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(action.icon, size: 22),
          const SizedBox(height: 4),
          FittedBox(fit: BoxFit.scaleDown, child: Text(action.label)),
        ],
      ),
    );
    if (!blocked) return button;
    return Tooltip(
      message: _fmHint,
      triggerMode: TooltipTriggerMode.tap,
      child: button,
    );
  }
}

class _HiddenSongsSheet extends StatefulWidget {
  const _HiddenSongsSheet({required this.localMusic});
  final LocalMusicController localMusic;

  @override
  State<_HiddenSongsSheet> createState() => _HiddenSongsSheetState();
}

class _HiddenSongsSheetState extends State<_HiddenSongsSheet> {
  bool _saving = false;

  Future<void> _restore([Song? song]) async {
    if (_saving) return;
    setState(() => _saving = true);
    final music = widget.localMusic;
    try {
      if (song == null) {
        await music.restoreAllHiddenTracks();
      } else {
        await music.unhideTrack(song.id);
      }
      if (!mounted) return;
      if (music.hiddenTrackPaths.isEmpty && ModalRoute.of(context)!.isCurrent) {
        Navigator.of(context).pop();
      }
      Toast.success(song == null ? '已清空全部隐藏规则' : '已恢复《${song.title}》');
    } catch (_) {
      if (mounted) Toast.error('恢复失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final music = widget.localMusic;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .72,
        ),
        child:
            ListenableSelector<
              ({
                int hiddenPathsCount,
                int hiddenPathsHash,
                int hiddenSongsCount,
                int hiddenSongsHash,
              })
            >(
              listenable: music,
              selector: () {
                final songs = music.hiddenSongs;
                final paths = music.hiddenTrackPaths;
                return (
                  hiddenPathsCount: paths.length,
                  hiddenPathsHash: Object.hashAllUnordered(paths),
                  hiddenSongsCount: songs.length,
                  hiddenSongsHash: Object.hashAll(songs.map((s) => s.hash)),
                );
              },
              builder: (context, _, _) {
                final songs = music.hiddenSongs;
                final outside = music.hiddenTrackPaths.length - songs.length;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ListTile(
                      title: Text(
                        '已隐藏的本地歌曲',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      trailing: TextButton(
                        onPressed: _saving ? null : _restore,
                        child: const Text('全部恢复'),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '隐藏仅移出列表，不删除本机音频文件。'
                          '${outside > 0 ? '\n另有 $outside 条规则不在当前扫描范围内，全部恢复会一并清除。' : ''}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ),
                    Flexible(
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: songs.length,
                        itemBuilder: (context, index) {
                          final song = songs[index];
                          return ListTile(
                            leading: Artwork(url: song.coverUrl, size: 44),
                            title: Text(
                              song.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              song.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: TextButton(
                              onPressed: _saving ? null : () => _restore(song),
                              child: const Text('恢复'),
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
    );
  }
}
