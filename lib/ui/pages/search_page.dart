import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import '../widgets/liquid_glass_ui.dart';
import '../widgets/app_section.dart';
import '../design_tokens.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../core/api_client.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../../services/search_history_service.dart';
import '../../services/search_ui_settings.dart';
import '../widgets/artwork.dart';
import '../widgets/clickable_artist_text.dart';
import '../widgets/song_artwork.dart';
import '../widgets/mini_player.dart';
import '../widgets/favorite_button.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/toast.dart';
import '../widgets/marquee_text.dart';
import '../widgets/scroll_to_top_button.dart';
import '../widgets/state_selector.dart';
import '../adaptive_layout.dart';
import 'artist_detail_page.dart';
import 'playlist_detail_page.dart';
import 'song_detail_page.dart';
import 'song_recognition_page.dart';
import 'dart:math' as math;

class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    this.initialKeyword = '',
  });

  final String initialKeyword;
  final MusicApi api;
  final AuthController auth;
  final PlayerController player;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

/// 搜索平台。
enum _SearchPlatform { kugou, netease }

/// 搜索类型。
enum _SearchType { song, artist, album, special }

typedef _SearchScopeKey = ({
  String query,
  _SearchType type,
  _SearchPlatform platform,
});

class _SearchScopeState {
  const _SearchScopeState({
    this.songs = const [],
    this.artists = const [],
    this.albums = const [],
    this.playlists = const [],
    this.seenKeys = const {},
    this.page = 0,
    this.hasMore = false,
    this.isLoading = false,
    this.isLoadingMore = false,
    this.error,
    this.loadMoreError,
  });

  final List<Song> songs;
  final List<SearchArtistItem> artists;
  final List<ArtistAlbum> albums;
  final List<PlaylistSummary> playlists;
  final Set<String> seenKeys;
  final int page;
  final bool hasMore;
  final bool isLoading;
  final bool isLoadingMore;
  final String? error;
  final String? loadMoreError;

  bool get isLoaded => page > 0 && error == null;

  _SearchScopeState copyWith({
    List<Song>? songs,
    List<SearchArtistItem>? artists,
    List<ArtistAlbum>? albums,
    List<PlaylistSummary>? playlists,
    Set<String>? seenKeys,
    int? page,
    bool? hasMore,
    bool? isLoading,
    bool? isLoadingMore,
    String? error,
    bool clearError = false,
    String? loadMoreError,
    bool clearLoadMoreError = false,
  }) {
    return _SearchScopeState(
      songs: songs ?? this.songs,
      artists: artists ?? this.artists,
      albums: albums ?? this.albums,
      playlists: playlists ?? this.playlists,
      seenKeys: seenKeys ?? this.seenKeys,
      page: page ?? this.page,
      hasMore: hasMore ?? this.hasMore,
      isLoading: isLoading ?? this.isLoading,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      error: clearError ? null : (error ?? this.error),
      loadMoreError: clearLoadMoreError
          ? null
          : (loadMoreError ?? this.loadMoreError),
    );
  }
}

class _SearchPageState extends State<SearchPage> {
  static const _pageSize = 30;
  static const _loadMoreThresholdPx = 400.0;

  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  final _resultsScrollController = ScrollController();
  Timer? _debounce;

  List<SearchHotCategory> _hotCategories = const [];
  var _hotLoading = false;
  List<String> _suggestions = const [];
  bool _suggestLoading = false;
  final Map<_SearchScopeKey, _SearchScopeState> _scopeStates = {};
  bool _searched = false;

  /// 最近一次真正发起搜索的关键词。
  ///
  /// 用来区分「输入框里是新词」和「已经搜过这个词」：用户改了关键词但还没
  /// 点搜索时，不应该继续展示上一次的旧结果，而是回到联想词列表。
  String _lastSearchedKeyword = '';

  /// 正式搜索的请求代次。
  ///
  /// 快速搜 A、B 时 A 可能后返回并覆盖 B 的结果，还会把 A 写进搜索历史。
  /// 每次发起搜索自增，返回时校验代次 + 关键词 + 类型 + 平台，过期结果直接丢弃。
  int _searchSerial = 0;

  _SearchPlatform _platform = _SearchPlatform.kugou;
  _SearchType _type = _SearchType.song;

  _SearchPlatform _effectivePlatform(
    _SearchType type,
    _SearchPlatform platform,
  ) => type == _SearchType.song ? platform : _SearchPlatform.kugou;

  _SearchScopeKey _scopeKey(
    String query,
    _SearchType type,
    _SearchPlatform platform,
  ) => (query: query, type: type, platform: _effectivePlatform(type, platform));

  _SearchScopeState? get _currentScopeState {
    if (!_searched || _lastSearchedKeyword.isEmpty) return null;
    return _scopeStates[_scopeKey(_lastSearchedKeyword, _type, _platform)];
  }

  // 搜索历史
  final _historyService = SearchHistoryService();
  final _searchUi = SearchUiSettings.instance;

  /// 是否展示热搜（设置项，默认开启）。关闭时搜索页不请求也不渲染热搜。
  bool get _showHotSearch => _searchUi.showHotSearch.value;
  List<String> _searchHistory = const [];

  @override
  void initState() {
    super.initState();
    if (widget.initialKeyword.isEmpty) _focusNode.requestFocus();
    _focusNode.addListener(_onFocusChanged);
    _resultsScrollController.addListener(_maybeLoadMore);
    _searchUi.showHotSearch.addListener(_onShowHotSearchChanged);
    _loadHotKeywords();
    _loadSearchHistory();
    if (widget.initialKeyword.isNotEmpty) {
      _onKeywordTap(widget.initialKeyword);
    }
    _lastRawText = _controller.text;
    _controller.addListener(_onTextChanged);
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onShowHotSearchChanged() {
    if (!mounted) return;
    setState(() {});
    _loadHotKeywords();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _focusNode.removeListener(_onFocusChanged);
    _resultsScrollController.removeListener(_maybeLoadMore);
    _searchUi.showHotSearch.removeListener(_onShowHotSearchChanged);
    _controller.dispose();
    _focusNode.dispose();
    _resultsScrollController.dispose();
    super.dispose();
  }

  Future<void> _loadHotKeywords() async {
    if (!_showHotSearch || _hotLoading || _hotCategories.isNotEmpty) return;
    _hotLoading = true;
    try {
      final categories = await widget.api.searchHotKeywords();
      if (mounted) {
        setState(() {
          _hotCategories = categories;
          _hotLoading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _hotLoading = false);
      }
    }
  }

  /// 加载本地搜索历史。
  Future<void> _loadSearchHistory() async {
    final history = await _historyService.getHistory();
    if (mounted) setState(() => _searchHistory = history);
  }

  String _lastRawText = '';

  void _onTextChanged() {
    final rawText = _controller.text;
    if (rawText == _lastRawText) return;
    _lastRawText = rawText;
    _debounce?.cancel();
    final text = rawText.trim();
    // 修改后再改回原词，也不能让旧请求回填结果或写入历史。光标移动不算修改。
    if (text.isEmpty || (_searched && text != _lastSearchedKeyword)) {
      _searchSerial++;
      setState(() {
        _suggestions = const [];
        _suggestLoading = false;
        _scopeStates.clear();
        _searched = false;
        _lastSearchedKeyword = '';
      });
      if (text.isEmpty) return;
    } else {
      setState(() {});
    }
    _debounce = Timer(const Duration(milliseconds: 300), () {
      _fetchSuggestions(text);
    });
  }

  Future<void> _fetchSuggestions(String keywords) async {
    setState(() => _suggestLoading = true);
    try {
      final suggestions = await widget.api.searchSuggest(keywords);
      // 请求返回时输入框可能已经变了，丢弃过期联想词
      if (mounted && _controller.text.trim() == keywords) {
        setState(() {
          _suggestions = suggestions;
          _suggestLoading = false;
        });
      }
    } catch (_) {
      if (mounted && _controller.text.trim() == keywords) {
        setState(() {
          _suggestions = const [];
          _suggestLoading = false;
        });
      }
    }
  }

  String _formatSearchError(Object error) {
    return switch (error) {
      http.ClientException() => '无法连接，请检查网络',
      TimeoutException() => '请求超时，请检查网络后重试',
      ApiException(statusCode: 401 || 403) => '搜索请求被拒绝',
      // 只有本地超时和会话切换等提示没有 HTTP 状态码，不能显示服务端原文。
      ApiException(statusCode: null, :final message) => message,
      _ => '搜索服务暂时不可用',
    };
  }

  Future<void> _search(String keywords, {bool forceRefresh = true}) async {
    if (keywords.isEmpty) return;
    _focusNode.unfocus();
    _debounce?.cancel();
    if (_resultsScrollController.hasClients) {
      _resultsScrollController.jumpTo(0.0);
    }
    final type = _type;
    final platform = _platform;
    final key = _scopeKey(keywords, type, platform);

    if (keywords != _lastSearchedKeyword) {
      _scopeStates.clear();
    }

    if (!forceRefresh) {
      final cached = _scopeStates[key];
      if (cached != null && cached.isLoaded) {
        _searchSerial++;
        setState(() {
          if (cached.isLoadingMore) {
            _scopeStates[key] = cached.copyWith(isLoadingMore: false);
          }
          _suggestions = const [];
          _suggestLoading = false;
          _searched = true;
          _lastSearchedKeyword = keywords;
        });
        return;
      }
    }

    final serial = ++_searchSerial;
    setState(() {
      _scopeStates[key] = const _SearchScopeState(isLoading: true);
      _suggestions = const [];
      _suggestLoading = false;
      _searched = true;
      _lastSearchedKeyword = keywords;
    });

    try {
      switch (type) {
        case _SearchType.artist:
          // 歌手搜索仅酷狗源支持，不受平台切换影响。
          final artists = await widget.api.searchArtists(keywords, page: 1);
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          setState(() {
            _scopeStates[key] = _SearchScopeState(
              artists: List<SearchArtistItem>.of(artists),
              seenKeys: {for (final a in artists) a.id},
              page: 1,
              hasMore: artists.isNotEmpty,
            );
          });
        case _SearchType.special:
          // 歌单搜索仅酷狗源支持，不受平台切换影响。
          final playlists = await widget.api.searchPlaylists(keywords, page: 1);
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          setState(() {
            _scopeStates[key] = _SearchScopeState(
              playlists: List<PlaylistSummary>.of(playlists),
              seenKeys: {for (final p in playlists) p.id},
              page: 1,
              hasMore: playlists.isNotEmpty,
            );
          });
        case _SearchType.album:
          final albums = await widget.api.searchAlbums(
            keywords,
            page: 1,
            pageSize: _pageSize,
          );
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          setState(() {
            _scopeStates[key] = _SearchScopeState(
              albums: List<ArtistAlbum>.of(albums),
              seenKeys: {for (final a in albums) a.id},
              page: 1,
              hasMore: albums.length >= _pageSize,
            );
          });
        case _SearchType.song:
          final songs = platform == _SearchPlatform.netease
              ? await widget.api.searchNetEaseSongs(
                  keywords,
                  limit: _pageSize,
                  offset: 0,
                )
              : await widget.api.searchSongs(
                  keywords,
                  page: 1,
                  pageSize: _pageSize,
                );
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          setState(() {
            _scopeStates[key] = _SearchScopeState(
              songs: List<Song>.of(songs),
              seenKeys: {for (final s in songs) s.hash},
              page: 1,
              hasMore: songs.length >= _pageSize,
            );
          });
      }
    } catch (error) {
      if (!_isCurrentSearch(serial, keywords, type, platform)) return;
      setState(() {
        _scopeStates[key] = _SearchScopeState(error: _formatSearchError(error));
      });
      return;
    }

    // 历史写入独立于搜索结果，本机存储异常不能让已取得的列表消失。
    try {
      await _historyService.add(keywords);
      if (_isCurrentSearch(serial, keywords, type, platform)) {
        await _loadSearchHistory();
      }
    } catch (_) {
      debugPrint('[KA Music][search] 无法更新搜索历史');
    }
  }

  void _maybeLoadMore() {
    if (!_resultsScrollController.hasClients) return;
    final state = _currentScopeState;
    if (state == null ||
        !state.isLoaded ||
        !state.hasMore ||
        state.isLoading ||
        state.isLoadingMore ||
        state.loadMoreError != null) {
      return;
    }
    final position = _resultsScrollController.position;
    if (position.maxScrollExtent <= 0) return;
    if (position.extentAfter < _loadMoreThresholdPx) {
      _loadMore();
    }
  }

  Future<void> _loadMore() async {
    final keywords = _lastSearchedKeyword;
    if (!_searched || keywords.isEmpty) return;
    final type = _type;
    final platform = _platform;
    final key = _scopeKey(keywords, type, platform);
    final current = _scopeStates[key];
    if (current == null ||
        !current.isLoaded ||
        !current.hasMore ||
        current.isLoading ||
        current.isLoadingMore) {
      return;
    }

    final nextPage = current.page + 1;
    final serial = ++_searchSerial;
    setState(() {
      _scopeStates[key] = current.copyWith(
        isLoadingMore: true,
        clearLoadMoreError: true,
      );
    });

    try {
      switch (type) {
        case _SearchType.artist:
          final incoming = await widget.api.searchArtists(
            keywords,
            page: nextPage,
          );
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          final latest = _scopeStates[key] ?? current;
          final seen = Set<String>.of(latest.seenKeys);
          final added = <SearchArtistItem>[
            for (final item in incoming)
              if (seen.add(item.id)) item,
          ];
          setState(() {
            _scopeStates[key] = latest.copyWith(
              artists: [...latest.artists, ...added],
              seenKeys: seen,
              page: nextPage,
              hasMore: incoming.isNotEmpty && added.isNotEmpty,
              isLoadingMore: false,
            );
          });
        case _SearchType.special:
          final incoming = await widget.api.searchPlaylists(
            keywords,
            page: nextPage,
          );
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          final latest = _scopeStates[key] ?? current;
          final seen = Set<String>.of(latest.seenKeys);
          final added = <PlaylistSummary>[
            for (final item in incoming)
              if (seen.add(item.id)) item,
          ];
          setState(() {
            _scopeStates[key] = latest.copyWith(
              playlists: [...latest.playlists, ...added],
              seenKeys: seen,
              page: nextPage,
              hasMore: incoming.isNotEmpty && added.isNotEmpty,
              isLoadingMore: false,
            );
          });
        case _SearchType.album:
          final incoming = await widget.api.searchAlbums(
            keywords,
            page: nextPage,
            pageSize: _pageSize,
          );
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          final latest = _scopeStates[key] ?? current;
          final seen = Set<String>.of(latest.seenKeys);
          final added = <ArtistAlbum>[
            for (final item in incoming)
              if (seen.add(item.id)) item,
          ];
          setState(() {
            _scopeStates[key] = latest.copyWith(
              albums: [...latest.albums, ...added],
              seenKeys: seen,
              page: nextPage,
              hasMore: incoming.length >= _pageSize && added.isNotEmpty,
              isLoadingMore: false,
            );
          });
        case _SearchType.song:
          final incoming = platform == _SearchPlatform.netease
              ? await widget.api.searchNetEaseSongs(
                  keywords,
                  limit: _pageSize,
                  offset: (nextPage - 1) * _pageSize,
                )
              : await widget.api.searchSongs(
                  keywords,
                  page: nextPage,
                  pageSize: _pageSize,
                );
          if (!_isCurrentSearch(serial, keywords, type, platform)) return;
          final latest = _scopeStates[key] ?? current;
          final seen = Set<String>.of(latest.seenKeys);
          final added = <Song>[
            for (final item in incoming)
              if (seen.add(item.hash)) item,
          ];
          setState(() {
            _scopeStates[key] = latest.copyWith(
              songs: [...latest.songs, ...added],
              seenKeys: seen,
              page: nextPage,
              hasMore: incoming.length >= _pageSize && added.isNotEmpty,
              isLoadingMore: false,
            );
          });
      }
    } catch (error) {
      if (!_isCurrentSearch(serial, keywords, type, platform)) return;
      final latest = _scopeStates[key] ?? current;
      setState(() {
        _scopeStates[key] = latest.copyWith(
          isLoadingMore: false,
          loadMoreError: _formatSearchError(error),
        );
      });
    }
  }

  /// 请求返回时校验是否仍是最新一次搜索：代次、关键词、类型、平台都要一致。
  ///
  /// 还要校验输入框内容：用户改了关键词但没重新搜索时，旧结果不应回填。
  bool _isCurrentSearch(
    int serial,
    String keywords,
    _SearchType type,
    _SearchPlatform platform,
  ) {
    return mounted &&
        serial == _searchSerial &&
        // 返回或替换转场时页面仍挂载，但路由已失效。被详情页临时覆盖时仍有效。
        ModalRoute.isActiveOf(context) != false &&
        keywords == _lastSearchedKeyword &&
        _controller.text.trim() == keywords &&
        type == _type &&
        platform == _platform;
  }

  void _onSubmit() {
    final text = _controller.text.trim();
    if (text.isNotEmpty) _search(text);
  }

  void _onKeywordTap(String keyword) {
    _controller.text = keyword;
    _controller.selection = TextSelection.fromPosition(
      TextPosition(offset: keyword.length),
    );
    _search(keyword);
  }

  Widget _recognitionButton() => IconButton(
    tooltip: '听歌识曲',
    icon: const Icon(Icons.graphic_eq_rounded),
    onPressed: () {
      _focusNode.unfocus();
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => SongRecognitionPage(
            auth: widget.auth,
            player: widget.player,
            onSearchSong: (query) {
              Navigator.of(context).pop();
              if (!mounted) return;
              // 保留用户选择的音源，直接搜单曲，避免先按旧词触发一次搜索。
              _type = _SearchType.song;
              _onKeywordTap(query);
            },
          ),
        ),
      );
    },
  );

  void _switchPlatform(_SearchPlatform platform) {
    if (_platform == platform) return;
    setState(() => _platform = platform);
    // 如果已有搜索关键词，切换平台后恢复该源的分页状态或发起首次搜索
    final text = _controller.text.trim();
    if (text.isNotEmpty && _searched) {
      _search(text, forceRefresh: false);
    }
  }

  void _switchType(_SearchType type) {
    if (_type == type) return;
    setState(() => _type = type);
    // 已有搜索关键词时切换类型后恢复该 Tab 的独立分页状态或发起首次搜索
    final text = _controller.text.trim();
    if (text.isNotEmpty && _searched) {
      _search(text, forceRefresh: false);
    }
  }

  /// 打开专辑：复用歌单详情页展示专辑曲目。
  void _openAlbum(ArtistAlbum album) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: widget.api,
          auth: widget.auth,
          player: widget.player,
          playlist: PlaylistSummary.fromAlbum(album),
        ),
      ),
    );
  }

  /// 打开歌手搜索结果对应的歌手详情页。
  void _openArtistItem(SearchArtistItem artist) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ArtistDetailPage(
          api: widget.api,
          auth: widget.auth,
          artist: artist.toArtistRef(),
          player: widget.player,
        ),
      ),
    );
  }

  /// 打开歌单搜索结果对应的歌单详情页。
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

  void _playSong(Song song) {
    final songs = _currentScopeState?.songs ?? const <Song>[];
    widget.player.playSong(song, queue: songs);
  }

  void _openArtist(Song song) {
    openArtistDetail(
      context: context,
      api: widget.api,
      auth: widget.auth,
      player: widget.player,
      song: song,
    );
  }

  Widget _buildCarSearchHeader(BuildContext context, ColorScheme colorScheme) {
    return Row(
      children: [
        IconButton(
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(Icons.arrow_back_ios_new_rounded),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Container(
            height: 46,
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest.withValues(alpha: .54),
              borderRadius: BorderRadius.circular(AppRadius.xxl),
            ),
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                TextField(
                  controller: _controller,
                  focusNode: _focusNode,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _onSubmit(),
                  textAlignVertical: TextAlignVertical.center,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: (!_focusNode.hasFocus && _controller.text.isNotEmpty)
                        ? Colors.transparent
                        : colorScheme.onSurface,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIconConstraints: const BoxConstraints(
                      minWidth: 46,
                      minHeight: 46,
                    ),
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    suffixIconConstraints: const BoxConstraints(
                      minWidth: 46,
                      minHeight: 46,
                    ),
                    suffixIcon: _controller.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded),
                            padding: EdgeInsets.zero,
                            onPressed: () {
                              _controller.clear();
                              _focusNode.requestFocus();
                            },
                          )
                        : null,
                    hintText: '搜索歌曲、歌手、专辑',
                    hintStyle: TextStyle(color: colorScheme.onSurfaceVariant),
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  ),
                ),
                if (!_focusNode.hasFocus && _controller.text.isNotEmpty)
                  Positioned.fill(
                    left: 46,
                    right: 46,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: () => _focusNode.requestFocus(),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: IgnorePointer(
                          child: MarqueeText(
                            text: _controller.text,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                              color: colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        _recognitionButton(),
        const SizedBox(width: 12),
        ElevatedButton(
          onPressed: _controller.text.trim().isNotEmpty
              ? _onSubmit
              : () => Navigator.of(context).pop(),
          style: ElevatedButton.styleFrom(
            backgroundColor: colorScheme.primary,
            foregroundColor: colorScheme.onPrimary,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.xxl),
            ),
          ),
          child: Text(
            _controller.text.trim().isNotEmpty ? '搜索' : '取消',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isLandscape = size.width > size.height;
    final colorScheme = Theme.of(context).colorScheme;
    // 车机式搜索栏仅在车机模式开启时使用，普通横屏用标准布局。
    final isCarMode = isLandscape && ThemeController.instance.carModeEnabled;

    if (isCarMode) {
      return Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
            child: Column(
              children: [
                _buildCarSearchHeader(context, colorScheme),
                const SizedBox(height: 16),
                Expanded(child: _buildBody(context)),
              ],
            ),
          ),
        ),
      );
    }

    return LiquidGlassBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          toolbarHeight: 64,
          titleSpacing: 4,
          title: DecoratedBox(
            decoration: BoxDecoration(
              color: colorScheme.surface,
              borderRadius: BorderRadius.circular(AppRadius.pill),
              border: Border.all(color: colorScheme.outlineVariant),
            ),
            child: SizedBox(
              height: 42,
              child: Stack(
                alignment: Alignment.centerLeft,
                children: [
                  TextField(
                    controller: _controller,
                    focusNode: _focusNode,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _onSubmit(),
                    textAlignVertical: TextAlignVertical.center,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color:
                          (!_focusNode.hasFocus && _controller.text.isNotEmpty)
                          ? Colors.transparent
                          : colorScheme.onSurface,
                    ),
                    cursorColor: colorScheme.primary,
                    decoration: InputDecoration(
                      isDense: true,
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 38,
                      ),
                      // 搜索按钮：点一下即用当前输入主动发起搜索，
                      // 与键盘上的「搜索」键、回车行为一致。
                      prefixIcon: IconButton(
                        icon: Icon(
                          Icons.search_rounded,
                          color: colorScheme.onSurfaceVariant,
                          size: 20,
                        ),
                        padding: EdgeInsets.zero,
                        splashRadius: 16,
                        tooltip: '搜索',
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 38,
                        ),
                        onPressed: _onSubmit,
                      ),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 38,
                      ),
                      suffixIcon: _controller.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.close_rounded, size: 18),
                              padding: EdgeInsets.zero,
                              splashRadius: 16,
                              constraints: const BoxConstraints(
                                minWidth: 36,
                                minHeight: 38,
                              ),
                              onPressed: () {
                                _controller.clear();
                                _focusNode.requestFocus();
                              },
                            )
                          : null,
                      hintText: '搜索歌曲、歌手、专辑',
                      hintStyle: TextStyle(
                        color: colorScheme.onSurfaceVariant,
                        fontSize: 14,
                      ),
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 0,
                      ),
                    ),
                  ),
                  if (!_focusNode.hasFocus && _controller.text.isNotEmpty)
                    Positioned.fill(
                      left: 36,
                      right: 36,
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: () => _focusNode.requestFocus(),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: IgnorePointer(
                            child: MarqueeText(
                              text: _controller.text,
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w500,
                                color: colorScheme.onSurface,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            _recognitionButton(),
            // 有内容时右上角是「搜索」，点一下主动发起搜索；
            // 输入框清空后变回「取消」，点了关闭搜索页。
            TextButton(
              onPressed: _controller.text.trim().isNotEmpty
                  ? _onSubmit
                  : () => Navigator.of(context).pop(),
              child: Text(
                _controller.text.trim().isNotEmpty ? '搜索' : '取消',
                style: TextStyle(
                  color: colorScheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: AdaptiveContentPadding(
          child: Stack(
            children: [
              Positioned.fill(child: _buildBody(context)),
              Positioned(
                left: 0,
                right: 0,
                bottom: MediaQuery.paddingOf(context).bottom + 10,
                child: MiniPlayer(player: widget.player, auth: widget.auth),
              ),
              Positioned(
                right: 20,
                bottom:
                    MediaQuery.paddingOf(context).bottom +
                    AppLayout.miniPlayerHeight +
                    AppLayout.miniPlayerGap +
                    8,
                child: ScrollToTopButton(controller: _resultsScrollController),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final text = _controller.text.trim();

    return Column(
      children: [
        // 类型/平台切换栏（仅搜索状态下显示）
        if (text.isNotEmpty || _searched) ...[
          _TypeSelector(type: _type, onChanged: _switchType),
          // 只有歌曲搜索同时支持网易云，其余类型（歌手/专辑/歌单）仅酷狗源
          if (_type == _SearchType.song)
            _PlatformSelector(platform: _platform, onChanged: _switchPlatform),
        ],
        Expanded(child: _buildContent(context, text)),
      ],
    );
  }

  Widget _buildContent(BuildContext context, String text) {
    final scope = _currentScopeState;
    if (scope != null && scope.isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    // 只有输入框内容与上次搜索词一致时才展示结果，否则回到联想词，
    // 保证「改了词就能看到新的联想词」而不是停留在旧结果上。
    final showResults =
        _searched && text.isNotEmpty && text == _lastSearchedKeyword;

    if (showResults && scope != null) {
      if (scope.error case final error?) {
        return _SearchFeedback(title: error, onRetry: _onSubmit);
      }
      switch (_type) {
        case _SearchType.artist:
          return scope.artists.isEmpty
              ? _SearchFeedback(title: '没有找到「$text」相关歌手')
              : _ArtistResults(
                  artists: scope.artists,
                  onTap: _openArtistItem,
                  controller: _resultsScrollController,
                  hasMore: scope.hasMore,
                  isLoadingMore: scope.isLoadingMore,
                  loadMoreError: scope.loadMoreError,
                  onRetryLoadMore: _loadMore,
                );
        case _SearchType.special:
          return scope.playlists.isEmpty
              ? _SearchFeedback(title: '没有找到「$text」相关歌单')
              : _PlaylistResults(
                  playlists: scope.playlists,
                  onTap: _openPlaylist,
                  controller: _resultsScrollController,
                  hasMore: scope.hasMore,
                  isLoadingMore: scope.isLoadingMore,
                  loadMoreError: scope.loadMoreError,
                  onRetryLoadMore: _loadMore,
                );
        case _SearchType.album:
          return scope.albums.isEmpty
              ? _SearchFeedback(title: '没有找到「$text」相关专辑')
              : _AlbumResults(
                  albums: scope.albums,
                  onTap: _openAlbum,
                  controller: _resultsScrollController,
                  hasMore: scope.hasMore,
                  isLoadingMore: scope.isLoadingMore,
                  loadMoreError: scope.loadMoreError,
                  onRetryLoadMore: _loadMore,
                );
        case _SearchType.song:
          return scope.songs.isEmpty
              ? _SearchFeedback(title: '没有找到「$text」相关歌曲')
              : _SearchResults(
                  songs: scope.songs,
                  onPlay: _playSong,
                  isLiked: (song) => widget.auth.isLiked(song),
                  onLikeTap: (song) =>
                      FavoriteAction.toggle(context, widget.auth, song),
                  auth: widget.auth,
                  player: widget.player,
                  onViewArtist: _openArtist,
                  controller: _resultsScrollController,
                  hasMore: scope.hasMore,
                  isLoadingMore: scope.isLoadingMore,
                  loadMoreError: scope.loadMoreError,
                  onRetryLoadMore: _loadMore,
                );
      }
    }

    if (text.isEmpty) {
      if (_showHotSearch && _hotLoading) {
        return const _HotSearchSkeleton();
      }

      final size = MediaQuery.sizeOf(context);
      final isLandscape = size.width > size.height;
      // 三列热搜布局是车机专属，普通横屏走下面的标准布局。
      final isCarMode = isLandscape && ThemeController.instance.carModeEnabled;

      if (isCarMode) {
        return ListView(
          padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
          children: [
            if (_searchHistory.isNotEmpty) ...[
              AppSectionHeader(
                title: '搜索历史',
                action: IconButton(
                  tooltip: '清空搜索历史',
                  onPressed: () async {
                    await _historyService.clear();
                    _loadSearchHistory();
                    if (mounted) {
                      Toast.show('已清空搜索历史', type: ToastType.info);
                    }
                  },
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _searchHistory.map((keyword) {
                  return _HistoryChip(
                    keyword: keyword,
                    onTap: () => _onKeywordTap(keyword),
                    onDelete: () async {
                      await _historyService.remove(keyword);
                      _loadSearchHistory();
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 24),
            ],
            if (_showHotSearch && _hotCategories.isNotEmpty) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (
                    var i = 0;
                    i < math.min(3, _hotCategories.length);
                    i++
                  ) ...[
                    Expanded(
                      child: _CarHotSearchColumn(
                        category: _hotCategories[i],
                        onTap: _onKeywordTap,
                      ),
                    ),
                    if (i < math.min(3, _hotCategories.length) - 1)
                      const SizedBox(width: 24),
                  ],
                ],
              ),
            ],
          ],
        );
      }

      // 历史记录 + 热搜面板共存于一个可滚动列表
      return ListView(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 160),
        children: [
          if (_searchHistory.isNotEmpty) ...[
            AppSectionHeader(
              title: '搜索历史',
              action: IconButton(
                tooltip: '清空搜索历史',
                onPressed: () async {
                  await _historyService.clear();
                  _loadSearchHistory();
                  if (mounted) {
                    Toast.show('已清空搜索历史', type: ToastType.info);
                  }
                },
                icon: const Icon(Icons.delete_outline_rounded),
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _searchHistory.map((keyword) {
                return _HistoryChip(
                  keyword: keyword,
                  onTap: () => _onKeywordTap(keyword),
                  onDelete: () async {
                    await _historyService.remove(keyword);
                    _loadSearchHistory();
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 24),
          ],
          if (!_showHotSearch || _hotCategories.isEmpty)
            const SizedBox.shrink()
          else
            // 热搜面板内部使用 Column + Expanded 结构，
            // 这里用固定高度 SizedBox 提供布局边界。
            SizedBox(
              height: 550,
              child: _HotSearchPanel(
                categories: _hotCategories,
                onTap: _onKeywordTap,
              ),
            ),
        ],
      );
    }

    if (_suggestLoading && _suggestions.isEmpty) {
      return const Padding(
        padding: EdgeInsets.only(top: 24),
        child: Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    // 联想词列表：首行固定给出「搜索 <关键词>」，即使接口没返回联想词，
    // 也能明确地主动发起搜索；其余行点击后填入并直接搜索。
    return _SuggestionList(
      keyword: text,
      suggestions: _suggestions,
      onTap: _onKeywordTap,
      onSubmit: _onSubmit,
    );
  }
}

/// 联想词列表。
///
/// 交互：点击任意一行 → 填入该词并立即搜索；首行永远是当前输入词本身，
/// 用于在接口没给联想词时也能直接搜索。
class _SuggestionList extends StatelessWidget {
  const _SuggestionList({
    required this.keyword,
    required this.suggestions,
    required this.onTap,
    required this.onSubmit,
  });

  final String keyword;
  final List<String> suggestions;
  final ValueChanged<String> onTap;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    // 去掉与输入词完全相同的联想词，避免首行重复
    final items = suggestions
        .where((item) => item.trim() != keyword)
        .toList(growable: false);

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 160),
      itemCount: items.length + 1,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        indent: 58,
        color: colorScheme.outlineVariant.withValues(alpha: .4),
      ),
      itemBuilder: (context, index) {
        if (index == 0) {
          return ListTile(
            leading: Icon(Icons.search_rounded, color: colorScheme.primary),
            title: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '搜索 ',
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  TextSpan(
                    text: keyword,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Icon(
              Icons.arrow_forward_rounded,
              size: 18,
              color: colorScheme.onSurfaceVariant,
            ),
            onTap: onSubmit,
          );
        }
        final item = items[index - 1];
        return ListTile(
          leading: Icon(
            Icons.search_rounded,
            color: colorScheme.onSurfaceVariant,
          ),
          title: _HighlightedKeyword(text: item, keyword: keyword),
          onTap: () => onTap(item),
        );
      },
    );
  }
}

/// 联想词文本：命中关键词的片段用主题色加粗，方便一眼看清补全内容。
class _HighlightedKeyword extends StatelessWidget {
  const _HighlightedKeyword({required this.text, required this.keyword});

  final String text;
  final String keyword;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final base = theme.textTheme.bodyLarge?.copyWith(
      fontWeight: FontWeight.w600,
    );
    final lowerText = text.toLowerCase();
    final lowerKeyword = keyword.toLowerCase();
    final index = lowerKeyword.isEmpty ? -1 : lowerText.indexOf(lowerKeyword);

    if (index < 0) {
      return Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: base,
      );
    }

    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: text.substring(0, index), style: base),
          TextSpan(
            text: text.substring(index, index + keyword.length),
            style: base?.copyWith(
              color: colorScheme.primary,
              fontWeight: FontWeight.w800,
            ),
          ),
          TextSpan(text: text.substring(index + keyword.length), style: base),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// 类型切换选择器（单曲/歌手/专辑/歌单）。
class _TypeSelector extends StatelessWidget {
  const _TypeSelector({required this.type, required this.onChanged});

  final _SearchType type;
  final ValueChanged<_SearchType> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 4),
      child: AppSegmentedControl<_SearchType>(
        values: _SearchType.values,
        selected: type,
        labelBuilder: (value) => switch (value) {
          _SearchType.song => '单曲',
          _SearchType.artist => '歌手',
          _SearchType.album => '专辑',
          _SearchType.special => '歌单',
        },
        onSelected: onChanged,
      ),
    );
  }
}

/// 平台切换选择器。
class _PlatformSelector extends StatelessWidget {
  const _PlatformSelector({required this.platform, required this.onChanged});

  final _SearchPlatform platform;
  final ValueChanged<_SearchPlatform> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 4),
      child: AppSegmentedControl<_SearchPlatform>(
        values: _SearchPlatform.values,
        selected: platform,
        labelBuilder: (value) => value == _SearchPlatform.kugou ? '酷狗' : '网易云',
        onSelected: onChanged,
      ),
    );
  }
}

class _HotSearchSkeleton extends StatefulWidget {
  const _HotSearchSkeleton();

  @override
  State<_HotSearchSkeleton> createState() => _HotSearchSkeletonState();
}

class _HotSearchSkeletonState extends State<_HotSearchSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _animation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);
    _animation = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeInOutSine,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseColor = Theme.of(context).colorScheme.onSurface;
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, _) {
        final alpha = isDark
            ? .06 + _animation.value * .08
            : .08 + _animation.value * .10;
        final color = baseColor.withValues(alpha: alpha);
        return ListView(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 160),
          children: [
            _SkeletonBlock(height: 22, width: 80, color: color),
            const SizedBox(height: 14),
            SizedBox(
              height: 36,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: 6,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (_, _) => _SkeletonBlock(
                  height: 32,
                  width: 72,
                  radius: 16,
                  color: color,
                ),
              ),
            ),
            const SizedBox(height: 22),
            for (var i = 0; i < 10; i++) ...[
              Padding(
                padding: EdgeInsets.only(bottom: i < 9 ? 10 : 0),
                child: Row(
                  children: [
                    _SkeletonBlock(height: 16, width: 22, color: color),
                    const SizedBox(width: 14),
                    Expanded(child: _SkeletonBlock(height: 16, color: color)),
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _SkeletonBlock extends StatelessWidget {
  const _SkeletonBlock({
    this.height = 16,
    this.width,
    this.radius = 4,
    required this.color,
  });

  final double height;
  final double? width;
  final double radius;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      width: width,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }
}

class _HotSearchPanel extends StatefulWidget {
  const _HotSearchPanel({required this.categories, required this.onTap});

  final List<SearchHotCategory> categories;
  final ValueChanged<String> onTap;

  @override
  State<_HotSearchPanel> createState() => _HotSearchPanelState();
}

class _HotSearchPanelState extends State<_HotSearchPanel> {
  late final PageController _pageController;
  var _page = 0;
  var _pageScrolling = false;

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

  void _selectPage(int page) {
    if (_page == page) return;
    setState(() => _page = page);
  }

  @override
  Widget build(BuildContext context) {
    final categories = widget.categories;
    if (categories.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: AppSectionHeader(title: '热搜'),
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 36,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.zero,
            itemCount: categories.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, index) {
              final active = index == _page;
              return _CategoryTab(
                label: categories[index].name,
                active: active,
                onTap: () {
                  if (index == _page && !_pageScrolling) return;
                  _pageController.animateToPage(
                    index,
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                  );
                },
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              if (notification.depth != 0) return false;
              if (notification is ScrollStartNotification) {
                _pageScrolling = true;
              } else if (notification is ScrollEndNotification) {
                _pageScrolling = false;
                final page = _pageController.page?.round() ?? _page;
                _selectPage(page.clamp(0, categories.length - 1));
              }
              return false;
            },
            child: PageView.builder(
              controller: _pageController,
              onPageChanged: _selectPage,
              itemCount: categories.length,
              itemBuilder: (context, index) {
                return _CategoryKeywordList(
                  keywords: categories[index].keywords,
                  onTap: widget.onTap,
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _CategoryTab extends StatelessWidget {
  const _CategoryTab({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ChoiceChip(
      label: Text(label),
      selected: active,
      onSelected: (_) => onTap(),
      showCheckmark: false,
    );
  }
}

class _CategoryKeywordList extends StatelessWidget {
  const _CategoryKeywordList({required this.keywords, required this.onTap});

  final List<SearchHotKeyword> keywords;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AppPanel(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: ListView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        itemCount: keywords.length,
        itemBuilder: (context, index) {
          final item = keywords[index];
          final rank = index + 1;
          return InkWell(
            onTap: () => onTap(item.keyword),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  SizedBox(
                    width: 28,
                    child: Text(
                      '$rank',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: _rankWeight(rank),
                        color: _rankColor(rank, colorScheme),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      item.keyword,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (rank <= 3 &&
                      item.reason != null &&
                      item.reason!.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: _rankColor(
                          rank,
                          colorScheme,
                        ).withValues(alpha: .14),
                        borderRadius: BorderRadius.circular(AppRadius.xs),
                      ),
                      child: Text(
                        '热',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: _rankColor(rank, colorScheme),
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  FontWeight _rankWeight(int rank) {
    return rank <= 3 ? FontWeight.w900 : FontWeight.w600;
  }

  Color _rankColor(int rank, ColorScheme colorScheme) {
    return switch (rank) {
      1 => const Color(0xFFFF2D55),
      2 => const Color(0xFFFF6B35),
      3 => const Color(0xFFFFB020),
      _ => colorScheme.onSurfaceVariant,
    };
  }
}

/// 歌手搜索结果的统计副行：只保留接口返回的、有意义的计数。
String _artistStatsText(SearchArtistItem artist) {
  return [
    if ((artist.songCount ?? 0) > 0) '${artist.songCount} 首歌曲',
    if ((artist.albumCount ?? 0) > 0) '${artist.albumCount} 张专辑',
    if ((artist.mvCount ?? 0) > 0) '${artist.mvCount} 个 MV',
  ].join(' · ');
}

/// 歌单播放量文案，与首页歌单卡片的「万次播放」写法保持一致。
String _playCountText(int value) {
  if (value >= 10000) {
    return '${(value / 10000).toStringAsFixed(1)} 万次播放';
  }
  return '$value 次播放';
}

/// 歌单搜索结果的副行：创建者、歌曲数、播放量按顺序拼接，缺失项省略。
String _playlistMetaText(PlaylistSummary playlist) {
  final creator = playlist.creatorName ?? playlist.subtitle;
  return [
    if (creator != null && creator.isNotEmpty) creator,
    if ((playlist.songCount ?? 0) > 0) '${playlist.songCount} 首歌曲',
    if ((playlist.playCount ?? 0) > 0) _playCountText(playlist.playCount!),
  ].join(' · ');
}

/// 搜索分页底部状态栏（加载中 / 失败重试 / 到底提示）。
class _SearchLoadMoreFooter extends StatelessWidget {
  const _SearchLoadMoreFooter({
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
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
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
        padding: EdgeInsets.fromLTRB(18, 16, 18, 24),
        child: Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2.4),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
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

/// 歌手搜索结果列表。
class _ArtistResults extends StatelessWidget {
  const _ArtistResults({
    required this.artists,
    required this.onTap,
    required this.hasMore,
    required this.isLoadingMore,
    required this.loadMoreError,
    required this.onRetryLoadMore,
    this.controller,
  });

  final List<SearchArtistItem> artists;
  final ValueChanged<SearchArtistItem> onTap;
  final bool hasMore;
  final bool isLoadingMore;
  final String? loadMoreError;
  final VoidCallback onRetryLoadMore;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListView.separated(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 160),
      itemCount: artists.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 2),
      itemBuilder: (context, index) {
        if (index == artists.length) {
          return _SearchLoadMoreFooter(
            hasMore: hasMore,
            isLoading: isLoadingMore,
            errorMessage: loadMoreError,
            onRetry: onRetryLoadMore,
          );
        }
        final artist = artists[index];
        final subtitle = _artistStatsText(artist);
        return InkWell(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          onTap: () => onTap(artist),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
            child: Row(
              children: [
                Artwork(
                  url: artist.avatarUrl,
                  size: 58,
                  borderRadius: 29,
                  icon: Icons.person_rounded,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        artist.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          fontSize: 14.5,
                        ),
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontWeight: FontWeight.w500,
                                fontSize: 13,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Icon(Icons.chevron_right_rounded, color: colorScheme.outline),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 歌单搜索结果列表。
class _PlaylistResults extends StatelessWidget {
  const _PlaylistResults({
    required this.playlists,
    required this.onTap,
    required this.hasMore,
    required this.isLoadingMore,
    required this.loadMoreError,
    required this.onRetryLoadMore,
    this.controller,
  });

  final List<PlaylistSummary> playlists;
  final ValueChanged<PlaylistSummary> onTap;
  final bool hasMore;
  final bool isLoadingMore;
  final String? loadMoreError;
  final VoidCallback onRetryLoadMore;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListView.separated(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 160),
      itemCount: playlists.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 2),
      itemBuilder: (context, index) {
        if (index == playlists.length) {
          return _SearchLoadMoreFooter(
            hasMore: hasMore,
            isLoading: isLoadingMore,
            errorMessage: loadMoreError,
            onRetry: onRetryLoadMore,
          );
        }
        final playlist = playlists[index];
        final subtitle = _playlistMetaText(playlist);
        return InkWell(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          onTap: () => onTap(playlist),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
            child: Row(
              children: [
                Artwork(
                  url: playlist.coverUrl,
                  size: 58,
                  borderRadius: 8,
                  icon: Icons.queue_music_rounded,
                ),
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
                          fontSize: 14.5,
                        ),
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontWeight: FontWeight.w500,
                                fontSize: 13,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Icon(Icons.chevron_right_rounded, color: colorScheme.outline),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 专辑搜索结果列表。
class _AlbumResults extends StatelessWidget {
  const _AlbumResults({
    required this.albums,
    required this.onTap,
    required this.hasMore,
    required this.isLoadingMore,
    required this.loadMoreError,
    required this.onRetryLoadMore,
    this.controller,
  });

  final List<ArtistAlbum> albums;
  final ValueChanged<ArtistAlbum> onTap;
  final bool hasMore;
  final bool isLoadingMore;
  final String? loadMoreError;
  final VoidCallback onRetryLoadMore;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListView.separated(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 160),
      itemCount: albums.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 2),
      itemBuilder: (context, index) {
        if (index == albums.length) {
          return _SearchLoadMoreFooter(
            hasMore: hasMore,
            isLoading: isLoadingMore,
            errorMessage: loadMoreError,
            onRetry: onRetryLoadMore,
          );
        }
        final album = albums[index];
        final subtitle = [
          if (album.authorName != null && album.authorName!.isNotEmpty)
            album.authorName!,
          if (album.publishDate != null && album.publishDate!.isNotEmpty)
            album.publishDate!,
        ].join(' · ');
        return InkWell(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          onTap: () => onTap(album),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
            child: Row(
              children: [
                Artwork(url: album.coverUrl, size: 58, borderRadius: 8),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        album.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          fontSize: 14.5,
                        ),
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontWeight: FontWeight.w500,
                                fontSize: 13,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Icon(Icons.chevron_right_rounded, color: colorScheme.outline),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SearchResults extends StatelessWidget {
  const _SearchResults({
    required this.songs,
    required this.onPlay,
    required this.isLiked,
    required this.onLikeTap,
    required this.auth,
    required this.player,
    required this.onViewArtist,
    required this.hasMore,
    required this.isLoadingMore,
    required this.loadMoreError,
    required this.onRetryLoadMore,
    this.controller,
  });

  final List<Song> songs;
  final void Function(Song song) onPlay;
  final bool Function(Song song) isLiked;
  final void Function(Song song) onLikeTap;
  final AuthController auth;
  final PlayerController player;
  final void Function(Song song) onViewArtist;
  final bool hasMore;
  final bool isLoadingMore;
  final String? loadMoreError;
  final VoidCallback onRetryLoadMore;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListView.separated(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 160),
      itemCount: songs.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 2),
      itemBuilder: (context, index) {
        if (index == songs.length) {
          return _SearchLoadMoreFooter(
            hasMore: hasMore,
            isLoading: isLoadingMore,
            errorMessage: loadMoreError,
            onRetry: onRetryLoadMore,
          );
        }
        final song = songs[index];
        // 其他平台歌曲（如网易云）仅支持播放，不支持收藏等操作
        final isExternal = song.source != SongSource.kugou;
        final artwork = SongArtwork(song: song, size: 58, borderRadius: 8);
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
            final titleStyle = Theme.of(context).textTheme.titleSmall?.copyWith(
              color: active ? activeColor : null,
              fontWeight: FontWeight.w700,
              fontSize: 14.5,
            );
            return InkWell(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              onTap: () => onPlay(song),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
                decoration: BoxDecoration(
                  color: active
                      ? activeColor.withValues(alpha: .08)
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
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: active
                                    ? MarqueeText(
                                        text: song.title,
                                        style: titleStyle,
                                      )
                                    : Text(
                                        song.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: titleStyle,
                                      ),
                              ),
                              if (song.needsVip) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: colorScheme.error.withValues(
                                      alpha: .16,
                                    ),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    'VIP',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: colorScheme.error,
                                          fontWeight: FontWeight.w800,
                                          fontSize: 10,
                                        ),
                                  ),
                                ),
                              ],
                            ],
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
                                  fontSize: 13,
                                ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    if (!isExternal)
                      ListenableSelector<bool>(
                        listenable: auth,
                        selector: () => isLiked(song),
                        builder: (context, liked, _) {
                          return IconButton(
                            onPressed: () => onLikeTap(song),
                            icon: Icon(
                              liked
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              color: liked
                                  ? Colors.redAccent
                                  : colorScheme.outline,
                              size: 27,
                            ),
                            visualDensity: VisualDensity.compact,
                          );
                        },
                      ),
                    // 三点菜单对全部源开放：网易云歌曲自 PR #192 起可播
                    // 可下载（wyy /song/url 解析），不再「仅支持播放」。
                    // 收藏按钮保留仅酷狗：依赖酷狗账号收藏体系。
                    IconButton(
                      tooltip: '更多',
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
                            if (!isExternal) ...[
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
                                onTap: () => onViewArtist(song),
                              ),
                            ],
                            SongSheetAction(
                              icon: Icons.info_outline_rounded,
                              title: '详细信息',
                              subtitle: '专辑、发行日期、时长、音源',
                              onTap: () => openSongDetailPage(
                                context,
                                song,
                                api: player.api,
                                auth: auth,
                                player: player,
                              ),
                            ),
                            if (player.downloadController != null)
                              buildSongDownloadAction(
                                context: context,
                                song: song,
                                downloads: player.downloadController!,
                                quality: player.downloadQuality,
                              ),
                          ],
                        );
                      },
                      icon: const Icon(Icons.more_horiz_rounded),
                      visualDensity: VisualDensity.compact,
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
}

class _SearchFeedback extends StatelessWidget {
  const _SearchFeedback({required this.title, this.onRetry});

  final String title;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final compact = MediaQuery.orientationOf(context) == Orientation.landscape;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(28, compact ? 12 : 60, 28, 100),
      child: Column(
        children: [
          if (!compact) ...[
            Icon(
              onRetry == null
                  ? Icons.search_off_rounded
                  : Icons.error_outline_rounded,
              size: 48,
              color: colorScheme.primary.withValues(alpha: .64),
            ),
            const SizedBox(height: 14),
          ],
          Text(
            title,
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          if (onRetry != null)
            TextButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('重试'),
            )
          else
            Text(
              '换个关键词试试',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

/// 搜索历史标签 Chip。
///
/// 左侧为关键词，右侧带一个删除小图标；整体可点击触发搜索。
class _HistoryChip extends StatelessWidget {
  const _HistoryChip({
    required this.keyword,
    required this.onTap,
    required this.onDelete,
  });

  final String keyword;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InputChip(
      label: Text(keyword),
      onPressed: onTap,
      onDeleted: onDelete,
      deleteIcon: Icon(
        Icons.close_rounded,
        size: 16,
        color: colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _CarHotSearchColumn extends StatelessWidget {
  const _CarHotSearchColumn({required this.category, required this.onTap});

  final SearchHotCategory category;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          category.name,
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w900,
            color: colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 12),
        ListView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: math.min(6, category.keywords.length),
          itemBuilder: (context, index) {
            final item = category.keywords[index];
            final rank = index + 1;
            return InkWell(
              onTap: () => onTap(item.keyword),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 24,
                      child: Text(
                        '$rank',
                        style: TextStyle(
                          fontWeight: rank <= 3
                              ? FontWeight.bold
                              : FontWeight.normal,
                          color: rank <= 3
                              ? Colors.redAccent
                              : colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        item.keyword,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w500),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}
