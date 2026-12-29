import 'package:flutter/material.dart';
import '../widgets/liquid_glass_ui.dart';
import '../widgets/app_section.dart';
import '../design_tokens.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../widgets/artist_album_card.dart';
import '../widgets/artwork.dart';
import '../widgets/expandable_intro.dart';
import '../widgets/favorite_button.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/marquee_text.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/state_selector.dart';
import '../adaptive_layout.dart';
import 'artist_albums_page.dart';
import 'playlist_detail_page.dart';

class ArtistDetailPage extends StatefulWidget {
  const ArtistDetailPage({
    super.key,
    required this.api,
    required this.auth,
    required this.artist,
    required this.player,
  });

  final MusicApi api;
  final AuthController auth;
  final ArtistRef artist;
  final PlayerController player;

  /// 按歌手名解析酷狗歌手 ID：优先 `/search/author` 精确匹配（忽略首尾空白与大小写），
  /// 其次取热度最高候选，最后兜底 `/search` 歌曲搜索。
  static Future<String> resolveArtistId(MusicApi api, String rawName) async {
    final trimmed = rawName.trim();
    if (trimmed.isEmpty) return '';
    final targetName = trimmed.toLowerCase();

    try {
      final authors = await api.searchAuthors(trimmed);
      if (authors.isNotEmpty) {
        SearchArtistItem? exactBest;
        SearchArtistItem? highestHeat;
        for (final author in authors) {
          if (author.id.isEmpty) continue;
          if (author.name.trim().toLowerCase() == targetName) {
            if (exactBest == null ||
                (author.heat ?? -1) > (exactBest.heat ?? -1)) {
              exactBest = author;
            }
          }
          if (highestHeat == null ||
              (author.heat ?? -1) > (highestHeat.heat ?? -1)) {
            highestHeat = author;
          }
        }
        if (exactBest != null) return exactBest.id;
        if (highestHeat != null) return highestHeat.id;
      }
    } catch (_) {
      // `/search/author` 不可用时继续尝试歌曲搜索兜底。
    }

    final searchResults = await api.searchSongs(trimmed, pageSize: 10);
    String? substringFallback;
    for (final song in searchResults) {
      for (final a in song.artists) {
        if (a.id.isEmpty) continue;
        final normalized = a.name.trim().toLowerCase();
        if (normalized == targetName) return a.id;
        substringFallback ??= normalized.contains(targetName) ? a.id : null;
      }
    }
    return substringFallback ?? '';
  }

  @override
  State<ArtistDetailPage> createState() => _ArtistDetailPageState();
}

class _ArtistDetailPageState extends State<ArtistDetailPage> {
  static const _pageSize = 30;
  static const _albumPreviewSize = 20;

  final _scrollController = ScrollController();
  final _songs = <Song>[];
  final _albums = <ArtistAlbum>[];
  // 专辑数量分页（issue #188）：首次只取 20 张，超出部分在
  // 「查看全部」页按页加载，避免歌手页首屏被大量专辑拖慢。
  var _hasMoreAlbums = false;

  ArtistDetail? _detail;
  String? _resolvedArtistId;
  var _nextPage = 1;
  var _hasMore = true;
  var _isInitialLoading = true;
  var _isLoadingMore = false;
  String? _errorMessage;
  String? _loadMoreError;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_maybeLoadMore);
    _loadInitial();
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_maybeLoadMore)
      ..dispose();
    super.dispose();
  }

  Future<void> _loadInitial() async {
    setState(() {
      _detail = null;
      _songs.clear();
      _albums.clear();
      _hasMoreAlbums = false;
      _nextPage = 1;
      _hasMore = true;
      _isInitialLoading = true;
      _isLoadingMore = false;
      _errorMessage = null;
      _loadMoreError = null;
    });

    try {
      var artistId = widget.artist.id;

      // If no ID (e.g. from search results), try to find it by name
      if (artistId.isEmpty && widget.artist.name.trim().isNotEmpty) {
        artistId = await ArtistDetailPage.resolveArtistId(
          widget.api,
          widget.artist.name,
        );
      }

      if (artistId.isEmpty) {
        if (!mounted) return;
        setState(() {
          _errorMessage = '未找到该歌手';
          _isInitialLoading = false;
        });
        return;
      }

      _resolvedArtistId = artistId;

      final results = await Future.wait([
        widget.api.artistDetail(artistId),
        widget.api.artistAudiosPage(
          artistId,
          page: 1,
          pageSize: _pageSize,
          sort: 'hot',
        ),
        widget.api.artistAlbumsPage(
          artistId,
          page: 1,
          pageSize: _albumPreviewSize,
        ),
      ]);
      if (!mounted) return;

      final detail = results[0] as ArtistDetail;
      final songPage = results[1] as SongPage;
      final albumPage = results[2] as ArtistAlbumPage;
      setState(() {
        _detail = detail;
        _songs.addAll(songPage.songs);
        _albums.addAll(albumPage.albums);
        // 用接口分页元数据判断是否还有更多专辑：按预览条目数判断会被
        // 脏数据/不足一页的歌手误判，导致「查看全部」按钮消失。
        _hasMoreAlbums = albumPage.hasMore;
        _nextPage = 2;
        _hasMore = songPage.rawItemCount == _pageSize;
        _isInitialLoading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _errorMessage = error.toString();
        _isInitialLoading = false;
      });
    }
  }

  void _maybeLoadMore() {
    if (!_scrollController.hasClients ||
        !_hasMore ||
        _isLoadingMore ||
        _loadMoreError != null) {
      return;
    }

    final position = _scrollController.position;
    if (position.extentAfter < 520) {
      _loadMore();
    }
  }

  Future<void> _loadMore() async {
    if (_isLoadingMore || !_hasMore) return;

    setState(() {
      _isLoadingMore = true;
      _loadMoreError = null;
    });

    try {
      final songPage = await widget.api.artistAudiosPage(
        _resolvedArtistId ?? widget.artist.id,
        page: _nextPage,
        pageSize: _pageSize,
        sort: 'hot',
      );
      if (!mounted) return;

      setState(() {
        _songs.addAll(songPage.songs);
        _nextPage++;
        _hasMore = songPage.rawItemCount == _pageSize;
        _isLoadingMore = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadMoreError = error.toString();
        _isLoadingMore = false;
      });
    }
  }

  void _openAlbum(ArtistAlbum album) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: PlaylistSummary.fromAlbum(
            album,
            artistName: widget.artist.name,
          ),
        ),
      ),
    );
  }

  void _openAllAlbums() {
    final artistId = _resolvedArtistId;
    if (artistId == null || artistId.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ArtistAlbumsPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          artistId: artistId,
          artistName: _detail?.name ?? widget.artist.name,
          initialAlbums: List<ArtistAlbum>.of(_albums),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    // MiniPlayer 高度约 64，距底部 16，合计预留空间防止遮挡最后一首歌
    final miniPlayerSpace = bottomInset + 64 + 16;
    return LiquidGlassBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          foregroundColor: Colors.white,
          elevation: 0,
          scrolledUnderElevation: 0,
          title: const SizedBox.shrink(),
        ),
        body: AdaptiveContentPadding(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(
                child: CustomScrollView(
                  controller: _scrollController,
                  slivers: [
                    SliverToBoxAdapter(
                      child: _ArtistHeader(
                        detail: _detail,
                        fallback: widget.artist,
                      ),
                    ),
                    if (_isInitialLoading)
                      const _ArtistDetailSkeleton()
                    else if (_errorMessage case final message?)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: _ArtistDetailError(
                          message: message,
                          onRetry: _loadInitial,
                        ),
                      )
                    else ...[
                      if (_detail?.introText case final intro?)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: ExpandableIntroCard(
                              title: '歌手介绍',
                              text: intro,
                            ),
                          ),
                        ),
                      if (_albums.isNotEmpty || _hasMoreAlbums)
                        SliverToBoxAdapter(
                          child: _ArtistAlbumSection(
                            albums: _albums,
                            onTap: _openAlbum,
                            onViewAll: _hasMoreAlbums ? _openAllAlbums : null,
                          ),
                        ),
                      SliverToBoxAdapter(
                        child: _SongSectionHeader(
                          count: _songs.length,
                          onPlayAll: _songs.isEmpty
                              ? null
                              : () => widget.player.playSong(
                                  _songs.first,
                                  queue: List<Song>.of(_songs),
                                ),
                        ),
                      ),
                      if (_songs.isEmpty)
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: _EmptyArtistSongs(),
                        )
                      else ...[
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                          sliver: SliverList.separated(
                            itemCount: _songs.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(height: 2),
                            itemBuilder: (context, index) {
                              final song = _songs[index];
                              return _ArtistSongRow(
                                song: song,
                                auth: widget.auth,
                                player: widget.player,
                                onTap: () => widget.player.playSong(
                                  song,
                                  queue: List<Song>.of(_songs),
                                ),
                              );
                            },
                          ),
                        ),
                        SliverToBoxAdapter(
                          child: _ArtistLoadMoreFooter(
                            hasMore: _hasMore,
                            isLoading: _isLoadingMore,
                            errorMessage: _loadMoreError,
                            onRetry: _loadMore,
                          ),
                        ),
                        // 底部留白：播放中时为 MiniPlayer 预留空间，
                        // 防止卡片遮挡导致用户点不到最底部的几首歌。
                        SliverToBoxAdapter(
                          child: ListenableSelector<bool>(
                            listenable: widget.player.playbackTrackNotifier,
                            selector: () => widget.player.currentSong != null,
                            builder: (context, hasSong, _) {
                              return SizedBox(
                                height: hasSong ? miniPlayerSpace : 0,
                              );
                            },
                          ),
                        ),
                      ],
                    ],
                  ],
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: bottomInset + 16,
                child: MiniPlayer(player: widget.player, auth: widget.auth),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ArtistHeader extends StatelessWidget {
  const _ArtistHeader({required this.detail, required this.fallback});

  final ArtistDetail? detail;
  final ArtistRef fallback;

  @override
  Widget build(BuildContext context) {
    final avatar = detail?.avatarUrl ?? fallback.avatarUrl;
    final topPadding = MediaQuery.paddingOf(context).top;

    return ClipRRect(
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
      child: SizedBox(
        height: topPadding + 286,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (avatar == null)
              const _ArtistPosterFallback()
            else
              Image.network(
                avatar,
                fit: BoxFit.cover,
                alignment: Alignment.topCenter,
                cacheWidth: 720,
                cacheHeight: 720,
                errorBuilder: (context, error, stackTrace) =>
                    const _ArtistPosterFallback(),
              ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: .20),
                    Colors.black.withValues(alpha: .06),
                    Colors.black.withValues(alpha: .58),
                  ],
                  stops: const [0, .48, 1],
                ),
              ),
            ),
            Positioned(
              left: 22,
              right: 22,
              bottom: 26,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    detail?.name ?? fallback.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w800,
                      height: 1.08,
                    ),
                  ),
                  const SizedBox(height: 10),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: .18),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: .22),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      child: Text(
                        detail?.birthday?.isNotEmpty == true
                            ? '生日 ${detail!.birthday}'
                            : '歌手 ID ${detail?.id ?? fallback.id}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Colors.white.withValues(alpha: .88),
                          fontWeight: FontWeight.w700,
                        ),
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

class _ArtistPosterFallback extends StatelessWidget {
  const _ArtistPosterFallback();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colorScheme.primaryContainer,
            colorScheme.surfaceContainerHigh,
          ],
        ),
      ),
      child: Icon(
        Icons.person_rounded,
        size: 88,
        color: colorScheme.onPrimaryContainer.withValues(alpha: .72),
      ),
    );
  }
}

/// 歌手专辑横向区块。
class _ArtistAlbumSection extends StatelessWidget {
  const _ArtistAlbumSection({
    required this.albums,
    required this.onTap,
    required this.onViewAll,
  });

  final List<ArtistAlbum> albums;
  final ValueChanged<ArtistAlbum> onTap;

  /// 仅当首屏 20 张可能不全时展示「查看全部」。
  final VoidCallback? onViewAll;

  @override
  Widget build(BuildContext context) {
    final action = onViewAll == null
        ? null
        : TextButton(onPressed: onViewAll, child: const Text('查看全部'));
    const headerPadding = EdgeInsets.fromLTRB(18, 0, 18, 0);
    if (albums.isEmpty) {
      return Padding(
        padding: headerPadding,
        child: AppSectionHeader(title: '专辑', action: action),
      );
    }
    return AppHorizontalRail<ArtistAlbum>(
      title: '专辑 ${albums.length}',
      items: albums,
      height: 168,
      itemWidth: 120,
      topPadding: 4,
      headerPadding: headerPadding,
      action: action,
      itemBuilder: (context, album) =>
          ArtistAlbumCard(album: album, onTap: () => onTap(album)),
    );
  }
}

class _SongSectionHeader extends StatelessWidget {
  const _SongSectionHeader({required this.count, required this.onPlayAll});

  final int count;
  final VoidCallback? onPlayAll;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 12),
      child: AppSectionHeader(
        title: count == 0 ? '歌曲' : '热门歌曲',
        subtitle: count == 0 ? null : '$count 首',
        action: TextButton.icon(
          onPressed: onPlayAll,
          icon: const Icon(Icons.play_arrow_rounded),
          label: const Text('播放'),
          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
        ),
      ),
    );
  }
}

class _ArtistSongRow extends StatelessWidget {
  const _ArtistSongRow({
    required this.song,
    required this.auth,
    required this.player,
    required this.onTap,
  });

  final Song song;
  final AuthController auth;
  final PlayerController player;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    final artwork = Artwork(url: song.coverUrl, size: 50, borderRadius: 9);
    return ListenableSelector<({bool active, bool playing})>(
      listenable: player.playbackTrackNotifier,
      selector: () {
        final active = player.currentSong?.hash == song.hash;
        return (active: active, playing: active && player.isPlaying);
      },
      child: artwork,
      builder: (context, trackState, cachedArtwork) {
        final active = trackState.active;
        final activeColor = colorScheme.primary;

        List<SongSheetAction> buildSongActions() => [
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
            onTap: () => showAddToPlaylistSheet(
              context: context,
              auth: auth,
              song: song,
            ),
          ),
          if (player.downloadController != null &&
              song.source != SongSource.local)
            buildSongDownloadAction(
              context: context,
              song: song,
              downloads: player.downloadController!,
              quality: player.downloadQuality,
            ),
        ];

        return GestureDetector(
          onSecondaryTapUp: (details) => showDesktopSongContextMenu(
            context: context,
            globalPosition: details.globalPosition,
            song: song,
            actions: buildSongActions(),
          ),
          child: InkWell(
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
                  Stack(
                    children: [
                      cachedArtwork!,
                      if (active)
                        Positioned(
                          right: 4,
                          bottom: 4,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colorScheme.surface.withValues(alpha: .9),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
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
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        active
                            ? MarqueeText(
                                text: song.title,
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(
                                      color: activeColor,
                                      fontWeight: FontWeight.w800,
                                    ),
                              )
                            : Text(
                                song.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(fontWeight: FontWeight.w800),
                              ),
                        const SizedBox(height: 3),
                        Text(
                          [
                            song.artist,
                            if (song.albumName?.isNotEmpty == true)
                              song.albumName!,
                          ].join(' · '),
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
                    onPressed: () {
                      showSongActionSheet(
                        context: context,
                        song: song,
                        actions: buildSongActions(),
                      );
                    },
                    icon: const Icon(Icons.more_horiz_rounded),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ArtistDetailSkeleton extends StatelessWidget {
  const _ArtistDetailSkeleton();

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 30),
      sliver: SliverList.list(
        children: [
          const _SkeletonBox(width: 110, height: 22, radius: 8),
          const SizedBox(height: 18),
          for (var index = 0; index < 8; index++) ...[
            const _SkeletonSongRow(),
            const SizedBox(height: 16),
          ],
        ],
      ),
    );
  }
}

class _SkeletonSongRow extends StatelessWidget {
  const _SkeletonSongRow();

  @override
  Widget build(BuildContext context) {
    return const Row(
      children: [
        _SkeletonBox(width: 50, height: 50, radius: 9),
        SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _SkeletonBox(width: double.infinity, height: 16, radius: 6),
              SizedBox(height: 8),
              _SkeletonBox(width: 150, height: 14, radius: 6),
            ],
          ),
        ),
        SizedBox(width: 12),
        _SkeletonBox(width: 42, height: 14, radius: 6),
      ],
    );
  }
}

class _SkeletonBox extends StatelessWidget {
  const _SkeletonBox({
    required this.width,
    required this.height,
    required this.radius,
  });

  final double width;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: .72),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: SizedBox(width: width, height: height),
    );
  }
}

class _EmptyArtistSongs extends StatelessWidget {
  const _EmptyArtistSongs();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Text(
        '暂无歌曲',
        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
          color: colorScheme.onSurfaceVariant,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _ArtistLoadMoreFooter extends StatelessWidget {
  const _ArtistLoadMoreFooter({
    required this.hasMore,
    required this.isLoading,
    required this.errorMessage,
    required this.onRetry,
  });

  final bool hasMore;
  final bool isLoading;
  final String? errorMessage;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (errorMessage != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 30),
        child: Center(
          child: TextButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('加载失败，点击重试'),
          ),
        ),
      );
    }

    if (isLoading) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(18, 14, 18, 30),
        child: Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2.4),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 30),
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

class _ArtistDetailError extends StatelessWidget {
  const _ArtistDetailError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline_rounded, size: 42),
          const SizedBox(height: 12),
          Text('歌手页面加载失败', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}
