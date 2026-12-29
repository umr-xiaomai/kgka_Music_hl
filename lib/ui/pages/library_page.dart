import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../design_tokens.dart';
import '../widgets/app_section.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/download_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../../services/playback_history_service.dart';
import '../widgets/artwork.dart';
import '../widgets/state_selector.dart';
import '../widgets/toast.dart';
import '../widgets/playlist_feedback.dart';
import '../widgets/import_playlist_sheet.dart';
import 'cloud_drive_page.dart';
import 'downloaded_songs_page.dart';
import 'playback_history_page.dart';
import 'playback_stats_page.dart';
import 'playlist_detail_page.dart';
import 'settings_page.dart';
import 'vip_info_page.dart';
import 'local_songs_page.dart';
import '../../controllers/local_music_controller.dart';
import '../../core/pinyin_utils.dart';

/// 歌单排序模式。
enum _PlaylistSortMode { defaultOrder, byName, bySongCount }

class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.downloads,
    required this.theme,
    required this.localMusic,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final DownloadController downloads;
  final ThemeController theme;
  final LocalMusicController localMusic;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  // 折叠状态管理（改 tab 为折叠）
  bool _expandedCreated = true;
  bool _expandedCollected = true;
  bool _expandedAlbums = false;
  bool _expandedCloud = true;

  // 歌单排序模式
  _PlaylistSortMode _sortMode = _PlaylistSortMode.defaultOrder;

  // 多选管理状态（按稳定歌单标识而非可变列表下标追踪选中项）
  int? _selectionAccount;
  int? _deletingAccount;
  bool get _multiSelectMode =>
      _selectionAccount == widget.auth.accountGeneration;
  bool get _deletingPlaylists =>
      _deletingAccount == widget.auth.accountGeneration;
  final Set<String> _selectedPlaylistKeys = {};
  String _selectedSection = 'created'; // 'created' | 'collected' | 'albums'

  String _playlistKey(PlaylistSummary playlist) {
    final listId = playlist.listId?.trim();
    if (listId != null && listId.isNotEmpty) return 'list:$listId';
    return 'id:${playlist.id.trim()}';
  }

  // 「最近」卡片探出的封面：取播放历史第一首歌，由历史落盘/清空事件驱动刷新。
  String? _recentCoverUrl;

  @override
  void initState() {
    super.initState();
    PlaybackHistoryService.revision.addListener(_onHistoryChanged);
    _loadRecentCover();
  }

  @override
  void didUpdateWidget(covariant LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.auth != widget.auth) {
      _selectionAccount = _deletingAccount = null;
      _selectedPlaylistKeys.clear();
    }
    if (oldWidget.player != widget.player) {
      _loadRecentCover();
    }
  }

  @override
  void dispose() {
    PlaybackHistoryService.revision.removeListener(_onHistoryChanged);
    super.dispose();
  }

  void _onHistoryChanged() {
    _loadRecentCover();
  }

  Future<void> _loadRecentCover() async {
    try {
      final history = await widget.player.getPlaybackHistory(limit: 1);
      final url = history.isEmpty ? null : history.first.coverUrl;
      if (!mounted || url == _recentCoverUrl) return;
      setState(() => _recentCoverUrl = url);
    } catch (_) {}
  }

  void _openPlaylist(PlaylistSummary playlist) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: playlist,
        ),
      ),
    );
  }

  bool _isLandscape(BuildContext ctx) {
    final size = MediaQuery.sizeOf(ctx);
    return size.width > size.height;
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SettingsPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          theme: widget.theme,
          downloads: widget.downloads,
          cache: widget.player.cacheService,
          localMusic: widget.localMusic,
        ),
      ),
    );
  }

  LibraryRefreshIssue? _refreshIssue;
  int? _refreshAccount;

  Future<void> _refreshLibrary() async {
    final auth = widget.auth;
    final account = auth.accountGeneration;
    if (_refreshIssue != null) setState(() => _refreshIssue = null);
    final issue = await auth.refreshLibrary();
    if (!mounted ||
        issue == null ||
        auth != widget.auth ||
        account != auth.accountGeneration) {
      return;
    }
    setState(() {
      _refreshAccount = account;
      _refreshIssue = issue;
    });
  }

  Future<void> _showCreatePlaylistDialog() async {
    final auth = widget.auth;
    final account = auth.accountGeneration;
    final name = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) => _CreatePlaylistSheet(),
    );
    if (name == null || !mounted || account != auth.accountGeneration) return;

    final result = await auth.createPlaylistWithResult(name);
    if (!mounted || account != auth.accountGeneration) return;
    showPlaylistWriteFeedback(result, '歌单已创建');
  }

  List<PlaylistSummary> _sortedPlaylists(List<PlaylistSummary> playlists) {
    switch (_sortMode) {
      case _PlaylistSortMode.byName:
        final sorted = List<PlaylistSummary>.of(playlists);
        sorted.sort((a, b) => PinyinUtils.comparePinyin(a.title, b.title));
        return sorted;
      case _PlaylistSortMode.bySongCount:
        final sorted = List<PlaylistSummary>.of(playlists);
        sorted.sort((a, b) => (b.songCount ?? 0).compareTo(a.songCount ?? 0));
        return sorted;
      case _PlaylistSortMode.defaultOrder:
        return playlists;
    }
  }

  String get _sortModeLabel {
    return switch (_sortMode) {
      _PlaylistSortMode.defaultOrder => '默认排序',
      _PlaylistSortMode.byName => '按名称',
      _PlaylistSortMode.bySongCount => '按歌曲数',
    };
  }

  Future<void> _showSortSheet(BuildContext context) async {
    final selected = await showModalBottomSheet<_PlaylistSortMode>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        final options = [
          (_PlaylistSortMode.defaultOrder, '默认排序'),
          (_PlaylistSortMode.byName, '按名称'),
          (_PlaylistSortMode.bySongCount, '按歌曲数'),
        ];
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '排序方式',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 12),
                Material(
                  color: colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(AppRadius.lg),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (var i = 0; i < options.length; i++) ...[
                        _SortOptionTile(
                          label: options[i].$2,
                          selected: _sortMode == options[i].$1,
                          onTap: () =>
                              Navigator.of(sheetContext).pop(options[i].$1),
                        ),
                        if (i < options.length - 1)
                          Divider(
                            height: 1,
                            indent: 16,
                            color: colorScheme.outlineVariant.withValues(
                              alpha: .3,
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (selected != null && selected != _sortMode) {
      setState(() => _sortMode = selected);
    }
  }

  void _enterMultiSelect(String section, PlaylistSummary playlist) {
    if (_deletingPlaylists) return;
    if (playlist.isLikedPlaylist) {
      Toast.info('「我喜欢」歌单不支持删除');
      return;
    }
    setState(() {
      _selectedSection = section;
      _selectionAccount = widget.auth.accountGeneration;
      _selectedPlaylistKeys
        ..clear()
        ..add(_playlistKey(playlist));
    });
  }

  void _toggleSelected(PlaylistSummary playlist) {
    if (_deletingPlaylists) return;
    if (playlist.isLikedPlaylist) {
      Toast.info('「我喜欢」歌单不支持删除');
      return;
    }
    final key = _playlistKey(playlist);
    setState(() {
      if (_selectedPlaylistKeys.contains(key)) {
        _selectedPlaylistKeys.remove(key);
        if (_selectedPlaylistKeys.isEmpty) {
          _selectionAccount = null;
        }
      } else {
        _selectedPlaylistKeys.add(key);
      }
    });
  }

  void _exitMultiSelect() {
    if (_deletingPlaylists) return;
    setState(() {
      _selectionAccount = null;
      _selectedPlaylistKeys.clear();
    });
  }

  Future<void> _deleteSelected(List<PlaylistSummary> currentList) async {
    if (!_multiSelectMode || _deletingPlaylists) return;
    final auth = widget.auth;
    final account = auth.accountGeneration;
    bool current() =>
        mounted &&
        auth == widget.auth &&
        auth.accountGeneration == account &&
        auth.isLoggedIn;
    final targets = currentList
        .where(
          (playlist) =>
              !playlist.isLikedPlaylist &&
              _selectedPlaylistKeys.contains(_playlistKey(playlist)),
        )
        .toList();
    if (targets.isEmpty) return;

    final previewTitles = targets.take(5).map((p) => '「${p.title}」').join('、');
    final suffix = targets.length > 5 ? ' 等 ${targets.length} 个歌单' : '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除歌单'),
        content: Text('确定要删除以下 ${targets.length} 个歌单吗？\n$previewTitles$suffix'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !current() || _deletingPlaylists) return;
    setState(() => _deletingAccount = account);
    var removed = 0;
    var failed = 0;
    try {
      for (final playlist in targets) {
        if (!current()) return;
        try {
          final result = await auth.deleteOrUncollectPlaylist(playlist);
          switch (result.outcome) {
            case PlaylistRemoval.confirmed:
              removed++;
            case PlaylistRemoval.rejected:
              failed++;
            case PlaylistRemoval.unconfirmed:
              break;
            case PlaylistRemoval.sessionChanged:
              return;
          }
        } catch (_) {
          // 目标已变为受保护歌单或缺少标识，未发出请求。
          failed++;
        }
      }
    } finally {
      if (current()) {
        setState(() {
          _deletingAccount = _selectionAccount = null;
          _selectedPlaylistKeys.clear();
        });
      }
    }
    if (!current()) return;
    if (removed == targets.length) {
      Toast.success('已删除 $removed 个歌单');
      return;
    }
    final unknown = targets.length - removed - failed;
    Toast.error(
      [
        '已删除 $removed 个歌单',
        if (failed > 0) '$failed 个删除失败',
        if (unknown > 0) '另有 $unknown 个未确认删除，请刷新核对',
      ].join('，'),
    );
  }

  Object _authLibrarySignature() {
    final auth = widget.auth;
    return (
      auth.accountGeneration,
      auth.isLoggedIn,
      auth.isRestoring,
      auth.isLoading,
      auth.profile?.nickname,
      auth.profile?.avatarUrl,
      auth.vipInfo?.hasActiveVip,
      auth.vipInfo?.displayLabel,
      auth.vipInfo?.primaryEndTime,
      auth.likedCount,
      auth.playlists.length,
      Object.hashAll(
        auth.playlists.map(
          (p) => Object.hash(
            p.id,
            p.title,
            p.songCount,
            p.coverUrl,
            p.isCreatedPlaylist,
            p.isCollectedAlbum,
            p.isLikedPlaylist,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        SafeArea(
          bottom: false,
          child: ListenableSelector<Object>(
            // downloads / localMusic 仅在快捷卡片内使用（那里各自有局部
            // 选择器），auth 也仅在资料/歌单/收藏数变化时刷新，避免单曲
            // 乐观收藏态或下载进度触发整个歌单列表频繁重建。
            listenable: widget.auth,
            selector: _authLibrarySignature,
            builder: (context, _, _) {
              final created = widget.auth.createdPlaylists;
              final collected = widget.auth.collectedPlaylists;
              final albums = widget.auth.collectedAlbums;
              final sortedCreated = _sortedPlaylists(created);
              final sortedCollected = _sortedPlaylists(collected);
              final sortedAlbums = _sortedPlaylists(albums);

              final scrollView = CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  // 1. 顶部 Header
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 14, 12, 0),
                      child: AppPageTitle(
                        title: '我的',
                        subtitle: '收藏与歌单',
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '创建歌单',
                              onPressed: _showCreatePlaylistDialog,
                              icon: const Icon(Icons.add_rounded),
                            ),
                            IconButton(
                              tooltip: '导入 QQ / 网易云歌单',
                              onPressed: () => showImportPlaylistSheet(
                                context: context,
                                api: widget.api,
                                auth: widget.auth,
                              ),
                              icon: const Icon(Icons.playlist_add_rounded),
                            ),
                            IconButton(
                              tooltip: '播放统计',
                              onPressed: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) =>
                                      PlaybackStatsPage(player: widget.player),
                                ),
                              ),
                              icon: const Icon(Icons.bar_chart_rounded),
                            ),
                            if (!(_isLandscape(context) &&
                                widget.theme.carModeEnabled))
                              IconButton(
                                tooltip: '设置',
                                onPressed: _openSettings,
                                icon: const Icon(Icons.settings_rounded),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),

                  // 2. 用户资料头部（同款用户区域）
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
                      child: _UserProfileHeader(
                        auth: widget.auth,
                        onOpenVip: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) =>
                                VipInfoPage(api: widget.api, auth: widget.auth),
                          ),
                        ),
                      ),
                    ),
                  ),

                  if (_refreshAccount == widget.auth.accountGeneration &&
                      _refreshIssue != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
                        child: Text(
                          '${_refreshIssue!.message}，请下拉刷新',
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: Theme.of(context).colorScheme.error,
                              ),
                        ),
                      ),
                    ),

                  // 3. 同款 2x2 核心功能卡片网格（我喜欢、最近播放、本地音乐、已下载）
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
                      child: _LibraryQuickGrid(
                        auth: widget.auth,
                        downloads: widget.downloads,
                        localMusic: widget.localMusic,
                        recentCoverUrl: _recentCoverUrl,
                        onOpenLiked: widget.auth.likedPlaylist == null
                            ? null
                            : () => _openPlaylist(widget.auth.likedPlaylist!),
                        onOpenRecent: () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => PlaybackHistoryPage(
                                api: widget.api,
                                auth: widget.auth,
                                player: widget.player,
                              ),
                            ),
                          );
                          _loadRecentCover();
                        },
                        onOpenLocal: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => LocalSongsPage(
                              player: widget.player,
                              localMusic: widget.localMusic,
                              auth: widget.auth,
                            ),
                          ),
                        ),
                        onOpenDownloads: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => DownloadedSongsPage(
                              api: widget.api,
                              auth: widget.auth,
                              player: widget.player,
                              downloads: widget.downloads,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                  const SliverToBoxAdapter(child: SizedBox(height: 16)),

                  // 4. 折叠分组 1：我创建的歌单
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: _CollapsibleSection(
                        title: '我创建的歌单',
                        count: created.length,
                        isExpanded: _expandedCreated,
                        onToggle: () => setState(
                          () => _expandedCreated = !_expandedCreated,
                        ),
                        trailingActions: [
                          IconButton(
                            icon: const Icon(Icons.add_rounded, size: 20),
                            visualDensity: VisualDensity.compact,
                            tooltip: '新建歌单',
                            onPressed: _multiSelectMode || _deletingPlaylists
                                ? null
                                : _showCreatePlaylistDialog,
                          ),
                          if (created.isNotEmpty)
                            IconButton(
                              icon: const Icon(Icons.sort_rounded, size: 19),
                              visualDensity: VisualDensity.compact,
                              tooltip: _sortModeLabel,
                              onPressed: _multiSelectMode || _deletingPlaylists
                                  ? null
                                  : () => _showSortSheet(context),
                            ),
                        ],
                        child: _multiSelectMode && _selectedSection == 'created'
                            ? Builder(
                                builder: (context) {
                                  final activeSelectedCount = sortedCreated
                                      .where(
                                        (p) =>
                                            !p.isLikedPlaylist &&
                                            _selectedPlaylistKeys.contains(
                                              _playlistKey(p),
                                            ),
                                      )
                                      .length;
                                  return Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      _MultiSelectBar(
                                        selectedCount: activeSelectedCount,
                                        deleting: _deletingPlaylists,
                                        onCancel: _exitMultiSelect,
                                        onDelete: () =>
                                            _deleteSelected(sortedCreated),
                                      ),
                                      _PlaylistGroup(
                                        playlists: sortedCreated,
                                        multiSelectMode: true,
                                        selectedKeys: _selectedPlaylistKeys,
                                        keyFor: _playlistKey,
                                        onOpen: _openPlaylist,
                                        onTapInMultiSelect: _toggleSelected,
                                      ),
                                    ],
                                  );
                                },
                              )
                            : (sortedCreated.isEmpty
                                  ? const _EmptyGroup()
                                  : _PlaylistGroup(
                                      playlists: sortedCreated,
                                      keyFor: _playlistKey,
                                      onOpen: _openPlaylist,
                                      onLongPress: (playlist) =>
                                          _enterMultiSelect(
                                            'created',
                                            playlist,
                                          ),
                                    )),
                      ),
                    ),
                  ),

                  const SliverToBoxAdapter(child: SizedBox(height: 16)),

                  // 5. 折叠分组 2：我收藏的歌单
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: _CollapsibleSection(
                        title: '我收藏的歌单',
                        count: collected.length,
                        isExpanded: _expandedCollected,
                        onToggle: () => setState(
                          () => _expandedCollected = !_expandedCollected,
                        ),
                        child: sortedCollected.isEmpty
                            ? const _EmptyGroup()
                            : _PlaylistGroup(
                                playlists: sortedCollected,
                                onOpen: _openPlaylist,
                              ),
                      ),
                    ),
                  ),

                  // 6. 折叠分组 3：收藏的专辑（若有或需要展示）
                  if (albums.isNotEmpty) ...[
                    const SliverToBoxAdapter(child: SizedBox(height: 16)),
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: _CollapsibleSection(
                          title: '收藏的专辑',
                          count: albums.length,
                          isExpanded: _expandedAlbums,
                          onToggle: () => setState(
                            () => _expandedAlbums = !_expandedAlbums,
                          ),
                          child: sortedAlbums.isEmpty
                              ? const _EmptyGroup()
                              : _PlaylistGroup(
                                  playlists: sortedAlbums,
                                  onOpen: _openPlaylist,
                                ),
                        ),
                      ),
                    ),
                  ],

                  const SliverToBoxAdapter(child: SizedBox(height: 16)),

                  // 7. 折叠分组 4：我的云盘（独立放到最下面）
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: _CollapsibleSection(
                        title: '我的云盘',
                        isExpanded: _expandedCloud,
                        onToggle: () =>
                            setState(() => _expandedCloud = !_expandedCloud),
                        child: _CloudDriveSectionItem(
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => CloudDrivePage(
                                api: widget.api,
                                auth: widget.auth,
                                player: widget.player,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                  // 底部安全留白，避免内容被悬浮黑胶底栏遮挡
                  const SliverToBoxAdapter(
                    child: SizedBox(height: AppLayout.mobileChromeHeight + 14),
                  ),
                ],
              );
              return RefreshIndicator(
                onRefresh: _refreshLibrary,
                child: scrollView,
              );
            },
          ),
        ),
      ],
    );
  }
}
// --- 1. 用户资料头部 (User Profile Header) ---

class _UserProfileHeader extends StatelessWidget {
  const _UserProfileHeader({required this.auth, this.onOpenVip});

  final AuthController auth;
  final VoidCallback? onOpenVip;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final profile = auth.profile;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 54,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: isDark ? .35 : .08,
                        ),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                ),
                ClipOval(
                  child:
                      profile?.avatarUrl == null || profile!.avatarUrl!.isEmpty
                      ? Center(
                          child: Icon(
                            Icons.person_rounded,
                            color: colorScheme.primary,
                            size: 30,
                          ),
                        )
                      : Image.network(
                          profile.avatarUrl!,
                          width: 54,
                          height: 54,
                          fit: BoxFit.cover,
                          cacheWidth: 108,
                          cacheHeight: 108,
                          errorBuilder: (_, _, _) => Center(
                            child: Icon(
                              Icons.person_rounded,
                              color: colorScheme.primary,
                              size: 30,
                            ),
                          ),
                        ),
                ),
                IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: isDark
                            ? Colors.white.withValues(alpha: .24)
                            : Colors.white.withValues(alpha: .95),
                        width: 1.8,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  profile?.nickname ?? 'KA Music 用户',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    fontSize: 20,
                  ),
                ),
                const SizedBox(height: 6),
                if (auth.isLoggedIn)
                  GestureDetector(
                    onTap: onOpenVip,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        gradient: auth.vipInfo?.hasActiveVip == true
                            ? const LinearGradient(
                                colors: [Color(0xFFF7D774), Color(0xFFE8A33D)],
                              )
                            : null,
                        color: auth.vipInfo?.hasActiveVip == true
                            ? null
                            : colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.workspace_premium_rounded,
                            size: 13,
                            color: auth.vipInfo?.hasActiveVip == true
                                ? const Color(0xFF4A2B00)
                                : colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            auth.vipInfo?.hasActiveVip == true
                                ? '${auth.vipInfo!.displayLabel}${auth.vipInfo!.primaryEndTime != null ? ' · ${auth.vipInfo!.primaryEndTime!.split(' ').first}到期' : ''}'
                                : '每日VIP福利',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: auth.vipInfo?.hasActiveVip == true
                                  ? const Color(0xFF4A2B00)
                                  : colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (auth.isLoggedIn)
            IconButton(
              tooltip: '同步个人信息',
              onPressed: auth.isLoading ? null : auth.refreshUserInfo,
              icon: auth.isLoading
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_rounded),
            ),
        ],
      ),
    );
  }
}

// --- 2. 同款 2x2 核心功能卡片网格 (2x2 Quick Grid) ---

class _LibraryQuickGrid extends StatelessWidget {
  const _LibraryQuickGrid({
    required this.auth,
    required this.downloads,
    required this.localMusic,
    required this.recentCoverUrl,
    required this.onOpenLiked,
    required this.onOpenRecent,
    required this.onOpenLocal,
    required this.onOpenDownloads,
  });

  final AuthController auth;
  final DownloadController downloads;
  final LocalMusicController localMusic;
  final String? recentCoverUrl;
  final VoidCallback? onOpenLiked;
  final VoidCallback onOpenRecent;
  final VoidCallback onOpenLocal;
  final VoidCallback onOpenDownloads;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _QuickHubTile(
                icon: Icons.favorite_rounded,
                title: '收藏',
                subtitle: '${auth.likedCount} 首',
                coverUrl: auth.likedPlaylist?.coverUrl,
                accent: const Color(0xFFFF3B5C),
                onTap: onOpenLiked,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _QuickHubTile(
                icon: Icons.access_time_filled_rounded,
                title: '最近',
                subtitle: '播放历史',
                subtitleIcon: Icons.history_rounded,
                coverUrl: recentCoverUrl,
                accent: const Color(0xFF2C7BF6),
                onTap: onOpenRecent,
              ),
            ),
          ],
        ),
        if (!kIsWeb) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: ListenableSelector<({int count, String? coverUrl})>(
                  listenable: localMusic,
                  selector: () => (
                    count: localMusic.songs.length,
                    coverUrl: localMusic.songs.isEmpty
                        ? null
                        : localMusic.songs.first.coverUrl,
                  ),
                  builder: (context, summary, _) => _QuickHubTile(
                    icon: Icons.computer_rounded,
                    title: '本地',
                    subtitle: '${summary.count} 首',
                    coverUrl: summary.coverUrl,
                    accent: const Color(0xFF00B8A9),
                    onTap: onOpenLocal,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: ListenableSelector<({int count, String? coverUrl})>(
                  listenable: downloads.downloadsRevisionNotifier,
                  selector: () {
                    var count = 0;
                    String? firstCover;
                    for (final entry in downloads.downloadEntries) {
                      if (entry.status == DownloadStatus.downloaded) {
                        if (count == 0) firstCover = entry.song.coverUrl;
                        count++;
                      }
                    }
                    return (count: count, coverUrl: firstCover);
                  },
                  builder: (context, summary, _) => _QuickHubTile(
                    icon: Icons.download_done_rounded,
                    title: '已下载',
                    subtitle: '${summary.count} 首',
                    coverUrl: summary.coverUrl,
                    accent: const Color(0xFF2E86FF),
                    onTap: onOpenDownloads,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _QuickHubTile extends StatefulWidget {
  const _QuickHubTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.onTap,
    this.coverUrl,
    this.subtitleIcon = Icons.play_arrow_rounded,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final String? coverUrl;
  final VoidCallback? onTap;
  final IconData subtitleIcon;

  @override
  State<_QuickHubTile> createState() => _QuickHubTileState();
}

class _QuickHubTileState extends State<_QuickHubTile> {
  bool _isPressed = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final accent = widget.accent;
    final tileBase = isDark
        ? colorScheme.surfaceContainerHighest
        : Colors.white;
    final coverUrl = widget.coverUrl;
    final hasCover = coverUrl != null && coverUrl.isNotEmpty;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _isPressed = true),
      onTapUp: (_) => setState(() => _isPressed = false),
      onTapCancel: () => setState(() => _isPressed = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _isPressed ? 0.96 : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: AppMotion.ease,
        child: Container(
          height: 78,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: colorScheme.outlineVariant.withValues(
                alpha: isDark ? .30 : .55,
              ),
            ),
            boxShadow: AppShadow.card,
          ),
          child: Row(
            children: [
              SizedBox(
                width: 68,
                height: 56,
                child: Stack(
                  alignment: Alignment.centerLeft,
                  clipBehavior: Clip.none,
                  children: [
                    // 右侧探出的倾斜小卡：优先展示该分类第一首歌的封面，
                    // 缺封面时退回主色卡片，保留半露的层次感。
                    Positioned(
                      left: hasCover ? 30 : 42,
                      top: 9,
                      child: Transform.rotate(
                        angle: 0.16,
                        child: hasCover
                            ? Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(8),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Color(0x1F000000),
                                      blurRadius: 6,
                                      offset: Offset(0, 2),
                                    ),
                                  ],
                                ),
                                child: Artwork(
                                  url: coverUrl,
                                  size: 38,
                                  borderRadius: 8,
                                ),
                              )
                            : Container(
                                width: 26,
                                height: 36,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(8),
                                  gradient: LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: [
                                      accent.withValues(
                                        alpha: isDark ? .55 : .45,
                                      ),
                                      accent.withValues(
                                        alpha: isDark ? .22 : .18,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                      ),
                    ),
                    Container(
                      width: 52,
                      height: 52,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            Color.lerp(tileBase, accent, isDark ? .36 : .18)!,
                            Color.lerp(tileBase, accent, isDark ? .22 : .09)!,
                          ],
                        ),
                      ),
                      child: Icon(widget.icon, color: accent, size: 25),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        fontSize: 16,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Icon(
                          widget.subtitleIcon,
                          size: 13,
                          color: colorScheme.onSurfaceVariant.withValues(
                            alpha: .75,
                          ),
                        ),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                            widget.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// --- 3. 折叠分组组件 (Collapsible Section) ---

class _CollapsibleSection extends StatelessWidget {
  const _CollapsibleSection({
    required this.title,
    this.count,
    required this.isExpanded,
    required this.onToggle,
    required this.child,
    this.trailingActions,
  });

  final String title;
  final int? count;
  final bool isExpanded;
  final VoidCallback onToggle;
  final Widget child;
  final List<Widget>? trailingActions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: onToggle,
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: isExpanded ? 0.0 : -0.25,
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOutCubic,
                  child: Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 22,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w900,
                    fontSize: 16,
                  ),
                ),
                if (count != null) ...[
                  const SizedBox(width: 6),
                  Text(
                    '$count',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
                const Spacer(),
                ...?trailingActions,
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        AnimatedCrossFade(
          firstChild: child,
          secondChild: const SizedBox.shrink(),
          crossFadeState: isExpanded
              ? CrossFadeState.showFirst
              : CrossFadeState.showSecond,
          duration: const Duration(milliseconds: 220),
          sizeCurve: Curves.easeOutCubic,
        ),
      ],
    );
  }
}

// --- 4. 云盘独立列表项组件 (Cloud Drive Section Item) ---

class _CloudDriveSectionItem extends StatelessWidget {
  const _CloudDriveSectionItem({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return AppPanel(
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(AppRadius.md),
              ),
              child: Icon(
                Icons.cloud_rounded,
                color: colorScheme.onPrimaryContainer,
                size: 22,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '云盘音乐',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '随时随地，同步云端音乐资产',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: colorScheme.outline,
            ),
          ],
        ),
      ),
    );
  }
}

// --- 5. 排序选项条目 (Sort Option Tile) ---

class _SortOptionTile extends StatelessWidget {
  const _SortOptionTile({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: selected ? colorScheme.primary : null,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
            if (selected)
              Icon(Icons.check_rounded, size: 20, color: colorScheme.primary),
          ],
        ),
      ),
    );
  }
}

// --- 6. 多选模式操作栏 (Multi-Select Bar) ---

class _MultiSelectBar extends StatelessWidget {
  const _MultiSelectBar({
    required this.selectedCount,
    required this.onCancel,
    required this.onDelete,
    this.deleting = false,
  });

  final int selectedCount;
  final VoidCallback onCancel;
  final VoidCallback onDelete;
  final bool deleting;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          IconButton(
            tooltip: '取消',
            onPressed: deleting ? null : onCancel,
            icon: const Icon(Icons.close_rounded),
          ),
          Expanded(
            child: Text(
              deleting ? '正在删除...' : '已选中 $selectedCount 项',
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          FilledButton.tonalIcon(
            onPressed: !deleting && selectedCount > 0 ? onDelete : null,
            icon: deleting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.delete_outline_rounded, size: 18),
            label: Text(deleting ? '删除中' : '删除'),
            style: FilledButton.styleFrom(foregroundColor: colorScheme.error),
          ),
        ],
      ),
    );
  }
}

// --- 7. 空态提示组件 (Empty Group) ---

class _EmptyGroup extends StatelessWidget {
  const _EmptyGroup();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.library_music_outlined,
              size: 42,
              color: colorScheme.outline,
            ),
            const SizedBox(height: 10),
            Text(
              '这里还没有内容',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// --- 8. 歌单卡片分组 (Playlist Group) ---

class _PlaylistGroup extends StatelessWidget {
  const _PlaylistGroup({
    required this.playlists,
    required this.onOpen,
    this.multiSelectMode = false,
    this.selectedKeys = const {},
    this.keyFor,
    this.onLongPress,
    this.onTapInMultiSelect,
  });

  final List<PlaylistSummary> playlists;
  final void Function(PlaylistSummary) onOpen;
  final bool multiSelectMode;
  final Set<String> selectedKeys;
  final String Function(PlaylistSummary)? keyFor;
  final void Function(PlaylistSummary playlist)? onLongPress;
  final void Function(PlaylistSummary playlist)? onTapInMultiSelect;

  bool _isSelected(PlaylistSummary playlist) {
    if (!multiSelectMode || playlist.isLikedPlaylist) return false;
    final key = keyFor?.call(playlist) ?? playlist.id;
    return selectedKeys.contains(key);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final isWide = size.width >= 720;
    final isUltraWide = size.width >= 1200;

    if (isWide) {
      return GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: isUltraWide ? 280 : 340,
          mainAxisExtent: 72,
          crossAxisSpacing: 12,
          mainAxisSpacing: 12,
        ),
        itemCount: playlists.length,
        itemBuilder: (context, i) {
          final playlist = playlists[i];
          return AppPanel(
            padding: EdgeInsets.zero,
            child: _PlaylistRow(
              playlist: playlist,
              selected: _isSelected(playlist),
              multiSelectMode: multiSelectMode,
              onTap: multiSelectMode
                  ? () => onTapInMultiSelect?.call(playlist)
                  : () => onOpen(playlist),
              onLongPress: onLongPress == null
                  ? null
                  : () => onLongPress!(playlist),
            ),
          );
        },
      );
    }

    return AppPanel(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          for (var i = 0; i < playlists.length; i++) ...[
            _PlaylistRow(
              playlist: playlists[i],
              selected: _isSelected(playlists[i]),
              multiSelectMode: multiSelectMode,
              onTap: multiSelectMode
                  ? () => onTapInMultiSelect?.call(playlists[i])
                  : () => onOpen(playlists[i]),
              onLongPress: onLongPress == null
                  ? null
                  : () => onLongPress!(playlists[i]),
            ),
            if (i < playlists.length - 1)
              Divider(
                height: 1,
                indent: 62,
                color: colorScheme.outlineVariant.withValues(alpha: .3),
              ),
          ],
        ],
      ),
    );
  }
}

// --- 9. 歌单列表单项 (Playlist Row) ---

class _PlaylistRow extends StatelessWidget {
  const _PlaylistRow({
    required this.playlist,
    required this.onTap,
    this.onLongPress,
    this.selected = false,
    this.multiSelectMode = false,
  });

  final PlaylistSummary playlist;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool selected;
  final bool multiSelectMode;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectable = !playlist.isLikedPlaylist;
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            if (multiSelectMode)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: !selectable
                    ? Icon(
                        Icons.lock_outline_rounded,
                        size: 22,
                        color: colorScheme.outline.withValues(alpha: .6),
                      )
                    : AnimatedSwitcher(
                        duration: const Duration(milliseconds: 150),
                        child: selected
                            ? Icon(
                                Icons.check_circle_rounded,
                                key: const ValueKey('checked'),
                                size: 26,
                                color: colorScheme.primary,
                              )
                            : Icon(
                                Icons.radio_button_unchecked_rounded,
                                key: const ValueKey('unchecked'),
                                size: 26,
                                color: colorScheme.outline,
                              ),
                      ),
              )
            else
              Artwork(url: playlist.coverUrl, size: 44, borderRadius: 8),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    playlist.songCount == null
                        ? (playlist.subtitle ?? '歌单')
                        : '${playlist.songCount} 首歌',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (!multiSelectMode)
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: colorScheme.outline,
              ),
          ],
        ),
      ),
    );
  }
}

// --- 10. 创建歌单 BottomSheet ---

class _CreatePlaylistSheet extends StatefulWidget {
  @override
  State<_CreatePlaylistSheet> createState() => _CreatePlaylistSheetState();
}

class _CreatePlaylistSheetState extends State<_CreatePlaylistSheet> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _submit([String? value]) {
    final trimmed = (value ?? _controller.text).trim();
    Navigator.of(context).pop(trimmed.isEmpty ? null : trimmed);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '创建歌单',
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            focusNode: _focusNode,
            maxLength: 40,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              hintText: '请输入歌单名称',
              counterText: '',
              border: OutlineInputBorder(),
            ),
            onSubmitted: _submit,
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: () => _submit(), child: const Text('创建')),
            ],
          ),
        ],
      ),
    );
  }
}
