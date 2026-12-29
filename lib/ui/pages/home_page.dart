import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../widgets/app_feedback.dart';
import '../widgets/app_section.dart';
import '../widgets/scroll_to_top_button.dart';
import '../design_tokens.dart';

import '../../config/app_config.dart';
import '../../core/playback_queue.dart';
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
import '../widgets/cover_palette.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/retryable_network_image.dart';
import '../widgets/state_selector.dart';
import '../widgets/toast.dart';
import 'app_shell.dart';
import 'artist_detail_page.dart';
import 'playlist_detail_page.dart';
import 'playlist_plaza_page.dart';
import 'scene_music_page.dart';
import 'search_page.dart';
import 'singer_list_page.dart';
import 'song_recognition_page.dart';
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
    this.onSwitchToMyTab,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final CacheService cache;
  final ThemeController theme;
  final DownloadController downloads;
  final LocalMusicController localMusic;

  /// 车机布局快捷入口：切到「我的」页。
  final VoidCallback? onSwitchToMyTab;

  @visibleForTesting
  static void resetAutoPlayForTest() => _HomePageState._hasAutoPlayed = false;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  static ({String user, DateTime savedAt, _HomeData data})? _memory;
  static Future<void>? _cacheWrite;
  _HomeRequest? _home;

  String? get _user {
    final id = widget.auth.session?.userId;
    if (id != null && id.isNotEmpty && id != '0') return id;
    return widget.auth.isLoggedIn ? null : '';
  }

  bool _current(_HomeRequest home) =>
      mounted &&
      identical(home, _home) &&
      home.generation == widget.auth.accountGeneration &&
      home.user == _user;

  static bool _hasAutoPlayed = false;

  final _scrollController = ScrollController();
  late final AppUpdateService _updateService;
  AppVersionInfo? _availableUpdate;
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
  List<SceneModule> _sceneModules = const [];
  var _isLoadingSceneModules = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _updateService = AppUpdateService(widget.api);
    if (!widget.auth.isRestoring || widget.auth.isLoggedIn) _startHome();
    widget.auth.addListener(_handleAuthChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadFmPreviews();
      unawaited(_loadSceneModules());
    });
    if (AppUpdateService.isSupportedPlatform) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _checkForUpdates());
    }
  }

  @override
  void didUpdateWidget(HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.auth != widget.auth) {
      oldWidget.auth.removeListener(_handleAuthChanged);
      widget.auth.addListener(_handleAuthChanged);
    }
    if (oldWidget.auth != widget.auth || oldWidget.api != widget.api) {
      _home = null;
      _resetFm();
      if (!widget.auth.isRestoring || widget.auth.isLoggedIn) _startHome();
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadFmPreviews());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || widget.auth.isRestoring) return;
    final home = _home;
    if (home != null && _current(home) && !_fresh(home.startedAt)) {
      unawaited(_reload(home));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    widget.auth.removeListener(_handleAuthChanged);
    super.dispose();
  }

  void _handleAuthChanged() {
    final home = _home;
    final changed = home?.generation != widget.auth.accountGeneration;
    if (changed) _resetFm();
    if (!widget.auth.isLoggedIn) {
      if (!widget.auth.isRestoring) {
        _memory = null;
        setState(() => _home = null);
      }
      return;
    }
    if (home == null || !_current(home)) {
      setState(_startHome);
    } else if (home.deferredAutoPlay && !widget.auth.isRestoring) {
      home.deferredAutoPlay = false;
      unawaited(_checkAndAutoPlay(home));
    }
    _loadPersonalFmPreview();
    if (changed) _loadShortVideoFmPreview();
  }

  void _startHome() {
    final home = _home = _HomeRequest(_user, widget.auth.accountGeneration);
    final memory = _memory;
    if (memory != null && memory.user == home.user) {
      home.data = memory.data;
      if (_fresh(memory.savedAt)) {
        home.startedAt = memory.savedAt;
        home.pending.clear();
        unawaited(_checkAndAutoPlay(home));
        return;
      }
      unawaited(_load(home));
      return;
    }
    unawaited(_restoreHome(home));
  }

  static bool _fresh(DateTime savedAt) {
    final now = DateTime.now();
    return DateUtils.isSameDay(savedAt, now) &&
        !savedAt.isAfter(now) &&
        now.difference(savedAt) < AppConfig.homeCacheTtl;
  }

  /// 开机自启播放：打开应用后自动加载并播放每日推荐歌单。
  ///
  /// 原实现要求 [PlayerController.currentSong] 为 null 才触发，但应用启动时
  /// main.dart 的 _restorePlaybackState() 总会先从本地/服务端恢复上次播放的
  /// currentSong，导致该条件几乎永远不成立，开关形同虚设。
  /// 改为“当前未在播放”时即触发；同时等待持久化设置恢复完成，
  /// 避免开关尚未从磁盘读出时被误判为关闭。
  Future<void> _checkAndAutoPlay(_HomeRequest home) async {
    if (_hasAutoPlayed || !_current(home)) return;
    final songs = home.data.daily.songs;
    final playbackRestored = songs.isEmpty
        ? context.findAncestorWidgetOfExactType<AppShell>()?.playbackRestored
        : null;
    // 新鲜快照可以立即展示，取链前仍要等本轮登录核对。
    if (home.user != '') {
      try {
        await widget.auth.waitForSession();
      } catch (_) {
        return;
      }
      if (_hasAutoPlayed || !_current(home)) return;
      // 本地凭据就绪到资料读完之间，令牌核对还没开始，等恢复结束再检查。
      if (widget.auth.isRestoring) {
        home.deferredAutoPlay = true;
        return;
      }
    }
    // 等待播放器设置恢复完成（含开机自启开关），最多兜底 2 秒，
    // 防止 SharedPreferences 异常时永久挂起。
    await Future.any([
      widget.player.settingsRestored,
      Future<void>.delayed(const Duration(seconds: 2)),
    ]);
    if (_hasAutoPlayed || !_current(home)) return;
    // 已有歌曲正在播放（例如通知栏/后台恢复），不抢占。
    if (widget.player.isPlaying) {
      _hasAutoPlayed = true;
      return;
    }
    bool canStart() =>
        !_hasAutoPlayed &&
        _current(home) &&
        widget.player.autoPlayOnStartupEnabled &&
        !widget.player.isPlaying &&
        !widget.player.isRecognitionActive &&
        widget.player.canStartAutomatically;
    if (!canStart()) return;
    if (songs.isEmpty) {
      // 每日推荐已成功返回空列表时，预加载上次播放的歌曲。
      // 自启开启时 main.dart 跳过了预加载，这里补上，保证用户仍能手动播放。
      try {
        await playbackRestored;
      } catch (_) {
        return;
      }
      if (!canStart()) return;
      final song = widget.player.currentSong;
      if (song != null) {
        unawaited(widget.player.prepareRestoredSong(expectedSong: song));
      }
      return;
    }
    // 必须推迟到首帧构建完成后执行：_checkAndAutoPlay 会在 initState
    // 阶段被同步调用，此时直接调用 playSong 会触发 notifyListeners()，
    // 违反 Flutter "build 阶段不能触发 setState/notifyListeners" 规则。
    // 叠加 Windows 平台 just_audio 的 WinRT MediaPlayer COM 线程在应用
    // 启动早期尚未完全就绪，立即 setUrl()/play() 会与 UI 渲染竞争，
    // 导致 "Lost connection to device" 进程崩溃。
    // Windows 上额外延迟 300ms 让 native 层完全稳定后再启动播放。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_hasAutoPlayed || !_current(home)) return;
      final delay = !kIsWeb && Platform.isWindows
          ? const Duration(milliseconds: 300)
          : Duration.zero;
      Future<void>.delayed(delay, () {
        // 二次校验：等待期间用户可能已手动开始播放或关闭开关。
        if (!canStart()) return;
        _hasAutoPlayed = true;
        widget.player.playSong(
          songs.first,
          queue: List<Song>.of(songs),
          userInitiated: false,
        );
      });
    });
  }

  Future<void> _load(_HomeRequest home) async {
    if (widget.auth.isRestoring && widget.auth.isLoggedIn) {
      try {
        await widget.auth.waitForSession();
      } catch (_) {
        if (_current(home)) {
          setState(() {
            home.pending.clear();
            home.sessionFailed = true;
          });
        }
        return;
      }
    }
    if (!_current(home)) return;
    // 只有下拉刷新指示器需要等整轮结束。每栏自行交付结果。
    await Future.wait(
      _HomeSection.values.map((section) => _loadSection(home, section)),
    );
  }

  Future<void> _loadSection(_HomeRequest home, _HomeSection section) {
    Future<void> fetch<T>(
      Future<T> Function() read,
      _HomeData Function(_HomeData, T) merge,
    ) async {
      final T result;
      try {
        result = await read();
      } catch (_) {
        if (!_current(home)) return;
        setState(() {
          home.pending.remove(section);
          home.failed.add(section);
        });
        return;
      }
      if (!_current(home)) return;
      setState(() {
        // 必须合并到返回时的最新数据，不能用发请求时的旧快照。
        home.data = merge(home.data, result);
        home.pending.remove(section);
        home.failed.remove(section);
      });
      if (section == _HomeSection.daily) unawaited(_checkAndAutoPlay(home));
      if (home.pending.isEmpty && home.failed.isEmpty) {
        unawaited(_saveHome(home));
      }
    }

    final api = widget.api;
    return switch (section) {
      _HomeSection.daily => fetch(
        api.dailyRecommend,
        (data, daily) => data.copyWith(daily: daily),
      ),
      _HomeSection.playlists => fetch(
        api.recommendedPlaylists,
        (data, playlists) => data.copyWith(playlists: playlists),
      ),
      _HomeSection.albums => fetch(
        api.albumShop,
        (data, albums) => data.copyWith(albums: albums),
      ),
      _HomeSection.topSongs => fetch(
        api.topSongs,
        (data, songs) => data.copyWith(topSongs: songs),
      ),
      _HomeSection.topAlbums => fetch(
        () => api.topAlbums(pageSize: 10),
        (data, albums) => data.copyWith(topAlbums: albums),
      ),
      _HomeSection.cards => fetch(
        api.recommendedSongCards,
        (data, cards) => data.copyWith(recommendedSongCards: cards),
      ),
    };
  }

  void _retry(_HomeRequest home, _HomeSection section) {
    if (!_current(home) ||
        !home.failed.contains(section) ||
        home.pending.contains(section)) {
      return;
    }
    setState(() => home.pending.add(section));
    unawaited(_loadSection(home, section));
  }

  Future<void> _saveHome(_HomeRequest home) async {
    final user = home.user;
    if (!_current(home) || user == null || !_fresh(home.startedAt)) return;
    final data = home.data;
    _memory = (user: user, savedAt: DateTime.now(), data: data);
    if (user.isEmpty) return;
    // 所有账号和页面共用一个磁盘键。只排队写完整结果，不让写入阻塞点播。
    final auth = widget.auth;
    final cache = widget.cache;
    final previous = _cacheWrite;
    Future<void> write() async {
      await previous;
      // 重建的首页可能已复用这份完整快照。出队时核对快照和账号，
      // 否则原页面销毁会丢掉新账号的写入，只留下前一账号的旧值。
      if (auth.session?.userId != user ||
          !identical(_memory?.data, data) ||
          !_fresh(home.startedAt)) {
        return;
      }
      try {
        await cache.write('cache_home', {
          'userId': user,
          'daily': data.daily.toCache(),
          'playlists': data.playlists.map((p) => p.toCache()).toList(),
          'albums': data.albums.map((a) => a.toCache()).toList(),
          'topSongs': data.topSongs.map((song) => song.toCache()).toList(),
          'topAlbums': data.topAlbums.map(_topAlbumToCache).toList(),
          'recommendedSongCards': data.recommendedSongCards
              .map((card) => card.toCache())
              .toList(),
        });
      } catch (error) {
        debugPrint('首页缓存写入失败：$error');
      }
    }

    final current = _cacheWrite = write();
    await current;
    if (identical(current, _cacheWrite)) _cacheWrite = null;
  }

  Future<void> _restoreHome(_HomeRequest home) async {
    final user = home.user;
    if (user == null || user.isEmpty) return _load(home);
    final cached = await widget.cache.read<_HomeData?>(
      'cache_home',
      decode: (json) =>
          json['userId'] == user ? _homeDataFromCache(json) : null,
      ttl: AppConfig.homeCacheTtl,
    );
    if (!_current(home)) return;
    final data = cached?.data;
    if (data != null) {
      final savedAt = cached!.savedAt;
      setState(() => home.data = data);
      if (savedAt != null && _fresh(savedAt)) {
        home.startedAt = savedAt;
        home.pending.clear();
        _memory = (user: user, savedAt: savedAt, data: data);
        unawaited(_checkAndAutoPlay(home));
        return;
      }
    }
    return _load(home);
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

  Future<void> _reload(_HomeRequest previous) {
    final home = _HomeRequest(
      previous.user,
      previous.generation,
      data: previous.data,
    );
    setState(() => _home = home);
    return _load(home);
  }

  Future<void> _refresh() async {
    final home = _home;
    if (home == null || !_current(home)) return;
    final future = _reload(home);
    final fmFuture = !widget.player.isPersonalFmActive
        ? _loadPersonalFmPreview(force: true)
        : Future<void>.value();
    final shortVideoFuture = _loadShortVideoFmPreview(force: true);
    final sceneFuture = _loadSceneModules();
    await Future.wait([future, fmFuture, shortVideoFuture, sceneFuture]);
  }

  /// 首页「场景音乐」海报区的模块数据。
  ///
  /// 属于附加发现内容：接口失败时保持隐藏，不影响推荐加载与错误态；不写入
  /// 推荐缓存，每次进入首页或下拉刷新时重新拉取。
  Future<void> _loadSceneModules() async {
    if (_isLoadingSceneModules) return;
    _isLoadingSceneModules = true;
    try {
      final modules = await widget.api.sceneModules();
      if (!mounted) return;
      setState(() => _sceneModules = modules);
    } catch (_) {
      // 静默忽略：拿不到场景模块就不显示该区块
    } finally {
      _isLoadingSceneModules = false;
    }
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

  void _openPlaylistPlaza() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistPlazaPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
        ),
      ),
    );
  }

  void _openSceneMusic() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SceneMusicPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
        ),
      ),
    );
  }

  void _openSceneModule(SceneModule module) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SceneMusicPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          initialModuleId: module.id,
        ),
      ),
    );
  }

  void _openFeaturedArtist(ArtistRef artist) {
    if (artist.name.trim().isEmpty) return;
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

  void _openSingerList() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SingerListPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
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

  void _openDailyAll(List<Song> songs) {
    if (songs.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: PlaylistSummary(
            id: 'daily-recommend',
            title: '潮流尝鲜',
            subtitle: '每日推荐 · 为你精选',
            coverUrl: songs.first.coverUrl,
            songCount: songs.length,
          ),
          initialSongs: songs,
          readOnly: true,
        ),
      ),
    );
  }

  void _playSong(Song song, List<Song> queue) {
    widget.player.playSong(song, queue: List<Song>.of(queue));
  }

  void _resetFm() {
    _isStartingPersonalFm = false;
    _isLoadingPersonalFmPreview = false;
    _hasRequestedPersonalFmPreview = false;
    _personalFmPreviewSongs = const [];
    _isStartingShortVideoFm = false;
    _isLoadingShortVideoFmPreview = false;
    _hasRequestedShortVideoFmPreview = false;
    _shortVideoFmPreviewSongs = const [];
  }

  void _loadFmPreviews() {
    if (!mounted || !widget.auth.isLoggedIn) return;
    _loadPersonalFmPreview();
    _loadShortVideoFmPreview();
  }

  // 同账号下拉不撤销点播，切号后旧回调也不能清掉新账号的加载标志。
  bool Function() _fmGuard() {
    final auth = widget.auth;
    final generation = auth.accountGeneration;
    return () =>
        mounted &&
        widget.auth == auth &&
        widget.auth.accountGeneration == generation;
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

    final current = _fmGuard();
    _hasRequestedPersonalFmPreview = true;
    setState(() => _isLoadingPersonalFmPreview = true);
    try {
      final songs = await widget.api.personalFm();
      if (!current() || !widget.auth.isLoggedIn) {
        return;
      }
      setState(() => _personalFmPreviewSongs = songs);
    } catch (_) {
      if (current()) _hasRequestedPersonalFmPreview = false;
    } finally {
      if (current()) {
        setState(() => _isLoadingPersonalFmPreview = false);
      }
    }
  }

  Future<void> _startPersonalFm() async {
    if (_isStartingPersonalFm) {
      return;
    }
    if (!widget.auth.isLoggedIn) {
      Toast.info('登录后才能使用私人 FM');
      return;
    }
    if (widget.player.isPersonalFmActive &&
        _user != null &&
        _user == widget.api.userId.value) {
      await widget.player.togglePlay();
      return;
    }

    final current = _fmGuard();
    setState(() => _isStartingPersonalFm = true);
    try {
      await widget.player.startPersonalFm(
        initialSongs: _personalFmPreviewSongs,
        onError: (message) {
          if (current()) Toast.error(message);
        },
      );
    } finally {
      if (current()) {
        setState(() => _isStartingPersonalFm = false);
      }
    }
  }

  void _openArtist(Song song) {
    if (song.source != SongSource.kugou) {
      Toast.info(
        song.source == SongSource.local ? '本地歌曲暂不支持查看歌手' : '其他平台歌曲暂不支持查看歌手',
      );
      return;
    }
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

    final current = _fmGuard();
    _hasRequestedShortVideoFmPreview = true;
    setState(() => _isLoadingShortVideoFmPreview = true);
    try {
      final songs = await widget.api.fmSongs(_shortVideoFmStation);
      if (!current()) {
        return;
      }
      if (songs.isNotEmpty) {
        setState(() => _shortVideoFmPreviewSongs = songs);
      } else {
        _hasRequestedShortVideoFmPreview = false;
      }
    } catch (_) {
      if (current()) _hasRequestedShortVideoFmPreview = false;
    } finally {
      if (current()) {
        setState(() => _isLoadingShortVideoFmPreview = false);
      }
    }
  }

  Future<void> _startShortVideoFm() async {
    if (_isStartingShortVideoFm) {
      return;
    }
    final current = _fmGuard();
    setState(() => _isStartingShortVideoFm = true);
    try {
      // 每次点击取新批次，首页预览只用于展示（issue #194）。
      final result = await widget.player.playFmStation(
        _shortVideoFmStation,
        isMounted: current,
        isStillValid: current,
      );
      if (!current() || result == null) return;
      if (result.songs.isEmpty) {
        Toast.info('短视频热门歌电台暂时没有可播放歌曲');
        return;
      }
      setState(() {
        _shortVideoFmPreviewSongs = result.songs;
        _hasRequestedShortVideoFmPreview = true;
      });
      await result.playback;
    } catch (error) {
      if (current()) {
        Toast.error('短视频热门歌加载失败：$error');
      }
    } finally {
      if (current()) {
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
    final home = _home;
    final data = home?.data ?? const _HomeData();
    final hasFmPreview =
        _personalFmPreviewSongs.isNotEmpty ||
        _shortVideoFmPreviewSongs.isNotEmpty;

    return Stack(
      children: [
        Positioned.fill(
          child: RefreshIndicator(
            key: ValueKey(home?.user),
            onRefresh: _refresh,
            child: CustomScrollView(
              controller: _scrollController,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                if (home == null ||
                    !_current(home) ||
                    (!data.hasContent &&
                        home.pending.contains(_HomeSection.daily) &&
                        home.failed.isEmpty))
                  const SliverToBoxAdapter(child: _HomeSkeleton())
                else if (!data.hasContent &&
                    !hasFmPreview &&
                    home.pending.isEmpty &&
                    (home.sessionFailed ||
                        (home.failed.length > 1 &&
                            home.failed.contains(_HomeSection.daily))))
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: AppErrorView(
                      title: '暂时连接不上音乐服务',
                      icon: Icons.wifi_off_rounded,
                      message: '请检查网络连接后重试',
                      onRetry: _refresh,
                    ),
                  )
                else ...[
                  SliverToBoxAdapter(
                    child: _HomeFrame(
                      child: _RecommendHeader(
                        auth: widget.auth,
                        albums: data.albums,
                        onSwitchToMyTab: widget.onSwitchToMyTab ?? () {},
                        onPersonalFmPlay: _startPersonalFm,
                        isPersonalFmLoading:
                            _isStartingPersonalFm ||
                            _isLoadingPersonalFmPreview,
                        personalFmPreviewSong: _personalFmPreviewSongs.isEmpty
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
                  if (home.sessionFailed || home.failed.isNotEmpty)
                    SliverToBoxAdapter(
                      child: _HomeFrame(
                        child: Wrap(
                          children: [
                            if (home.sessionFailed)
                              TextButton(
                                onPressed: _refresh,
                                child: const Text('重新加载首页'),
                              ),
                            for (final section in home.failed)
                              TextButton.icon(
                                onPressed: home.pending.contains(section)
                                    ? null
                                    : () => _retry(home, section),
                                icon: const Icon(Icons.refresh_rounded),
                                label: Text('重试${section.label}'),
                              ),
                          ],
                        ),
                      ),
                    ),
                  SliverToBoxAdapter(
                    child: _HomeFrame(
                      child: _RecommendContentView(
                        data: data,
                        auth: widget.auth,
                        player: widget.player,
                        onPlay: (song, queue) {
                          if (_current(home)) _playSong(song, queue);
                        },
                        onLikeTap: (song) =>
                            FavoriteAction.toggle(context, widget.auth, song),
                        onViewArtist: _openArtist,
                        onOpenPlaylist: _openPlaylist,
                        onOpenTopAlbum: _openTopAlbum,
                        onOpenRecommendedSongCard: _openRecommendedSongCard,
                        onOpenDailyAll: _openDailyAll,
                        sceneModules: _sceneModules,
                        onOpenPlaylistPlaza: _openPlaylistPlaza,
                        onOpenSceneMusic: _openSceneMusic,
                        onOpenSceneModule: _openSceneModule,
                        onOpenFeaturedArtist: _openFeaturedArtist,
                        onOpenSingerList: _openSingerList,
                        onPersonalFmPlay: _startPersonalFm,
                        isPersonalFmLoading:
                            _isStartingPersonalFm ||
                            _isLoadingPersonalFmPreview,
                        personalFmPreviewSong: _personalFmPreviewSongs.isEmpty
                            ? null
                            : _personalFmPreviewSongs.first,
                        personalFmPreviewSongs: _personalFmPreviewSongs,
                        shortVideoFmPreviewSongs: _shortVideoFmPreviewSongs,
                      ),
                    ),
                  ),
                  const SliverToBoxAdapter(child: SizedBox(height: 166)),
                ],
              ],
            ),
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
    required this.onSwitchToMyTab,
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
  final VoidCallback onSwitchToMyTab;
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

  Route<void> _searchRoute([String keyword = '']) => MaterialPageRoute(
    builder: (_) => SearchPage(
      api: api,
      auth: auth,
      player: player,
      initialKeyword: keyword,
    ),
  );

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
        _HeaderCircleButton(
          tooltip: '听歌识曲',
          icon: Icons.graphic_eq_rounded,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (context) => SongRecognitionPage(
                player: player,
                auth: auth,
                onSearchSong: (query) =>
                    Navigator.of(context).pushReplacement(_searchRoute(query)),
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        _HeaderCircleButton(
          tooltip: '搜索',
          icon: Icons.search_rounded,
          onTap: () => Navigator.of(context).push(_searchRoute()),
        ),
        const SizedBox(width: AppSpacing.sm),
        _HeaderCircleButton(
          tooltip: '设置',
          icon: Icons.settings_rounded,
          onTap: onSettingsTap,
        ),
      ],
    );

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: EdgeInsets.only(
          top: isCarMode ? AppSpacing.sm : AppSpacing.lg,
          bottom: isCarMode ? AppSpacing.lg : AppSpacing.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isCarMode)
              ListenableSelector<String?>(
                listenable: auth,
                selector: () => auth.profile?.nickname.trim(),
                child: headerActions,
                builder: (context, nickname, trailing) {
                  final greeting = _homeGreeting(DateTime.now().hour);
                  final subtitle = nickname == null || nickname.isEmpty
                      ? '$greeting，今天想听点什么？'
                      : '$greeting，$nickname';
                  return AppPageTitle(
                    title: '发现',
                    subtitle: subtitle,
                    trailing: trailing,
                  );
                },
              ),
            if (updateVersion != null) ...[
              const SizedBox(height: AppSpacing.md),
              AppUpdateBanner(
                version: updateVersion!,
                onTap: onUpdateTap,
                onClose: onUpdateClose,
              ),
            ],
            if (isCarMode) ...[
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
                        onSwitchToMyTab: onSwitchToMyTab,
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
                _CarQuickStatsPills(
                  auth: auth,
                  player: player,
                  onSwitchToMyTab: onSwitchToMyTab,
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

class _HeaderCircleButton extends StatelessWidget {
  const _HeaderCircleButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: tooltip,
      onPressed: onTap,
      style: IconButton.styleFrom(
        fixedSize: const Size.square(42),
        backgroundColor: colorScheme.surfaceContainerHighest.withValues(
          alpha: .66,
        ),
        foregroundColor: colorScheme.onSurface,
        shape: const CircleBorder(),
      ),
      icon: Icon(icon, size: 21),
    );
  }
}

String _homeGreeting(int hour) {
  if (hour < 6) return '夜深了';
  if (hour < 12) return '早上好';
  if (hour < 18) return '下午好';
  return '晚上好';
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
    return ListenableSelector<
      ({bool fmActive, String? fmSongKey, bool fmLoading, bool fmPlaying})
    >(
      listenable: player,
      selector: () {
        final fmActive = player.isPersonalFmActive;
        final song = fmActive ? player.currentSong : null;
        return (
          fmActive: fmActive,
          fmSongKey: song == null ? null : '${song.hash}|${song.coverUrl}',
          fmLoading: player.isLoadingPersonalFm,
          fmPlaying: fmActive && player.isPlaying,
        );
      },
      builder: (context, state, _) {
        final currentFmSong = state.fmActive
            ? player.currentSong
            : personalFmPreviewSong;
        final heroImageUrl =
            currentFmSong?.coverUrl ??
            (albums.isNotEmpty ? albums.first.coverUrl : null);
        final personalFmLoading = isPersonalFmLoading || state.fmLoading;
        final personalFmPlaying = state.fmPlaying;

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
                              cacheWidth: 720,
                              cacheHeight: 720,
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
    required this.onOpenDailyAll,
    required this.sceneModules,
    required this.onOpenPlaylistPlaza,
    required this.onOpenSceneMusic,
    required this.onOpenSceneModule,
    required this.onOpenFeaturedArtist,
    required this.onOpenSingerList,
    required this.onPersonalFmPlay,
    required this.isPersonalFmLoading,
    required this.personalFmPreviewSong,
    required this.personalFmPreviewSongs,
    required this.shortVideoFmPreviewSongs,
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
  final ValueChanged<List<Song>> onOpenDailyAll;
  final List<SceneModule> sceneModules;
  final VoidCallback onOpenPlaylistPlaza;
  final VoidCallback onOpenSceneMusic;
  final ValueChanged<SceneModule> onOpenSceneModule;
  final ValueChanged<ArtistRef> onOpenFeaturedArtist;
  final VoidCallback onOpenSingerList;
  final VoidCallback onPersonalFmPlay;
  final bool isPersonalFmLoading;
  final Song? personalFmPreviewSong;
  final List<Song> personalFmPreviewSongs;
  final List<Song> shortVideoFmPreviewSongs;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isCarMode =
        size.width > size.height && ThemeController.instance.carModeEnabled;

    final discovery = <Widget>[
      if (!isCarMode) ...[
        _DiscoveryHeroRail(
          player: player,
          songs: personalFmPreviewSongs.isNotEmpty
              ? personalFmPreviewSongs
              : (shortVideoFmPreviewSongs.isNotEmpty
                    ? shortVideoFmPreviewSongs
                    : data.daily.songs),
          onPersonalFmPlay: onPersonalFmPlay,
          isPersonalFmLoading: isPersonalFmLoading,
          personalFmPreviewSong: personalFmPreviewSong,
          onPlay: onPlay,
        ),
        const SizedBox(height: AppSpacing.xxl),
      ],
      if (sceneModules.isNotEmpty) ...[
        _SceneRail(
          modules: sceneModules,
          onTap: onOpenSceneModule,
          onOpenAll: onOpenSceneMusic,
        ),
        const SizedBox(height: AppSpacing.xxl),
      ],
      if (data.daily.songs.isNotEmpty) ...[
        _DiscoverySongSection(
          songs: data.daily.songs,
          auth: auth,
          player: player,
          onPlay: onPlay,
          onLikeTap: onLikeTap,
          onViewArtist: onViewArtist,
          onOpenAll: () => onOpenDailyAll(data.daily.songs),
        ),
        const SizedBox(height: AppSpacing.xxl),
      ],
      if (data.topAlbums.isNotEmpty) ...[
        _DiscoveryBanner(
          title: data.topAlbums.first.name,
          subtitle: data.topAlbums.first.singerName ?? '',
          coverUrl: data.topAlbums.first.coverUrl,
          onTap: () => onOpenTopAlbum(data.topAlbums.first),
        ),
        const SizedBox(height: AppSpacing.xxl),
      ] else if (data.playlists.isNotEmpty) ...[
        _DiscoveryBanner(
          title: data.playlists.first.title,
          subtitle: data.playlists.first.subtitle ?? '精选歌单',
          coverUrl: data.playlists.first.coverUrl,
          onTap: () => onOpenPlaylist(data.playlists.first),
        ),
        const SizedBox(height: AppSpacing.xxl),
      ],
    ];

    final featuredArtists = _featuredArtistsIn(data.topSongs);
    final leftChildren = _withRailSpacing([
      if (data.playlists.isNotEmpty)
        _PlaylistRail(
          playlists: data.playlists,
          onTap: onOpenPlaylist,
          onOpenPlaza: onOpenPlaylistPlaza,
        ),
      if (data.topSongs.isNotEmpty)
        _TopSongRail(
          songs: data.topSongs,
          onPlay: (song) => onPlay(song, data.topSongs),
        ),
    ]);
    final rightChildren = _withRailSpacing([
      if (featuredArtists.isNotEmpty)
        _SingerRail(
          artists: featuredArtists,
          onTap: onOpenFeaturedArtist,
          onOpenAll: onOpenSingerList,
        ),
      if (data.topAlbums.isNotEmpty)
        _TopAlbumRail(albums: data.topAlbums, onTap: onOpenTopAlbum),
      if (data.recommendedSongCards.isNotEmpty)
        _RecommendedSongCardRail(
          cards: data.recommendedSongCards,
          onTap: onOpenRecommendedSongCard,
        ),
    ]);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ...discovery,
        if (leftChildren.isNotEmpty || rightChildren.isNotEmpty)
          LayoutBuilder(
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
                    if (leftChildren.isNotEmpty)
                      const SizedBox(height: AppSpacing.xxl),
                    ...rightChildren,
                  ],
                ],
              );
            },
          ),
      ],
    );
  }
}

/// 首页顶部横向推荐带：红心 Radio 卡片 + 短视频热歌 + 圆形歌单封面。
class _DiscoveryHeroRail extends StatefulWidget {
  const _DiscoveryHeroRail({
    required this.player,
    required this.songs,
    required this.onPersonalFmPlay,
    required this.isPersonalFmLoading,
    required this.personalFmPreviewSong,
    required this.onPlay,
  });

  final PlayerController player;
  final List<Song> songs;
  final VoidCallback onPersonalFmPlay;
  final bool isPersonalFmLoading;
  final Song? personalFmPreviewSong;
  final void Function(Song song, List<Song> queue) onPlay;

  @override
  State<_DiscoveryHeroRail> createState() => _DiscoveryHeroRailState();
}

class _DiscoveryHeroRailState extends State<_DiscoveryHeroRail> {
  int _selectedIndex = 0;

  @override
  void didUpdateWidget(covariant _DiscoveryHeroRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.songs.isEmpty) {
      _selectedIndex = 0;
    } else if (_selectedIndex >= widget.songs.length) {
      _selectedIndex = widget.songs.length - 1;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableSelector<
      ({
        bool fmActive,
        String? fmSongKey,
        String? currentKey,
        bool fmLoading,
        bool fmPlaying,
      })
    >(
      listenable: widget.player,
      selector: () {
        final fmActive = widget.player.isPersonalFmActive;
        final song = fmActive ? widget.player.currentSong : null;
        final current = widget.player.currentSong;
        return (
          fmActive: fmActive,
          fmSongKey: song == null
              ? null
              : '${song.hash}|${song.title}|${song.artist}|${song.coverUrl}',
          currentKey: current == null ? null : trackKey(current),
          fmLoading: widget.player.isLoadingPersonalFm,
          fmPlaying: fmActive && widget.player.isPlaying,
        );
      },
      builder: (context, state, _) {
        final currentFmSong = state.fmActive ? widget.player.currentSong : null;
        // 红心 Radio 播放时使用 FM 会话的实时队列（续杯后会继续增长），
        // 其它情况沿用首页传入的预览/每日歌曲列表。
        final fmQueue = state.fmActive ? widget.player.queue : const <Song>[];
        final songs = fmQueue.isNotEmpty ? fmQueue : widget.songs;
        final currentSong = widget.player.currentSong;
        final followIndex = currentSong == null
            ? -1
            : songs.indexWhere(
                (song) => song.matchesPlaybackTrack(currentSong),
              );
        final selectedSong = songs.isEmpty
            ? null
            : songs[_selectedIndex.clamp(0, songs.length - 1)];
        final heroSong =
            currentFmSong ?? selectedSong ?? widget.personalFmPreviewSong;
        final fmLoading = widget.isPersonalFmLoading || state.fmLoading;
        final fmPlaying = state.fmPlaying;

        return SizedBox(
          height: 150,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // 左侧红心 Radio 卡片固定不动；右侧歌曲封面卡片可横向滑动，
              // 第一张圆形封面有一半压在卡片下方，卡片右侧磨砂透出模糊封面。
              Positioned(
                left: 178 - 75,
                right: 0,
                top: 0,
                bottom: 0,
                child: _SongCoverCarousel(
                  songs: songs,
                  followIndex: followIndex >= 0 ? followIndex : null,
                  onSelected: (index) {
                    if (index != _selectedIndex) {
                      setState(() => _selectedIndex = index);
                    }
                  },
                  onPlay: widget.onPlay,
                ),
              ),
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: 178,
                child: _RadioCard(
                  subtitle: heroSong == null
                      ? '根据你的口味持续更新'
                      : '${heroSong.artist} - ${heroSong.title}',
                  coverUrl: heroSong?.coverUrl,
                  loading: fmLoading,
                  playing: fmPlaying,
                  onTap: fmLoading ? null : widget.onPersonalFmPlay,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 横向滑动的歌曲封面卡片：松手吸附到最近的歌曲并播放。
///
/// [followIndex] 由播放器当前歌曲算出：曲终自动切歌（含红心 Radio 续播下一首）
/// 时海报自动滚动到对应封面，不触发重新点播。
class _SongCoverCarousel extends StatefulWidget {
  const _SongCoverCarousel({
    required this.songs,
    required this.onPlay,
    this.onSelected,
    this.followIndex,
  });

  final List<Song> songs;
  final void Function(Song song, List<Song> queue) onPlay;
  final ValueChanged<int>? onSelected;
  final int? followIndex;

  @override
  State<_SongCoverCarousel> createState() => _SongCoverCarouselState();
}

class _SongCoverCarouselState extends State<_SongCoverCarousel> {
  static const _itemExtent = 162.0; // 150 圆形封面 + 12 间距

  final _scrollController = ScrollController();
  int _currentIndex = 0;
  int _lastPlayedIndex = 0;

  /// 已经跟随过的当前曲目标识，避免同一首歌重复触发滚动。
  String? _followedTrackKey;

  /// 自动跟随滚动动画的目标下标；动画期间的滚动结束事件不触发点播。
  int? _pendingFollowIndex;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncFollow();
    });
  }

  @override
  void didUpdateWidget(covariant _SongCoverCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final maxIndex = widget.songs.isEmpty ? 0 : widget.songs.length - 1;
    _currentIndex = _currentIndex.clamp(0, maxIndex);
    _lastPlayedIndex = _lastPlayedIndex.clamp(0, maxIndex);
    if (_followKey() != _followedTrackKey) {
      // didUpdateWidget 在父级构建期间执行，选中回调与滚动推迟到帧后。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncFollow();
      });
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  String? _followKey() {
    final follow = widget.followIndex;
    if (follow == null || follow < 0 || follow >= widget.songs.length) {
      return null;
    }
    return trackKey(widget.songs[follow]);
  }

  /// 跟随播放器的当前歌曲移动到对应海报，不触发重新点播。
  void _syncFollow() {
    final follow = widget.followIndex;
    if (follow == null || follow < 0 || follow >= widget.songs.length) return;
    final key = trackKey(widget.songs[follow]);
    if (key == _followedTrackKey) return;
    _followedTrackKey = key;
    final changed = follow != _currentIndex;
    _currentIndex = follow;
    // 自动跟随不是用户选歌：同步「最近一次点播位置」，滚动结束回调据此跳过点播。
    _lastPlayedIndex = follow;
    if (changed) {
      setState(() {});
      widget.onSelected?.call(follow);
    }
    _scrollToIndex(follow);
  }

  void _scrollToIndex(int index) {
    if (widget.songs.isEmpty) return;
    if (!_scrollController.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToIndex(index);
      });
      return;
    }
    final position = _scrollController.position;
    final target = (index * _itemExtent).clamp(0.0, position.maxScrollExtent);
    if ((position.pixels - target).abs() <= 0.5) return;
    _pendingFollowIndex = index;
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  void _playIndex(int index) {
    if (index < 0 || index >= widget.songs.length) return;
    if (index == _lastPlayedIndex) return;
    _lastPlayedIndex = index;
    widget.onPlay(widget.songs[index], widget.songs);
  }

  void _onScrollEnd(ScrollEndNotification notification) {
    if (!_scrollController.hasClients || widget.songs.isEmpty) {
      _pendingFollowIndex = null;
      return;
    }
    // 自动跟随动画的落点受视口宽窄与列表末尾夹取影响，不按落点重新点播或吸附。
    if (_pendingFollowIndex != null && notification.dragDetails == null) {
      _pendingFollowIndex = null;
      return;
    }
    _pendingFollowIndex = null;
    final position = _scrollController.position;
    final maxExtent = position.maxScrollExtent;
    final offset = position.pixels.clamp(0.0, maxExtent);
    var index = (offset / _itemExtent).round();
    index = index.clamp(0, widget.songs.length - 1);
    final target = (index * _itemExtent).clamp(0.0, maxExtent);
    if ((offset - target).abs() > 0.5) {
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    }
    if (index != _currentIndex) {
      setState(() => _currentIndex = index);
      widget.onSelected?.call(index);
    }
    _playIndex(index);
  }

  void _onTapIndex(int index) {
    if (index == _currentIndex) {
      widget.onSelected?.call(index);
      _lastPlayedIndex = -1;
      _playIndex(index);
      return;
    }
    if (!_scrollController.hasClients) return;
    final target = (index * _itemExtent).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.songs.isEmpty) return const SizedBox.shrink();
    return NotificationListener<ScrollStartNotification>(
      onNotification: (notification) {
        // 用户开始拖动时取消自动跟随标记，落点按用户选择处理。
        if (notification.depth == 0 && notification.dragDetails != null) {
          _pendingFollowIndex = null;
        }
        return false;
      },
      child: NotificationListener<ScrollEndNotification>(
        onNotification: (notification) {
          if (notification.depth == 0) _onScrollEnd(notification);
          return false;
        },
        child: ListView.builder(
          controller: _scrollController,
          scrollDirection: Axis.horizontal,
          physics: const ClampingScrollPhysics(),
          padding: EdgeInsets.zero,
          itemExtent: _itemExtent,
          itemCount: widget.songs.length,
          itemBuilder: (context, index) {
            final song = widget.songs[index];
            return Padding(
              padding: const EdgeInsets.only(right: 12),
              child: GestureDetector(
                onTap: () => _onTapIndex(index),
                child: Tooltip(
                  message: '${song.title} - ${song.artist}',
                  child: ClipOval(
                    child: Artwork(
                      url: song.coverUrl,
                      size: 150,
                      borderRadius: 150,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _RadioCard extends StatefulWidget {
  const _RadioCard({
    required this.subtitle,
    required this.coverUrl,
    required this.loading,
    required this.playing,
    required this.onTap,
  });

  final String subtitle;
  final String? coverUrl;
  final bool loading;
  final bool playing;
  final VoidCallback? onTap;

  @override
  State<_RadioCard> createState() => _RadioCardState();
}

class _RadioCardState extends State<_RadioCard> {
  static const _fallbackAccent = Color(0xFFFF8A3D);

  Color? _accent;

  @override
  void initState() {
    super.initState();
    _refreshAccent();
  }

  @override
  void didUpdateWidget(covariant _RadioCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl) {
      _refreshAccent();
    }
  }

  Future<void> _refreshAccent() async {
    final url = widget.coverUrl;
    final color = await CoverPalette.colorFor(url);
    if (!mounted || widget.coverUrl != url) return;
    setState(() => _accent = color);
  }

  @override
  Widget build(BuildContext context) {
    final accent = _accent ?? _fallbackAccent;
    final light = Color.lerp(accent, Colors.white, .62)!;
    final lighter = Color.lerp(accent, Colors.white, .84)!;
    final subtitleColor = Color.lerp(accent, Colors.black, .55)!;
    final playColor = Color.lerp(accent, Colors.black, .28)!;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.xl),
        onTap: widget.onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.xl),
          child: Stack(
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [light, lighter],
                    ),
                  ),
                ),
              ),
              // 右侧与封面圆重叠的 75px：用同一张封面做模糊，并通过渐变遮罩
              // 从左到右淡入，避免卡片中间出现生硬的颜色断层。
              if (widget.coverUrl != null)
                Positioned(
                  left: 178 - 75,
                  top: 0,
                  bottom: 0,
                  width: 75,
                  child: IgnorePointer(
                    child: RepaintBoundary(
                      child: ClipRect(
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            ShaderMask(
                              shaderCallback: (rect) => const LinearGradient(
                                begin: Alignment.centerLeft,
                                end: Alignment.centerRight,
                                colors: [Colors.transparent, Colors.white],
                                stops: [0.0, 0.6],
                              ).createShader(rect),
                              blendMode: BlendMode.dstIn,
                              child: OverflowBox(
                                alignment: Alignment.centerLeft,
                                minWidth: 150,
                                maxWidth: 150,
                                minHeight: 150,
                                maxHeight: 150,
                                child: ImageFiltered(
                                  imageFilter: ImageFilter.blur(
                                    sigmaX: 14,
                                    sigmaY: 14,
                                  ),
                                  child: Image.network(
                                    widget.coverUrl!,
                                    width: 150,
                                    height: 150,
                                    fit: BoxFit.cover,
                                    cacheWidth: 300,
                                    cacheHeight: 300,
                                    errorBuilder: (_, _, _) =>
                                        const SizedBox.shrink(),
                                  ),
                                ),
                              ),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.centerLeft,
                                  end: Alignment.centerRight,
                                  colors: [
                                    lighter.withValues(alpha: 0),
                                    lighter.withValues(alpha: .28),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          '红心',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w900,
                            height: 1.05,
                            color: Color(0xFF2A1A12),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Icon(
                          Icons.favorite_rounded,
                          size: 18,
                          color: const Color(0xFFFF7A59).withValues(alpha: .9),
                        ),
                      ],
                    ),
                    const Text(
                      'Radio',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        height: 1.05,
                        color: Color(0xFF2A1A12),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      widget.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: subtitleColor,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.bottomRight,
                      child: Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: playColor,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: widget.loading
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Icon(
                                widget.playing
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 24,
                              ),
                      ),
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

/// 首页「潮流尝鲜」歌曲区块：小标题 + 大标题 + 播放/查看全部 + 3 首歌曲。
class _DiscoverySongSection extends StatelessWidget {
  const _DiscoverySongSection({
    required this.songs,
    required this.auth,
    required this.player,
    required this.onPlay,
    required this.onLikeTap,
    required this.onViewArtist,
    required this.onOpenAll,
  });

  final List<Song> songs;
  final AuthController auth;
  final PlayerController player;
  final void Function(Song song, List<Song> queue) onPlay;
  final ValueChanged<Song> onLikeTap;
  final ValueChanged<Song> onViewArtist;
  final VoidCallback onOpenAll;

  @override
  Widget build(BuildContext context) {
    if (songs.isEmpty) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    final preview = songs.take(3).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 2),
          child: Text(
            '宝藏音乐故事 · 为你推荐',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 2, top: 4, bottom: 6),
          child: Row(
            children: [
              Text(
                '潮流尝鲜',
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w900,
                  letterSpacing: -.3,
                ),
              ),
              const SizedBox(width: 10),
              Tooltip(
                message: '播放全部',
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => onPlay(songs.first, songs),
                    child: Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest.withValues(
                          alpha: .8,
                        ),
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.play_arrow_rounded,
                        size: 22,
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '查看全部',
                onPressed: onOpenAll,
                icon: const Icon(Icons.chevron_right_rounded),
              ),
            ],
          ),
        ),
        for (final song in preview)
          _DiscoverySongRow(
            song: song,
            queue: songs,
            onPlay: onPlay,
            auth: auth,
            onLikeTap: () => onLikeTap(song),
            player: player,
            onViewArtist: () => onViewArtist(song),
          ),
      ],
    );
  }
}

class _DiscoverySongRow extends StatelessWidget {
  const _DiscoverySongRow({
    required this.song,
    required this.queue,
    required this.onPlay,
    required this.auth,
    required this.onLikeTap,
    required this.player,
    required this.onViewArtist,
  });

  final Song song;
  final List<Song> queue;
  final void Function(Song song, List<Song> queue) onPlay;
  final AuthController auth;
  final VoidCallback onLikeTap;
  final PlayerController player;
  final VoidCallback onViewArtist;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final albumName = song.albumName?.trim() ?? '';
    final reason = albumName.isEmpty ? '每日推荐 · 为你精选' : '每日推荐 · $albumName';

    // 与旧首页歌曲行一致：响应 player 重建，同时排除语义树规避 Windows AXTree 竞态。
    final artwork = Artwork(
      url: song.coverUrl,
      size: 56,
      borderRadius: AppRadius.md,
    );
    return ExcludeSemantics(
      child: ListenableSelector<({bool active, bool playing})>(
        listenable: player.playbackTrackNotifier,
        selector: () {
          final active =
              song.hash.isNotEmpty && player.currentSong?.hash == song.hash;
          return (active: active, playing: active && player.isPlaying);
        },
        child: artwork,
        builder: (context, trackState, cachedArtwork) {
          final active = trackState.active;
          final activeColor = colorScheme.primary;
          return Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              onTap: () => onPlay(song, queue),
              onLongPress: onViewArtist,
              child: AnimatedContainer(
                duration: AppMotion.fast,
                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
                decoration: BoxDecoration(
                  color: active
                      ? activeColor.withValues(alpha: .07)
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
                            right: 5,
                            bottom: 5,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: colorScheme.surface.withValues(
                                  alpha: .88,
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
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            song.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(
                                  color: active
                                      ? activeColor
                                      : colorScheme.onSurface,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 16,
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
                                      ? activeColor.withValues(alpha: .8)
                                      : colorScheme.onSurface,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            reason,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontSize: 12,
                                ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (song.source == SongSource.kugou)
                      ListenableSelector<bool>(
                        listenable: auth,
                        selector: () => auth.isLiked(song),
                        builder: (context, isLiked, _) {
                          return IconButton(
                            tooltip: isLiked ? '取消收藏' : '收藏',
                            constraints: const BoxConstraints.tightFor(
                              width: 38,
                              height: 38,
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
                          );
                        },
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

/// 首页大幅推荐卡片：封面 + 标题 + 圆形加号按钮。
class _DiscoveryBanner extends StatelessWidget {
  const _DiscoveryBanner({
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final String? coverUrl;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 1.95,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.xxl),
          onTap: onTap,
          child: Ink(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.xxl),
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.xxl),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (coverUrl != null)
                    Image.network(
                      coverUrl!,
                      fit: BoxFit.cover,
                      cacheWidth: 480,
                      cacheHeight: 480,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.black.withValues(alpha: .05),
                          Colors.black.withValues(alpha: .58),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.end,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (subtitle.trim().isNotEmpty) ...[
                                Text(
                                  subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: .82),
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 4),
                              ],
                              Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 26,
                                  fontWeight: FontWeight.w900,
                                  height: 1.1,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Container(
                          width: 44,
                          height: 44,
                          decoration: const BoxDecoration(
                            color: Color(0xFFFFE3D0),
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: const Icon(
                            Icons.add_rounded,
                            color: Color(0xFF2A1A12),
                            size: 26,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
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

/// 在相邻区块之间插入统一间距；空列表不占位。
List<Widget> _withRailSpacing(List<Widget> sections) {
  final children = <Widget>[];
  for (final section in sections) {
    if (children.isNotEmpty) {
      children.add(const SizedBox(height: AppSpacing.xxl));
    }
    children.add(section);
  }
  return children;
}

/// 从新歌速递里挑选带封面的歌手，作为首页「热门歌手」海报区的数据。
List<ArtistRef> _featuredArtistsIn(List<Song> songs) {
  final artists = <ArtistRef>[];
  final seen = <String>{};
  for (final song in songs) {
    for (final artist in song.artists) {
      final avatar = artist.avatarUrl;
      if (avatar == null || avatar.isEmpty) continue;
      if (artist.name.trim().isEmpty) continue;
      final key = artist.id.isNotEmpty ? artist.id : artist.name;
      if (!seen.add(key)) continue;
      artists.add(artist);
      if (artists.length >= 12) return artists;
    }
  }
  return artists;
}

/// 场景音乐海报区：横版海报 + 场景名 + 说明，点击进入对应场景电台。
class _SceneRail extends StatelessWidget {
  const _SceneRail({
    required this.modules,
    required this.onTap,
    required this.onOpenAll,
  });

  final List<SceneModule> modules;
  final ValueChanged<SceneModule> onTap;
  final VoidCallback onOpenAll;

  @override
  Widget build(BuildContext context) {
    if (modules.isEmpty) return const SizedBox.shrink();
    return AppHorizontalRail<SceneModule>(
      title: '场景音乐',
      items: modules,
      height: 172,
      itemWidth: 184,
      topPadding: 0,
      padding: EdgeInsets.zero,
      headerPadding: EdgeInsets.zero,
      action: TextButton(onPressed: onOpenAll, child: const Text('查看全部')),
      itemBuilder: (context, module) =>
          _SceneCard(module: module, onTap: () => onTap(module)),
    );
  }
}

class _SceneCard extends StatelessWidget {
  const _SceneCard({required this.module, required this.onTap});

  static const double _defaultWidth = 184;
  static const double _defaultHeight = 120;

  final SceneModule module;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final moduleTitle = module.title?.trim() ?? '';
    final title = moduleTitle.isNotEmpty ? moduleTitle : module.label;
    final subtitle = module.label.trim().isNotEmpty && module.label != title
        ? module.label
        : module.tags.map((tag) => tag.name).take(3).join(' · ');
    final posterUrl = module.posterUrl;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : _defaultWidth;
        final imageHeight = width * _defaultHeight / _defaultWidth;
        Widget fallback() => DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                colorScheme.primary.withValues(alpha: .88),
                const Color(0xFF70D6FF),
                colorScheme.secondary.withValues(alpha: .72),
              ],
            ),
          ),
          child: const Center(
            child: Icon(
              Icons.wb_twilight_rounded,
              color: Colors.white,
              size: 28,
            ),
          ),
        );
        final Widget poster = posterUrl == null || posterUrl.isEmpty
            ? fallback()
            : RetryableNetworkImage(
                url: posterUrl,
                fit: BoxFit.cover,
                width: width,
                height: imageHeight,
                cacheWidth: (width * 2).round(),
                placeholderBuilder: (_) => fallback(),
              );
        return InkWell(
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.md),
                child: SizedBox(
                  width: width,
                  height: imageHeight,
                  child: poster,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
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

/// 热门歌手海报区：圆形头像 + 歌手名，右上角进入全部歌手。
class _SingerRail extends StatelessWidget {
  const _SingerRail({
    required this.artists,
    required this.onTap,
    required this.onOpenAll,
  });

  final List<ArtistRef> artists;
  final ValueChanged<ArtistRef> onTap;
  final VoidCallback onOpenAll;

  @override
  Widget build(BuildContext context) {
    if (artists.isEmpty) return const SizedBox.shrink();
    return AppHorizontalRail<ArtistRef>(
      title: '热门歌手',
      items: artists,
      height: 162,
      itemWidth: 120,
      topPadding: 0,
      padding: EdgeInsets.zero,
      headerPadding: EdgeInsets.zero,
      action: TextButton(onPressed: onOpenAll, child: const Text('全部歌手')),
      itemBuilder: (context, artist) =>
          _SingerCard(artist: artist, onTap: () => onTap(artist)),
    );
  }
}

class _SingerCard extends StatelessWidget {
  const _SingerCard({required this.artist, required this.onTap});

  final ArtistRef artist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 120.0;
        return InkWell(
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Artwork(
                url: artist.avatarUrl,
                size: size,
                borderRadius: size / 2,
                icon: Icons.person_rounded,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                artist.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _PlaylistRail extends StatefulWidget {
  const _PlaylistRail({
    required this.playlists,
    required this.onTap,
    required this.onOpenPlaza,
  });

  final List<PlaylistSummary> playlists;
  final ValueChanged<PlaylistSummary> onTap;
  final VoidCallback onOpenPlaza;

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
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: widget.onOpenPlaza,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('歌单广场'),
          ),
          if (playlists.length > _collapsedCount)
            TextButton.icon(
              onPressed: () => setState(() => _expanded = !_expanded),
              icon: Icon(
                _expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 18,
              ),
              label: Text(_expanded ? '收起' : '展开全部'),
            ),
        ],
      ),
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

enum _HomeSection {
  daily('每日推荐'),
  playlists('推荐歌单'),
  albums('专辑商店'),
  topSongs('新歌速递'),
  topAlbums('新碟上架'),
  cards('推荐歌曲');

  const _HomeSection(this.label);
  final String label;
}

// 每次整页加载都有独立身份。局部重试沿用这一轮，其他栏目和自播不受影响。
class _HomeRequest {
  _HomeRequest(this.user, this.generation, {this.data = const _HomeData()});

  final String? user;
  final int generation;
  DateTime startedAt = DateTime.now();
  _HomeData data;
  final pending = _HomeSection.values.toSet();
  final failed = <_HomeSection>{};
  bool sessionFailed = false;
  bool deferredAutoPlay = false;
}

class _HomeData {
  const _HomeData({
    this.daily = const DailyRecommend(title: '每日推荐', songs: []),
    this.playlists = const [],
    this.albums = const [],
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

  bool get hasContent =>
      daily.songs.isNotEmpty ||
      playlists.isNotEmpty ||
      albums.isNotEmpty ||
      topSongs.isNotEmpty ||
      topAlbums.isNotEmpty ||
      recommendedSongCards.isNotEmpty;

  _HomeData copyWith({
    DailyRecommend? daily,
    List<PlaylistSummary>? playlists,
    List<AlbumShopItem>? albums,
    List<Song>? topSongs,
    List<TopAlbumItem>? topAlbums,
    List<RecommendedSongCard>? recommendedSongCards,
  }) => _HomeData(
    daily: daily ?? this.daily,
    playlists: playlists ?? this.playlists,
    albums: albums ?? this.albums,
    topSongs: topSongs ?? this.topSongs,
    topAlbums: topAlbums ?? this.topAlbums,
    recommendedSongCards: recommendedSongCards ?? this.recommendedSongCards,
  );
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
