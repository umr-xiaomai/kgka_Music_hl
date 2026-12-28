import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/api_client.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../design_tokens.dart';
import '../widgets/app_feedback.dart';
import '../widgets/app_section.dart';
import '../widgets/favorite_button.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/song_artwork.dart';
import '../widgets/state_selector.dart';
import '../widgets/toast.dart';
import 'artist_detail_page.dart';
import 'song_detail_page.dart';

/// 相似歌曲页（`/ai/recommend`）。
///
/// 从歌曲信息页的「相似歌曲」入口进入，展示接口按当前歌曲推荐的曲目。
/// 推荐列表不写入持久队列来源，只是临时队列（与歌手页作品列表一致）。
///
/// [auth] 可选：缺失时不显示收藏按钮与迷你播放器，其余功能照常可用。
class SimilarSongsPage extends StatefulWidget {
  const SimilarSongsPage({
    super.key,
    required this.api,
    required this.player,
    required this.song,
    this.auth,
  });

  final MusicApi api;
  final PlayerController player;
  final Song song;
  final AuthController? auth;

  @override
  State<SimilarSongsPage> createState() => _SimilarSongsPageState();
}

class _SimilarSongsPageState extends State<SimilarSongsPage> {
  final _songs = <Song>[];

  bool _loading = true;
  String? _errorMessage;

  /// 只有酷狗且有数字 `album_audio_id` 的曲目才能取相似推荐。
  bool get _supported =>
      widget.song.source == SongSource.kugou &&
      widget.song.hasNumericAlbumAudioId;

  @override
  void initState() {
    super.initState();
    if (_supported) {
      unawaited(_load());
    } else {
      _loading = false;
    }
  }

  Future<void> _load() async {
    final albumAudioId = widget.song.albumAudioId;
    if (!_supported || albumAudioId == null) return;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final songs = await widget.api.aiRecommend(albumAudioId);
      if (!mounted) return;
      setState(() {
        _songs
          ..clear()
          ..addAll(songs);
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage = switch (error) {
          http.ClientException() => '无法连接，请检查网络',
          TimeoutException() => '请求超时，请检查网络后重试',
          ApiException(statusCode: 401 || 403) => '相似歌曲请求被拒绝',
          ApiException(statusCode: null, :final message) => message,
          _ => '相似歌曲暂时不可用',
        };
      });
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
    final auth = widget.auth;
    if (auth == null) return;
    await showAddToPlaylistSheet(context: context, auth: auth, song: song);
  }

  void _openArtist(Song song) {
    if (song.source != SongSource.kugou) {
      Toast.info(
        song.source == SongSource.local
            ? '本地歌曲暂不支持查看歌手'
            : '其他平台歌曲暂不支持查看歌手',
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
          auth: widget.auth!,
          artist: artist,
          player: widget.player,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final auth = widget.auth;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      ),
      child: Scaffold(
        appBar: AppBar(centerTitle: false, title: const Text('相似歌曲')),
        body: Stack(
          children: [
            Positioned.fill(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeader(context),
                  Expanded(child: _buildContent(context)),
                ],
              ),
            ),
            if (auth != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: bottomInset + AppLayout.miniPlayerGap,
                child: MiniPlayer(player: widget.player, auth: auth),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 0),
      child: AppPageTitle(
        eyebrow: '相似歌曲',
        title: widget.song.title,
        subtitle: widget.song.artist,
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    if (!_supported) {
      return const AppEmptyState(
        icon: Icons.auto_awesome_rounded,
        title: '这首歌暂不支持相似推荐',
        subtitle: '仅酷狗歌曲提供 AI 相似推荐',
      );
    }
    if (_loading && _songs.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_errorMessage case final message? when _songs.isEmpty) {
      return AppErrorView(
        title: '相似歌曲加载失败',
        message: message,
        onRetry: () => unawaited(_load()),
      );
    }
    if (_songs.isEmpty) {
      return const AppEmptyState(
        icon: Icons.auto_awesome_rounded,
        title: '暂无相似歌曲',
        subtitle: '换一首歌再试试',
      );
    }
    return _buildSongList(context);
  }

  Widget _buildSongList(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    // MiniPlayer 高度 68、距底部 10，合计预留空间防止遮挡最后一首。
    final miniPlayerSpace =
        bottomInset + AppLayout.miniPlayerHeight + AppLayout.miniPlayerGap;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
            child: AppSectionHeader(
              title: '推荐曲目',
              subtitle: '${_songs.length} 首歌曲',
              action: FilledButton.icon(
                onPressed: _playAll,
                icon: const Icon(Icons.play_arrow_rounded),
                label: const Text('播放全部'),
              ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          sliver: SliverList.separated(
            itemCount: _songs.length,
            separatorBuilder: (_, _) => const SizedBox(height: 4),
            itemBuilder: (context, index) {
              final song = _songs[index];
              return _SimilarSongRow(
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
          child: ListenableSelector<bool>(
            listenable: widget.player.playbackTrackNotifier,
            selector: () =>
                widget.auth != null && widget.player.currentSong != null,
            builder: (context, hasMiniPlayer, _) => SizedBox(
              height: hasMiniPlayer ? miniPlayerSpace : AppSpacing.lg,
            ),
          ),
        ),
      ],
    );
  }
}

/// 相似歌曲行，样式与排行榜 / 播放历史保持一致。
class _SimilarSongRow extends StatelessWidget {
  const _SimilarSongRow({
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
  final AuthController? auth;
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
      if (auth != null)
        SongSheetAction(
          icon: Icons.playlist_add_rounded,
          title: '添加到歌单',
          onTap: onAddToPlaylist,
        ),
      if (auth != null)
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
          final active = player.currentSong?.matchesPlaybackTrack(song) ?? false;
          return (active: active, playing: active && player.isPlaying);
        },
        child: artwork,
        builder: (context, trackState, cachedArtwork) {
          final active = trackState.active;
          final activeColor = colorScheme.primary;
          final auth = this.auth;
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
                  if (auth != null)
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
