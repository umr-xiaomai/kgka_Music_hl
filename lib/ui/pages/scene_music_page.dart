import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/api_client.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../adaptive_layout.dart';
import '../design_tokens.dart';
import '../widgets/app_feedback.dart';
import '../widgets/app_section.dart';
import '../widgets/favorite_button.dart';
import '../widgets/liquid_glass_ui.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/song_artwork.dart';
import '../widgets/state_selector.dart';
import '../widgets/status_bar_overlay.dart';
import '../widgets/toast.dart';
import 'artist_detail_page.dart';
import 'song_detail_page.dart';

/// 场景音乐页：场景模块 + 细分标签 + 歌曲电台列表。
///
/// 顶部是模块选择条（`/scene/lists` 的 `music_tag.module_id`），其下是该模块的
/// 子标签；切换模块会自动选中它的第一个标签。歌曲来自 `/scene/audio/list`，
/// 接口不返回总页数，用「返回条数不足一页」判断末页，滚动接近底部自动续页。
/// 场景列表只是临时队列，不写入持久化队列来源。
class SceneMusicPage extends StatefulWidget {
  const SceneMusicPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    this.initialModuleId,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;

  /// 从其它入口进入时希望直接选中的模块 id；不匹配时回退到第一个模块。
  final String? initialModuleId;

  @override
  State<SceneMusicPage> createState() => _SceneMusicPageState();
}

class _SceneMusicPageState extends State<SceneMusicPage> {
  /// `/scene/audio/list` 单页条数，同时用于判断是否还有下一页。
  static const _pageSize = 30;

  final _scrollController = ScrollController();
  final _songs = <Song>[];

  List<SceneModule> _modules = const [];
  SceneModule? _selectedModule;
  SceneTag? _selectedTag;

  bool _modulesLoading = true;
  bool _isRefreshing = false;
  String? _modulesError;

  bool _songsLoading = false;
  bool _loadingMore = false;
  bool _hasMore = true;
  String? _songsError;
  String? _loadMoreError;

  /// 已加载到的页号，只在成功响应里推进。
  int _page = 1;

  /// 歌曲请求代次：切换模块 / 标签 / 下拉刷新时递增，迟到的旧响应直接丢弃。
  int _songsSerial = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_maybeLoadMore);
    unawaited(_loadModules());
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_maybeLoadMore)
      ..dispose();
    super.dispose();
  }

  /// 拉取场景模块列表。
  ///
  /// [silent] 为 true 且已有模块时保留现有列表：刷新失败只提示，不清空。
  /// [keepSelection] 为 true 时保留当前模块与标签，由调用方（下拉刷新）决定
  /// 是否重拉歌曲，避免重复请求。
  Future<void> _loadModules({
    bool silent = false,
    bool keepSelection = false,
  }) async {
    final keepVisible = silent && _modules.isNotEmpty;
    if (!keepVisible) {
      setState(() {
        _modulesLoading = true;
        _modulesError = null;
      });
    }
    try {
      final modules = await widget.api.sceneModules();
      if (!mounted) return;
      if (modules.isEmpty && keepVisible) {
        Toast.error('场景列表刷新失败，已保留当前内容');
        return;
      }
      if (modules.isEmpty) {
        setState(() {
          _modules = const [];
          _modulesLoading = false;
          _modulesError = null;
          _selectedModule = null;
          _selectedTag = null;
          _songs.clear();
          _songsLoading = false;
          _songsError = null;
          _loadMoreError = null;
          _loadingMore = false;
          _hasMore = false;
        });
        return;
      }
      if (keepSelection) {
        final previousModuleId = _selectedModule?.id;
        final previousTagId = _selectedTag?.tagId;
        final module = modules.firstWhere(
          (item) => item.id == previousModuleId,
          orElse: () => modules.first,
        );
        final tag = module.tags.firstWhere(
          (item) => item.tagId == previousTagId,
          orElse: () => module.tags.first,
        );
        setState(() {
          _modules = modules;
          _modulesLoading = false;
          _modulesError = null;
          _selectedModule = module;
          _selectedTag = tag;
        });
        return;
      }
      setState(() {
        _modules = modules;
        _modulesLoading = false;
        _modulesError = null;
      });
      final preferredId = widget.initialModuleId;
      final module = modules.firstWhere(
        (item) => item.id == preferredId,
        orElse: () => modules.first,
      );
      _selectModule(module);
    } catch (error) {
      if (!mounted) return;
      if (keepVisible) {
        Toast.error('场景列表刷新失败，已保留当前内容');
        return;
      }
      setState(() {
        _modulesLoading = false;
        _modulesError = _describeError(error);
      });
    }
  }

  /// 切换模块：自动选中它的第一个标签并重新加载歌曲。
  void _selectModule(SceneModule module) {
    if (module.id == _selectedModule?.id && _selectedTag != null) return;
    setState(() {
      _selectedModule = module;
      _selectedTag = module.tags.isEmpty ? null : module.tags.first;
    });
    _scrollToTop();
    unawaited(_reloadSongs());
  }

  void _selectTag(SceneTag tag) {
    if (tag.tagId == _selectedTag?.tagId) return;
    setState(() => _selectedTag = tag);
    _scrollToTop();
    unawaited(_reloadSongs());
  }

  void _scrollToTop() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  /// 重新拉取当前模块 + 标签的第 1 页。
  ///
  /// [silent] 为 true 且已有歌曲时保留现有列表：刷新失败只提示，不清空。
  Future<void> _reloadSongs({bool silent = false}) async {
    final module = _selectedModule;
    final tag = _selectedTag;
    if (module == null || tag == null) return;
    final serial = ++_songsSerial;
    final keepVisible = silent && _songs.isNotEmpty;
    setState(() {
      // 在途翻页随代次一起作废，避免旧响应回写或页码被推进。
      _loadingMore = false;
      _loadMoreError = null;
      _songsLoading = true;
      if (!keepVisible) {
        _songs.clear();
        _songsError = null;
      }
    });
    try {
      final songs = await widget.api.sceneSongs(
        moduleId: module.id,
        tagId: tag.tagId,
        page: 1,
        pageSize: _pageSize,
      );
      if (!mounted || serial != _songsSerial) return;
      setState(() {
        _songs
          ..clear()
          ..addAll(songs);
        _songsLoading = false;
        _songsError = null;
        _page = 1;
        _hasMore = songs.length >= _pageSize;
      });
    } catch (error) {
      if (!mounted || serial != _songsSerial) return;
      if (keepVisible) {
        setState(() => _songsLoading = false);
        Toast.error('场景歌曲刷新失败，已保留当前列表');
        return;
      }
      setState(() {
        _songsLoading = false;
        _songsError = _describeError(error);
      });
    }
  }

  /// 滚动接近底部时续页，距底 400px 触发。
  void _maybeLoadMore() {
    if (!_scrollController.hasClients) return;
    if (_loadingMore || _songsLoading || !_hasMore) return;
    // 翻页失败后不再自动重试，等用户点底部提示重试。
    if (_loadMoreError != null) return;
    if (_scrollController.position.extentAfter > 400) return;
    unawaited(_loadMore());
  }

  Future<void> _loadMore() async {
    final module = _selectedModule;
    final tag = _selectedTag;
    if (module == null || tag == null) return;
    if (_loadingMore || _songsLoading || !_hasMore) return;
    final serial = _songsSerial;
    final nextPage = _page + 1;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final songs = await widget.api.sceneSongs(
        moduleId: module.id,
        tagId: tag.tagId,
        page: nextPage,
        pageSize: _pageSize,
      );
      if (!mounted || serial != _songsSerial) return;
      setState(() {
        _songs.addAll(songs);
        _page = nextPage;
        _hasMore = songs.length >= _pageSize;
        _loadingMore = false;
      });
    } catch (error) {
      if (!mounted || serial != _songsSerial) return;
      setState(() {
        _loadingMore = false;
        _loadMoreError = _describeError(error);
      });
    }
  }

  /// 下拉刷新：静默刷新模块，再重拉当前标签的第 1 页，避免整页闪白。
  Future<void> _reloadAll() async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    try {
      await _loadModules(silent: _modules.isNotEmpty, keepSelection: true);
      if (_selectedTag != null) {
        await _reloadSongs(silent: _songs.isNotEmpty);
      }
    } finally {
      if (mounted) {
        setState(() => _isRefreshing = false);
      }
    }
  }

  void _playAll() {
    if (_songs.isEmpty) return;
    _play(_songs.first);
  }

  void _play(Song song) {
    widget.player.playSong(song, queue: List<Song>.of(_songs));
  }

  Future<void> _addSongToPlaylist(Song song) async {
    await showAddToPlaylistSheet(
      context: context,
      auth: widget.auth,
      song: song,
    );
  }

  void _openArtist(Song song) {
    if (song.source != SongSource.kugou) {
      Toast.info(
        song.source == SongSource.local ? '本地歌曲暂不支持查看歌手' : '其他平台歌曲暂不支持查看歌手',
      );
      return;
    }
    final artist = song.artists.firstWhere(
      (item) => item.name.isNotEmpty,
      orElse: () => const ArtistRef(id: '', name: ''),
    );
    if (artist.name.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ArtistDetailPage(
          api: widget.api,
          auth: widget.auth,
          artist: artist,
          player: widget.player,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return StatusBarOverlay(
      brightness: Theme.of(context).brightness,
      child: LiquidGlassBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            centerTitle: false,
            title: const Text('场景音乐'),
            actions: [
              IconButton(
                tooltip: '刷新',
                onPressed: (_modulesLoading || _isRefreshing)
                    ? null
                    : _reloadAll,
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          body: AdaptiveContentPadding(
            child: Stack(
              children: [
                Positioned.fill(child: _buildBody(context)),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: bottomInset + AppLayout.miniPlayerGap,
                  child: MiniPlayer(player: widget.player, auth: widget.auth),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_modules.isEmpty) {
      if (_modulesLoading) {
        return const Center(
          child: SizedBox.square(
            dimension: 24,
            child: CircularProgressIndicator(strokeWidth: 2.4),
          ),
        );
      }
      if (_modulesError case final message?) {
        return AppErrorView(
          title: '场景音乐加载失败',
          message: message,
          onRetry: () => unawaited(_loadModules()),
        );
      }
      return const AppEmptyState(
        icon: Icons.explore_off_rounded,
        title: '暂时没有场景音乐',
        subtitle: '稍后再来看看',
      );
    }

    final module = _selectedModule;
    final tag = _selectedTag;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ModuleSelector(
          modules: _modules,
          selectedId: module?.id,
          onSelected: _selectModule,
        ),
        if (module != null && module.tags.isNotEmpty)
          _TagSelector(
            key: ValueKey(module.id),
            tags: module.tags,
            selectedId: tag?.tagId,
            onSelected: _selectTag,
          ),
        Expanded(child: _buildSongs(context)),
      ],
    );
  }

  Widget _buildSongs(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    // 迷你播放器悬浮在底部，预留它自身高度与下方间距，避免遮住最后一首。
    final bottomSpace =
        bottomInset + AppLayout.miniPlayerHeight + AppLayout.miniPlayerGap + 14;
    return RefreshIndicator(
      onRefresh: _reloadAll,
      child: CustomScrollView(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(child: _buildActions(context)),
          if (_songsLoading && _songs.isEmpty)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(18, 40, 18, 0),
                child: Center(
                  child: SizedBox.square(
                    dimension: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.4),
                  ),
                ),
              ),
            )
          else if (_songsError case final message? when _songs.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Padding(
                padding: EdgeInsets.only(bottom: bottomSpace),
                child: AppErrorView(
                  title: '场景歌曲加载失败',
                  message: message,
                  onRetry: () => unawaited(_reloadSongs()),
                ),
              ),
            )
          else if (_songs.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Padding(
                padding: EdgeInsets.only(bottom: bottomSpace),
                child: const AppEmptyState(
                  icon: Icons.music_off_rounded,
                  title: '这个场景暂时没有歌曲',
                  subtitle: '换个场景或标签试试',
                ),
              ),
            )
          else ...[
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              sliver: SliverList.separated(
                itemCount: _songs.length,
                separatorBuilder: (_, _) => const SizedBox(height: 4),
                itemBuilder: (context, index) {
                  final song = _songs[index];
                  return _SceneSongRow(
                    song: song,
                    player: widget.player,
                    auth: widget.auth,
                    api: widget.api,
                    onTap: () => _play(song),
                    onAddToPlaylist: () => _addSongToPlaylist(song),
                    onViewArtist: () => _openArtist(song),
                  );
                },
              ),
            ),
            SliverToBoxAdapter(
              child: _LoadMoreFooter(
                hasMore: _hasMore,
                loading: _loadingMore,
                errorMessage: _loadMoreError,
                bottomPadding: bottomSpace,
                onRetry: () => unawaited(_loadMore()),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActions(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
      child: AppSectionHeader(
        title: _selectedTag?.name ?? _selectedModule?.label ?? '场景音乐',
        subtitle: _countText,
        action: FilledButton.icon(
          onPressed: _songs.isEmpty ? null : _playAll,
          icon: const Icon(Icons.play_arrow_rounded),
          label: const Text('播放全部'),
        ),
      ),
    );
  }

  String get _countText {
    if (_songsLoading && _songs.isEmpty) return '加载中…';
    if (_songs.isEmpty) return '暂无歌曲';
    return _hasMore ? '已加载 ${_songs.length} 首歌曲' : '${_songs.length} 首歌曲';
  }
}

/// 顶部可横向滑动的场景模块选择条。
class _ModuleSelector extends StatefulWidget {
  const _ModuleSelector({
    required this.modules,
    required this.selectedId,
    required this.onSelected,
  });

  final List<SceneModule> modules;
  final String? selectedId;
  final ValueChanged<SceneModule> onSelected;

  @override
  State<_ModuleSelector> createState() => _ModuleSelectorState();
}

class _ModuleSelectorState extends State<_ModuleSelector> {
  /// 每项宽度 152 + 间距 8，用于把选中项滚进可视区。
  static const _itemExtent = 160.0;

  final _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _ModuleSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedId != widget.selectedId) {
      _revealSelected();
    }
  }

  /// 选中项滚动到可视区中段，避免它在屏幕外时看不到当前选中的是哪个。
  void _revealSelected() {
    final index = widget.modules.indexWhere(
      (module) => module.id == widget.selectedId,
    );
    if (index < 0 || !_controller.hasClients) return;
    final position = _controller.position;
    final target = (index * _itemExtent - position.viewportDimension / 2 + 76)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    _controller.animateTo(
      target,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 68,
      child: ListView.separated(
        controller: _controller,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 8),
        itemCount: widget.modules.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final module = widget.modules[index];
          return _ModuleChip(
            module: module,
            selected: module.id == widget.selectedId,
            onTap: () => widget.onSelected(module),
          );
        },
      ),
    );
  }
}

class _ModuleChip extends StatelessWidget {
  const _ModuleChip({
    required this.module,
    required this.selected,
    required this.onTap,
  });

  final SceneModule module;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    // 模块主色只在合法 #RRGGBB 时点缀选中态，否则沿用主题色。
    final accent =
        _parseHexColor(module.backgroundColor) ?? colorScheme.primary;
    // 模块名与展示名不同才补一行次级小字，避免重复。
    final label = module.label;
    final title = module.title;
    final secondary = title == null || title.isEmpty || title == label
        ? null
        : title;
    return SizedBox(
      width: 152,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.lg),
          child: AnimatedContainer(
            duration: AppMotion.fast,
            curve: AppMotion.ease,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: selected
                  ? accent.withValues(alpha: .12)
                  : colorScheme.surface,
              borderRadius: BorderRadius.circular(AppRadius.lg),
              border: Border.all(
                color: selected
                    ? accent.withValues(alpha: .55)
                    : colorScheme.outlineVariant,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: selected
                        ? colorScheme.onSurface
                        : colorScheme.onSurfaceVariant,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
                if (secondary != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    secondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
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

/// 当前模块的细分标签条。
class _TagSelector extends StatelessWidget {
  const _TagSelector({
    super.key,
    required this.tags,
    required this.selectedId,
    required this.onSelected,
  });

  final List<SceneTag> tags;
  final String? selectedId;
  final ValueChanged<SceneTag> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 52,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(18, 6, 18, 8),
        itemCount: tags.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final tag = tags[index];
          return Center(
            child: _TagChip(
              tag: tag,
              selected: tag.tagId == selectedId,
              onTap: () => onSelected(tag),
            ),
          );
        },
      ),
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({
    required this.tag,
    required this.selected,
    required this.onTap,
  });

  final SceneTag tag;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 200),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          child: AnimatedContainer(
            duration: AppMotion.fast,
            curve: AppMotion.ease,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color: selected
                  ? colorScheme.primary.withValues(alpha: .10)
                  : colorScheme.surface,
              borderRadius: BorderRadius.circular(AppRadius.pill),
              border: Border.all(
                color: selected
                    ? colorScheme.primary.withValues(alpha: .55)
                    : colorScheme.outlineVariant,
              ),
            ),
            child: Text(
              tag.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: selected
                    ? colorScheme.onSurface
                    : colorScheme.onSurfaceVariant,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 翻页底部状态：加载中 / 失败重试 / 是否还有更多。
class _LoadMoreFooter extends StatelessWidget {
  const _LoadMoreFooter({
    required this.hasMore,
    required this.loading,
    required this.errorMessage,
    required this.bottomPadding,
    required this.onRetry,
  });

  final bool hasMore;
  final bool loading;
  final String? errorMessage;
  final double bottomPadding;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (errorMessage != null) {
      return Padding(
        padding: EdgeInsets.fromLTRB(18, 6, 18, bottomPadding),
        child: Center(
          child: TextButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('加载失败，点击重试'),
          ),
        ),
      );
    }

    if (loading) {
      return Padding(
        padding: EdgeInsets.fromLTRB(18, 10, 18, bottomPadding),
        child: const Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2.4),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(18, 6, 18, bottomPadding),
      child: Center(
        child: Text(
          hasMore ? '继续下滑加载更多' : '已加载全部',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

/// 场景歌曲行，样式与排行榜 / 相似歌曲保持一致。
class _SceneSongRow extends StatelessWidget {
  const _SceneSongRow({
    required this.song,
    required this.player,
    required this.auth,
    required this.api,
    required this.onTap,
    required this.onAddToPlaylist,
    required this.onViewArtist,
  });

  final Song song;
  final PlayerController player;
  final AuthController auth;
  final MusicApi api;
  final VoidCallback onTap;
  final VoidCallback onAddToPlaylist;
  final VoidCallback onViewArtist;

  List<SongSheetAction> _buildActions(BuildContext context) {
    final downloads = player.downloadController;
    return [
      SongSheetAction(
        icon: Icons.queue_music_rounded,
        title: '下一首播放',
        onTap: () => addSongToQueueWithFeedback(
          context: context,
          player: player,
          song: song,
        ),
      ),
      SongSheetAction(
        icon: Icons.playlist_add_rounded,
        title: '添加到歌单',
        onTap: onAddToPlaylist,
      ),
      SongSheetAction(
        icon: Icons.person_rounded,
        title: '查看歌手',
        onTap: onViewArtist,
      ),
      SongSheetAction(
        icon: Icons.info_outline_rounded,
        title: '详细信息',
        subtitle: '专辑、发行日期、时长、音源',
        onTap: () => openSongDetailPage(
          context,
          song,
          api: api,
          auth: auth,
          player: player,
        ),
      ),
      if (downloads != null)
        SongSheetAction(
          icon: downloads.isDownloaded(song)
              ? Icons.download_done_rounded
              : Icons.download_rounded,
          title: downloads.isDownloaded(song) ? '已下载' : '下载',
          onTap: () => downloads.download(song, player.downloadQuality),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    // 歌曲行随 player 重建，排除语义树避免 Windows AXTree 竞态崩溃。
    final artwork = SongArtwork(song: song, size: 50, borderRadius: 9);
    return ExcludeSemantics(
      child: ListenableSelector<({bool active, bool playing})>(
        listenable: player.playbackTrackNotifier,
        selector: () {
          final active =
              player.currentSong?.matchesPlaybackTrack(song) ?? false;
          return (active: active, playing: active && player.isPlaying);
        },
        child: artwork,
        builder: (context, trackState, cachedArtwork) {
          final active = trackState.active;
          final activeColor = colorScheme.primary;
          return InkWell(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            onTap: onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
              decoration: BoxDecoration(
                color: active
                    ? activeColor.withValues(alpha: .09)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(AppRadius.lg),
              ),
              child: Row(
                children: [
                  SizedBox.square(
                    dimension: 50,
                    child: Stack(
                      children: [
                        cachedArtwork!,
                        if (active)
                          Positioned(
                            right: 4,
                            bottom: 4,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: colorScheme.surface.withValues(
                                  alpha: .9,
                                ),
                                borderRadius: BorderRadius.circular(
                                  AppRadius.sm,
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(3),
                                child: NowPlayingBadge(
                                  active: active,
                                  playing: trackState.playing,
                                  color: activeColor,
                                  size: 14,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          song.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(
                                color: active ? activeColor : null,
                                fontWeight: FontWeight.w800,
                              ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          song.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: active
                                    ? activeColor.withValues(alpha: .72)
                                    : colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    formatDuration(song.duration),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: active
                          ? activeColor.withValues(alpha: .72)
                          : colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  FavoriteIconButton(
                    song: song,
                    auth: auth,
                    size: 38,
                    iconSize: 19,
                  ),
                  IconButton(
                    tooltip: '更多',
                    onPressed: () => showSongActionSheet(
                      context: context,
                      song: song,
                      actions: _buildActions(context),
                    ),
                    icon: const Icon(Icons.more_horiz_rounded),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 接口给出的模块主色，只接受 `#RRGGBB`（`#` 可省略），其余视为无主色。
Color? _parseHexColor(String? value) {
  if (value == null) return null;
  final hex = value.trim().replaceFirst('#', '');
  if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(hex)) return null;
  return Color(0xFF000000 | int.parse(hex, radix: 16));
}

/// 把网络异常转成可展示的中文提示。
String _describeError(Object error) => switch (error) {
  http.ClientException() => '无法连接，请检查网络',
  TimeoutException() => '请求超时，请检查网络后重试',
  ApiException(statusCode: 401 || 403) => '场景音乐请求被拒绝',
  ApiException(:final message) => message,
  _ => '场景音乐暂时不可用',
};
