import 'dart:async';
import 'dart:math' as math;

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
import '../widgets/artwork.dart';
import '../widgets/mini_player.dart';
import '../widgets/toast.dart';
import 'playlist_detail_page.dart';

/// 歌单广场：按场景 / 主题 / 语种 / 风格 / 心情 / 年代浏览歌单。
///
/// 数据来自两个匿名接口：
/// - `/playlist/tags`：一级大类与其子标签；
/// - `/top/playlist?category_id=<子标签 id>`：该标签下的歌单，按页返回。
///
/// 接口不返回 `has_next`，所以用「本页返回条数是否满 [_pageSize]」判断末页。
class PlaylistPlazaPage extends StatefulWidget {
  const PlaylistPlazaPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;

  @override
  State<PlaylistPlazaPage> createState() => _PlaylistPlazaPageState();
}

class _PlaylistPlazaPageState extends State<PlaylistPlazaPage> {
  /// 每页条数：`/top/playlist` 每页约 30 条。
  static const _pageSize = 30;

  /// 距底部多少像素开始预加载下一页。
  static const _loadMoreThreshold = 400.0;

  final _scrollController = ScrollController();

  /// 本次页面生命周期内已加载的分页缓存（切换标签再切回时直接显示）。
  final _cache = <String, _TagCache>{};

  List<PlaylistTagCategory> _categories = const [];
  PlaylistTagCategory? _selectedCategory;
  PlaylistTagItem? _selectedTag;
  List<PlaylistSummary> _playlists = const [];

  var _tagsLoading = true;
  String? _tagsError;

  var _isFirstPageLoading = false;
  String? _listError;
  var _isLoadingMore = false;
  String? _loadMoreError;
  var _nextPage = 1;
  var _hasMore = false;

  /// 当前展示标签的请求代次：切换标签或刷新后丢弃过期响应。
  var _generation = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_maybeLoadMore);
    unawaited(_loadTags());
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_maybeLoadMore)
      ..dispose();
    super.dispose();
  }

  /// 拉取分类与子标签，成功后默认选中第一个大类与其第一个子标签。
  Future<void> _loadTags() async {
    setState(() {
      _tagsLoading = true;
      _tagsError = null;
    });
    try {
      final categories = await widget.api.playlistTags();
      if (!mounted) return;
      // 没有子标签的大类无法加载歌单，直接过滤掉。
      final usable = categories
          .where((category) => category.children.isNotEmpty)
          .toList(growable: false);
      setState(() {
        _categories = usable;
        _tagsLoading = false;
        _selectedCategory = null;
        _selectedTag = null;
      });
      if (usable.isEmpty) return;
      _selectCategory(usable.first);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _tagsLoading = false;
        _tagsError = _describeError(error);
      });
    }
  }

  void _selectCategory(PlaylistTagCategory category) {
    if (_selectedCategory?.id == category.id) return;
    setState(() {
      _selectedCategory = category;
      _selectedTag = null;
    });
    if (category.children.isEmpty) return;
    _selectTag(category.children.first);
  }

  void _selectTag(PlaylistTagItem tag) {
    if (_selectedTag?.id == tag.id) return;
    _generation++;
    final cached = _cache[tag.id];
    setState(() {
      _selectedTag = tag;
      _isFirstPageLoading = cached == null;
      _isLoadingMore = false;
      _listError = null;
      _loadMoreError = null;
      _playlists = cached?.playlists ?? const [];
      _nextPage = cached?.nextPage ?? 1;
      _hasMore = cached?.hasMore ?? false;
    });
    _jumpToTop();
    if (cached == null) unawaited(_loadFirstPage(tag));
  }

  Future<void> _loadFirstPage(PlaylistTagItem tag) async {
    final serial = _generation;
    try {
      final page = await widget.api.recommendedPlaylists(
        categoryId: _categoryIdOf(tag),
        page: 1,
      );
      if (!mounted || serial != _generation) return;
      final hasMore = page.length >= _pageSize;
      _cache[tag.id] = _TagCache(
        playlists: page,
        nextPage: 2,
        hasMore: hasMore,
      );
      setState(() {
        _playlists = page;
        _nextPage = 2;
        _hasMore = hasMore;
        _isFirstPageLoading = false;
        _listError = null;
        _loadMoreError = null;
      });
    } catch (error) {
      if (!mounted || serial != _generation) return;
      setState(() {
        _isFirstPageLoading = false;
        _listError = _describeError(error);
      });
    }
  }

  /// 首屏错误态的「重试」：回到加载中再请求当前标签第 1 页。
  Future<void> _retryCurrentTag() async {
    final tag = _selectedTag;
    if (tag == null) return;
    setState(() {
      _isFirstPageLoading = true;
      _listError = null;
      _loadMoreError = null;
      _isLoadingMore = false;
    });
    await _loadFirstPage(tag);
  }

  /// 下拉刷新：重新拉取当前标签第 1 页，失败时保留已有歌单。
  Future<void> _refresh() async {
    final tag = _selectedTag;
    if (tag == null) {
      await _loadTags();
      return;
    }
    final serial = ++_generation;
    setState(() {
      _isLoadingMore = false;
      _loadMoreError = null;
    });
    try {
      final page = await widget.api.recommendedPlaylists(
        categoryId: _categoryIdOf(tag),
        page: 1,
      );
      if (!mounted || serial != _generation) return;
      final hasMore = page.length >= _pageSize;
      _cache[tag.id] = _TagCache(
        playlists: page,
        nextPage: 2,
        hasMore: hasMore,
      );
      setState(() {
        _playlists = page;
        _nextPage = 2;
        _hasMore = hasMore;
        _isFirstPageLoading = false;
        _listError = null;
      });
    } catch (error) {
      if (!mounted || serial != _generation) return;
      if (_playlists.isNotEmpty) {
        setState(() => _isFirstPageLoading = false);
        Toast.error('刷新失败，已保留当前歌单');
        return;
      }
      setState(() {
        _isFirstPageLoading = false;
        _listError = _describeError(error);
      });
    }
  }

  void _maybeLoadMore() {
    if (!_scrollController.hasClients) return;
    if (!_hasMore ||
        _isLoadingMore ||
        _isFirstPageLoading ||
        _listError != null ||
        _loadMoreError != null) {
      return;
    }
    final position = _scrollController.position;
    if (position.hasContentDimensions &&
        position.extentAfter < _loadMoreThreshold) {
      unawaited(_loadMore());
    }
  }

  Future<void> _loadMore() async {
    final tag = _selectedTag;
    if (tag == null || _isLoadingMore || _isFirstPageLoading || !_hasMore) {
      return;
    }
    final serial = _generation;
    setState(() {
      _isLoadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await widget.api.recommendedPlaylists(
        categoryId: _categoryIdOf(tag),
        page: _nextPage,
      );
      if (!mounted || serial != _generation) return;
      final seenIds = {for (final playlist in _playlists) playlist.id};
      final merged = [
        ..._playlists,
        ...page.where((playlist) => seenIds.add(playlist.id)),
      ];
      final hasMore = page.length >= _pageSize;
      final nextPage = _nextPage + 1;
      _cache[tag.id] = _TagCache(
        playlists: merged,
        nextPage: nextPage,
        hasMore: hasMore,
      );
      setState(() {
        _playlists = merged;
        _nextPage = nextPage;
        _hasMore = hasMore;
        _isLoadingMore = false;
      });
    } catch (error) {
      if (!mounted || serial != _generation) return;
      setState(() {
        _isLoadingMore = false;
        _loadMoreError = _describeError(error);
      });
    }
  }

  int _categoryIdOf(PlaylistTagItem tag) => int.tryParse(tag.id) ?? 0;

  void _jumpToTop() {
    if (!_scrollController.hasClients) return;
    _scrollController.jumpTo(0);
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

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      appBar: AppBar(centerTitle: false, title: const Text('歌单广场')),
      body: Stack(
        children: [
          Positioned.fill(
            child: AdaptiveContentPadding(
              child: RefreshIndicator(
                onRefresh: _refresh,
                child: CustomScrollView(
                  controller: _scrollController,
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: _buildSlivers(context),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: bottomInset + AppLayout.miniPlayerGap,
            child: MiniPlayer(player: widget.player, auth: widget.auth),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildSlivers(BuildContext context) {
    if (_categories.isEmpty) {
      return [_buildTagsFallback()];
    }

    final category = _selectedCategory ?? _categories.first;
    final tags = category.children;
    final slivers = <Widget>[
      SliverToBoxAdapter(
        child: _CategorySelector(
          categories: _categories,
          selectedId: category.id,
          onSelected: _selectCategory,
        ),
      ),
      if (tags.isNotEmpty)
        SliverToBoxAdapter(
          child: _TagChipBar(
            tags: tags,
            selectedId: _selectedTag?.id,
            onSelected: _selectTag,
          ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
          child: AppSectionHeader(title: '推荐歌单', subtitle: _sectionSubtitle()),
        ),
      ),
    ];

    if (_isFirstPageLoading && _playlists.isEmpty) {
      slivers.add(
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
        ),
      );
    } else if (_listError != null && _playlists.isEmpty) {
      slivers.add(
        SliverFillRemaining(
          hasScrollBody: false,
          child: AppErrorView(
            title: '歌单加载失败',
            message: _listError!,
            onRetry: () => unawaited(_retryCurrentTag()),
          ),
        ),
      );
    } else if (_playlists.isEmpty) {
      slivers.add(
        const SliverFillRemaining(
          hasScrollBody: false,
          child: AppEmptyState(
            icon: Icons.queue_music_outlined,
            title: '这个分类暂时没有歌单',
            subtitle: '换一个分类看看吧',
          ),
        ),
      );
    } else {
      slivers
        ..add(_buildGrid(context))
        ..add(SliverToBoxAdapter(child: _buildFooter(context)));
    }
    return slivers;
  }

  /// 分类列表尚未就绪时的骨架：加载中 / 可重试错误 / 空分类。
  Widget _buildTagsFallback() {
    if (_tagsLoading) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(18, 60, 18, 0),
          child: Center(
            child: SizedBox.square(
              dimension: 24,
              child: CircularProgressIndicator(strokeWidth: 2.4),
            ),
          ),
        ),
      );
    }
    if (_tagsError case final message?) {
      return SliverFillRemaining(
        hasScrollBody: false,
        child: AppErrorView(
          title: '歌单分类加载失败',
          message: message,
          onRetry: () => unawaited(_loadTags()),
        ),
      );
    }
    return const SliverFillRemaining(
      hasScrollBody: false,
      child: AppEmptyState(
        icon: Icons.category_outlined,
        title: '暂时没有可用的歌单分类',
        subtitle: '稍后再来看看吧',
      ),
    );
  }

  String? _sectionSubtitle() {
    final parts = <String>[
      if (_isFirstPageLoading && _playlists.isEmpty)
        '加载中…'
      else if (_selectedTag case final tag?)
        tag.name,
      if (_playlists.isNotEmpty) '${_playlists.length} 个歌单',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  Widget _buildGrid(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final columns = AdaptiveLayout.gridColumnsFor(context, minItemWidth: 170);
    final horizontalPadding = AdaptiveLayout.isTablet(context) ? 24.0 : 18.0;
    const crossSpacing = 14.0;
    final itemWidth = math.max(
      1.0,
      (size.width - horizontalPadding * 2 - crossSpacing * (columns - 1)) /
          columns,
    );
    final textScaler = MediaQuery.textScalerOf(context);
    // 封面 + 2 行标题 + 1 行副行；多留余量，放大字体时不挤压封面。
    final textHeight =
        8 +
        textScaler.scale(15) * 1.35 * 2 +
        2 +
        textScaler.scale(12) * 1.4 +
        4;

    return SliverPadding(
      padding: EdgeInsets.fromLTRB(horizontalPadding, 0, horizontalPadding, 0),
      sliver: SliverGrid.builder(
        itemCount: _playlists.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: crossSpacing,
          mainAxisSpacing: 16,
          mainAxisExtent: itemWidth + textHeight,
        ),
        itemBuilder: (context, index) {
          final playlist = _playlists[index];
          return _PlaylistCard(
            playlist: playlist,
            onTap: () => _openPlaylist(playlist),
          );
        },
      ),
    );
  }

  Widget _buildFooter(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    // 底部为悬浮迷你播放器留出空间，最后一屏歌单不会被遮挡。
    final bottomSpace =
        bottomInset +
        AppLayout.miniPlayerHeight +
        AppLayout.miniPlayerGap +
        AppSpacing.xl;
    final colorScheme = Theme.of(context).colorScheme;

    if (_isLoadingMore) {
      return Padding(
        padding: EdgeInsets.fromLTRB(18, 14, 18, bottomSpace),
        child: const Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2.4),
          ),
        ),
      );
    }
    if (_loadMoreError != null) {
      return Padding(
        padding: EdgeInsets.fromLTRB(18, 6, 18, bottomSpace),
        child: Center(
          child: TextButton.icon(
            onPressed: () => unawaited(_loadMore()),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('加载失败，点击重试'),
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(18, 14, 18, bottomSpace),
      child: Center(
        child: Text(
          _hasMore ? '继续下滑加载更多' : '已加载全部',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

/// 单个标签已加载的分页结果。
class _TagCache {
  const _TagCache({
    required this.playlists,
    required this.nextPage,
    required this.hasMore,
  });

  final List<PlaylistSummary> playlists;
  final int nextPage;
  final bool hasMore;
}

/// 一级分类（场景 / 主题 / 语种 …）：横向滚动的分段控件。
class _CategorySelector extends StatelessWidget {
  const _CategorySelector({
    required this.categories,
    required this.selectedId,
    required this.onSelected,
  });

  final List<PlaylistTagCategory> categories;
  final String? selectedId;
  final ValueChanged<PlaylistTagCategory> onSelected;

  @override
  Widget build(BuildContext context) {
    // 放进横向滚动：360dp 窄屏下 6 个分类不会被挤压或溢出。
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
      child: AppSegmentedControl<PlaylistTagCategory>(
        values: categories,
        selected: categories.firstWhere(
          (category) => category.id == selectedId,
          orElse: () => categories.first,
        ),
        labelBuilder: (category) => category.name,
        onSelected: onSelected,
        expanded: false,
      ),
    );
  }
}

/// 二级子标签：横向滚动的胶囊 chips。
class _TagChipBar extends StatelessWidget {
  const _TagChipBar({
    required this.tags,
    required this.selectedId,
    required this.onSelected,
  });

  final List<PlaylistTagItem> tags;
  final String? selectedId;
  final ValueChanged<PlaylistTagItem> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 52,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
        itemCount: tags.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final tag = tags[index];
          return Center(
            child: _TagChip(
              tag: tag,
              selected: tag.id == selectedId,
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

  final PlaylistTagItem tag;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: AnimatedContainer(
          duration: AppMotion.fast,
          curve: AppMotion.ease,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: selected
                ? colorScheme.primary.withValues(alpha: .12)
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
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

/// 歌单卡片：封面 + 标题（最多 2 行）+ 创建者 / 歌曲数 / 播放量。
class _PlaylistCard extends StatelessWidget {
  const _PlaylistCard({required this.playlist, required this.onTap});

  final PlaylistSummary playlist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final meta = _playlistMetaText(playlist);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Artwork(
              url: playlist.coverUrl,
              size: double.infinity,
              borderRadius: AppRadius.md,
              icon: Icons.queue_music_rounded,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            playlist.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              meta,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 歌单卡片的副行：创建者、歌曲数、播放量按顺序拼接，缺失项省略。
String _playlistMetaText(PlaylistSummary playlist) {
  final creator = playlist.creatorName ?? playlist.subtitle;
  return [
    if (creator != null && creator.isNotEmpty) creator,
    if ((playlist.songCount ?? 0) > 0) '${playlist.songCount} 首歌曲',
    if ((playlist.playCount ?? 0) > 0) _playCountText(playlist.playCount!),
  ].join(' · ');
}

String _playCountText(int value) {
  if (value >= 10000) {
    return '${(value / 10000).toStringAsFixed(1)} 万次播放';
  }
  return '$value 次播放';
}

String _describeError(Object error) => switch (error) {
  http.ClientException() => '无法连接，请检查网络',
  TimeoutException() => '请求超时，请检查网络后重试',
  ApiException(statusCode: 401 || 403) => '请求被拒绝，请稍后重试',
  ApiException(statusCode: null, :final message) => message,
  _ => '歌单服务暂时不可用',
};
