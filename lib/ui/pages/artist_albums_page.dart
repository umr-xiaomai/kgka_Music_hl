import 'package:flutter/material.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../design_tokens.dart';
import '../widgets/artist_album_card.dart';
import '../widgets/toast.dart';
import 'playlist_detail_page.dart';

/// 歌手全部专辑页（issue #188：歌手页只显示最早 20 张且无法展开）。
///
/// 独立的网格页按页加载，避免把超长网格塞进歌手详情页的滚动流：
/// - 首屏直接复用歌手页已加载的专辑，无二次等待；
/// - 滚动到底按页拉取（接口 `artist/albums` 原生支持 page/pageSize）；
/// - 按 id 去重，翻页期间歌手上新不会产生重复卡片。
class ArtistAlbumsPage extends StatefulWidget {
  const ArtistAlbumsPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.artistId,
    required this.artistName,
    this.initialAlbums = const [],
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final String artistId;
  final String artistName;

  /// 歌手页已加载的专辑，用于首屏秒开。
  final List<ArtistAlbum> initialAlbums;

  @override
  State<ArtistAlbumsPage> createState() => _ArtistAlbumsPageState();
}

class _ArtistAlbumsPageState extends State<ArtistAlbumsPage> {
  static const _pageSize = 30;

  final _scrollController = ScrollController();
  final _albums = <ArtistAlbum>[];
  final _seenIds = <String>{};

  var _nextPage = 1;
  var _hasMore = true;
  var _isLoading = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    for (final album in widget.initialAlbums) {
      if (_seenIds.add(album.id)) _albums.add(album);
    }
    _scrollController.addListener(_onScroll);
    _loadNextPage();
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients || !_hasMore || _isLoading) return;
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 600) {
      _loadNextPage();
    }
  }

  Future<void> _loadNextPage() async {
    if (_isLoading || !_hasMore) return;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final page = await widget.api.artistAlbums(
        widget.artistId,
        page: _nextPage,
        pageSize: _pageSize,
      );
      if (!mounted) return;
      setState(() {
        for (final album in page) {
          if (_seenIds.add(album.id)) _albums.add(album);
        }
        _hasMore = page.length == _pageSize;
        _nextPage++;
        _isLoading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _errorMessage = error.toString();
      });
      if (_albums.isEmpty) {
        Toast.error('专辑加载失败，请稍后重试');
      }
    }
  }

  void _openAlbum(ArtistAlbum album) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: PlaylistSummary(
            id: album.id,
            title: album.name,
            subtitle: album.authorName ?? widget.artistName,
            coverUrl: album.coverUrl,
          ),
        ),
      ),
    );
  }

  int _columnsFor(double width) {
    if (width >= 1000) return 7;
    if (width >= 780) return 6;
    if (width >= 560) return 4;
    return 3;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final columns = _columnsFor(size.width);
    final horizontalPadding = size.width >= 560 ? 24.0 : 16.0;
    final crossSpacing = 14.0;
    final itemWidth =
        (size.width - horizontalPadding * 2 - crossSpacing * (columns - 1)) /
            columns;

    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.artistName} 的专辑'),
      ),
      body: _buildBody(context, columns, horizontalPadding, crossSpacing,
          itemWidth),
    );
  }

  Widget _buildBody(
    BuildContext context,
    int columns,
    double horizontalPadding,
    double crossSpacing,
    double itemWidth,
  ) {
    if (_albums.isEmpty) {
      if (_isLoading) {
        return const Center(child: CircularProgressIndicator(strokeWidth: 2));
      }
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.album_outlined,
              size: 48,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text(
              _errorMessage == null ? '暂无专辑' : '专辑加载失败',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 8),
              TextButton(
                onPressed: _loadNextPage,
                child: const Text('重试'),
              ),
            ],
          ],
        ),
      );
    }

    final extraRows = _isLoading ? 1 : 0;
    return RefreshIndicator(
      onRefresh: () async {
        setState(() {
          _albums.clear();
          _seenIds.clear();
          _nextPage = 1;
          _hasMore = true;
        });
        await _loadNextPage();
      },
      child: GridView.builder(
        controller: _scrollController,
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          12,
          horizontalPadding,
          24,
        ),
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: _albums.length + extraRows,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: crossSpacing,
          mainAxisSpacing: 16,
          childAspectRatio: itemWidth / (itemWidth + 52),
        ),
        itemBuilder: (context, index) {
          if (index >= _albums.length) {
            return const Center(
              child: SizedBox.square(
                dimension: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            );
          }
          final album = _albums[index];
          return ArtistAlbumCard(
            album: album,
            width: itemWidth,
            onTap: () => _openAlbum(album),
          );
        },
      ),
    );
  }
}
