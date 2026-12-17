import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../widgets/app_feedback.dart';
import '../widgets/app_section.dart';
import '../widgets/scroll_to_top_button.dart';
import '../design_tokens.dart';

import '../../config/app_config.dart';
import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/app_version.dart';
import '../../models/music_models.dart';
import '../../services/app_update_service.dart';
import '../../services/cache_service.dart';
import '../../services/music_api.dart';
import '../widgets/app_update_widgets.dart';
import '../widgets/artwork.dart';
import '../widgets/favorite_button.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/toast.dart';
import 'artist_detail_page.dart';
import 'playlist_detail_page.dart';
import 'rank_page.dart';
import 'search_page.dart';
import '../../controllers/theme_controller.dart';
import '../../controllers/download_controller.dart';
import '../../controllers/local_music_controller.dart';
import 'playback_history_page.dart';
import 'settings_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.cache,
    required this.theme,
    required this.downloads,
    required this.localMusic,
    this.sectionIndex = 0,
    this.onTabSwitch,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final CacheService cache;
  final ThemeController theme;
  final DownloadController downloads;
  final LocalMusicController localMusic;
  final int sectionIndex;
  final ValueChanged<int>? onTabSwitch;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static _HomeData? _cachedData;
  static bool _hasAutoPlayed = false;

  final _scrollController = ScrollController();
  Future<_HomeData>? _future;
  late final AppUpdateService _updateService;
  AppVersionInfo? _availableUpdate;
  var _sectionIndex = 0;
  var _updateBannerDismissed = false;
  var _autoUpdateDialogShown = false;
  static const _shortVideoFmStation = FmStation(
    id: '1048',
    name: '短视频热门歌',
    type: 2,
  );
  var _isStartingPersonalFm = false;
  var _isLoadingPersonalFmPreview = false;
  var _hasRequestedPersonalFmPreview = false;
  List<Song> _personalFmPreviewSongs = const [];
  var _isStartingShortVideoFm = false;
  var _isLoadingShortVideoFmPreview = false;
  var _hasRequestedShortVideoFmPreview = false;
  List<Song> _shortVideoFmPreviewSongs = const [];

  @override
  void initState() {
    super.initState();
    _sectionIndex = widget.sectionIndex;
    _updateService = AppUpdateService(widget.api);
    final cached = _cachedData;
    if (cached != null) {
      _future = Future.value(cached);
      unawaited(_checkAndAutoPlay(cached));
      // 有缓存数据，立即显示并后台静默刷新
      _silentRefresh();
    } else if (!widget.auth.isRestoring) {
      _future = _load();
    } else {
      _tryRestoreFromCache();
    }
    widget.auth.addListener(_handleAuthChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadPersonalFmPreview();
      _loadShortVideoFmPreview();
    });
    if (AppUpdateService.isSupportedPlatform) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _checkForUpdates());
    }
  }

  @override
  void didUpdateWidget(HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sectionIndex != widget.sectionIndex) {
      _sectionIndex = widget.sectionIndex;
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    widget.auth.removeListener(_handleAuthChanged);
    super.dispose();
  }

  void _handleAuthChanged() {
    if (!widget.auth.isRestoring) {
      if (widget.auth.isLoggedIn) {
        _loadPersonalFmPreview();
      } else {
        _hasRequestedPersonalFmPreview = false;
        if (_personalFmPreviewSongs.isNotEmpty && mounted) {
          setState(() => _personalFmPreviewSongs = const []);
        }
      }
    }
    if (widget.auth.isRestoring || !widget.auth.isLoggedIn) {
      return;
    }
    // 首次加载（无缓存）或 auth 恢复完成后触发加载
    if (_future == null) {
      setState(() {
        _future = _load();
      });
    }
  }

  /// 开机自启播放：打开应用后自动加载并播放每日推荐歌单。
  ///
  /// 原实现要求 [PlayerController.currentSong] 为 null 才触发，但应用启动时
  /// main.dart 的 _restorePlaybackState() 总会先从本地/服务端恢复上次播放的
  /// currentSong，导致该条件几乎永远不成立，开关形同虚设。
  /// 改为“当前未在播放”时即触发；同时等待持久化设置恢复完成，
  /// 避免开关尚未从磁盘读出时被误判为关闭。
  Future<void> _checkAndAutoPlay(_HomeData data) async {
    if (_hasAutoPlayed) return;
    // 等待播放器设置恢复完成（含开机自启开关），最多兜底 2 秒，
    // 防止 SharedPreferences 异常时永久挂起。
    await Future.any([
      widget.player.settingsRestored,
      Future<void>.delayed(const Duration(seconds: 2)),
    ]);
    if (!mounted || _hasAutoPlayed) return;
    // 已有歌曲正在播放（例如通知栏/后台恢复），不抢占。
    if (widget.player.isPlaying) {
      _hasAutoPlayed = true;
      return;
    }
    if (!widget.player.autoPlayOnStartupEnabled) return;
    final songs = data.daily.songs;
    if (songs.isEmpty) {
      // 推荐歌单不可用（无网/无缓存）时的降级：预加载上次播放的歌曲。
      // 自启开启时 main.dart 跳过了预加载，这里补上，保证用户仍能手动播放。
      if (widget.player.currentSong != null) {
        unawaited(widget.player.prepareRestoredSong());
      }
      return;
    }
    _hasAutoPlayed = true;
    // 必须推迟到首帧构建完成后执行：_checkAndAutoPlay 会在 initState
    // 阶段被同步调用，此时直接调用 playSong 会触发 notifyListeners()，
    // 违反 Flutter "build 阶段不能触发 setState/notifyListeners" 规则。
    // 叠加 Windows 平台 just_audio 的 WinRT MediaPlayer COM 线程在应用
    // 启动早期尚未完全就绪，立即 setUrl()/play() 会与 UI 渲染竞争，
    // 导致 "Lost connection to device" 进程崩溃。
    // Windows 上额外延迟 300ms 让 native 层完全稳定后再启动播放。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final delay = Platform.isWindows
          ? const Duration(milliseconds: 300)
          : Duration.zero;
      Future<void>.delayed(delay, () {
        if (!mounted) return;
        // 二次校验：等待期间用户可能已手动开始播放或关闭开关。
        if (!widget.player.autoPlayOnStartupEnabled) return;
        if (widget.player.isPlaying) return;
        widget.player.playSong(
          songs.first,
          queue: List<Song>.of(songs),
          userInitiated: false,
        );
      });
    });
  }

  /// 后台静默刷新首页数据。
  ///
  /// 先从缓存显示（已在 initState/_tryRestoreFromCache 中完成），
  /// 然后后台请求最新数据，成功后更新 UI，失败则保持缓存数据。
  Future<void> _silentRefresh() async {
    try {
      final results = await Future.wait([
        widget.api.dailyRecommend(),
        widget.api.recommendedPlaylists(),
        widget.api.albumShop(),
        widget.api.topSongs(),
        widget.api.topAlbums(pageSize: 10),
        widget.api.recommendedSongCards(),
      ]);
      if (!mounted) return;
      final data = _HomeData(
        daily: results[0] as DailyRecommend,
        playlists: results[1] as List<PlaylistSummary>,
        albums: results[2] as List<AlbumShopItem>,
        topSongs: results[3] as List<Song>,
        topAlbums: results[4] as List<TopAlbumItem>,
        recommendedSongCards: results[5] as List<RecommendedSongCard>,
      );
      _cachedData = data;
      // 先触发自启播放，避免缓存写入失败（磁盘异常等）连带影响自动播放。
      unawaited(_checkAndAutoPlay(data));
      await widget.cache.write('cache_home', {
        'daily': data.daily.toCache(),
        'playlists': data.playlists.map((p) => p.toCache()).toList(),
        'albums': data.albums.map((a) => a.toCache()).toList(),
        'topSongs': data.topSongs.map((song) => song.toCache()).toList(),
        'topAlbums': data.topAlbums.map(_topAlbumToCache).toList(),
        'recommendedSongCards': data.recommendedSongCards
            .map((card) => card.toCache())
            .toList(),
      });
      if (!mounted) return;
      setState(() {
        _future = Future.value(data);
      });
    } catch (_) {
      // 静默刷新失败，保持缓存数据不变
    }
  }

  Future<_HomeData> _load() async {
    final results = await Future.wait([
      widget.api.dailyRecommend(),
      widget.api.recommendedPlaylists(),
      widget.api.albumShop(),
      widget.api.topSongs(),
      widget.api.topAlbums(pageSize: 10),
      widget.api.recommendedSongCards(),
    ]);
    final data = _HomeData(
      daily: results[0] as DailyRecommend,
      playlists: results[1] as List<PlaylistSummary>,
      albums: results[2] as List<AlbumShopItem>,
      topSongs: results[3] as List<Song>,
      topAlbums: results[4] as List<TopAlbumItem>,
      recommendedSongCards: results[5] as List<RecommendedSongCard>,
    );
    _cachedData = data;
    // 先触发自启播放，避免缓存写入失败（磁盘异常等）连带影响自动播放。
    unawaited(_checkAndAutoPlay(data));
    await widget.cache.write('cache_home', {
      'daily': data.daily.toCache(),
      'playlists': data.playlists.map((p) => p.toCache()).toList(),
      'albums': data.albums.map((a) => a.toCache()).toList(),
      'topSongs': data.topSongs.map((song) => song.toCache()).toList(),
      'topAlbums': data.topAlbums.map(_topAlbumToCache).toList(),
      'recommendedSongCards': data.recommendedSongCards
          .map((card) => card.toCache())
          .toList(),
    });
    return data;
  }

  Future<void> _tryRestoreFromCache() async {
    final cached = await widget.cache.read<Map<String, dynamic>>(
      'cache_home',
      decode: (json) => json,
      ttl: AppConfig.homeCacheTtl,
    );
    if (!mounted || _future != null) return;
    if (cached != null) {
      final data = _homeDataFromCache(cached.data);
      _cachedData = data;
      unawaited(_checkAndAutoPlay(data));
      setState(() {
        _future = Future.value(data);
      });
      // 缓存数据已显示，后台静默刷新
      _silentRefresh();
    } else {
      // 无缓存数据，直接从网络加载
      setState(() {
        _future = _load();
      });
    }
  }

  _HomeData _homeDataFromCache(Map<String, dynamic> json) {
    return _HomeData(
      daily: DailyRecommend.fromCache(json['daily'] as Map<String, dynamic>),
      playlists: (json['playlists'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PlaylistSummary.fromCache)
          .toList(),
      albums: (json['albums'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(AlbumShopItem.fromCache)
          .toList(),
      topSongs: (json['topSongs'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .where((song) => song.hash.isNotEmpty)
          .toList(),
      topAlbums: (json['topAlbums'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(_topAlbumFromCache)
          .toList(),
      recommendedSongCards: (json['recommendedSongCards'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(RecommendedSongCard.fromCache)
          .where((card) => card.cardId > 0 && card.songs.isNotEmpty)
          .toList(),
    );
  }

  Future<void> _refresh() async {
    final future = _load();
    setState(() {
      _future = future;
    });
    final fmFuture = !widget.player.isPersonalFmActive
        ? _loadPersonalFmPreview(force: true)
        : Future<void>.value();
    final shortVideoFuture = _loadShortVideoFmPreview(force: true);
    await Future.wait([future, fmFuture, shortVideoFuture]);
  }

  Future<void> _checkForUpdates() async {
    try {
      final version = await _updateService.checkForUpdate();
      if (!mounted || version == null) {
        return;
      }

      if (version.forceUpdate) {
        if (_autoUpdateDialogShown) {
          return;
        }
        _autoUpdateDialogShown = true;
        await showAppUpdateDialog(
          context: context,
          service: _updateService,
          version: version,
          force: true,
        );
        return;
      }

      if (!_updateBannerDismissed) {
        setState(() => _availableUpdate = version);
      }
    } catch (_) {
      // The automatic check should stay quiet; manual checks surface errors.
    }
  }

  Future<void> _showUpdateDetails() {
    final version = _availableUpdate;
    if (version == null) {
      return Future.value();
    }
    return showAppUpdateDialog(
      context: context,
      service: _updateService,
      version: version,
      force: false,
    );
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

  void _openTopAlbum(TopAlbumItem album) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: PlaylistSummary(
            id: album.id,
            title: album.name,
            subtitle: album.singerName,
            coverUrl: album.coverUrl,
          ),
        ),
      ),
    );
  }

  void _openRecommendedSongCard(RecommendedSongCard card) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: PlaylistSummary(
            id: 'recommended-card-${card.cardId}',
            title: card.title,
            subtitle: card.description?.trim().isNotEmpty == true
                ? card.description
                : card.songSummary,
            coverUrl: card.coverUrl,
            songCount: card.songs.length,
          ),
          initialSongs: card.songs,
          readOnly: true,
        ),
      ),
    );
  }

  void _playSong(Song song, List<Song> queue) {
    widget.player.playSong(song, queue: List<Song>.of(queue));
  }

  Future<void> _loadPersonalFmPreview({bool force = false}) async {
    if (force) {
      _hasRequestedPersonalFmPreview = false;
    }
    if (!mounted ||
        widget.auth.isRestoring ||
        !widget.auth.isLoggedIn ||
        _isLoadingPersonalFmPreview ||
        _hasRequestedPersonalFmPreview) {
      return;
    }

    _hasRequestedPersonalFmPreview = true;
    setState(() => _isLoadingPersonalFmPreview = true);
    try {
      final songs = await widget.api.personalFm();
      if (!mounted || !widget.auth.isLoggedIn) {
        return;
      }
      setState(() => _personalFmPreviewSongs = songs);
    } catch (_) {
      _hasRequestedPersonalFmPreview = false;
    } finally {
      if (mounted) {
        setState(() => _isLoadingPersonalFmPreview = false);
      }
    }
  }

  Future<void> _startPersonalFm() async {
    if (widget.player.isPersonalFmActive) {
      await widget.player.togglePlay();
      return;
    }
    if (_isStartingPersonalFm) {
      return;
    }
    if (!widget.auth.isLoggedIn) {
      Toast.info('登录后才能使用私人 FM');
      return;
    }

    setState(() => _isStartingPersonalFm = true);
    try {
      final success = await widget.player.startPersonalFm(
        initialSongs: _personalFmPreviewSongs,
      );
      if (!success) {
        Toast.error(widget.player.errorMessage ?? '私人 FM 加载失败，请稍后再试');
      }
    } finally {
      if (mounted) {
        setState(() => _isStartingPersonalFm = false);
      }
    }
  }

  void _openArtist(Song song) {
    final artist = song.artists.firstWhere(
      (a) => a.name.isNotEmpty,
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

  Future<void> _loadShortVideoFmPreview({bool force = false}) async {
    if (force) {
      _hasRequestedShortVideoFmPreview = false;
    }
    if (!mounted ||
        _isLoadingShortVideoFmPreview ||
        _hasRequestedShortVideoFmPreview) {
      return;
    }

    _hasRequestedShortVideoFmPreview = true;
    setState(() => _isLoadingShortVideoFmPreview = true);
    try {
      final songs = await widget.api.fmSongs(_shortVideoFmStation);
      if (!mounted) {
        return;
      }
      if (songs.isNotEmpty) {
        setState(() => _shortVideoFmPreviewSongs = songs);
      } else {
        _hasRequestedShortVideoFmPreview = false;
      }
    } catch (_) {
      _hasRequestedShortVideoFmPreview = false;
    } finally {
      if (mounted) {
        setState(() => _isLoadingShortVideoFmPreview = false);
      }
    }
  }

  Future<void> _startShortVideoFm() async {
    if (_isStartingShortVideoFm) {
      return;
    }
    setState(() => _isStartingShortVideoFm = true);
    try {
      // 与电台页 _playStation 保持一致：每次点击都重新拉一批，而不是复用
      // 预览缓存重播同一批（issue #194）。
      final songs = await widget.api.fmSongs(_shortVideoFmStation);
      if (!mounted) return;
      if (songs.isEmpty) {
        Toast.info('短视频热门歌电台暂时没有可播放歌曲');
        return;
      }
      setState(() {
        _shortVideoFmPreviewSongs = songs;
        _hasRequestedShortVideoFmPreview = true;
      });
      await widget.player.playSong(songs.first, queue: songs);
    } catch (error) {
      if (mounted) {
        Toast.error('短视频热门歌加载失败：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _isStartingShortVideoFm = false);
      }
    }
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
          cache: widget.cache,
          localMusic: widget.localMusic,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final isLandscape = size.width > size.height;
    final isCarMode = isLandscape && ThemeController.instance.carModeEnabled;
    final useNavRail = size.width >= 720;
    final hasBottomBar = !isCarMode && !useNavRail;
    final buttonBottom = bottomInset + (hasBottomBar ? 84.0 : 20.0);

    return Stack(
      children: [
        Positioned.fill(
          child: FutureBuilder<_HomeData>(
            future: _future,
            builder: (context, snapshot) {
              final data = snapshot.data ?? _cachedData;
              return RefreshIndicator(
                onRefresh: _refresh,
                child: CustomScrollView(
                  controller: _scrollController,
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    if (data == null &&
                        (_future == null ||
                            snapshot.connectionState ==
                                ConnectionState.waiting))
                      const SliverToBoxAdapter(child: _HomeSkeleton())
                    else if (data == null && snapshot.hasError)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: AppErrorView(
                          title: '暂时连接不上音乐服务',
                          icon: Icons.wifi_off_rounded,
                          message: snapshot.error.toString(),
                          onRetry: _refresh,
                        ),
                      )
                    else ...[
                      SliverToBoxAdapter(
                        child: _HomeFrame(
                          child: _RecommendHeader(
                            auth: widget.auth,
                            albums: data!.albums,
                            sectionIndex: _sectionIndex,
                            onSectionChanged: (value) {
                              if (value == -1) {
                                widget.onTabSwitch?.call(0);
                              } else {
                                if (_sectionIndex == value &&
                                    _scrollController.hasClients &&
                                    _scrollController.offset > 0) {
                                  HapticFeedback.lightImpact();
                                  _scrollController.animateTo(
                                    0.0,
                                    duration: const Duration(milliseconds: 380),
                                    curve: Curves.easeOutCubic,
                                  );
                                  return;
                                }
                                setState(() => _sectionIndex = value);
                                widget.onTabSwitch?.call(value == 0 ? 1 : 2);
                              }
                            },
                            onPersonalFmPlay: _startPersonalFm,
                            isPersonalFmLoading:
                                _isStartingPersonalFm ||
                                _isLoadingPersonalFmPreview,
                            personalFmPreviewSong:
                                _personalFmPreviewSongs.isEmpty
                                ? null
                                : _personalFmPreviewSongs.first,
                            onShortVideoFmPlay: _startShortVideoFm,
                            isShortVideoFmLoading:
                                _isStartingShortVideoFm ||
                                _isLoadingShortVideoFmPreview,
                            shortVideoFmPreviewSong:
                                _shortVideoFmPreviewSongs.isEmpty
                                ? null
                                : _shortVideoFmPreviewSongs.first,
                            api: widget.api,
                            player: widget.player,
                            updateVersion: _updateBannerDismissed
                                ? null
                                : _availableUpdate,
                            onUpdateTap: () {
                              _showUpdateDetails();
                            },
                            onUpdateClose: () {
                              setState(() => _updateBannerDismissed = true);
                            },
                            onSettingsTap: _openSettings,
                          ),
                        ),
                      ),
                      SliverToBoxAdapter(
                        child: _HomeFrame(
                          child: Column(
                            children: [
                              _PersistentTabPane(
                                visible: _sectionIndex == 0,
                                child: _RecommendContentView(
                                  data: data,
                                  auth: widget.auth,
                                  player: widget.player,
                                  onPlay: _playSong,
                                  onLikeTap: (song) => FavoriteAction.toggle(
                                    context,
                                    widget.auth,
                                    song,
                                  ),
                                  onViewArtist: _openArtist,
                                  onOpenPlaylist: _openPlaylist,
                                  onOpenTopAlbum: _openTopAlbum,
                                  onOpenRecommendedSongCard:
                                      _openRecommendedSongCard,
                                ),
                              ),
                              _PersistentTabPane(
                                visible: _sectionIndex == 1,
                                child: _RadioSection(
                                  api: widget.api,
                                  player: widget.player,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SliverToBoxAdapter(child: SizedBox(height: 166)),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
        Positioned(
          right: 20,
          bottom: buttonBottom,
          child: ScrollToTopButton(controller: _scrollController),
        ),
      ],
    );
  }
}

class _HomeFrame extends StatelessWidget {
  const _HomeFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth > 1280
            ? 1280.0
            : constraints.maxWidth;
        final horizontalPadding = constraints.maxWidth >= 1100
            ? AppSpacing.xxl
            : constraints.maxWidth >= 640
            ? AppSpacing.xl
            : AppSpacing.lg;
        return Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: width,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
              child: child,
            ),
          ),
        );
      },
    );
  }
}

class _RecommendHeader extends StatelessWidget {
  const _RecommendHeader({
    required this.auth,
    required this.albums,
    required this.sectionIndex,
    required this.onSectionChanged,
    required this.onPersonalFmPlay,
    required this.isPersonalFmLoading,
    required this.personalFmPreviewSong,
    required this.onShortVideoFmPlay,
    required this.isShortVideoFmLoading,
    required this.shortVideoFmPreviewSong,
    required this.api,
    required this.player,
    required this.updateVersion,
    required this.onUpdateTap,
    required this.onUpdateClose,
    required this.onSettingsTap,
  });

  final AuthController auth;
  final List<AlbumShopItem> albums;
  final int sectionIndex;
  final ValueChanged<int> onSectionChanged;
  final VoidCallback onPersonalFmPlay;
  final bool isPersonalFmLoading;
  final Song? personalFmPreviewSong;
  final VoidCallback onShortVideoFmPlay;
  final bool isShortVideoFmLoading;
  final Song? shortVideoFmPreviewSong;
  final MusicApi api;
  final PlayerController player;
  final AppVersionInfo? updateVersion;
  final VoidCallback onUpdateTap;
  final VoidCallback onUpdateClose;
  final VoidCallback onSettingsTap;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isLandscape = size.width > size.height;
    final isCarMode = isLandscape && ThemeController.instance.carModeEnabled;
    final isUltraWide =
        isCarMode &&
        size.width >= 1150 &&
        size.height >= 600 &&
        (size.width / size.height) > 2.0;
    final headerActions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton.outlined(
          tooltip: '排行榜',
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => RankPage(api: api, auth: auth, player: player),
            ),
          ),
          icon: const Icon(Icons.leaderboard_rounded, size: 20),
        ),
        const SizedBox(width: AppSpacing.sm),
        IconButton.outlined(
          tooltip: '设置',
          onPressed: onSettingsTap,
          icon: const Icon(Icons.settings_rounded, size: 20),
        ),
      ],
    );

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: EdgeInsets.only(
          top: isCarMode ? AppSpacing.sm : AppSpacing.xl,
          bottom: AppSpacing.lg,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isCarMode) ...[
              AnimatedBuilder(
                animation: auth,
                builder: (context, _) {
                  final nickname = auth.profile?.nickname.trim();
                  final greeting = _homeGreeting(DateTime.now().hour);
                  return AppPageTitle(
                    eyebrow: 'KA MUSIC',
                    title: greeting,
                    subtitle: nickname == null || nickname.isEmpty
                        ? '今天想从哪一首开始？'
                        : '$nickname，今天想从哪一首开始？',
                    trailing: headerActions,
                  );
                },
              ),
              const SizedBox(height: AppSpacing.xl),
              _TopTabs(
                index: sectionIndex,
                onChanged: onSectionChanged,
                onPersonalFmPlay: onPersonalFmPlay,
                personalFmLoading: isPersonalFmLoading,
              ),
              const SizedBox(height: AppSpacing.md),
              _SmartSearch(api: api, auth: auth, player: player),
            ],
            if (updateVersion != null) ...[
              const SizedBox(height: AppSpacing.md),
              AppUpdateBanner(
                version: updateVersion!,
                onTap: onUpdateTap,
                onClose: onUpdateClose,
              ),
            ],
            if (sectionIndex == 0) ...[
              const SizedBox(height: AppSpacing.xl),
              if (isUltraWide)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 6,
                      child: _FeatureShelf(
                        albums: albums,
                        player: player,
                        onPersonalFmPlay: onPersonalFmPlay,
                        isPersonalFmLoading: isPersonalFmLoading,
                        personalFmPreviewSong: personalFmPreviewSong,
                        onShortVideoFmPlay: onShortVideoFmPlay,
                        isShortVideoFmLoading: isShortVideoFmLoading,
                        shortVideoFmPreviewSong: shortVideoFmPreviewSong,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xl),
                    Expanded(
                      flex: 4,
                      child: _CarQuickStatsPills(
                        auth: auth,
                        player: player,
                        onSwitchToMyTab: () => onSectionChanged(-1),
                        api: api,
                        isSideBySide: true,
                      ),
                    ),
                  ],
                )
              else ...[
                _FeatureShelf(
                  albums: albums,
                  player: player,
                  onPersonalFmPlay: onPersonalFmPlay,
                  isPersonalFmLoading: isPersonalFmLoading,
                  personalFmPreviewSong: personalFmPreviewSong,
                  onShortVideoFmPlay: onShortVideoFmPlay,
                  isShortVideoFmLoading: isShortVideoFmLoading,
                  shortVideoFmPreviewSong: shortVideoFmPreviewSong,
                ),
                if (isCarMode)
                  _CarQuickStatsPills(
                    auth: auth,
                    player: player,
                    onSwitchToMyTab: () => onSectionChanged(-1),
                    api: api,
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

String _homeGreeting(int hour) {
  if (hour < 6) return '夜深了';
  if (hour < 12) return '早上好';
  if (hour < 18) return '下午好';
  return '晚上好';
}

class _PersistentTabPane extends StatelessWidget {
  const _PersistentTabPane({required this.visible, required this.child});

  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TickerMode(
      enabled: visible,
      child: Offstage(offstage: !visible, child: child),
    );
  }
}

class _TopTabs extends StatelessWidget {
  const _TopTabs({
    required this.index,
    required this.onChanged,
    required this.onPersonalFmPlay,
    required this.personalFmLoading,
  });

  final int index;
  final ValueChanged<int> onChanged;
  final VoidCallback onPersonalFmPlay;
  final bool personalFmLoading;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: AppSegmentedControl<int>(
            values: const [0, 1],
            selected: index,
            labelBuilder: (value) => value == 0 ? '推荐' : '电台',
            onSelected: onChanged,
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        TextButton.icon(
          onPressed: personalFmLoading ? null : onPersonalFmPlay,
          icon: personalFmLoading
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.auto_awesome_rounded, size: 18),
          label: const Text('猜你喜欢'),
        ),
      ],
    );
  }
}

class _SmartSearch extends StatelessWidget {
  const _SmartSearch({
    required this.api,
    required this.auth,
    required this.player,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;

  void _openSearch(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SearchPage(api: api, auth: auth, player: player),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AppPanel(
      borderRadius: AppRadius.pill,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.md,
      ),
      onTap: () => _openSearch(context),
      child: Row(
        children: [
          Icon(
            Icons.search_rounded,
            size: 20,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '搜索歌曲，歌手',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Icon(
            Icons.arrow_forward_rounded,
            size: 18,
            color: colorScheme.onSurfaceVariant,
          ),
        ],
      ),
    );
  }
}

class _FeatureShelf extends StatelessWidget {
  const _FeatureShelf({
    required this.albums,
    required this.player,
    required this.onPersonalFmPlay,
    required this.isPersonalFmLoading,
    required this.personalFmPreviewSong,
    required this.onShortVideoFmPlay,
    required this.isShortVideoFmLoading,
    required this.shortVideoFmPreviewSong,
  });

  final List<AlbumShopItem> albums;
  final PlayerController player;
  final VoidCallback onPersonalFmPlay;
  final bool isPersonalFmLoading;
  final Song? personalFmPreviewSong;
  final VoidCallback onShortVideoFmPlay;
  final bool isShortVideoFmLoading;
  final Song? shortVideoFmPreviewSong;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: player,
      builder: (context, _) {
        final currentFmSong = player.isPersonalFmActive
            ? player.currentSong
            : personalFmPreviewSong;
        final heroImageUrl =
            currentFmSong?.coverUrl ??
            (albums.isNotEmpty ? albums.first.coverUrl : null);
        final personalFmLoading =
            isPersonalFmLoading || player.isLoadingPersonalFm;
        final personalFmPlaying = player.isPersonalFmActive && player.isPlaying;

        return LayoutBuilder(
          builder: (context, constraints) {
            final heroHeight = constraints.maxWidth >= 920
                ? 318.0
                : constraints.maxWidth >= 560
                ? 282.0
                : 238.0;
            return Column(
              children: [
                SizedBox(
                  height: heroHeight,
                  child: AppPanel(
                    padding: EdgeInsets.zero,
                    borderRadius: AppRadius.xxl,
                    onTap: personalFmLoading ? null : onPersonalFmPlay,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.xxl),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (heroImageUrl != null)
                            Image.network(
                              heroImageUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  const SizedBox.shrink(),
                            )
                          else
                            const _HeroFallback(),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withValues(alpha: .08),
                                  Colors.black.withValues(alpha: .76),
                                ],
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.all(AppSpacing.xl),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Spacer(),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: AppSpacing.md,
                                    vertical: 7,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: .15),
                                    borderRadius: BorderRadius.circular(
                                      AppRadius.pill,
                                    ),
                                    border: Border.all(
                                      color: Colors.white.withValues(alpha: .2),
                                    ),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.auto_awesome_rounded,
                                        color: Colors.white,
                                        size: 15,
                                      ),
                                      SizedBox(width: 6),
                                      Text(
                                        '为你挑选',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: AppSpacing.md),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '猜你喜欢',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .headlineMedium
                                                ?.copyWith(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.w800,
                                                ),
                                          ),
                                          const SizedBox(height: 7),
                                          Text(
                                            currentFmSong == null
                                                ? '红心 Radio · 根据你的口味与最近播放持续更新'
                                                : '${currentFmSong.artist} · ${currentFmSong.title}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodyMedium
                                                ?.copyWith(
                                                  color: Colors.white
                                                      .withValues(alpha: .76),
                                                ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: AppSpacing.lg),
                                    _HeroPlayButton(
                                      loading: personalFmLoading,
                                      icon: personalFmPlaying
                                          ? Icons.pause_rounded
                                          : Icons.play_arrow_rounded,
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
                ),
                const SizedBox(height: AppSpacing.md),
                AppPanel(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                    vertical: AppSpacing.md,
                  ),
                  borderRadius: AppRadius.pill,
                  onTap: isShortVideoFmLoading ? null : onShortVideoFmPlay,
                  child: Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: Theme.of(
                            context,
                          ).colorScheme.surfaceContainerHigh,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.local_fire_department_rounded),
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '短视频热歌',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              shortVideoFmPreviewSong == null
                                  ? '短视频热门歌 · 电台'
                                  : '${shortVideoFmPreviewSong!.artist} · ${shortVideoFmPreviewSong!.title}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                                  ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: AppSpacing.md),
                      if (isShortVideoFmLoading)
                        const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      else
                        const Icon(Icons.play_arrow_rounded),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _HeroFallback extends StatelessWidget {
  const _HeroFallback();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colorScheme.surfaceContainerHighest,
            colorScheme.surfaceContainer,
          ],
        ),
      ),
    );
  }
}

class _HeroPlayButton extends StatelessWidget {
  const _HeroPlayButton({required this.loading, required this.icon});

  final bool loading;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 50,
      height: 50,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: .92),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: loading
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: Colors.black87,
              ),
            )
          : Icon(icon, color: Colors.black87, size: 28),
    );
  }
}

class _RecommendContentView extends StatelessWidget {
  const _RecommendContentView({
    required this.data,
    required this.auth,
    required this.player,
    required this.onPlay,
    required this.onLikeTap,
    required this.onViewArtist,
    required this.onOpenPlaylist,
    required this.onOpenTopAlbum,
    required this.onOpenRecommendedSongCard,
  });

  final _HomeData data;
  final AuthController auth;
  final PlayerController player;
  final void Function(Song song, List<Song> queue) onPlay;
  final ValueChanged<Song> onLikeTap;
  final ValueChanged<Song> onViewArtist;
  final ValueChanged<PlaylistSummary> onOpenPlaylist;
  final ValueChanged<TopAlbumItem> onOpenTopAlbum;
  final ValueChanged<RecommendedSongCard> onOpenRecommendedSongCard;

  @override
  Widget build(BuildContext context) {
    final leftChildren = <Widget>[
      _SongSection(
        title: '母带音质·精选',
        songs: data.daily.songs,
        onPlay: onPlay,
        isLiked: auth.isLiked,
        onLikeTap: onLikeTap,
        auth: auth,
        player: player,
        onViewArtist: onViewArtist,
      ),
      if (data.playlists.isNotEmpty) ...[
        const SizedBox(height: AppSpacing.xxl),
        _PlaylistRail(playlists: data.playlists, onTap: onOpenPlaylist),
      ],
      if (data.topSongs.isNotEmpty) ...[
        const SizedBox(height: AppSpacing.xxl),
        _TopSongRail(
          songs: data.topSongs,
          onPlay: (song) => onPlay(song, data.topSongs),
        ),
      ],
    ];
    final rightChildren = <Widget>[
      if (data.topAlbums.isNotEmpty)
        _TopAlbumRail(albums: data.topAlbums, onTap: onOpenTopAlbum),
      if (data.topAlbums.isNotEmpty && data.recommendedSongCards.isNotEmpty)
        const SizedBox(height: AppSpacing.xxl),
      if (data.recommendedSongCards.isNotEmpty)
        _RecommendedSongCardRail(
          cards: data.recommendedSongCards,
          onTap: onOpenRecommendedSongCard,
        ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= 900) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: leftChildren,
                ),
              ),
              const SizedBox(width: AppSpacing.xxl),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: rightChildren,
                ),
              ),
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ...leftChildren,
            if (rightChildren.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.xxl),
              ...rightChildren,
            ],
          ],
        );
      },
    );
  }
}

class _SongSection extends StatefulWidget {
  const _SongSection({
    required this.title,
    required this.songs,
    required this.onPlay,
    required this.isLiked,
    required this.onLikeTap,
    required this.auth,
    required this.player,
    required this.onViewArtist,
  });

  final String title;
  final List<Song> songs;
  final void Function(Song song, List<Song> queue) onPlay;
  final bool Function(Song song) isLiked;
  final void Function(Song song) onLikeTap;
  final AuthController auth;
  final PlayerController player;
  final void Function(Song song) onViewArtist;

  @override
  State<_SongSection> createState() => _SongSectionState();
}

class _SongSectionState extends State<_SongSection> {
  late final PageController _pageController;
  int _page = 0;

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.songs.isEmpty) {
      return const SizedBox.shrink();
    }

    return AnimatedBuilder(
      animation: widget.auth,
      builder: (context, _) {
        return Column(
          children: [
            AppSectionHeader(
              title: widget.title,
              action: TextButton.icon(
                onPressed: () =>
                    widget.onPlay(widget.songs.first, widget.songs),
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: const Text('播放全部'),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            LayoutBuilder(
              builder: (context, constraints) {
                final maxWidth = constraints.maxWidth;
                final int crossAxisCount;
                final int itemsPerPage;
                if (maxWidth >= 1050) {
                  crossAxisCount = 3;
                  itemsPerPage = 6;
                } else if (maxWidth >= 650) {
                  crossAxisCount = 2;
                  itemsPerPage = 6;
                } else {
                  crossAxisCount = 1;
                  itemsPerPage = 5;
                }

                final rowCount = (itemsPerPage / crossAxisCount).ceil();
                final pageCount = (widget.songs.length / itemsPerPage).ceil();

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      height: rowCount * 72.0,
                      child: PageView.builder(
                        controller: _pageController,
                        itemCount: pageCount,
                        onPageChanged: (i) => setState(() => _page = i),
                        itemBuilder: (context, pageIndex) {
                          final start = pageIndex * itemsPerPage;
                          final end = (start + itemsPerPage).clamp(
                            0,
                            widget.songs.length,
                          );
                          final pageSongs = widget.songs.sublist(start, end);

                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (
                                int col = 0;
                                col < crossAxisCount;
                                col++
                              ) ...[
                                if (col > 0)
                                  const SizedBox(width: AppSpacing.lg),
                                Expanded(
                                  child: Column(
                                    children: [
                                      for (
                                        int i = col;
                                        i < pageSongs.length;
                                        i += crossAxisCount
                                      )
                                        _HomeSongRow(
                                          song: pageSongs[i],
                                          queue: widget.songs,
                                          onPlay: widget.onPlay,
                                          isLiked: widget.isLiked(pageSongs[i]),
                                          onLikeTap: () =>
                                              widget.onLikeTap(pageSongs[i]),
                                          auth: widget.auth,
                                          player: widget.player,
                                          onViewArtist: () =>
                                              widget.onViewArtist(pageSongs[i]),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                    ),
                    if (pageCount > 1) ...[
                      const SizedBox(height: AppSpacing.sm),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: List.generate(pageCount, (i) {
                          final active = i == _page;
                          return AnimatedContainer(
                            duration: AppMotion.fast,
                            width: active ? 16 : 6,
                            height: 6,
                            margin: const EdgeInsets.symmetric(horizontal: 3),
                            decoration: BoxDecoration(
                              color: active
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(
                                      context,
                                    ).colorScheme.outlineVariant,
                              borderRadius: BorderRadius.circular(
                                AppRadius.pill,
                              ),
                            ),
                          );
                        }),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        );
      },
    );
  }
}

class _HomeSongRow extends StatelessWidget {
  const _HomeSongRow({
    required this.song,
    required this.queue,
    required this.onPlay,
    required this.isLiked,
    required this.onLikeTap,
    required this.auth,
    required this.player,
    required this.onViewArtist,
  });

  final Song song;
  final List<Song> queue;
  final void Function(Song song, List<Song> queue) onPlay;
  final bool isLiked;
  final VoidCallback onLikeTap;
  final AuthController auth;
  final PlayerController player;
  final VoidCallback onViewArtist;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    // 主页歌曲行响应 player 重建（播放进度/状态），高频更新会触发
    // Windows AXTree 竞态崩溃，排除语义树以规避 Flutter Windows 引擎 bug
    return ExcludeSemantics(
      child: AnimatedBuilder(
        animation: player,
        builder: (context, _) {
          final active =
              song.hash.isNotEmpty && player.currentSong?.hash == song.hash;
          final activeColor = colorScheme.primary;
          return Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.md),
              onTap: () => onPlay(song, queue),
              child: AnimatedContainer(
                duration: AppMotion.fast,
                padding: const EdgeInsets.symmetric(
                  vertical: 6,
                  horizontal: AppSpacing.sm,
                ),
                decoration: BoxDecoration(
                  color: active
                      ? colorScheme.primary.withValues(alpha: .07)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
                child: Row(
                  children: [
                    Stack(
                      children: [
                        Artwork(
                          url: song.coverUrl,
                          size: 52,
                          borderRadius: AppRadius.sm,
                        ),
                        if (active)
                          Positioned(
                            right: 5,
                            bottom: 5,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Theme.of(
                                  context,
                                ).colorScheme.surface.withValues(alpha: .88),
                                borderRadius: BorderRadius.circular(
                                  AppRadius.sm,
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(3),
                                child: NowPlayingBadge(
                                  active: active,
                                  playing: player.isPlaying,
                                  color: activeColor,
                                  size: 14,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(width: AppSpacing.md),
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
                                  fontWeight: FontWeight.w700,
                                  fontSize: 16,
                                ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            song.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: active
                                      ? activeColor.withValues(alpha: .72)
                                      : colorScheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w500,
                                ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    if (song.source == SongSource.kugou)
                      IconButton(
                        tooltip: isLiked ? '取消收藏' : '收藏',
                        constraints: const BoxConstraints.tightFor(
                          width: 36,
                          height: 36,
                        ),
                        padding: EdgeInsets.zero,
                        onPressed: onLikeTap,
                        icon: Icon(
                          isLiked
                              ? Icons.favorite_rounded
                              : Icons.favorite_border_rounded,
                          color: isLiked
                              ? colorScheme.error
                              : colorScheme.onSurfaceVariant,
                          size: 22,
                        ),
                      ),
                    IconButton(
                      tooltip: '更多',
                      constraints: const BoxConstraints.tightFor(
                        width: 36,
                        height: 36,
                      ),
                      padding: EdgeInsets.zero,
                      onPressed: () {
                        showSongActionSheet(
                          context: context,
                          song: song,
                          actions: [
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
                            SongSheetAction(
                              icon: Icons.person_rounded,
                              title: '查看歌手',
                              onTap: onViewArtist,
                            ),
                            if (player.downloadController != null)
                              SongSheetAction(
                                icon:
                                    player.downloadController!.isDownloaded(
                                      song,
                                    )
                                    ? Icons.download_done_rounded
                                    : Icons.download_rounded,
                                title:
                                    player.downloadController!.isDownloaded(
                                      song,
                                    )
                                    ? '已下载'
                                    : '下载',
                                onTap: () => player.downloadController!
                                    .download(song, player.audioQuality),
                              ),
                          ],
                        );
                      },
                      icon: const Icon(Icons.more_horiz_rounded),
                      iconSize: 21,
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 新歌速递横向区块。
class _TopSongRail extends StatelessWidget {
  const _TopSongRail({required this.songs, required this.onPlay});

  final List<Song> songs;
  final ValueChanged<Song> onPlay;

  @override
  Widget build(BuildContext context) {
    return AppHorizontalRail<Song>(
      title: '新歌速递',
      items: songs,
      height: 188,
      itemWidth: 136,
      topPadding: 0,
      padding: EdgeInsets.zero,
      headerPadding: EdgeInsets.zero,
      itemBuilder: (context, song) =>
          _TopSongCard(song: song, onTap: () => onPlay(song)),
    );
  }
}

class _TopSongCard extends StatelessWidget {
  const _TopSongCard({required this.song, required this.onTap});

  final Song song;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 136.0;
        return InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Artwork(
                url: song.coverUrl,
                size: size,
                borderRadius: AppRadius.md,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                song.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 2),
              Text(
                song.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 新碟上架横向区块。
class _TopAlbumRail extends StatelessWidget {
  const _TopAlbumRail({required this.albums, required this.onTap});

  final List<TopAlbumItem> albums;
  final ValueChanged<TopAlbumItem> onTap;

  @override
  Widget build(BuildContext context) {
    if (albums.isEmpty) return const SizedBox.shrink();
    return AppHorizontalRail<TopAlbumItem>(
      title: '新碟上架',
      items: albums,
      height: 188,
      itemWidth: 136,
      topPadding: 0,
      padding: EdgeInsets.zero,
      headerPadding: EdgeInsets.zero,
      itemBuilder: (context, album) =>
          _TopAlbumCard(album: album, onTap: () => onTap(album)),
    );
  }
}

class _TopAlbumCard extends StatelessWidget {
  const _TopAlbumCard({required this.album, required this.onTap});

  final TopAlbumItem album;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 136.0;
        return InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Artwork(
                url: album.coverUrl,
                size: size,
                borderRadius: AppRadius.md,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                album.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 2),
              Text(
                album.singerName ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 探索发现中的 6 组推荐歌曲。
class _RecommendedSongCardRail extends StatelessWidget {
  const _RecommendedSongCardRail({required this.cards, required this.onTap});

  final List<RecommendedSongCard> cards;
  final ValueChanged<RecommendedSongCard> onTap;

  @override
  Widget build(BuildContext context) {
    return AppHorizontalRail<RecommendedSongCard>(
      title: '推荐歌曲',
      items: cards,
      height: 188,
      itemWidth: 136,
      topPadding: 0,
      padding: EdgeInsets.zero,
      headerPadding: EdgeInsets.zero,
      itemBuilder: (context, card) =>
          _RecommendedSongCardTile(card: card, onTap: () => onTap(card)),
    );
  }
}

class _RecommendedSongCardTile extends StatelessWidget {
  const _RecommendedSongCardTile({required this.card, required this.onTap});

  final RecommendedSongCard card;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 136.0;
        return InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Artwork(
                url: card.coverUrl,
                size: size,
                borderRadius: AppRadius.md,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                card.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 2),
              Text(
                card.description?.trim().isNotEmpty == true
                    ? card.description!
                    : card.songSummary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _PlaylistRail extends StatefulWidget {
  const _PlaylistRail({required this.playlists, required this.onTap});

  final List<PlaylistSummary> playlists;
  final ValueChanged<PlaylistSummary> onTap;

  @override
  State<_PlaylistRail> createState() => _PlaylistRailState();
}

class _PlaylistRailState extends State<_PlaylistRail> {
  static const _collapsedCount = 6;
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final playlists = widget.playlists;
    if (playlists.isEmpty) {
      return const SizedBox.shrink();
    }

    final visible = _expanded
        ? playlists
        : playlists.take(_collapsedCount).toList();

    return AppHorizontalRail<PlaylistSummary>(
      title: '推荐歌单',
      items: visible,
      height: 224,
      itemWidth: 148,
      topPadding: 0,
      padding: EdgeInsets.zero,
      headerPadding: EdgeInsets.zero,
      action: playlists.length > _collapsedCount
          ? TextButton.icon(
              onPressed: () => setState(() => _expanded = !_expanded),
              icon: Icon(
                _expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 18,
              ),
              label: Text(_expanded ? '收起' : '展开全部'),
            )
          : null,
      itemBuilder: (context, playlist) => _PlaylistCard(
        playlist: playlist,
        onTap: () => widget.onTap(playlist),
      ),
    );
  }
}

class _PlaylistCard extends StatelessWidget {
  const _PlaylistCard({required this.playlist, required this.onTap});

  final PlaylistSummary playlist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 148.0;

        return InkWell(
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Artwork(
                url: playlist.coverUrl,
                size: size,
                borderRadius: AppRadius.md,
              ),
              const SizedBox(height: AppSpacing.sm),
              SizedBox(
                height: 40,
                child: Text(
                  playlist.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(
                    context,
                  ).textTheme.titleSmall?.copyWith(height: 1.16),
                ),
              ),
              const SizedBox(height: 2),
              Text(
                playlist.subtitle ?? _playCount(playlist.playCount),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _RadioSection extends StatefulWidget {
  const _RadioSection({required this.api, required this.player});

  final MusicApi api;
  final PlayerController player;

  @override
  State<_RadioSection> createState() => _RadioSectionState();
}

class _RadioSectionState extends State<_RadioSection> {
  static Future<_RadioData>? _cachedFuture;

  late Future<_RadioData> _future;
  String? _loadingStationId;

  @override
  void initState() {
    super.initState();
    _future = _cachedFuture ??= _load();
  }

  Future<_RadioData> _load() async {
    final results = await Future.wait([
      widget.api.fmRecommendedStations(),
      widget.api.fmClassGroups(),
    ]);
    final recommended = results[0] as List<FmStation>;
    final groups = results[1] as List<FmClassGroup>;
    final imageIds =
        [...recommended, ...groups.expand((group) => group.stations.take(4))]
            .where((station) => station.artworkUrl == null)
            .map((station) => station.id)
            .toList();
    final images = await widget.api.fmImages(imageIds);

    FmStation applyImage(FmStation station) {
      final image = images[station.id];
      return image == null ? station : station.mergeImage(image);
    }

    return _RadioData(
      recommended: recommended.map(applyImage).toList(),
      groups: groups
          .map(
            (group) => FmClassGroup(
              id: group.id,
              name: group.name,
              stations: group.stations.map(applyImage).toList(),
            ),
          )
          .toList(),
    );
  }

  Future<void> _refresh() async {
    final future = _load();
    _cachedFuture = future;
    setState(() {
      _future = future;
    });
    await future;
  }

  Future<void> _playStation(FmStation station) async {
    if (_loadingStationId != null) {
      return;
    }

    setState(() => _loadingStationId = station.id);
    try {
      final songs = await widget.api.fmSongs(station);
      final queue = songs.isEmpty ? station.previewSongs : songs;
      if (!mounted) {
        return;
      }
      if (queue.isEmpty) {
        Toast.info('这个电台暂时没有可播放歌曲');
        return;
      }
      widget.player.playSong(queue.first, queue: queue);
    } catch (error) {
      if (!mounted) {
        return;
      }
      Toast.error('电台加载失败：$error');
    } finally {
      if (mounted) {
        setState(() => _loadingStationId = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final isLandscape = screenSize.width > screenSize.height;
    // 电台双卡+网格布局是车机专属，普通横屏用原布局。
    final isCarMode = isLandscape && ThemeController.instance.carModeEnabled;

    return FutureBuilder<_RadioData>(
      future: _future,
      builder: (context, snapshot) {
        final data = snapshot.data;
        if (snapshot.connectionState == ConnectionState.waiting &&
            data == null) {
          return const _RadioSkeleton();
        }
        if (data == null && snapshot.hasError) {
          return AppErrorView(
            title: '暂时连接不上音乐服务',
            icon: Icons.wifi_off_rounded,
            message: snapshot.error.toString(),
            onRetry: _refresh,
          );
        }
        final radio = data ?? _RadioData.empty;

        if (isCarMode) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.md),
                  child: AppSectionHeader(
                    title: '推荐电台',
                    action: IconButton.filledTonal(
                      tooltip: '刷新',
                      onPressed: _refresh,
                      icon: const Icon(Icons.refresh_rounded),
                      style: IconButton.styleFrom(
                        fixedSize: const Size.square(42),
                        shape: const CircleBorder(),
                      ),
                    ),
                  ),
                ),
                if (radio.recommended.isNotEmpty)
                  SizedBox(
                    height: 190,
                    child: radio.recommended.length >= 2
                        ? Row(
                            children: [
                              Expanded(
                                child: _RadioHeroCard(
                                  station: radio.recommended[0],
                                  loading:
                                      _loadingStationId ==
                                      radio.recommended[0].id,
                                  onTap: () =>
                                      _playStation(radio.recommended[0]),
                                ),
                              ),
                              const SizedBox(width: AppSpacing.lg),
                              Expanded(
                                child: _RadioHeroCard(
                                  station: radio.recommended[1],
                                  loading:
                                      _loadingStationId ==
                                      radio.recommended[1].id,
                                  onTap: () =>
                                      _playStation(radio.recommended[1]),
                                ),
                              ),
                            ],
                          )
                        : _RadioHeroCard(
                            station: radio.recommended.first,
                            loading:
                                _loadingStationId == radio.recommended.first.id,
                            onTap: () => _playStation(radio.recommended.first),
                          ),
                  ),
                if (radio.recommended.length > 2) ...[
                  const SizedBox(height: 14),
                  _RadioStationGrid(
                    stations: radio.recommended.skip(2).toList(),
                    loadingStationId: _loadingStationId,
                    onTap: _playStation,
                  ),
                ],
                for (final group in radio.groups) ...[
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.md),
                    child: AppSectionHeader(
                      title: group.name,
                      action: Icon(
                        Icons.radio_rounded,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                  ),
                  _RadioStationGrid(
                    stations: group.stations,
                    loadingStationId: _loadingStationId,
                    onTap: _playStation,
                  ),
                ],
                if (radio.recommended.isEmpty && radio.groups.isEmpty)
                  const _RadioEmpty(),
              ],
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AppSectionHeader(
                title: '推荐电台',
                action: IconButton.filledTonal(
                  tooltip: '刷新',
                  onPressed: _refresh,
                  icon: const Icon(Icons.refresh_rounded),
                  style: IconButton.styleFrom(
                    fixedSize: const Size.square(42),
                    shape: const CircleBorder(),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              if (radio.recommended.isNotEmpty)
                _RadioHeroCard(
                  station: radio.recommended.first,
                  loading: _loadingStationId == radio.recommended.first.id,
                  onTap: () => _playStation(radio.recommended.first),
                ),
              if (radio.recommended.length > 1) ...[
                const SizedBox(height: AppSpacing.lg),
                _RadioStationRail(
                  stations: radio.recommended.skip(1).toList(),
                  loadingStationId: _loadingStationId,
                  onTap: _playStation,
                ),
              ],
              for (final group in radio.groups) ...[
                const SizedBox(height: AppSpacing.xxl),
                AppSectionHeader(
                  title: group.name,
                  action: Icon(
                    Icons.radio_rounded,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                _RadioStationRail(
                  stations: group.stations,
                  loadingStationId: _loadingStationId,
                  onTap: _playStation,
                ),
              ],
              if (radio.recommended.isEmpty && radio.groups.isEmpty)
                const _RadioEmpty(),
            ],
          ),
        );
      },
    );
  }
}

class _RadioHeroCard extends StatelessWidget {
  const _RadioHeroCard({
    required this.station,
    required this.loading,
    required this.onTap,
  });

  final FmStation station;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 2.08,
      child: AppPanel(
        borderRadius: AppRadius.lg,
        padding: EdgeInsets.zero,
        onTap: loading ? null : onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (station.bannerUrl ?? station.artworkUrl case final url?)
                Image.network(
                  url,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: .08),
                      Colors.black.withValues(alpha: .72),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Spacer(),
                    Text(
                      station.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      station.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Colors.white.withValues(alpha: .82),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              Positioned(
                right: 14,
                bottom: 14,
                child: _RadioPlayBadge(loading: loading),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RadioStationRail extends StatelessWidget {
  const _RadioStationRail({
    required this.stations,
    required this.loadingStationId,
    required this.onTap,
  });

  final List<FmStation> stations;
  final String? loadingStationId;
  final ValueChanged<FmStation> onTap;

  @override
  Widget build(BuildContext context) {
    if (stations.isEmpty) {
      return const SizedBox.shrink();
    }

    return SizedBox(
      height: 182,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: stations.length,
        separatorBuilder: (_, _) => const SizedBox(width: 13),
        itemBuilder: (context, index) {
          final station = stations[index];
          return _RadioStationCard(
            station: station,
            loading: loadingStationId == station.id,
            onTap: () => onTap(station),
          );
        },
      ),
    );
  }
}

class _RadioStationGrid extends StatelessWidget {
  const _RadioStationGrid({
    required this.stations,
    required this.loadingStationId,
    required this.onTap,
  });

  final List<FmStation> stations;
  final String? loadingStationId;
  final ValueChanged<FmStation> onTap;

  @override
  Widget build(BuildContext context) {
    if (stations.isEmpty) {
      return const SizedBox.shrink();
    }
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      itemCount: stations.length,
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 160,
        mainAxisSpacing: 16,
        crossAxisSpacing: 14,
        childAspectRatio: 0.72,
      ),
      itemBuilder: (context, index) {
        final station = stations[index];
        return _RadioStationCard(
          station: station,
          loading: loadingStationId == station.id,
          onTap: () => onTap(station),
        );
      },
    );
  }
}

class _RadioStationCard extends StatelessWidget {
  const _RadioStationCard({
    required this.station,
    required this.loading,
    required this.onTap,
  });

  final FmStation station;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.md),
      onTap: loading ? null : onTap,
      child: SizedBox(
        width: 120,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              children: [
                Artwork(
                  url: station.artworkUrl,
                  size: 120,
                  borderRadius: AppRadius.md,
                ),
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: .42),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: _RadioPlayBadge(loading: loading, compact: true),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              station.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(height: 1.16),
            ),
            const SizedBox(height: 2),
            Text(
              station.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RadioPlayBadge extends StatelessWidget {
  const _RadioPlayBadge({required this.loading, this.compact = false});

  final bool loading;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final size = compact ? 30.0 : 42.0;
    return SizedBox(
      width: size,
      height: size,
      child: loading
          ? Center(
              child: SizedBox.square(
                dimension: compact ? 16 : 20,
                child: const CircularProgressIndicator(
                  strokeWidth: 2.2,
                  color: Colors.white,
                ),
              ),
            )
          : Icon(
              Icons.play_arrow_rounded,
              color: Colors.white,
              size: compact ? 22 : 30,
              shadows: const [
                Shadow(
                  color: Color(0x99000000),
                  blurRadius: 8,
                  offset: Offset(0, 2),
                ),
              ],
            ),
    );
  }
}

class _RadioSkeleton extends StatelessWidget {
  const _RadioSkeleton();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const _SkeletonBox(width: 112, height: 24, radius: 8),
          const SizedBox(height: 14),
          const _SkeletonBox(width: double.infinity, height: 170, radius: 14),
          const SizedBox(height: 22),
          const _SkeletonBox(width: 90, height: 22, radius: 8),
          const SizedBox(height: 12),
          SizedBox(
            height: 164,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: 3,
              separatorBuilder: (_, _) => const SizedBox(width: 13),
              itemBuilder: (context, index) {
                return _SkeletonBox(
                  width: index == 2 ? 76 : 128,
                  height: 164,
                  radius: 10,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _RadioEmpty extends StatelessWidget {
  const _RadioEmpty();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 46, 10, 70),
      child: Center(
        child: Column(
          children: [
            Icon(
              Icons.radio_rounded,
              size: 42,
              color: colorScheme.primary.withValues(alpha: .72),
            ),
            const SizedBox(height: 12),
            Text(
              '暂无电台内容',
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w900),
            ),
          ],
        ),
      ),
    );
  }
}

// ignore: unused_element
class _RadioUnsupported extends StatelessWidget {
  const _RadioUnsupported();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 54, 28, 166),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.radio_rounded,
            size: 42,
            color: colorScheme.primary.withValues(alpha: .72),
          ),
          const SizedBox(height: 14),
          Text(
            '电台暂不支持',
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 6),
          Text(
            '等接口准备好后再接入这个频道。',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeSkeleton extends StatelessWidget {
  const _HomeSkeleton();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      bottom: false,
      child: _HomeFrame(
        child: Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xl, bottom: 166),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: const [
                        _SkeletonBox(width: 68, height: 12, radius: 6),
                        SizedBox(height: AppSpacing.md),
                        _SkeletonBox(width: 150, height: 38, radius: 8),
                        SizedBox(height: AppSpacing.sm),
                        _SkeletonBox(width: 210, height: 16, radius: 6),
                      ],
                    ),
                  ),
                  _SkeletonBox.circle(size: 40),
                  const SizedBox(width: AppSpacing.sm),
                  _SkeletonBox.circle(size: 40),
                ],
              ),
              const SizedBox(height: AppSpacing.xl),
              const _SkeletonBox(
                width: double.infinity,
                height: 42,
                radius: AppRadius.pill,
              ),
              const SizedBox(height: AppSpacing.md),
              const _SkeletonBox(
                width: double.infinity,
                height: 48,
                radius: AppRadius.pill,
              ),
              const SizedBox(height: AppSpacing.xl),
              const _SkeletonBox(
                width: double.infinity,
                height: 238,
                radius: AppRadius.xxl,
              ),
              const SizedBox(height: AppSpacing.md),
              const _SkeletonBox(
                width: double.infinity,
                height: 62,
                radius: AppRadius.pill,
              ),
              const SizedBox(height: AppSpacing.xxl),
              const _SkeletonBox(width: 154, height: 24, radius: 8),
              const SizedBox(height: AppSpacing.lg),
              for (var index = 0; index < 5; index++) ...[
                Row(
                  children: [
                    const _SkeletonBox(width: 52, height: 52, radius: 8),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: const [
                          _SkeletonBox(
                            width: double.infinity,
                            height: 16,
                            radius: 6,
                          ),
                          SizedBox(height: AppSpacing.sm),
                          _SkeletonBox(width: 140, height: 14, radius: 6),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.sm),
              ],
              const SizedBox(height: AppSpacing.lg),
              SizedBox(
                height: 178,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: 4,
                  separatorBuilder: (_, _) =>
                      const SizedBox(width: AppSpacing.md),
                  itemBuilder: (context, index) =>
                      const _SkeletonBox(width: 136, height: 178, radius: 12),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SkeletonBox extends StatelessWidget {
  const _SkeletonBox({
    required this.width,
    required this.height,
    required this.radius,
  });

  const _SkeletonBox.circle({required double size})
    : width = size,
      height = size,
      radius = size / 2;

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

class _HomeData {
  const _HomeData({
    required this.daily,
    required this.playlists,
    required this.albums,
    this.topSongs = const [],
    this.topAlbums = const [],
    this.recommendedSongCards = const [],
  });

  final DailyRecommend daily;
  final List<PlaylistSummary> playlists;
  final List<AlbumShopItem> albums;
  final List<Song> topSongs;
  final List<TopAlbumItem> topAlbums;
  final List<RecommendedSongCard> recommendedSongCards;
}

class _RadioData {
  const _RadioData({required this.recommended, required this.groups});

  static const empty = _RadioData(recommended: [], groups: []);

  final List<FmStation> recommended;
  final List<FmClassGroup> groups;
}

String _playCount(int? value) {
  if (value == null) {
    return '精选歌单';
  }
  if (value >= 10000) {
    return '${(value / 10000).toStringAsFixed(1)} 万次播放';
  }
  return '$value 次播放';
}

class _CarQuickStatsPills extends StatefulWidget {
  const _CarQuickStatsPills({
    required this.auth,
    required this.player,
    required this.onSwitchToMyTab,
    required this.api,
    this.isSideBySide = false,
  });

  final AuthController auth;
  final PlayerController player;
  final VoidCallback onSwitchToMyTab;
  final MusicApi api;
  final bool isSideBySide;

  @override
  State<_CarQuickStatsPills> createState() => _CarQuickStatsPillsState();
}

class _CarQuickStatsPillsState extends State<_CarQuickStatsPills> {
  int _historyCount = 0;

  @override
  void initState() {
    super.initState();
    _loadHistoryCount();
  }

  Future<void> _loadHistoryCount() async {
    try {
      final count = await widget.player.getPlaybackHistoryCount();
      if (mounted) {
        setState(() {
          _historyCount = count;
        });
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(top: widget.isSideBySide ? 0 : AppSpacing.xl),
      child: Row(
        children: [
          Expanded(
            child: _PillCard(
              title: '已播歌曲',
              value: '$_historyCount',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => PlaybackHistoryPage(
                    api: widget.api,
                    auth: widget.auth,
                    player: widget.player,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _PillCard(
              title: '收藏歌曲',
              value: '${widget.auth.likedCount}',
              onTap: () {
                if (widget.auth.likedPlaylist != null) {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => PlaylistDetailPage(
                        api: widget.api,
                        auth: widget.auth,
                        player: widget.player,
                        playlist: widget.auth.likedPlaylist!,
                      ),
                    ),
                  );
                } else {
                  Toast.info('暂无收藏歌单');
                }
              },
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _PillCard(
              title: '自建歌单',
              value: '${widget.auth.createdPlaylists.length}',
              onTap: widget.onSwitchToMyTab,
            ),
          ),
        ],
      ),
    );
  }
}

class _PillCard extends StatelessWidget {
  const _PillCard({
    required this.title,
    required this.value,
    required this.onTap,
  });

  final String title;
  final String value;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return AppPanel(
      borderRadius: AppRadius.pill,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      onTap: onTap,
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: colorScheme.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.graphic_eq_rounded,
              color: colorScheme.onPrimaryContainer,
              size: 18,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  value,
                  style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Map<String, dynamic> _topAlbumToCache(TopAlbumItem album) => {
  'id': album.id,
  'name': album.name,
  'singerName': album.singerName,
  'coverUrl': album.coverUrl,
  'publishTime': album.publishTime,
  'songCount': album.songCount,
};

TopAlbumItem _topAlbumFromCache(Map<String, dynamic> json) => TopAlbumItem(
  id: (json['id'] as String?) ?? '',
  name: (json['name'] as String?) ?? '未知专辑',
  singerName: json['singerName'] as String?,
  coverUrl: json['coverUrl'] as String?,
  publishTime: json['publishTime'] as String?,
  songCount: json['songCount'] as int?,
);
