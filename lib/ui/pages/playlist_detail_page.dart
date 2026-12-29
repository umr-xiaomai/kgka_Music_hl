import 'dart:async';
import 'dart:io';

import '../../services/platform_file_dialog.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../widgets/app_section.dart';
import '../widgets/app_feedback.dart';
import '../design_tokens.dart';
import 'package:flutter/services.dart';

import '../../config/app_config.dart';
import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/pinyin_utils.dart';
import '../../models/music_models.dart';
import '../../services/cache_service.dart';
import '../../services/music_api.dart';
import '../../services/playlist_export.dart';
import '../widgets/artwork.dart';
import '../widgets/cover_palette.dart';
import '../widgets/expandable_intro.dart';
import '../widgets/favorite_button.dart';
import '../widgets/song_artwork.dart';
import '../widgets/import_playlist_sheet.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/toast.dart';
import '../widgets/playlist_feedback.dart';
import '../widgets/marquee_text.dart';
import '../adaptive_layout.dart';
import '../widgets/scroll_to_list_row.dart';
import '../widgets/scroll_to_top_button.dart';
import '../widgets/state_selector.dart';
import 'artist_detail_page.dart';
import 'comment_page.dart';

/// 缓存中完整歌单歌曲列表的 key 后缀。
const _fullSongsCacheSuffix = '_full';

class PlaylistDetailPage extends StatefulWidget {
  const PlaylistDetailPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.playlist,
    this.initialSongs,
    this.readOnly = false,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final PlaylistSummary playlist;
  final List<Song>? initialSongs;
  final bool readOnly;

  @override
  State<PlaylistDetailPage> createState() => _PlaylistDetailPageState();
}

class _PlaylistDetailPageState extends State<PlaylistDetailPage> {
  final _scrollController = ScrollController();
  final _searchController = TextEditingController();
  final _songs = <Song>[];
  int _songsRevision = 0;
  int _cachedFilterRevision = -1;
  String? _cachedFilterQuery;
  _SongSortMode? _cachedFilterSortMode;
  List<Song> _cachedFilteredSongs = const [];
  // 已确认删除的歌单曲目，不能被本次进页时发出的旧请求重新加入。
  final _removedSongIds = <String>{};
  CacheService get _cache => widget.auth.playlistCache;
  late final int _entryAccount;

  // 同一歌单 ID 可在切号后重新使用。曲目与详情分开返回，都要核对归属。
  bool get _canApplyRead =>
      mounted && (_isAlbum || widget.auth.accountGeneration == _entryAccount);

  PlaylistSummary? _info;
  AlbumDetail? _albumDetail;
  var _isInitialLoading = true;
  String? _errorMessage;
  String? _loadMoreError;
  List<PlaylistSummary> _similarPlaylists = const [];
  bool _isMutating = false;
  bool _isExportingPlaylist = false;
  bool _isSearching = false;
  bool _isLoadingAllSongs = false;
  bool _isStartingPlayback = false;
  bool _allSongsLoaded = false;
  String _searchQuery = '';
  _SongSortMode _sortMode = _SongSortMode.defaultOrder;

  /// 多选模式（用于批量下载）。
  bool _selectionMode = false;
  final Set<String> _selectedHashes = {};
  bool _batchDownloading = false;

  /// 自动定位当前播放歌曲相关状态。
  bool _autoLocateDone = false;
  bool _isLocating = false;
  final _songListKey = GlobalKey();

  /// 封面主色（用于顶部渐变背景）及其对应的封面地址。
  Color? _accent;
  String? _accentCoverUrl;

  /// 滚动后顶栏是否收起为大标题状态。
  bool _showCollapsedTitle = false;

  int get _selectedCount => _selectedHashes.length;

  String get _sortModeLabel {
    return switch (_sortMode) {
      _SongSortMode.defaultOrder => '默认排序',
      _SongSortMode.byTitle => '按歌名',
      _SongSortMode.byArtist => '按歌手',
      _SongSortMode.byAlbum => '按专辑',
    };
  }

  Future<void> _showSortSheet(BuildContext context) async {
    final selected = await showModalBottomSheet<_SongSortMode>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        final options = [
          (_SongSortMode.defaultOrder, '默认排序'),
          (_SongSortMode.byTitle, '按歌名'),
          (_SongSortMode.byArtist, '按歌手'),
          (_SongSortMode.byAlbum, '按专辑'),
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

  bool get _isStaticCollection => widget.initialSongs != null;

  /// 当前页面歌曲列表对应的队列来源，供重启后重建队列使用。
  QueueOrigin? get _currentQueueOrigin {
    // 远端只能按原顺序重建整个列表，不能把单首筛选结果扩展为整单。
    if (_isStaticCollection ||
        _searchQuery.isNotEmpty ||
        _sortMode != _SongSortMode.defaultOrder) {
      return null;
    }
    final title = _info?.title ?? widget.playlist.title;
    if (_isAlbum) {
      final albumId = widget.playlist.albumId ?? widget.playlist.id;
      return QueueOrigin.album(id: albumId, title: title);
    }
    return QueueOrigin.playlist(id: widget.playlist.id, title: title);
  }

  bool get _isAlbum => !_isStaticCollection && widget.playlist.isCollectedAlbum;

  @override
  void initState() {
    super.initState();
    _entryAccount = widget.auth.accountGeneration;
    _scrollController.addListener(_onScrollChanged);
    _loadInitial();
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_onScrollChanged)
      ..dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onScrollChanged() {
    final collapsed =
        _scrollController.hasClients && _scrollController.offset > 240;
    if (collapsed != _showCollapsedTitle && mounted) {
      setState(() => _showCollapsedTitle = collapsed);
    }
  }

  /// 封面地址变化时重新提取主色，驱动顶部渐变背景。
  void _syncAccent() {
    final url = _info?.coverUrl ?? widget.playlist.coverUrl;
    if (url == _accentCoverUrl) return;
    _accentCoverUrl = url;
    _accent = null;
    if (url == null || url.isEmpty) return;
    CoverPalette.colorFor(url)
        .then((color) {
          if (!mounted || _accentCoverUrl != url) return;
          setState(() => _accent = color);
        })
        .catchError((_) {});
  }

  List<Song> get _filteredSongs {
    if (_cachedFilterRevision == _songsRevision &&
        _cachedFilterQuery == _searchQuery &&
        _cachedFilterSortMode == _sortMode) {
      return _cachedFilteredSongs;
    }
    _cachedFilterRevision = _songsRevision;
    _cachedFilterQuery = _searchQuery;
    _cachedFilterSortMode = _sortMode;
    _cachedFilteredSongs = _filterAndSortSongs(_songs, _searchQuery, _sortMode);
    return _cachedFilteredSongs;
  }

  List<Song> _filterAndSortSongs(
    List<Song> songs,
    String query,
    _SongSortMode sortMode,
  ) {
    if (query.isEmpty && sortMode == _SongSortMode.defaultOrder) {
      return songs;
    }
    List<Song> list;
    if (query.isEmpty) {
      list = List<Song>.of(songs);
    } else {
      final q = query.toLowerCase();
      list = songs.where((song) {
        return song.title.toLowerCase().contains(q) ||
            song.artist.toLowerCase().contains(q) ||
            (song.albumName?.toLowerCase().contains(q) ?? false);
      }).toList();
    }

    switch (sortMode) {
      case _SongSortMode.byTitle:
        list.sort((a, b) => PinyinUtils.comparePinyin(a.title, b.title));
        break;
      case _SongSortMode.byArtist:
        list.sort((a, b) => PinyinUtils.comparePinyin(a.artist, b.artist));
        break;
      case _SongSortMode.byAlbum:
        list.sort(
          (a, b) =>
              PinyinUtils.comparePinyin(a.albumName ?? '', b.albumName ?? ''),
        );
        break;
      case _SongSortMode.defaultOrder:
        break;
    }
    return list;
  }

  void _toggleSearch() {
    setState(() {
      _isSearching = !_isSearching;
      if (!_isSearching) {
        _searchQuery = '';
        _searchController.clear();
      }
    });
    if (_isSearching && !_allSongsLoaded) {
      unawaited(_loadAllSongs());
    }
  }

  Future<void>? _initialLoadFuture;
  Future<void>? _allSongsFuture;
  Future<List<Song>>? _entrySongsRefreshFuture;

  List<Song> _retainedSongs(List<Song> songs) => _removedSongIds.isEmpty
      ? songs
      : songs.where((song) => !_removedSongIds.contains(song.id)).toList();

  bool get _accountScopedPlaylist {
    if (_isAlbum) return false;
    final source = widget.playlist.sourceGlobalId;
    return widget.playlist.isCreatedPlaylist ||
        widget.playlist.isLikedPlaylist ||
        source == null ||
        source.isEmpty;
  }

  String? get _detailCacheKey => widget.auth.playlistDetailCacheKey(
    _isAlbum
        ? (widget.playlist.albumId ?? widget.playlist.id)
        : widget.playlist.id,
    album: _isAlbum,
    accountScoped: _accountScopedPlaylist,
  );

  String? get _fullSongsCacheKey {
    final key = _detailCacheKey;
    return key == null ? null : '$key$_fullSongsCacheSuffix';
  }

  Future<List<Song>> _requestAllSongs({
    void Function(List<Song>)? onFirstBatch,
  }) {
    final id = _isAlbum
        ? (widget.playlist.albumId ?? widget.playlist.id)
        : widget.playlist.id;
    return _isAlbum
        ? widget.api.albumSongs(id, page: 1, pageSize: 5000)
        : widget.api.playlistSongs(
            id,
            fetchAll: true,
            onFirstBatch: onFirstBatch,
          );
  }

  List<Song> _uniqueSongs(Iterable<Song> songs) {
    final identities = <String>{};
    return songs.where((song) {
      final identity = song.hash.isNotEmpty ? song.hash.toLowerCase() : song.id;
      return identity.isNotEmpty && identities.add(identity);
    }).toList();
  }

  /// 需要刷新时每轮只发起一次完整歌曲请求；页面内所有播放操作复用结果。
  Future<List<Song>> _refreshSongsOnEntry() {
    return _entrySongsRefreshFuture ??= _fetchEntrySongs();
  }

  Future<List<Song>> _fetchEntrySongs() async {
    try {
      final songs = await _requestAllSongs(
        onFirstBatch: (batch) {
          if (!_canApplyRead || _songs.isNotEmpty) return;
          setState(() {
            _songs.addAll(_retainedSongs(_uniqueSongs(batch)));
            _songsRevision++;
            _errorMessage = null;
            _isInitialLoading = false;
          });
        },
      );
      return _uniqueSongs(songs);
    } finally {
      _entrySongsRefreshFuture = null;
    }
  }

  void _setCompleteSongs(List<Song> songs) {
    _songs
      ..clear()
      ..addAll(_retainedSongs(songs));
    _songsRevision++;
    _allSongsLoaded = true;
    _errorMessage = null;
    _loadMoreError = null;
    _isInitialLoading = false;
  }

  /// 加载完整歌单（已加载/正在加载时复用同一个 Future）。
  Future<void> _loadAllSongs() {
    if (!_canApplyRead) return Future.value();
    if (_isStaticCollection || _allSongsLoaded) return Future.value();
    if (_allSongsFuture case final loading?) return loading;
    if (_entrySongsRefreshFuture case final loading?) {
      // 首批已显示时让搜索、全选和整单下载等待同一轮曲目，不等待详情。
      return loading.then<void>((_) {}, onError: (_) {});
    }
    return _initialLoadFuture ?? (_allSongsFuture = _fetchAllSongs());
  }

  Future<void> _refreshForCache(
    Future<void> Function(bool Function() canWrite) refresh,
  ) => _isAlbum
      ? refresh(() => true)
      : widget.auth.refreshPlaylistCache(widget.playlist.id, refresh);

  Future<void> _fetchAllSongs() async {
    setState(() => _isLoadingAllSongs = true);
    try {
      // 优先尝试从完整歌单缓存读取（命中则跳过网络请求）
      CacheResult<Map<String, dynamic>>? fullCached;
      final cacheKey = _fullSongsCacheKey;
      if (cacheKey != null) {
        try {
          fullCached = await _cache.read<Map<String, dynamic>>(
            cacheKey,
            decode: (json) => json,
            ttl: AppConfig.playlistDetailTtl,
          );
        } catch (_) {}
      }

      if (!_canApplyRead) return;
      late List<Song> allSongs;
      final expected =
          widget.auth.findUserPlaylist(widget.playlist)?.songCount ??
          widget.playlist.songCount ??
          _info?.songCount;
      final cachedRows = fullCached?.data['songs'];
      if (fullCached != null &&
          !fullCached.isStale &&
          cachedRows is List &&
          (expected == null || cachedRows.length == expected) &&
          cachedRows.every(
            (row) =>
                row is Map<String, dynamic> && asString(row['hash']) != null,
          )) {
        allSongs = _uniqueSongs(
          cachedRows
              .whereType<Map<String, dynamic>>()
              .map(Song.fromCache)
              .where((song) => song.hash.isNotEmpty),
        );
      } else {
        await _refreshForCache((canWrite) async {
          allSongs = _retainedSongs(await _refreshSongsOnEntry());
          if (!_canApplyRead || !canWrite()) return;
          final cacheKey = _fullSongsCacheKey;
          if (cacheKey != null) {
            await _cache.write(cacheKey, {
              'songs': allSongs.map((s) => s.toCache()).toList(),
            });
          }
        });
      }

      if (!_canApplyRead) return;
      setState(() {
        _isLoadingAllSongs = false;
        if (!_allSongsLoaded) _setCompleteSongs(allSongs);
      });
    } catch (_) {
      if (mounted) setState(() => _isLoadingAllSongs = false);
    } finally {
      _allSongsFuture = null;
    }
  }

  // 整单操作可能在等待同一轮分页。已有页内重试时就地说明结果，避免再弹一次。
  void _reportIncomplete(String message) {
    if (!_canApplyRead) return;
    if (!_isAlbum && _loadMoreError != null) {
      setState(() => _loadMoreError = message);
    } else {
      Toast.error(message);
    }
  }

  /// 多选模式下，确保完整歌单已加载（全选/反选需针对整个歌单）。
  Future<void> _ensureAllSongsForSelection() async {
    if (_allSongsLoaded) return;
    await _loadAllSongs();
    if (!mounted) return;
    if (!_allSongsLoaded) {
      _reportIncomplete('完整歌单加载失败，仅对已加载的歌曲生效');
    }
  }

  void _enterSelectionMode() {
    if (_filteredSongs.isEmpty) {
      Toast.info('歌单还没有歌曲');
      return;
    }
    setState(() {
      _selectionMode = true;
      _selectedHashes.clear();
      _batchDownloading = false;
    });
  }

  void _exitSelectionMode() {
    if (!_selectionMode) return;
    setState(() {
      _selectionMode = false;
      _selectedHashes.clear();
    });
  }

  void _toggleSongSelection(Song song) {
    setState(() {
      if (!_selectedHashes.add(song.hash)) {
        _selectedHashes.remove(song.hash);
      }
    });
  }

  bool get _isAllSelected =>
      _songs.isNotEmpty &&
      _songs.every((s) => _selectedHashes.contains(s.hash));

  /// 全选 / 取消全选（针对完整歌单）。
  Future<void> _toggleSelectAll() async {
    await _ensureAllSongsForSelection();
    if (!mounted) return;
    setState(() {
      if (_isAllSelected) {
        _selectedHashes.clear();
      } else {
        _selectedHashes.addAll(_songs.map((s) => s.hash));
      }
    });
  }

  /// 反选（针对完整歌单）。
  Future<void> _toggleInvertSelection() async {
    await _ensureAllSongsForSelection();
    if (!mounted) return;
    setState(() {
      for (final song in _songs) {
        if (!_selectedHashes.add(song.hash)) {
          _selectedHashes.remove(song.hash);
        }
      }
    });
  }

  /// 把选中的歌曲批量加入下载队列。
  Future<void> _downloadSelected() async {
    if (!_canApplyRead || _batchDownloading) return;
    final account = _entryAccount;
    final selected = _songs
        .where((s) => _selectedHashes.contains(s.hash))
        .toList();
    if (selected.isEmpty) {
      Toast.info('请先选择歌曲');
      return;
    }
    if (!_canApplyRead || account != widget.auth.accountGeneration) return;
    await _enqueueDownloads(
      selected,
      exitSelection: true,
      expectedAccount: account,
    );
  }

  Future<void> _downloadAll() async {
    if (!_canApplyRead || _batchDownloading) return;
    final account = _entryAccount;
    final query = _searchQuery;
    final sort = _sortMode;
    if (!_allSongsLoaded) {
      await _loadAllSongs();
      if (!_canApplyRead ||
          account != widget.auth.accountGeneration ||
          _batchDownloading) {
        return;
      }
      if (!_allSongsLoaded) {
        _reportIncomplete('完整歌单加载失败，请重试或选择已加载的歌曲');
        return;
      }
    }
    final songs = List<Song>.of(_filterAndSortSongs(_songs, query, sort));
    if (songs.isEmpty) {
      Toast.info('歌单暂无可下载歌曲');
      return;
    }
    if (!_canApplyRead || account != widget.auth.accountGeneration) return;
    await _enqueueDownloads(songs, expectedAccount: account);
  }

  Future<void> _enqueueDownloads(
    List<Song> songs, {
    bool exitSelection = false,
    int? expectedAccount,
  }) async {
    if (!_canApplyRead ||
        (expectedAccount != null &&
            expectedAccount != widget.auth.accountGeneration)) {
      return;
    }
    final downloads = widget.player.downloadController;
    if (downloads == null) {
      Toast.error('下载功能不可用');
      return;
    }
    setState(() => _batchDownloading = true);
    try {
      final result = await downloads.enqueueBatch(
        songs,
        widget.player.downloadQuality,
      );
      if (!_canApplyRead ||
          (expectedAccount != null &&
              expectedAccount != widget.auth.accountGeneration)) {
        return;
      }
      final message = [
        if (result.enqueued > 0) '已加入下载队列 ${result.enqueued} 首',
        if (result.skipped > 0) '已跳过 ${result.skipped} 首',
        if (result.cancelled > 0) '已取消 ${result.cancelled} 首',
        if (result.failed > 0) '入队失败 ${result.failed} 首',
      ].join('，');
      if (result.failed > 0 && result.enqueued == 0) {
        Toast.error(message);
      } else if (result.enqueued == result.total) {
        Toast.success(message);
      } else {
        Toast.info(message);
      }
    } catch (_) {
      Toast.error('加入下载队列失败');
    } finally {
      if (mounted) {
        setState(() => _batchDownloading = false);
        if (exitSelection) _exitSelectionMode();
      }
    }
  }

  Future<void> _playAll() async {
    if (!_canApplyRead || _isStartingPlayback) return;
    final account = _entryAccount;
    setState(() => _isStartingPlayback = true);
    try {
      // 不等待完整歌单网络请求：先用页面上已有歌曲立即建立队列并播放，
      // 这样首曲和“下一曲”都能马上响应。
      final startedQueue = List<Song>.of(_filteredSongs);
      if (startedQueue.isEmpty ||
          !_canApplyRead ||
          account != widget.auth.accountGeneration) {
        return;
      }
      await _playFromVisibleQueue(startedQueue.first, startedQueue, account);
    } finally {
      if (_canApplyRead) setState(() => _isStartingPlayback = false);
    }
  }

  Future<void> _playFromVisibleQueue(
    Song song,
    List<Song> startedQueue, [
    int? expectedAccount,
  ]) async {
    if (!_canApplyRead ||
        (expectedAccount != null &&
            expectedAccount != widget.auth.accountGeneration)) {
      return;
    }
    final pending = widget.player.playSong(
      song,
      queue: startedQueue,
      origin: _currentQueueOrigin,
    );
    final request = widget.player.playRequestSerial;
    // 只补全点击时尚在刷新的列表，后续浏览、筛选和切歌不改变点歌顺序。
    final entryRefresh = _entrySongsRefreshFuture;
    if (entryRefresh != null) {
      unawaited(
        _syncPlayingQueueAfterEntryRefresh(
          startedQueue,
          entryRefresh,
          _searchQuery,
          _sortMode,
          expectedAccount,
        ),
      );
    }
    await pending;
    if (!_canApplyRead ||
        (expectedAccount != null &&
            expectedAccount != widget.auth.accountGeneration) ||
        request != widget.player.playRequestSerial) {
      return;
    }
    _showPlaybackErrorIfNeeded();
  }

  Future<void> _syncPlayingQueueAfterEntryRefresh(
    List<Song> startedQueue,
    Future<List<Song>> entryRefresh,
    String query,
    _SongSortMode sortMode,
    int? expectedAccount,
  ) async {
    // 退出详情页后仍由播放器核对来源身份，切源、删歌或清空后拒绝旧结果。
    final player = widget.player;
    final auth = widget.auth;
    final account = expectedAccount ?? (_isAlbum ? null : _entryAccount);
    try {
      final refreshedSongs = await entryRefresh;
      if ((account != null && account != auth.accountGeneration) ||
          refreshedSongs.isEmpty) {
        return;
      }
      await player.replaceQueueIfMatches(
        expectedQueue: startedQueue,
        newQueue: _filterAndSortSongs(
          _retainedSongs(refreshedSongs),
          query,
          sortMode,
        ),
      );
    } catch (_) {
      // 进入页面时的刷新失败不影响已经建立的本地播放队列。
    }
  }

  void _showPlaybackErrorIfNeeded() {
    final error = widget.player.errorMessage;
    if (error == null || error.isEmpty) return;
    final message = error.replaceFirst(
      RegExp(r'^(Exception|Bad state):\s*'),
      '',
    );
    Toast.error('播放失败：$message');
  }

  /// 专辑详情：补全封面与介绍。
  ///
  /// 专辑列表项（歌手页 / 搜索结果）的封面字段常常残缺，介绍也完全没有，
  /// 这里单独拉一次 `/album/detail`。失败时保持列表项原样，不影响曲目加载。
  Future<AlbumDetail?> _loadAlbumDetail(String albumId) async {
    try {
      final detail = await widget.api.albumDetail(albumId);
      if (!mounted) return detail;
      setState(() {
        _albumDetail = detail;
        final base = _info ?? widget.playlist;
        if (detail.coverUrl != null) {
          _info = base.copyWithCover(detail.coverUrl);
        }
      });
      return detail;
    } catch (_) {
      return null;
    }
  }

  Widget _refreshable(Widget child) {
    if (_isStaticCollection) return child;
    return RefreshIndicator(
      notificationPredicate: (event) =>
          event.depth == 0 && !_isSearching && !_selectionMode && !_isMutating,
      onRefresh: () => _loadInitial(force: true),
      child: child,
    );
  }

  Future<void> _loadInitial({bool force = false}) {
    if (_initialLoadFuture != null) return _initialLoadFuture!;
    if (_allSongsFuture != null) return _allSongsFuture!;
    return _initialLoadFuture = _fetchInitial(force: force).whenComplete(() {
      _initialLoadFuture = null;
    });
  }

  Future<void> _fetchInitial({required bool force}) async {
    if (!force) {
      setState(() {
        _isInitialLoading = true;
        _errorMessage = null;
        _loadMoreError = null;
        _allSongsLoaded = false;
        _autoLocateDone = false;
        _info = null;
        _albumDetail = null;
        _songs.clear();
        _songsRevision++;
      });
    }

    if (_isStaticCollection) {
      final songs = List<Song>.of(widget.initialSongs!);
      if (!mounted) return;
      setState(() {
        _info = widget.playlist;
        _songs
          ..clear()
          ..addAll(songs);
        _songsRevision++;
        _isInitialLoading = false;
        _allSongsLoaded = true;
      });
      if (widget.player.currentSong != null) {
        unawaited(_autoLocateCurrentSong());
      }
      return;
    }

    final cacheKey = _detailCacheKey;

    // 先读缓存，命中则立即显示
    CacheResult<Map<String, dynamic>>? cached;
    if (!force) {
      if (cacheKey != null) {
        cached = await _cache.read<Map<String, dynamic>>(
          cacheKey,
          decode: (json) {
            if (json['songs'] is! List) {
              throw const FormatException('无效的歌单缓存');
            }
            return json;
          },
          ttl: AppConfig.playlistDetailTtl,
        );
      }
    }
    if (!_canApplyRead) return;
    if (cached != null) {
      final cacheData = cached.data;
      final infoJson = cacheData['info'];
      setState(() {
        if (infoJson is Map<String, dynamic>) {
          _info = PlaylistSummary.fromCache(infoJson);
        }
        _songs.clear();
        _songs.addAll(
          (cacheData['songs'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(Song.fromCache)
              .toList(),
        );
        _songsRevision++;
        _isInitialLoading = false;
      });
      final expectedCount =
          widget.auth.findUserPlaylist(widget.playlist)?.songCount ??
          widget.playlist.songCount ??
          _info?.songCount;
      // 旧版本也可能仅缓存第一页，只有完整、未过期的快照可以跳过全量加载。
      if (!cached.isStale &&
          cacheData['complete'] == true &&
          (cacheData['songs'] as List).length == _songs.length &&
          _songs.every((song) => song.hash.isNotEmpty) &&
          (_isAlbum || _info?.id == widget.playlist.id) &&
          (expectedCount == null || expectedCount == _songs.length)) {
        _allSongsLoaded = true;
        if (_isAlbum) {
          unawaited(
            _loadAlbumDetail(widget.playlist.albumId ?? widget.playlist.id),
          );
        }
        unawaited(_loadSimilarPlaylists());
        if (widget.player.currentSong != null) {
          unawaited(_autoLocateCurrentSong());
        }
        return;
      }
      if (widget.player.currentSong != null) {
        unawaited(_autoLocateCurrentSong());
      }
    }

    await _refreshForCache(
      (canWrite) => _refreshDetail(
        cacheKey,
        canWrite,
        force: force,
        hasCache: cached != null,
      ),
    );
  }

  Future<void> _refreshDetail(
    String? cacheKey,
    bool Function() canWrite, {
    required bool force,
    required bool hasCache,
  }) async {
    if (_loadMoreError != null) setState(() => _loadMoreError = null);
    // 详情只补全标题、封面和介绍，慢响应不阻塞点歌、搜索或整单操作。
    final info = _isAlbum ? null : _loadPlaylistInfo();
    if (_isAlbum) {
      unawaited(
        _loadAlbumDetail(widget.playlist.albumId ?? widget.playlist.id),
      );
    }
    try {
      final songs = await _refreshSongsOnEntry();
      if (!_canApplyRead) return;
      setState(() => _setCompleteSongs(songs));
    } catch (error) {
      if (!_canApplyRead) return;
      setState(() {
        _isInitialLoading = false;
        if (_songs.isEmpty && !hasCache && !force) {
          _errorMessage = _isAlbum
              ? error.toString()
              : playlistReadMessage(error);
        } else if (!_isAlbum || !_allSongsLoaded) {
          _loadMoreError = _allSongsLoaded ? '刷新失败，已保留当前列表，点击重试' : '加载失败，点击重试';
        }
      });
      if (force && _isAlbum) Toast.error('刷新失败，已保留当前列表');
      return;
    }
    unawaited(_loadSimilarPlaylists());
    if (widget.player.currentSong != null) {
      unawaited(_autoLocateCurrentSong());
    }
    final detail = await info;
    if (!_canApplyRead || (info != null && detail == null)) return;
    if (detail != null) setState(() => _info = detail);
    if (!canWrite() || cacheKey == null || !_canApplyRead) return;
    await _cache.write(cacheKey, {
      'complete': true,
      if (detail != null) 'info': detail.toCache(),
      'songs': _songs.map((s) => s.toCache()).toList(),
    });
  }

  Future<PlaylistSummary?> _loadPlaylistInfo() async {
    try {
      return await widget.api.playlistInfo(widget.playlist.id);
    } catch (_) {
      return null;
    }
  }

  /// 加载相似歌单（增强展示，失败静默忽略）。
  Future<void> _loadSimilarPlaylists() async {
    if (_isStaticCollection) return;
    try {
      final similar = await widget.api.similarPlaylists(widget.playlist.id);
      if (!mounted || similar.isEmpty) return;
      setState(() => _similarPlaylists = similar);
    } catch (_) {}
  }

  /// 打开页面时保留自动定位，也允许随时重新定位到当前歌曲。
  Future<void> _autoLocateCurrentSong() => _locateCurrentSong();

  Future<void> _locateCurrentSong({bool userInitiated = false}) async {
    if (_isLocating || (!userInitiated && _autoLocateDone)) return;
    var current = widget.player.currentSong;
    if (current == null) return;
    final isLoaded = _songs.any(current.matchesPlaybackTrack);
    if (!userInitiated && !isLoaded) return;

    setState(() => _isLocating = true);
    try {
      if (!isLoaded) {
        // 缓存可能缺少新加入的歌曲，先等进入页面时发起的刷新。
        if (_initialLoadFuture case final refresh?) await refresh;
        if (!mounted) return;
        if (!_allSongsLoaded) await _loadAllSongs();
        if (!mounted) return;
        current = widget.player.currentSong;
        if (current == null) return;
      }
      if (!_songs.any(current.matchesPlaybackTrack)) {
        if (_allSongsLoaded) {
          Toast.info('当前播放歌曲不在此歌单');
        } else {
          Toast.error('歌单加载失败，请重试');
        }
        return;
      }

      if (userInitiated &&
          _searchQuery.isNotEmpty &&
          !_filteredSongs.any(current.matchesPlaybackTrack)) {
        FocusScope.of(context).unfocus();
        _toggleSearch();
      }

      // 首次加载和退出搜索都会改变列表布局，等布局更新后再读取偏移。
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      current = widget.player.currentSong;
      if (current == null) return;
      final index = _filteredSongs.indexWhere(current.matchesPlaybackTrack);
      if (scrollToListRow(
        controller: _scrollController,
        listKey: _songListKey,
        index: index,
      )) {
        _autoLocateDone = true;
      }
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  PlaylistSummary get _currentPlaylist => _info ?? widget.playlist;

  /// 评论目标 id：歌单用 global collection id，收藏专辑用专辑 id；两者都为空时无入口。
  String? get _commentTargetId {
    final raw = _isAlbum
        ? (widget.playlist.albumId ?? widget.playlist.id)
        : widget.playlist.sourceGlobalId;
    final id = raw?.trim();
    return id == null || id.isEmpty ? null : id;
  }

  void _openComments() {
    final info = _currentPlaylist;
    final subtitle = _commentSubtitle(info);
    final targetId = _commentTargetId ?? '';
    if (_isAlbum) {
      openAlbumComments(
        context,
        api: widget.api,
        albumId: targetId,
        title: info.title,
        subtitle: subtitle,
      );
      return;
    }
    openPlaylistComments(
      context,
      api: widget.api,
      gid: targetId,
      title: info.title,
      subtitle: subtitle,
    );
  }

  /// 评论页副标题：优先用创建者，缺失时退回专辑标识或歌单自身说明。
  String? _commentSubtitle(PlaylistSummary info) {
    final creator = info.creatorName?.trim();
    if (creator != null && creator.isNotEmpty) return creator;
    if (_isAlbum) return '专辑';
    final fallback = info.subtitle?.trim();
    return fallback == null || fallback.isEmpty ? null : fallback;
  }

  PlaylistSummary get _libraryPlaylist {
    return widget.auth.findUserPlaylist(_currentPlaylist) ?? _currentPlaylist;
  }

  bool get _isInLibrary =>
      !widget.readOnly && widget.auth.isPlaylistInLibrary(_currentPlaylist);

  bool get _canEdit =>
      !widget.readOnly && widget.auth.canEditPlaylist(_currentPlaylist);

  Future<void> _collectPlaylist() async {
    if (!_canApplyRead || _isAlbum || _isMutating) return;
    final account = _entryAccount;
    setState(() => _isMutating = true);
    try {
      final result = await widget.auth.collectPlaylist(
        _currentPlaylist,
        expectedAccountGeneration: account,
      );
      if (_canApplyRead && account == widget.auth.accountGeneration) {
        showPlaylistWriteFeedback(result, '歌单已收藏');
      }
    } finally {
      if (_canApplyRead) setState(() => _isMutating = false);
    }
  }

  Future<void> _deleteOrUncollectPlaylist() async {
    final auth = widget.auth;
    final route = ModalRoute.of(context);
    if (route == null) return;
    bool current() =>
        mounted &&
        auth == widget.auth &&
        auth.accountGeneration == _entryAccount &&
        route.isCurrent;
    if (!current() || _isMutating) return;
    final target = _libraryPlaylist;
    final title = target.isCollectedAlbum
        ? '取消收藏专辑'
        : target.isCreatedPlaylist
        ? '删除歌单'
        : '取消收藏';
    final message = target.isCollectedAlbum
        ? '确定要取消收藏这个专辑吗？'
        : target.isCreatedPlaylist
        ? '确定要删除这个歌单吗？'
        : '确定要取消收藏这个歌单吗？';
    final confirmed = await _confirm(title: title, message: message);
    if (confirmed != true || !current() || _isMutating) return;

    setState(() => _isMutating = true);
    try {
      final result = await auth.deleteOrUncollectPlaylist(target);
      if (!current() || result.outcome == PlaylistRemoval.sessionChanged) {
        return;
      }
      if (result.outcome != PlaylistRemoval.confirmed) {
        Toast.error(result.error ?? '请先刷新歌单核对删除结果');
        return;
      }
      Toast.success('操作完成');
      route.navigator?.pop();
    } catch (error) {
      if (current()) Toast.error('操作失败：$error');
    } finally {
      if (mounted) setState(() => _isMutating = false);
    }
  }

  Future<void> _removeSong(Song song) async {
    if (!mounted || _isMutating) return;
    final auth = widget.auth;
    final expectedGen = auth.accountGeneration;
    if (expectedGen != _entryAccount) return;
    bool current() =>
        mounted && auth == widget.auth && auth.accountGeneration == expectedGen;
    final target = _libraryPlaylist;
    final downloads = widget.player.downloadController;
    final entry = downloads?.entryFor(song);
    final choice = await _confirmSongRemoval(
      isDownloaded:
          song.source != SongSource.local &&
          downloads?.isDownloaded(song) == true,
    );
    if (choice == null || !current() || _isMutating) return;

    setState(() => _isMutating = true);
    try {
      final receipt = await auth.removeSongFromPlaylistWithReceipt(
        target,
        song,
        expectedAccountGeneration: expectedGen,
      );
      if (!current() ||
          receipt.outcome == PlaylistSongRemovalOutcome.sessionChanged) {
        return;
      }
      if (receipt.outcome != PlaylistSongRemovalOutcome.confirmed) {
        Toast.error(receipt.error ?? '请先刷新歌单核对删除结果');
        return;
      }
      setState(() {
        _removedSongIds.add(song.id);
        _songs.removeWhere((item) => item.id == song.id);
        _songsRevision++;
      });
    } catch (error) {
      if (current()) Toast.error('操作失败：$error');
      return;
    } finally {
      if (mounted) setState(() => _isMutating = false);
    }

    if (choice == _SongRemovalChoice.playlistAndDownload) {
      try {
        final deleted = await downloads!.deleteDownload(song, expected: entry);
        if (!current()) return;
        Toast.success(deleted ? '已从歌单删除，并删除本地文件' : '已从歌单删除，保留本地文件');
      } catch (error) {
        if (current()) Toast.error('已从歌单删除，但本地文件删除失败：$error');
      }
    } else {
      Toast.success('已从歌单删除');
    }
  }

  Future<_SongRemovalChoice?> _confirmSongRemoval({
    required bool isDownloaded,
  }) {
    if (!isDownloaded) {
      return _confirm(title: '删除歌曲', message: '从当前歌单删除这首歌？').then(
        (confirmed) =>
            confirmed == true ? _SongRemovalChoice.playlistOnly : null,
      );
    }

    return showDialog<_SongRemovalChoice>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: const Text('删除歌曲'),
          content: const Text('这首歌已下载到本地，是否同时删除本地文件？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(
                dialogContext,
              ).pop(_SongRemovalChoice.playlistOnly),
              child: const Text('仅从歌单删除'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colorScheme.error,
                foregroundColor: colorScheme.onError,
              ),
              onPressed: () => Navigator.of(
                dialogContext,
              ).pop(_SongRemovalChoice.playlistAndDownload),
              child: const Text('同时删除'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _addSongToPlaylist(Song song) async {
    if (!_canApplyRead) return;
    final auth = widget.auth;
    final expectedGen = auth.accountGeneration;
    bool current() =>
        mounted && auth == widget.auth && auth.accountGeneration == expectedGen;
    final playlists = auth.createdPlaylists
        .where((playlist) => playlist.listId?.isNotEmpty == true)
        .toList();
    if (song.source != SongSource.kugou || playlists.isEmpty) {
      await showAddToPlaylistSheet(context: context, auth: auth, song: song);
      return;
    }

    final target = await _pickSongPlaylist(playlists);
    if (target == null || !current()) return;
    try {
      final result = await auth.addSongToPlaylist(
        target,
        song,
        expectedAccountGeneration: expectedGen,
      );
      if (current()) showPlaylistWriteFeedback(result, '已添加到 ${target.title}');
    } catch (error) {
      if (current()) Toast.error('添加失败：$error');
    }
  }

  Future<PlaylistSummary?> _pickSongPlaylist(List<PlaylistSummary> playlists) {
    final theme = Theme.of(context);
    return showModalBottomSheet<PlaylistSummary>(
      context: context,
      showDragHandle: true,
      backgroundColor: theme.colorScheme.surface,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '添加到歌单',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: playlists.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (context, index) {
                    final playlist = playlists[index];
                    return ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      leading: Artwork(
                        url: playlist.coverUrl,
                        size: 46,
                        borderRadius: 9,
                      ),
                      title: Text(
                        playlist.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text('${playlist.songCount ?? 0} 首歌'),
                      onTap: () => Navigator.of(context).pop(playlist),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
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

  Future<void> _sharePlaylist() async {
    if (_isExportingPlaylist) return;
    final action = await showModalBottomSheet<_PlaylistShareAction>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.save_alt_rounded),
              title: const Text('导出完整歌单为 TXT'),
              subtitle: const Text('按原顺序保存歌名、歌手和时长'),
              onTap: () => Navigator.of(
                sheetContext,
              ).pop(_PlaylistShareAction.exportTxt),
            ),
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('复制歌单到剪贴板'),
              onTap: () =>
                  Navigator.of(sheetContext).pop(_PlaylistShareAction.copy),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _PlaylistShareAction.exportTxt:
        await _exportPlaylist();
      case _PlaylistShareAction.copy:
        await _copyPlaylist();
    }
  }

  Future<void> _exportPlaylist() async {
    if (_isExportingPlaylist) return;
    setState(() => _isExportingPlaylist = true);
    final info = _currentPlaylist;
    try {
      Toast.info('正在准备完整歌单…');
      final songs = _isStaticCollection
          ? List<Song>.of(_songs)
          : _isAlbum
          ? await _requestAllSongs()
          : await widget.api.playlistSongsForExport(widget.playlist.id);
      if (!_canApplyRead) return;
      final savedUri = await PlatformFileDialog.saveFile(
        fileName: playlistExportFileName(info.title),
        bytes: encodePlaylistExport(songs),
        mimeType: 'text/plain',
        dialogTitle: '导出歌单',
      );
      if (mounted && savedUri != null) {
        Toast.success('已导出 ${songs.length} 首歌曲');
      }
    } catch (error) {
      debugPrint('Playlist export failed: $error');
      if (_canApplyRead) Toast.error('歌单导出失败，请重试');
    } finally {
      if (mounted) setState(() => _isExportingPlaylist = false);
    }
  }

  Future<void> _copyPlaylist() async {
    if (!_canApplyRead) return;
    final account = _entryAccount;
    if (!_allSongsLoaded) {
      await _loadAllSongs();
      if (!_canApplyRead || account != widget.auth.accountGeneration) return;
      if (!_allSongsLoaded) {
        _reportIncomplete('完整歌单加载失败，请重试');
        return;
      }
    }
    if (!_canApplyRead || account != widget.auth.accountGeneration) return;
    final info = _currentPlaylist;
    final songs = _songs;
    final buffer = StringBuffer();
    buffer.writeln('🎵 ${info.title}');
    if (info.subtitle != null && info.subtitle!.trim().isNotEmpty) {
      buffer.writeln('by ${info.subtitle}');
    }
    buffer.writeln('共 ${songs.length} 首');
    buffer.writeln('---');
    for (var i = 0; i < songs.length; i++) {
      final song = songs[i];
      buffer.writeln('${i + 1}. ${song.title} - ${song.artist}');
    }
    try {
      await Clipboard.setData(ClipboardData(text: buffer.toString()));
      if (_canApplyRead && account == widget.auth.accountGeneration) {
        Toast.success('歌单信息已复制到剪贴板');
      }
    } catch (_) {
      if (_canApplyRead && account == widget.auth.accountGeneration) {
        Toast.error('复制歌单失败，可尝试导出 TXT');
      }
    }
  }

  /// 显示歌单操作 BottomSheet（收藏/删除/取消收藏）。
  void _showPlaylistActionSheet() {
    final options = <_ActionOption>[
      _ActionOption(
        icon: Icons.share_outlined,
        title: '分享歌单',
        onTap: _sharePlaylist,
      ),
    ];
    if (!_isAlbum && !_isInLibrary) {
      options.add(
        _ActionOption(
          icon: Icons.bookmark_add_outlined,
          title: '收藏歌单',
          onTap: _collectPlaylist,
        ),
      );
    }
    if (_isInLibrary && !_libraryPlaylist.isLikedPlaylist) {
      final isAlbum = _libraryPlaylist.isCollectedAlbum;
      final isCreated = _libraryPlaylist.isCreatedPlaylist;
      options.add(
        _ActionOption(
          icon: isCreated
              ? Icons.delete_outline_rounded
              : Icons.bookmark_remove_outlined,
          title: isAlbum
              ? '取消收藏专辑'
              : isCreated
              ? '删除歌单'
              : '取消收藏',
          danger: isCreated,
          onTap: _deleteOrUncollectPlaylist,
        ),
      );
    }
    if (options.isEmpty) return;

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '歌单操作',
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
                        _ActionOptionTile(option: options[i]),
                        if (i < options.length - 1)
                          Divider(
                            height: 1,
                            indent: 58,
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
  }

  /// 通过歌单 ID 导入并打开歌单详情。
  /// 公开静态 API，供外部调用。
  // ignore: unused_element
  static Future<void> importPlaylistById({
    required BuildContext context,
    required MusicApi api,
    required AuthController auth,
    required PlayerController player,
    required String playlistId,
  }) async {
    Toast.info('正在导入歌单...');
    try {
      final info = await api.playlistInfo(playlistId);
      if (!context.mounted) return;
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => PlaylistDetailPage(
            api: api,
            auth: auth,
            player: player,
            playlist: info,
          ),
        ),
      );
    } catch (e) {
      if (context.mounted) Toast.error('导入失败：$e');
    }
  }

  void _openSimilarPlaylist(PlaylistSummary playlist) {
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

  Future<bool?> _confirm({required String title, required String message}) {
    return showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final visibleSongs = _filteredSongs;
    final canEdit = _canEdit;
    final colorScheme = Theme.of(context).colorScheme;
    final info = _info ?? widget.playlist;
    _syncAccent();
    final compactHero = MediaQuery.sizeOf(context).height < 640;
    final expandedHeight = compactHero ? 304.0 : 412.0;
    final sheetDecoration = BoxDecoration(
      color: colorScheme.surface,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
    );
    final hasCollapsedTitle = _showCollapsedTitle || _isSearching;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      extendBody: true,
      body: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: _isSearching
                  ? ColoredBox(color: colorScheme.surface)
                  : _PlaylistBackdrop(
                      accent: _accent,
                      heroHeight: expandedHeight,
                    ),
            ),
          ),
          AdaptiveContentPadding(
            child: Stack(
              children: [
                // Windows 平台滚动时 sliver item 回收重建会产生大量语义节点更新，
                // 触发 Flutter Windows 引擎 AXTree 更新 bug（console 提示
                // "Failed to update ui::AXTree"）。仅在 Windows 上排除语义树，
                // 其余平台（含 macOS VoiceOver 与移动端）保留无障碍功能。
                ExcludeSemantics(
                  excluding: !kIsWeb && Platform.isWindows,
                  child: _refreshable(
                    CustomScrollView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      controller: _scrollController,
                      slivers: [
                        SliverAppBar(
                          pinned: true,
                          stretch: !_isSearching,
                          expandedHeight: _isSearching ? 0 : expandedHeight,
                          surfaceTintColor: Colors.transparent,
                          backgroundColor: hasCollapsedTitle
                              ? colorScheme.surface
                              : Colors.transparent,
                          elevation: 0,
                          scrolledUnderElevation: 0,
                          title: _isSearching
                              ? TextField(
                                  controller: _searchController,
                                  autofocus: true,
                                  onChanged: (value) =>
                                      setState(() => _searchQuery = value),
                                  decoration: InputDecoration(
                                    hintText: '搜索歌曲名或歌手名',
                                    filled: false,
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 9,
                                    ),
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                    hintStyle: TextStyle(
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                  ),
                                )
                              : (_showCollapsedTitle
                                    ? GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: () {
                                          if (_scrollController.hasClients &&
                                              _scrollController.offset > 0) {
                                            HapticFeedback.lightImpact();
                                            _scrollController.animateTo(
                                              0.0,
                                              duration: const Duration(
                                                milliseconds: 380,
                                              ),
                                              curve: Curves.easeOutCubic,
                                            );
                                          }
                                        },
                                        child: Text(
                                          info.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 17,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      )
                                    : null),
                          actions: [
                            if (_selectionMode)
                              TextButton(
                                onPressed: _exitSelectionMode,
                                child: const Text('取消'),
                              )
                            else if (!_isSearching) ...[
                              if (!widget.readOnly)
                                IconButton(
                                  tooltip: '导入歌单',
                                  onPressed: () => showImportPlaylistSheet(
                                    context: context,
                                    api: widget.api,
                                    auth: widget.auth,
                                  ),
                                  icon: const Icon(Icons.playlist_add_rounded),
                                ),
                              if (!widget.readOnly &&
                                  !_isAlbum &&
                                  (!_isInLibrary ||
                                      (!_libraryPlaylist.isLikedPlaylist &&
                                          !_libraryPlaylist.isCreatedPlaylist)))
                                IconButton(
                                  tooltip: _isInLibrary ? '取消收藏歌单' : '收藏歌单',
                                  onPressed: _isMutating
                                      ? null
                                      : (_isInLibrary
                                            ? _deleteOrUncollectPlaylist
                                            : _collectPlaylist),
                                  icon: Icon(
                                    _isInLibrary
                                        ? Icons.bookmark_added_rounded
                                        : Icons.bookmark_add_outlined,
                                  ),
                                ),
                              if (_isMutating)
                                const Padding(
                                  padding: EdgeInsets.only(right: 16),
                                  child: Center(
                                    child: SizedBox.square(
                                      dimension: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.2,
                                      ),
                                    ),
                                  ),
                                )
                              else if (!widget.readOnly &&
                                  ((!_isAlbum && !_isInLibrary) ||
                                      (_isInLibrary &&
                                          !_libraryPlaylist.isLikedPlaylist)))
                                IconButton(
                                  tooltip: '更多',
                                  onPressed: _showPlaylistActionSheet,
                                  icon: const Icon(Icons.more_vert_rounded),
                                ),
                            ] else
                              IconButton(
                                tooltip: '关闭搜索',
                                onPressed: _toggleSearch,
                                icon: const Icon(Icons.close_rounded),
                              ),
                          ],
                          flexibleSpace: _isSearching
                              ? null
                              : FlexibleSpaceBar(
                                  stretchModes: const [
                                    StretchMode.zoomBackground,
                                  ],
                                  background: _HeroHeader(
                                    info: info,
                                    compact: compactHero,
                                    isExporting: _isExportingPlaylist,
                                    isDownloading: _batchDownloading,
                                    onShare: _sharePlaylist,
                                    onDownload: _downloadAll,
                                  ),
                                ),
                        ),
                        if (_isInitialLoading)
                          DecoratedSliver(
                            decoration: sheetDecoration,
                            sliver: const _PlaylistDetailSkeleton(),
                          )
                        else if (_errorMessage case final message?)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: AppErrorView(
                              title: _isAlbum ? '专辑加载失败' : '歌单加载失败',
                              message: message,
                              onRetry: _loadInitial,
                            ),
                          )
                        else
                          DecoratedSliver(
                            decoration: sheetDecoration,
                            sliver: SliverMainAxisGroup(
                              slivers: [
                                if (_albumDetail?.intro?.trim()
                                    case final intro? when intro.isNotEmpty)
                                  SliverToBoxAdapter(
                                    child: Padding(
                                      padding: const EdgeInsets.only(top: 10),
                                      child: ExpandableIntroCard(
                                        title: '专辑介绍',
                                        text: intro,
                                      ),
                                    ),
                                  ),
                                SliverToBoxAdapter(
                                  child: _Actions(
                                    count: _allSongsLoaded
                                        ? _songs.length
                                        : _currentPlaylist.songCount ??
                                              _songs.length,
                                    loadedCount: _songs.length,
                                    sortLabel: _sortModeLabel,
                                    sortActive:
                                        _sortMode != _SongSortMode.defaultOrder,
                                    onSortTap: () => _showSortSheet(context),
                                    onSearchTap: _toggleSearch,
                                    onPlay:
                                        visibleSongs.isEmpty ||
                                            _isStartingPlayback
                                        ? null
                                        : _playAll,
                                    searchQuery: _searchQuery,
                                    searchResultCount: _searchQuery.isNotEmpty
                                        ? visibleSongs.length
                                        : null,
                                    selectionMode: _selectionMode,
                                    selectedCount: _selectedCount,
                                    onSelectTap: visibleSongs.isEmpty
                                        ? null
                                        : _enterSelectionMode,
                                    onCommentTap: _commentTargetId == null
                                        ? null
                                        : _openComments,
                                  ),
                                ),
                                if (!_isAlbum && _loadMoreError != null)
                                  SliverToBoxAdapter(
                                    child: _playlistRetry(
                                      _loadMoreError!,
                                      () => _loadInitial(force: true),
                                    ),
                                  ),
                                if (_isLoadingAllSongs)
                                  const SliverToBoxAdapter(
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(
                                        horizontal: 16,
                                      ),
                                      child: LinearProgressIndicator(
                                        minHeight: 2,
                                      ),
                                    ),
                                  )
                                else if (_searchQuery.isNotEmpty &&
                                    visibleSongs.isEmpty)
                                  const SliverToBoxAdapter(
                                    child: _SearchEmpty(),
                                  ),
                                if (visibleSongs.isNotEmpty) ...[
                                  SliverPadding(
                                    padding: const EdgeInsets.fromLTRB(
                                      8,
                                      0,
                                      8,
                                      12,
                                    ),
                                    sliver: SliverPrototypeExtentList.builder(
                                      key: _songListKey,
                                      prototypeItem: const _SongRowPrototype(),
                                      itemCount: visibleSongs.length,
                                      itemBuilder: (context, index) {
                                        final song = visibleSongs[index];
                                        return _SongRow(
                                          song: song,
                                          player: widget.player,
                                          auth: widget.auth,
                                          canDelete: canEdit,
                                          selectionMode: _selectionMode,
                                          selected: _selectedHashes.contains(
                                            song.hash,
                                          ),
                                          onToggleSelect: () =>
                                              _toggleSongSelection(song),
                                          onTap: () => _playFromVisibleQueue(
                                            song,
                                            List<Song>.of(visibleSongs),
                                          ),
                                          onAddToPlaylist: () =>
                                              _addSongToPlaylist(song),
                                          onDelete: () => _removeSong(song),
                                          onViewArtist: () => _openArtist(song),
                                        );
                                      },
                                    ),
                                  ),
                                  if (_searchQuery.isEmpty &&
                                      (_isAlbum || _loadMoreError == null))
                                    SliverToBoxAdapter(
                                      child: _LoadMoreFooter(
                                        isLoading: !_allSongsLoaded,
                                        errorMessage: _loadMoreError,
                                        onRetry: () =>
                                            _loadInitial(force: true),
                                      ),
                                    ),
                                  if (_searchQuery.isEmpty &&
                                      _similarPlaylists.isNotEmpty)
                                    SliverToBoxAdapter(
                                      child: _SimilarPlaylistsSection(
                                        playlists: _similarPlaylists,
                                        onTap: _openSimilarPlaylist,
                                      ),
                                    ),
                                  const SliverToBoxAdapter(
                                    child: SizedBox(
                                      height: AppLayout.detailBottomPadding,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: bottomInset + AppLayout.miniPlayerGap,
                  child: _selectionMode
                      ? _SelectionBar(
                          selectedCount: _selectedCount,
                          allSelected: _isAllSelected,
                          downloading: _batchDownloading,
                          onToggleAll: _toggleSelectAll,
                          onInvert: _toggleInvertSelection,
                          onDownload: _selectedCount == 0
                              ? null
                              : _downloadSelected,
                        )
                      : MiniPlayer(player: widget.player, auth: widget.auth),
                ),
                if (!_selectionMode &&
                    !_isInitialLoading &&
                    _errorMessage == null)
                  Positioned(
                    left: 20,
                    bottom:
                        bottomInset +
                        AppLayout.miniPlayerHeight +
                        AppLayout.miniPlayerGap +
                        8,
                    child: ListenableSelector<bool>(
                      listenable: widget.player.playbackTrackNotifier,
                      selector: () => widget.player.currentSong != null,
                      builder: (context, hasSong, _) {
                        if (!hasSong) {
                          return const SizedBox.shrink();
                        }
                        return FloatingGlassButton(
                          icon: Icons.my_location_rounded,
                          iconSize: 22,
                          tooltip: '定位到当前歌曲',
                          onTap: _isLocating
                              ? null
                              : () => _locateCurrentSong(userInitiated: true),
                        );
                      },
                    ),
                  ),
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  right: 20,
                  bottom:
                      bottomInset +
                      (_selectionMode
                          ? 78
                          : AppLayout.miniPlayerHeight +
                                AppLayout.miniPlayerGap +
                                8),
                  child: ScrollToTopButton(controller: _scrollController),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 相似歌单横向区块。
class _SimilarPlaylistsSection extends StatelessWidget {
  const _SimilarPlaylistsSection({
    required this.playlists,
    required this.onTap,
  });

  final List<PlaylistSummary> playlists;
  final ValueChanged<PlaylistSummary> onTap;

  @override
  Widget build(BuildContext context) {
    return AppHorizontalRail<PlaylistSummary>(
      title: '相似歌单',
      items: playlists,
      height: 170,
      itemWidth: 120,
      topPadding: 20,
      itemBuilder: (context, playlist) => _SimilarPlaylistCard(
        playlist: playlist,
        onTap: () => onTap(playlist),
      ),
    );
  }
}

class _SimilarPlaylistCard extends StatelessWidget {
  const _SimilarPlaylistCard({required this.playlist, required this.onTap});

  final PlaylistSummary playlist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.lg),
      child: SizedBox(
        width: 120,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              child: Artwork(url: playlist.coverUrl, size: 120),
            ),
            const SizedBox(height: 6),
            Text(
              playlist.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
            ),
            Text(
              playlist.creatorName ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 歌单操作选项数据。
class _ActionOption {
  const _ActionOption({
    required this.icon,
    required this.title,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String title;
  final VoidCallback onTap;
  final bool danger;
}

/// 歌单操作选项条目。
class _ActionOptionTile extends StatelessWidget {
  const _ActionOptionTile({required this.option});

  final _ActionOption option;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final color = option.danger ? colorScheme.error : colorScheme.onSurface;
    return InkWell(
      onTap: () {
        Navigator.of(context).pop();
        option.onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Icon(option.icon, size: 22, color: color),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                option.title,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 歌单详情页顶部背景：只用封面主色做平滑渐变。
///
/// 不叠封面图：封面自身的画面色块（如海面/天空）模糊后会在中部透出形成
/// 色带，改为纯主色晕染后整体过渡均匀。渐变高度对齐头图区域（[heroHeight]），
/// 底部由不透明圆角面板盖住，避免按屏幕比例收尾造成断层。
class _PlaylistBackdrop extends StatelessWidget {
  const _PlaylistBackdrop({required this.accent, required this.heroHeight});

  final Color? accent;
  final double heroHeight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final base = accent ?? colorScheme.primary;
    final top = Color.lerp(colorScheme.surface, base, isDark ? .40 : .34)!;
    final mid = Color.lerp(colorScheme.surface, base, isDark ? .26 : .21)!;
    final bottom = Color.lerp(colorScheme.surface, base, isDark ? .10 : .08)!;
    final tintHeight = heroHeight + 30;

    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: colorScheme.surface),
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          height: tintHeight,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0.0, 0.50, 0.84, 1.0],
                colors: [top, mid, bottom, colorScheme.surface],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 酷狗风歌单顶部：居中大封面 + 标题 + 来源 + 分享/下载圆形按钮。
class _HeroHeader extends StatelessWidget {
  const _HeroHeader({
    required this.info,
    required this.compact,
    required this.isExporting,
    required this.isDownloading,
    required this.onShare,
    required this.onDownload,
  });

  final PlaylistSummary info;
  final bool compact;
  final bool isExporting;
  final bool isDownloading;
  final VoidCallback onShare;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final coverSize = compact ? 112.0 : 156.0;
    final creator = info.creatorName?.trim();
    final creatorLabel = creator == null || creator.isEmpty
        ? 'KA Music'
        : creator;

    return SafeArea(
      bottom: false,
      child: SingleChildScrollView(
        physics: const NeverScrollableScrollPhysics(),
        child: Padding(
          padding: EdgeInsets.fromLTRB(24, compact ? 4 : 46, 24, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: coverSize,
                height: coverSize,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                alpha: theme.brightness == Brightness.dark
                                    ? .42
                                    : .18,
                              ),
                              blurRadius: 24,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: Artwork(
                          url: info.coverUrl,
                          size: coverSize,
                          borderRadius: 16,
                        ),
                      ),
                    ),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: .92),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.music_note_rounded,
                          size: 15,
                          color: Color(0xFF2B2B2B),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(height: compact ? 8 : 14),
              Text(
                info.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: compact ? 17 : 20,
                  fontWeight: FontWeight.w800,
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '来自 $creatorLabel',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12.5,
                  fontWeight: FontWeight.w600,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              SizedBox(height: compact ? 8 : 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _HeroAction(
                    icon: Icons.share_rounded,
                    label: '分享',
                    busy: isExporting,
                    onTap: onShare,
                  ),
                  if (!kIsWeb) ...[
                    SizedBox(width: compact ? 36 : 56),
                    _HeroAction(
                      icon: Icons.download_rounded,
                      label: '下载',
                      busy: isDownloading,
                      onTap: onDownload,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HeroAction extends StatelessWidget {
  const _HeroAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: colorScheme.surface.withValues(alpha: isDark ? .22 : .88),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: busy ? null : onTap,
            child: SizedBox.square(
              dimension: 44,
              child: Center(
                child: busy
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(icon, size: 20, color: colorScheme.onSurface),
              ),
            ),
          ),
        ),
        const SizedBox(height: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _PlaylistDetailSkeleton extends StatelessWidget {
  const _PlaylistDetailSkeleton();

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 118),
      sliver: SliverList.list(
        children: [
          Row(
            children: [
              const _SkeletonBox(width: 108, height: 18, radius: 7),
              const Spacer(),
              _SkeletonBox(width: 104, height: 40, radius: 20),
            ],
          ),
          const SizedBox(height: 20),
          for (var index = 0; index < 10; index++) ...[
            const _PlaylistSkeletonSongRow(),
            const SizedBox(height: 18),
          ],
        ],
      ),
    );
  }
}

class _PlaylistSkeletonSongRow extends StatelessWidget {
  const _PlaylistSkeletonSongRow();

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
              _SkeletonBox(width: 142, height: 14, radius: 6),
            ],
          ),
        ),
        SizedBox(width: 12),
        _SkeletonBox(width: 38, height: 14, radius: 6),
        SizedBox(width: 18),
        _SkeletonBox(width: 24, height: 24, radius: 12),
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

class _Actions extends StatelessWidget {
  const _Actions({
    required this.count,
    required this.loadedCount,
    required this.onPlay,
    required this.sortLabel,
    required this.onSortTap,
    required this.onSearchTap,
    this.sortActive = false,
    this.searchQuery,
    this.searchResultCount,
    this.selectionMode = false,
    this.selectedCount = 0,
    this.onSelectTap,
    this.onCommentTap,
  });

  final int count;
  final int loadedCount;
  final VoidCallback? onPlay;
  final String? searchQuery;
  final int? searchResultCount;
  final String sortLabel;
  final VoidCallback onSortTap;
  final VoidCallback onSearchTap;
  final bool sortActive;
  final bool selectionMode;
  final int selectedCount;
  final VoidCallback? onSelectTap;

  /// 歌单 / 专辑评论入口；为空时不显示。
  final VoidCallback? onCommentTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isSearching = searchQuery != null && searchQuery!.isNotEmpty;
    final playLabel = isSearching
        ? '播放结果'
        : '${count > 0 ? count : loadedCount}首歌曲';

    if (selectionMode) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
        child: Row(
          children: [
            Icon(
              Icons.check_circle_rounded,
              size: 18,
              color: colorScheme.primary,
            ),
            const SizedBox(width: 6),
            Text(
              '已选择 $selectedCount 首',
              style: theme.textTheme.bodyLarge?.copyWith(
                color: colorScheme.primary,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 6, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _PlayAllPill(label: playLabel, onTap: onPlay),
                ),
              ),
              if (onCommentTap != null)
                IconButton(
                  tooltip: '评论',
                  onPressed: onCommentTap,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.comment_outlined),
                ),
              IconButton(
                tooltip: '搜索',
                onPressed: onSearchTap,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.search_rounded),
              ),
              if (!kIsWeb && !isSearching && onSelectTap != null)
                IconButton(
                  tooltip: '批量选择',
                  onPressed: onSelectTap,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.checklist_rounded),
                ),
              IconButton(
                tooltip: '排序：$sortLabel',
                onPressed: onSortTap,
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.swap_vert_rounded,
                  color: sortActive ? colorScheme.primary : null,
                ),
              ),
            ],
          ),
          if (isSearching)
            Padding(
              padding: const EdgeInsets.only(left: 4, top: 2),
              child: Text(
                '搜索结果：${searchResultCount ?? 0} 首',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            )
          else if (count > 0 && loadedCount < count)
            Padding(
              padding: const EdgeInsets.only(left: 4, top: 2),
              child: Text(
                '已加载 $loadedCount / $count 首',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 酷狗风渐蓝播放胶囊按钮。
class _PlayAllPill extends StatelessWidget {
  const _PlayAllPill({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final radius = BorderRadius.circular(999);
    return Opacity(
      opacity: enabled ? 1 : .5,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: Ink(
            height: 40,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF4FC8FF), Color(0xFF2E7BF6)],
              ),
              borderRadius: radius,
            ),
            child: Padding(
              padding: const EdgeInsets.only(left: 6, right: 16),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: .24),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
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

class _SearchEmpty extends StatelessWidget {
  const _SearchEmpty();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 40, 18, 160),
      child: Column(
        children: [
          Icon(
            Icons.search_off_rounded,
            size: 48,
            color: colorScheme.onSurfaceVariant.withValues(alpha: .5),
          ),
          const SizedBox(height: 12),
          Text(
            '没有找到匹配的歌曲',
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

Widget _playlistRetry(String message, VoidCallback onRetry) => Center(
  child: TextButton.icon(
    onPressed: onRetry,
    icon: const Icon(Icons.refresh_rounded),
    label: Text(message),
  ),
);

class _LoadMoreFooter extends StatelessWidget {
  const _LoadMoreFooter({
    required this.isLoading,
    required this.errorMessage,
    required this.onRetry,
  });

  final bool isLoading;
  final String? errorMessage;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (errorMessage != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 118),
        child: _playlistRetry(errorMessage!, onRetry),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 118),
      child: Center(
        child: Text(
          isLoading ? '正在加载其余歌曲…' : '已加载全部',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

// 以列表使用的字体和当前缩放比例测量行高，长歌单也能准确跳到指定行。
// 以列表使用的字体和当前缩放比例测量行高，长歌单也能准确跳到指定行。
class _SongRowPrototype extends StatelessWidget {
  const _SongRowPrototype();

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
      child: Row(
        children: [
          const SizedBox.square(dimension: 46),
          const SizedBox(width: 12),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '曲目',
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: 3),
              Text('歌手', style: textTheme.bodySmall?.copyWith(fontSize: 12.5)),
            ],
          ),
        ],
      ),
    );
  }
}

class _SongRow extends StatelessWidget {
  const _SongRow({
    required this.song,
    required this.player,
    required this.auth,
    required this.canDelete,
    required this.onTap,
    required this.onAddToPlaylist,
    required this.onDelete,
    required this.onViewArtist,
    this.selectionMode = false,
    this.selected = false,
    this.onToggleSelect,
  });

  final Song song;
  final PlayerController player;
  final AuthController auth;
  final bool canDelete;
  final VoidCallback onTap;
  final VoidCallback onAddToPlaylist;
  final VoidCallback onDelete;
  final VoidCallback onViewArtist;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onToggleSelect;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    // 歌曲行响应 player 重建，高频更新会触发 Windows AXTree 竞态崩溃
    final artwork = SongArtwork(song: song, size: 46, borderRadius: 8);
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
          final titleStyle = Theme.of(context).textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w700,
            fontSize: 15,
          );
          final artistStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
            fontSize: 12.5,
            color: active
                ? activeColor.withValues(alpha: .72)
                : colorScheme.onSurfaceVariant,
          );
          List<SongSheetAction> buildSongActions() => [
            SongSheetAction(
              icon: Icons.play_arrow_rounded,
              title: '立即播放',
              onTap: onTap,
            ),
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
            if (canDelete)
              SongSheetAction(
                icon: Icons.delete_outline_rounded,
                title: '从歌单删除',
                danger: true,
                onTap: onDelete,
              ),
            if (player.downloadController != null)
              SongSheetAction(
                icon: player.downloadController!.isDownloaded(song)
                    ? Icons.download_done_rounded
                    : Icons.download_rounded,
                title: player.downloadController!.isDownloaded(song)
                    ? '已下载'
                    : '下载',
                onTap: () => player.downloadController!.download(
                  song,
                  player.downloadQuality,
                ),
              ),
          ];

          return GestureDetector(
            onSecondaryTapUp: selectionMode
                ? null
                : (details) => showDesktopSongContextMenu(
                    context: context,
                    globalPosition: details.globalPosition,
                    song: song,
                    actions: buildSongActions(),
                  ),
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: selectionMode ? onToggleSelect : onTap,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                decoration: BoxDecoration(
                  color: active
                      ? activeColor.withValues(alpha: .08)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    if (selectionMode) ...[
                      Checkbox(
                        value: selected,
                        onChanged: (_) => onToggleSelect?.call(),
                        visualDensity: VisualDensity.compact,
                      ),
                      const SizedBox(width: 2),
                    ],
                    SizedBox.square(
                      dimension: 46,
                      child: Stack(
                        children: [
                          cachedArtwork!,
                          if (active)
                            Positioned(
                              right: 3,
                              bottom: 3,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: colorScheme.surface.withValues(
                                    alpha: .92,
                                  ),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.all(2.5),
                                  child: NowPlayingBadge(
                                    active: active,
                                    playing: trackState.playing,
                                    color: activeColor,
                                    size: 13,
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
                          active
                              ? MarqueeText(
                                  text: song.title,
                                  style: titleStyle?.copyWith(
                                    color: activeColor,
                                  ),
                                )
                              : Text(
                                  song.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: titleStyle,
                                ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Flexible(
                                fit: FlexFit.loose,
                                child: Text(
                                  song.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: artistStyle,
                                ),
                              ),
                              if (!selectionMode) ...[
                                const SizedBox(width: 6),
                                _DownloadedIndicator(
                                  player: player,
                                  song: song,
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (!selectionMode) ...[
                      FavoriteIconButton(
                        song: song,
                        auth: auth,
                        size: 36,
                        iconSize: 20,
                      ),
                      IconButton(
                        tooltip: '更多',
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          showSongActionSheet(
                            context: context,
                            song: song,
                            actions: buildSongActions().skip(1).toList(),
                          );
                        },
                        icon: const Icon(Icons.more_vert_rounded, size: 20),
                      ),
                    ],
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

class _DownloadedIndicator extends StatelessWidget {
  const _DownloadedIndicator({required this.player, required this.song});

  final PlayerController player;
  final Song song;

  @override
  Widget build(BuildContext context) {
    final downloads = player.downloadController;
    if (downloads == null) return const SizedBox.shrink();

    return ListenableSelector<bool>(
      listenable: downloads,
      selector: () => downloads.isDownloaded(song),
      builder: (context, downloaded, _) {
        if (!downloaded) {
          return const SizedBox.shrink();
        }
        return Tooltip(
          message: '已下载',
          child: Material(
            color: const Color(0x1A24C768),
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: () => Toast.info('已下载，播放时将优先使用本地文件'),
              child: const SizedBox.square(
                dimension: 16,
                child: Icon(
                  Icons.check_rounded,
                  size: 12,
                  color: Color(0xFF24C768),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 多选模式底部操作栏：全选 / 反选 / 批量下载。
class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.selectedCount,
    required this.allSelected,
    required this.downloading,
    required this.onToggleAll,
    required this.onInvert,
    required this.onDownload,
  });

  final int selectedCount;
  final bool allSelected;
  final bool downloading;
  final VoidCallback onToggleAll;
  final VoidCallback onInvert;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: AppPanel(
        padding: const EdgeInsets.fromLTRB(8, 4, 12, 4),
        child: Row(
          children: [
            TextButton(
              onPressed: onToggleAll,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(allSelected ? '取消全选' : '全选'),
            ),
            TextButton(
              onPressed: onInvert,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('反选'),
            ),
            Expanded(
              child: Text(
                '已选择 $selectedCount 首',
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            FilledButton.icon(
              onPressed: downloading ? null : onDownload,
              icon: downloading
                  ? const SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_rounded, size: 18),
              label: Text(downloading ? '加入中…' : '下载($selectedCount)'),
              style: FilledButton.styleFrom(
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _SongSortMode { defaultOrder, byTitle, byArtist, byAlbum }

enum _SongRemovalChoice { playlistOnly, playlistAndDownload }

enum _PlaylistShareAction { exportTxt, copy }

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
