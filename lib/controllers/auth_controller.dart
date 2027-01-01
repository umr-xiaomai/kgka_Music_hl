import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../core/api_client.dart';
import '../models/music_models.dart';
import '../services/cache_service.dart';
import '../services/music_api.dart';
import '../services/playlist_import_service.dart';
import '../services/vip_background_task.dart';

enum LibraryRefreshIssue { playlists, likes }

enum PlaylistRemoval { confirmed, rejected, unconfirmed, sessionChanged }

enum PlaylistSongRemovalOutcome {
  confirmed,
  rejected,
  unconfirmed,
  sessionChanged,
}

typedef PlaylistSongRemovalReceipt = ({
  PlaylistSongRemovalOutcome outcome,
  String? error,
});

/// 写请求的回执与随后的摘要读取分别记录，避免并发操作借用彼此的错误。
typedef PlaylistWriteResult = ({
  String? createdId,
  String? error,
  bool refreshFailed,
});

class AuthController extends ChangeNotifier {
  AuthController(this._api, this._cacheService) {
    _vipBackgroundTask.onClaimSuccess = () {
      refreshVipInfo();
    };
  }

  static const _tokenKey = 'ka_music_token';
  static const _t1Key = 'ka_music_t1';
  static const _sessionIdKey = 'ka_music_session_id';
  static const _userIdKey = 'ka_music_user_id';
  static const _playlistCachePrefix = 'ka_music_cached_playlists';
  static const _playlistEmptyCountPrefix = 'ka_music_playlist_empty_count';
  static const _likedHashesKey = 'ka_music_liked_hashes';
  final MusicApi _api;
  final CacheService _cacheService;
  late final VipBackgroundTask _vipBackgroundTask = VipBackgroundTask(_api);

  VipBackgroundTask get vipClaim => _vipBackgroundTask;
  // 歌单页和写操作共用同一个文件存储，确保失效与落盘顺序一致。
  CacheService get playlistCache => _cacheService;

  // 详情和完整曲目分两个键保存，同一歌单只能由最近发起的读取发布。
  // 只记录在途请求。较新读取即使失败，也不让旧请求补写缓存。
  final _playlistCacheReads = <String, Object>{};

  Future<void> refreshPlaylistCache(
    String id,
    Future<void> Function(bool Function() canWrite) refresh,
  ) async {
    final request = _playlistCacheReads[id] = Object();
    bool current() => _playlistCacheReads[id] == request;
    try {
      await refresh(current);
    } finally {
      if (current()) _playlistCacheReads.remove(id);
    }
  }

  bool isRestoring = true;
  Future<void>? _sessionCheck;
  final Completer<void> _localCredentialsReady = Completer<void>();

  /// 本地凭据已读入内存并注入 [MusicApi] 后完成（不等待慢速网络资料拉取）。
  Future<void> get localCredentialsRestored => _localCredentialsReady.future;

  void _markLocalCredentialsReady() {
    if (!_localCredentialsReady.isCompleted) {
      _localCredentialsReady.complete();
    }
  }

  /// 启动时允许先看本机资料，涉及远端账号的操作等本轮身份核对结束。
  Future<void> waitForSession() async {
    final generation = _likeSessionGeneration;
    await _sessionCheck;
    if (generation != _likeSessionGeneration || !isLoggedIn) {
      throw StateError('登录状态已变化，请重新操作');
    }
  }

  Future<String?> _runForAccount(Future<void> Function() action) =>
      _run(() async {
        if (_sessionCheck != null) await waitForSession();
        await action();
      });

  bool isLoading = false;
  String? errorMessage;
  LoginSession? session;
  UserProfile? profile;
  UserVipInfo? vipInfo;
  List<PlaylistSummary> playlists = const [];

  final Set<String> _likedHashes = {};
  final Map<String, bool> _pendingLikes = {};
  final Map<String, Song> _likedPlaylistTracks = {};
  int _likeSessionGeneration = 0;
  int get accountGeneration => _likeSessionGeneration;
  int _likedStateRevision = 0;
  int _playlistRevision = 0;
  // 文件存储按键串行写入，但读取需等同账号最新写入，避免恢复刚删除的歌单。
  final _playlistCacheWrites = <String, Future<void>>{};
  // 无 UID 时只保留本代已采纳的摘要，补齐 UID 后再落盘。
  List<PlaylistSummary>? _sessionPlaylists;
  int _sessionPlaylistEmptyCount = 0;
  int _authAttemptSerial = 0;
  int? _pendingLoginAttempt;
  int _runSerial = 0;

  /// 取消尚未确认提交的候选登录尝试（如离开扫码页、刷新二维码或卸载登录页）。
  /// 已通过 [_setLoginSession] 提交的会话不受影响。
  void cancelPendingLogin() {
    if (_pendingLoginAttempt == null) return;
    _pendingLoginAttempt = null;
    _authAttemptSerial++;
    _runSerial++;
    if (isLoading || errorMessage != null) {
      isLoading = false;
      errorMessage = null;
      notifyListeners();
    }
  }

  bool get isLoggedIn => session?.isValid == true;

  String _likedHash(Song song) => song.hash.trim().toLowerCase();

  bool isLiked(Song song) {
    if (song.source != SongSource.kugou) return false;
    final hash = _likedHash(song);
    return _pendingLikes[hash] ?? _likedHashes.contains(hash);
  }

  bool isLikePending(Song song) =>
      song.source == SongSource.kugou &&
      _pendingLikes.containsKey(_likedHash(song));

  int get likedCount {
    final playlist = likedPlaylist;
    if (playlist != null && playlist.songCount != null) {
      return playlist.songCount!;
    }
    return _likedHashes.length;
  }

  Future<void> toggleLike(Song song) async {
    final playlist = likedPlaylist;
    final hash = _likedHash(song);
    if (!isLoggedIn ||
        playlist == null ||
        song.source != SongSource.kugou ||
        hash.isEmpty ||
        _pendingLikes.containsKey(hash)) {
      return;
    }

    await _setLiked(playlist, song, liked: !_likedHashes.contains(hash));
  }

  Future<void> _setLiked(
    PlaylistSummary playlist,
    Song song, {
    required bool liked,
    Song? playlistTrack,
    int? expectedAccountGeneration,
  }) async {
    final targetListId = _playlistListId(playlist);
    final currentPlaylist = likedPlaylist;
    if (!isLoggedIn ||
        targetListId == null ||
        currentPlaylist == null ||
        _playlistListId(currentPlaylist) != targetListId) {
      throw StateError('收藏列表已更改，请刷新后重试');
    }
    final hash = _likedHash(song);
    if (_pendingLikes.containsKey(hash)) {
      throw StateError('这首歌的收藏状态正在更新，请稍后重试');
    }
    final generation = expectedAccountGeneration ?? _likeSessionGeneration;
    if (generation != _likeSessionGeneration) return;
    _pendingLikes[hash] = liked;
    notifyListeners();
    try {
      if (_sessionCheck != null) await waitForSession();
      if (generation != _likeSessionGeneration) return;
      if (!liked) {
        // 删除接口需要收藏歌单内的 fileid，播放器里的 song.id 可能是 mixsongid。
        final playlistSong =
            playlistTrack ??
            _likedPlaylistTracks[hash] ??
            await _resolveLikedSongForRemoval(playlist, targetListId, hash);
        if (generation != _likeSessionGeneration) return;
        await _api.removeFromPlaylist(targetListId, playlistSong);
      } else {
        await _api.addToPlaylist(targetListId, song);
      }
      if (generation != _likeSessionGeneration) return;

      _likedStateRevision++;
      var countDelta = 0;
      if (liked) {
        if (hash.isNotEmpty && _likedHashes.add(hash)) {
          countDelta = 1;
        }
      } else {
        final removed = _likedHashes.remove(hash);
        _likedPlaylistTracks.remove(hash);
        // 刷新可能已同步了本次取消。仅在详情页移除未缓存的曲目时补扣。
        if (removed ||
            (playlistTrack != null && likedCount > _likedHashes.length)) {
          countDelta = -1;
        }
      }
      if (countDelta != 0) {
        _syncLikedPlaylistCount(delta: countDelta);
      }
      try {
        await Future.wait([
          _invalidatePlaylistDetailCache(
            playlist,
            expectedAccountGeneration: generation,
          ),
          _persistLikedHashes(generation),
        ]);
      } catch (error) {
        // 服务端已经更新成功，本地缓存失败时保留正确的收藏状态。
        debugPrint('收藏缓存写入失败：$error');
      }
    } catch (_) {
      if (generation == _likeSessionGeneration) {
        if (!liked) _likedPlaylistTracks.remove(hash);
        rethrow;
      }
    } finally {
      if (generation == _likeSessionGeneration) {
        _pendingLikes.remove(hash);
        notifyListeners();
      }
    }
  }

  Future<Song> _resolveLikedSongForRemoval(
    PlaylistSummary playlist,
    String targetListId,
    String hash,
  ) async {
    final generation = _likeSessionGeneration;
    final ids = <String>{playlist.id, targetListId}
      ..removeWhere((id) => id.isEmpty);

    for (final id in ids) {
      if (generation != _likeSessionGeneration) break;
      try {
        final songs = await _api.playlistSongs(id, fetchAll: true);
        for (final song in songs) {
          if (_likedHash(song) == hash && _hasPlaylistFileId(song)) {
            return song;
          }
        }
      } catch (_) {
        // 尝试另一个 playlist id；全部失败后再向上抛出明确错误。
      }
    }

    throw StateError('未找到收藏歌单中的歌曲，请刷新收藏列表后重试');
  }

  bool _hasPlaylistFileId(Song song) =>
      song.id.isNotEmpty && song.id.toLowerCase() != _likedHash(song);

  Future<void> _invalidatePlaylistDetailCache(
    PlaylistSummary playlist, {
    int? expectedAccountGeneration,
  }) async {
    final generation = expectedAccountGeneration ?? _likeSessionGeneration;
    final ids = <String>{playlist.id, playlist.listId ?? ''}
      ..removeWhere((id) => id.isEmpty);
    for (final id in ids) {
      if (generation != _likeSessionGeneration) return;
      _playlistCacheReads.remove(id);
      final cacheKey = playlistDetailCacheKey(id);
      if (cacheKey == null) continue;
      await _cacheService.remove(cacheKey);
      if (generation != _likeSessionGeneration) return;
      await _cacheService.remove('${cacheKey}_full');
    }
  }

  PlaylistSummary? get likedPlaylist {
    for (final playlist in playlists) {
      if (playlist.isLikedPlaylist) {
        return playlist;
      }
    }
    return null;
  }

  List<PlaylistSummary> get createdPlaylists {
    return playlists
        .where(
          (playlist) =>
              !playlist.isCollectedAlbum && playlist.isCreatedPlaylist,
        )
        .toList();
  }

  List<PlaylistSummary> get collectedPlaylists {
    return playlists
        .where(
          (playlist) =>
              !playlist.isLikedPlaylist &&
              !playlist.isCollectedAlbum &&
              !playlist.isCreatedPlaylist,
        )
        .toList();
  }

  List<PlaylistSummary> get collectedAlbums {
    return playlists.where((playlist) => playlist.isCollectedAlbum).toList();
  }

  PlaylistSummary? findUserPlaylist(PlaylistSummary playlist) {
    for (final item in playlists) {
      if (item.id == playlist.id ||
          (playlist.listId != null && item.listId == playlist.listId) ||
          (item.sourceGlobalId != null && item.sourceGlobalId == playlist.id) ||
          (playlist.sourceGlobalId != null &&
              item.sourceGlobalId == playlist.sourceGlobalId)) {
        return item;
      }
    }
    return null;
  }

  bool isPlaylistInLibrary(PlaylistSummary playlist) {
    return findUserPlaylist(playlist) != null;
  }

  bool canEditPlaylist(PlaylistSummary playlist) {
    final item = findUserPlaylist(playlist) ?? playlist;
    return item.isCreatedPlaylist;
  }

  void _syncLikedPlaylistCount({int? delta, int? exactCount}) {
    if (playlists.isEmpty) return;
    var updated = false;
    final next = playlists.map((item) {
      if (!item.isLikedPlaylist) return item;
      final nextCount =
          exactCount ??
          (item.songCount != null
              ? (item.songCount! + (delta ?? 0)).clamp(
                  _likedHashes.length,
                  1 << 30,
                )
              : _likedHashes.length);
      if (item.songCount == nextCount) return item;
      updated = true;
      return item.copyWithSongCount(nextCount);
    }).toList();
    if (updated) {
      playlists = next;
    }
  }

  Future<String?> createPlaylist(String name, {bool private = false}) async {
    return (await createPlaylistWithResult(name, private: private)).createdId;
  }

  Future<PlaylistWriteResult> createPlaylistWithResult(
    String name, {
    bool private = false,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      return (createdId: null, error: '请输入歌单名称', refreshFailed: false);
    }
    return _writeAndRefresh(
      () => _api.createPlaylist(trimmed, private: private),
    );
  }

  Future<PlaylistWriteResult> collectPlaylist(
    PlaylistSummary playlist, {
    int? expectedAccountGeneration,
  }) => _writeAndRefresh(() async {
    await _api.collectPlaylist(
      name: playlist.title,
      globalCollectionId: playlist.id,
    );
    return null;
  }, expectedAccountGeneration: expectedAccountGeneration);

  Future<PlaylistWriteResult> _writeAndRefresh(
    Future<String?> Function() write, {
    int? expectedAccountGeneration,
  }) async {
    final generation = expectedAccountGeneration ?? _likeSessionGeneration;
    const changed = (createdId: null, error: null, refreshFailed: false);
    if (generation != _likeSessionGeneration) return changed;
    String? createdId;
    var refreshFailed = false;
    var applied = false;
    final operation = _runForAccount(() async {
      if (generation != _likeSessionGeneration) return;
      try {
        createdId = await write();
      } catch (_) {
        if (generation != _likeSessionGeneration) return;
        rethrow;
      }
      if (generation != _likeSessionGeneration) return;
      try {
        applied = await _refreshPlaylistSummaries(generation);
      } catch (_) {
        refreshFailed = true;
      }
    });
    final runId = _runSerial;
    final error = await operation;
    if (generation != _likeSessionGeneration) return changed;
    // 后发的下拉刷新接管了 _run 的结束通知，写入后才采纳的摘要仍要展示。
    if (applied && runId != _runSerial) notifyListeners();
    return (createdId: createdId, error: error, refreshFailed: refreshFailed);
  }

  final _importWrites = PlaylistImportWrites();

  /// 进程重启后无法用会话代数识别用户。创建目标前先按现有资料流程补齐 ID。
  Future<void> preparePlaylistImport() async {
    await waitForSession();
    if (_api.userId.value != null) return;
    await refreshVipInfo();
    if (_api.userId.value == null) {
      throw StateError('暂时无法确认账号，请重试或重新登录后再导入');
    }
  }

  PlaylistImportService beginPlaylistImport() =>
      _importWrites.begin(_api, accountGeneration);

  Future<LibraryRefreshIssue?> refreshImportedPlaylist(
    PlaylistSummary playlist,
  ) async {
    final generation = _likeSessionGeneration;
    await _invalidatePlaylistDetailCache(playlist);
    try {
      return await _refreshLibrary(generation, imported: playlist);
    } catch (_) {
      return LibraryRefreshIssue.playlists;
    } finally {
      if (generation == _likeSessionGeneration) notifyListeners();
    }
  }

  Future<({PlaylistRemoval outcome, String? error})> deleteOrUncollectPlaylist(
    PlaylistSummary playlist,
  ) async {
    final target = findUserPlaylist(playlist) ?? playlist;
    if (target.isLikedPlaylist) {
      throw ApiException('「我喜欢」歌单不支持删除');
    }
    final listId = _playlistListId(target);
    if (listId == null) throw ApiException('缺少歌单标识，请刷新歌单');
    final generation = _likeSessionGeneration;
    // 并行刷新可以接管全局错误提示，不能改变这次删除的回执。
    var outcome = PlaylistRemoval.unconfirmed;
    final deletion = _runForAccount(() async {
      try {
        await _api.deletePlaylist(listId);
      } on ApiException catch (e) {
        if (e is! PlaylistWriteUnconfirmed) outcome = PlaylistRemoval.rejected;
        rethrow;
      }
      if (generation != _likeSessionGeneration) return;
      outcome = PlaylistRemoval.confirmed;
      _playlistRevision++;
      // 已确认删除，即使删掉最后一项也不能用空列表保护逻辑恢复旧缓存。
      playlists = playlists.where((p) => _playlistListId(p) != listId).toList();
      try {
        await _saveCachedPlaylists(
          playlists,
          expectedAccountGeneration: generation,
        );
        if (generation != _likeSessionGeneration) return;
        await _invalidatePlaylistDetailCache(target);
      } catch (error) {
        debugPrint('歌单已删除，本地缓存更新失败：$error');
      }
    });
    // _run 在启动时分配序号。只有后续操作接管了结束通知时才补发列表变更，
    // 否则用户先退回「我的」再下拉刷新，会一直看到已确认删除的歌单。
    final runId = _runSerial;
    final error = await deletion;
    if (generation != _likeSessionGeneration) {
      return (outcome: PlaylistRemoval.sessionChanged, error: null);
    }
    if (outcome == PlaylistRemoval.confirmed && runId != _runSerial) {
      notifyListeners();
    }
    return (outcome: outcome, error: error);
  }

  Future<PlaylistWriteResult> addSongToPlaylist(
    PlaylistSummary playlist,
    Song song, {
    int? expectedAccountGeneration,
  }) async {
    if (song.source != SongSource.kugou) {
      throw ApiException(
        song.source == SongSource.local ? '本地歌曲暂不支持添加到歌单' : '其他平台歌曲暂不支持添加到歌单',
      );
    }
    final listId = _playlistListId(playlist);
    if (listId == null) throw ApiException('缺少歌单标识，请刷新歌单');
    final generation = expectedAccountGeneration ?? _likeSessionGeneration;
    return _writeAndRefresh(() async {
      if (playlist.isLikedPlaylist) {
        await _setLiked(
          playlist,
          song,
          liked: true,
          expectedAccountGeneration: generation,
        );
      } else {
        await _api.addToPlaylist(listId, song);
        if (generation != _likeSessionGeneration) return null;
        try {
          await _invalidatePlaylistDetailCache(
            playlist,
            expectedAccountGeneration: generation,
          );
        } catch (error) {
          debugPrint('歌曲已添加，歌单缓存清理失败：$error');
        }
      }
      return null;
    }, expectedAccountGeneration: generation);
  }

  Future<void> removeSongFromPlaylist(
    PlaylistSummary playlist,
    Song song, {
    int? expectedAccountGeneration,
  }) async {
    await removeSongFromPlaylistWithReceipt(
      playlist,
      song,
      expectedAccountGeneration: expectedAccountGeneration,
    );
  }

  /// 只按本次写入回执判断能否移除曲目。后续摘要刷新失败不撤销已确认的删除。
  Future<PlaylistSongRemovalReceipt> removeSongFromPlaylistWithReceipt(
    PlaylistSummary playlist,
    Song song, {
    int? expectedAccountGeneration,
  }) async {
    final generation = expectedAccountGeneration ?? _likeSessionGeneration;
    const changed = (
      outcome: PlaylistSongRemovalOutcome.sessionChanged,
      error: null,
    );
    if (generation != _likeSessionGeneration) return changed;
    final target = findUserPlaylist(playlist) ?? playlist;
    final listId = _playlistListId(target);
    var outcome = PlaylistSongRemovalOutcome.unconfirmed;
    var applied = false;
    final removal = _runForAccount(() async {
      if (generation != _likeSessionGeneration) return;
      try {
        if (listId == null) throw ApiException('缺少歌单标识，请刷新歌单');
        if (target.isLikedPlaylist) {
          await _setLiked(
            target,
            song,
            liked: false,
            playlistTrack: song,
            expectedAccountGeneration: generation,
          );
        } else {
          await _api.removeFromPlaylist(listId, song);
          if (generation != _likeSessionGeneration) return;
          try {
            await _invalidatePlaylistDetailCache(
              target,
              expectedAccountGeneration: generation,
            );
          } catch (error) {
            debugPrint('歌曲已移除，歌单缓存清理失败：$error');
          }
        }
      } catch (error) {
        if (generation != _likeSessionGeneration) return;
        if (error is StateError ||
            (error is ApiException && error is! PlaylistWriteUnconfirmed)) {
          outcome = PlaylistSongRemovalOutcome.rejected;
        }
        rethrow;
      }
      if (generation != _likeSessionGeneration) return;
      outcome = PlaylistSongRemovalOutcome.confirmed;
      try {
        applied = await _refreshPlaylistSummaries(generation);
      } catch (error) {
        debugPrint('歌曲已移除，歌单列表刷新失败：$error');
      }
    });
    final runId = _runSerial;
    final error = await removal;
    if (generation != _likeSessionGeneration) return changed;
    if (applied && runId != _runSerial) notifyListeners();
    return (outcome: outcome, error: error);
  }

  Future<void> restore() async {
    final generation = _likeSessionGeneration;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (generation != _likeSessionGeneration) return;
      final storedUserId = prefs.getString(_userIdKey);
      final restored = LoginSession(
        userId: storedUserId,
        token: prefs.getString(_tokenKey),
        t1: prefs.getString(_t1Key),
        sessionId: prefs.getString(_sessionIdKey),
      );

      if (!restored.isValid) {
        _markLocalCredentialsReady();
        return;
      }

      session = restored;
      _api.setSession(restored);
      _markLocalCredentialsReady();

      // 只提前展示绑定了明确账号的本地快照。缺少 ID 时等待在线身份。
      var needProfile = true;
      var needVip = true;
      var needLists = true;
      var needLikes = true;
      final userId = _cacheUserId;
      if (userId != null) {
        final (user, vip, lists) = await (
          _cacheService.read<UserProfile>(
            'cache_user_$userId',
            decode: UserProfile.fromCache,
            ttl: AppConfig.userProfileTtl,
          ),
          _cacheService.read<UserVipInfo>(
            'cache_vip_$userId',
            decode: UserVipInfo.fromJson,
            ttl: AppConfig.userProfileTtl,
          ),
          _loadCachedPlaylists(userId, prefs),
        ).wait;
        if (generation != _likeSessionGeneration) return;
        profile = user?.data;
        if (!_hasMismatchedUserId(storedUserId, vip?.data.userId)) {
          vipInfo = vip?.data;
        }
        playlists = lists.data;
        needProfile = user == null || user.isStale;
        needVip = vipInfo == null || vip == null || vip.isStale;
        needLists = lists.isStale;
        final loadedLikes = _loadLikedHashes(prefs);
        final count = likedPlaylist?.songCount;
        needLikes =
            !loadedLikes || (count != null && count != _likedHashes.length);
      }
      final check = _sessionCheck = refreshSession();
      notifyListeners();
      await check;
      if (generation != _likeSessionGeneration) return;
      _sessionCheck = null;
      isRestoring = false;
      notifyListeners();
      try {
        await Future.wait([
          if (needProfile) _refreshUserInfo(generation),
          if (needVip) refreshVipInfo(),
          if (needLists)
            _refreshLibrary(generation)
          else if (needLikes)
            _syncLikedSongs(),
        ]);
      } finally {
        if (generation == _likeSessionGeneration) {
          _vipBackgroundTask.schedule(session);
          notifyListeners();
        }
      }
    } catch (error) {
      if (generation == _likeSessionGeneration) errorMessage = error.toString();
    } finally {
      _markLocalCredentialsReady();
      if (generation == _likeSessionGeneration && isRestoring) {
        _sessionCheck = null;
        isRestoring = false;
        notifyListeners();
      }
    }
  }

  String? _playlistListId(PlaylistSummary playlist) {
    if (playlist.listId?.isNotEmpty == true) {
      return playlist.listId;
    }
    if (playlist.id.isNotEmpty) {
      return playlist.id;
    }
    return null;
  }

  bool _hasMismatchedUserId(String? storedUserId, String? refreshedUserId) {
    final stored = storedUserId?.trim() ?? '';
    final refreshed = refreshedUserId?.trim() ?? '';
    if (stored.isEmpty ||
        stored == '0' ||
        refreshed.isEmpty ||
        refreshed == '0') {
      return false;
    }
    return stored != refreshed;
  }

  Future<void> refreshSession() async {
    final active = session;
    if (active == null) return;
    final generation = _likeSessionGeneration;
    final prefs = await SharedPreferences.getInstance();
    if (generation != _likeSessionGeneration) return;
    final storedUserId = prefs.getString(_userIdKey);
    final candidate = LoginSession(
      userId: active.userId,
      token: active.token,
      t1: active.t1,
      sessionId: active.sessionId ?? _api.clientSessionId,
      nickname: active.nickname,
      avatarUrl: active.avatarUrl,
    );
    try {
      final refreshed = await _api.refreshToken(current: candidate);
      if (generation != _likeSessionGeneration) return;
      if (_hasMismatchedUserId(storedUserId, refreshed.userId)) {
        await _clearSession();
        return;
      }
      session = refreshed;
      _api.setSession(refreshed, isRenewal: true);
      await Future.wait([
        prefs.setString(_tokenKey, refreshed.token ?? ''),
        _saveRenewedUserId(prefs, generation),
      ]);
      if (generation != _likeSessionGeneration) return;
      await prefs.setString(_t1Key, refreshed.t1 ?? '');
      if (generation != _likeSessionGeneration) return;
      final effectiveSessionId = refreshed.sessionId;
      if (effectiveSessionId != null && effectiveSessionId.isNotEmpty) {
        await prefs.setString(_sessionIdKey, effectiveSessionId);
      }
    } catch (_) {
      // Refresh failed, continue with existing session
    }
  }

  Future<void> sendCode(String mobile) async {
    await _run(() => _api.sendLoginCode(mobile));
  }

  Future<void> loginWithSession(
    LoginSession session, {
    bool Function()? isCancelled,
  }) async {
    final attempt = ++_authAttemptSerial;
    _pendingLoginAttempt = attempt;
    bool attemptInvalid() =>
        attempt != _authAttemptSerial || (isCancelled?.call() ?? false);

    try {
      await _run(() async {
        var candidate = session;
        // 扫码结果缺少 t1。以独立候选会话刷新核对，确认前不改写全局活跃会话与听歌账号。
        if (candidate.t1 == null || candidate.t1!.isEmpty) {
          LoginSession? refreshed;
          try {
            refreshed = await _api.refreshToken(current: candidate);
          } catch (_) {
            // 服务端暂时不可用，保留扫码凭据。
          }
          if (attemptInvalid()) return;
          if (_hasMismatchedUserId(candidate.userId, refreshed?.userId)) {
            _pendingLoginAttempt = null;
            if (!isLoggedIn) {
              await _clearSession();
            }
            throw ApiException('扫码账号与刷新结果不一致，请重新登录');
          }
          if (refreshed != null && refreshed.token?.isNotEmpty == true) {
            candidate = LoginSession(
              userId: refreshed.userId ?? candidate.userId,
              token: refreshed.token,
              t1: refreshed.t1,
              sessionId: refreshed.sessionId ?? candidate.sessionId,
              nickname: candidate.nickname,
              avatarUrl: candidate.avatarUrl,
            );
          }
        }

        final prefs = await SharedPreferences.getInstance();
        if (attemptInvalid()) return;

        _pendingLoginAttempt = null;
        _setLoginSession(candidate);
        final generation = _likeSessionGeneration;

        await prefs.remove(_likedHashesKey);
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_tokenKey, candidate.token ?? '');
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_t1Key, candidate.t1 ?? '');
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_sessionIdKey, candidate.sessionId ?? '');
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_userIdKey, candidate.userId ?? '');
        if (generation != _likeSessionGeneration) return;

        // 用 session 数据构造临时 profile，UI 立即展示用户信息；
        // refreshProfile 成功后会覆盖为完整数据。
        if (candidate.nickname != null && candidate.nickname!.isNotEmpty) {
          profile = UserProfile(
            nickname: candidate.nickname!,
            avatarUrl: candidate.avatarUrl,
          );
        }

        await _ensureDeviceRegistered(generation);
        if (generation != _likeSessionGeneration) return;
        await refreshProfile(silent: true);
        if (generation != _likeSessionGeneration) return;
        _vipBackgroundTask.schedule(this.session);
      });
    } finally {
      if (_pendingLoginAttempt == attempt) {
        _pendingLoginAttempt = null;
      }
    }
  }

  Future<PhoneLoginResult?> login(
    String mobile,
    String code, {
    String? userId,
  }) async {
    final attempt = ++_authAttemptSerial;
    _pendingLoginAttempt = attempt;
    PhoneLoginResult? result;
    try {
      await _run(() async {
        if (!isLoggedIn) {
          _api.setSession(null);
        }
        final fetched = await _api.loginWithPhone(
          mobile: mobile,
          code: code,
          userId: userId,
        );
        if (attempt != _authAttemptSerial) return;
        result = fetched;
        if (fetched.requiresUserSelection) {
          _pendingLoginAttempt = null;
          return;
        }
        final nextSession = fetched.session!;
        final prefs = await SharedPreferences.getInstance();
        if (attempt != _authAttemptSerial) return;

        _pendingLoginAttempt = null;
        _setLoginSession(nextSession);
        final generation = _likeSessionGeneration;

        await prefs.remove(_likedHashesKey);
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_tokenKey, nextSession.token ?? '');
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_t1Key, nextSession.t1 ?? '');
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_sessionIdKey, nextSession.sessionId ?? '');
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_userIdKey, nextSession.userId ?? '');
        if (generation != _likeSessionGeneration) return;

        await _ensureDeviceRegistered(generation);
        if (generation != _likeSessionGeneration) return;
        await refreshProfile(silent: true);
        if (generation != _likeSessionGeneration) return;
        _vipBackgroundTask.schedule(session);
      });
    } finally {
      if (_pendingLoginAttempt == attempt) {
        _pendingLoginAttempt = null;
      }
    }
    return result;
  }

  /// 登录确认后按当前会话向服务端初始化设备标识（`GET /register/dev`）。
  ///
  /// 与桌面端对齐，避免服务端会话长期使用占位 `dfid="-"`；注册失败不阻断登录，
  /// 后续签到前仍会再次兜底尝试。
  Future<void> _ensureDeviceRegistered(int generation) async {
    final previousSessionId = session?.sessionId;
    await _api.ensureDeviceRegistered();
    if (generation != _likeSessionGeneration) return;
    final updatedSessionId = _api.clientSessionId;
    if ((previousSessionId == null || previousSessionId.isEmpty) &&
        updatedSessionId != null &&
        updatedSessionId.isNotEmpty &&
        session != null) {
      session = LoginSession(
        userId: session!.userId,
        token: session!.token,
        t1: session!.t1,
        sessionId: updatedSessionId,
        nickname: session!.nickname,
        avatarUrl: session!.avatarUrl,
      );
      final prefs = await SharedPreferences.getInstance();
      if (generation != _likeSessionGeneration) return;
      await prefs.setString(_sessionIdKey, updatedSessionId);
    }
  }

  void _setLoginSession(LoginSession nextSession) {
    playlists = const [];
    profile = null;
    vipInfo = null;
    _resetAccountState();
    session = nextSession;
    _api.setSession(nextSession);
    notifyListeners();
  }

  Future<void> refreshVipInfo() async {
    if (!isLoggedIn) return;
    final generation = _likeSessionGeneration;
    try {
      if (_sessionCheck != null) await waitForSession();
      final latestVip = await _api.vipDetail();
      if (generation != _likeSessionGeneration) return;
      if (_hasMismatchedUserId(session?.userId, latestVip.userId)) return;
      vipInfo = latestVip;
      if (latestVip.userId != null &&
          latestVip.userId!.isNotEmpty &&
          latestVip.userId != '0' &&
          _cacheUserId == null) {
        final prefs = await SharedPreferences.getInstance();
        if (generation != _likeSessionGeneration || _cacheUserId != null) {
          return;
        }
        session = LoginSession(
          userId: latestVip.userId,
          token: session?.token,
          t1: session?.t1,
          sessionId: session?.sessionId ?? _api.clientSessionId,
          nickname: session?.nickname,
          avatarUrl: session?.avatarUrl,
        );
        _api.setSession(session, isRenewal: true);
        await _saveRenewedUserId(prefs, generation);
      }
      if (generation != _likeSessionGeneration) return;
      final userId = _cacheUserId;
      if (userId != null) {
        await _cacheService.write('cache_vip_$userId', latestVip.toCache());
      }
      if (generation == _likeSessionGeneration) notifyListeners();
    } catch (_) {
      // 静默忽略 VIP 查询异常，不影响主资料加载
    }
  }

  Future<void> refreshUserInfo() =>
      _runForAccount(() => _refreshUserInfo(_likeSessionGeneration));

  Future<void> _refreshUserInfo(int generation) async {
    final latestProfile = await _api.userDetail();
    if (generation != _likeSessionGeneration) return;
    profile = latestProfile;
    final userId = _cacheUserId;
    if (userId != null) {
      await _cacheService.write('cache_user_$userId', latestProfile.toCache());
    }
  }

  Future<LibraryRefreshIssue?> refreshLibrary() async {
    LibraryRefreshIssue? issue;
    final error = await _runForAccount(() async {
      issue = await _refreshLibrary(_likeSessionGeneration);
    });
    return error == null ? issue : LibraryRefreshIssue.playlists;
  }

  Future<LibraryRefreshIssue?> _refreshLibrary(
    int generation, {
    PlaylistSummary? imported,
  }) async {
    if (generation != _likeSessionGeneration) return null;
    bool includesLikes() =>
        imported == null ||
        imported.isLikedPlaylist ||
        imported.id == likedPlaylist?.id ||
        (imported.listId != null && imported.listId == likedPlaylist?.listId);

    // 从摘要请求起就标记本轮喜欢同步。仅刷新其他歌单的摘要不打断它。
    final syncLikes = includesLikes();
    final likes = syncLikes ? ++_likedStateRevision : _likedStateRevision;
    final applied = await _refreshPlaylistSummaries(
      generation,
      syncingLikes: syncLikes,
    );
    if (!applied || likes != _likedStateRevision || !includesLikes()) {
      return null;
    }
    return _syncLikedSongs();
  }

  /// 保留完整同步入口供首次登录使用。日常资料与歌单刷新各自独立。
  Future<void> refreshProfile({bool silent = false}) async {
    final generation = _likeSessionGeneration;
    await _run(() async {
      await Future.wait([
        _refreshUserInfo(generation),
        refreshVipInfo(),
        _refreshLibrary(generation),
      ]);
    }, silent: silent);
  }

  // 只有当前轮已采用的摘要才能继续同步喜欢。旧响应连错误也不能发布。
  Future<bool> _refreshPlaylistSummaries(
    int generation, {
    bool syncingLikes = false,
  }) async {
    if (generation != _likeSessionGeneration) return false;
    final revision = ++_playlistRevision;
    final likes = _likedStateRevision;
    bool current() =>
        revision == _playlistRevision &&
        (!syncingLikes || likes == _likedStateRevision);

    try {
      final loaded = await _loadUserPlaylistsWithCache(current);
      if (!current()) return false;
      final fetched = loaded.playlists;
      // 独立创建、收藏等仍要展示新歌单。若读摘要期间确认了红心操作，
      // 按原规则保留该歌单更新后的内存曲数，缓存仍对应服务端摘要。
      final previous = likes == _likedStateRevision ? null : likedPlaylist;
      playlists = fetched;
      if (previous != null &&
          previous.id == likedPlaylist?.id &&
          previous.listId == likedPlaylist?.listId) {
        _syncLikedPlaylistCount(exactCount: previous.songCount);
      }
      if (loaded.shouldPersist) {
        await _saveCachedPlaylists(
          fetched,
          expectedAccountGeneration: generation,
        );
      }
      return true;
    } catch (error) {
      if (!current()) return false;
      // 分页读取也会独立核对 API 会话，可能早于控制器发现切换。
      if (error is ApiException &&
          error.statusCode == null &&
          error.message == '会话已切换') {
        return false;
      }
      rethrow;
    }
  }

  Future<void> logout() async {
    await _run(() async {
      try {
        await _api.logout();
      } finally {
        await _clearSession();
      }
    });
  }

  Future<LibraryRefreshIssue?> _syncLikedSongs() async {
    final playlist = likedPlaylist;
    if (playlist == null) return null;
    final revision = _likedStateRevision;
    final generation = _likeSessionGeneration;
    bool current() =>
        revision == _likedStateRevision &&
        playlist.songCount == likedPlaylist?.songCount &&
        playlist.id == likedPlaylist?.id &&
        playlist.listId == likedPlaylist?.listId;

    final List<Song> songs;
    try {
      songs = await _api.playlistSongs(playlist.id, fetchAll: true);
    } catch (_) {
      return current() ? LibraryRefreshIssue.likes : null;
    }
    if (!current()) return null;
    try {
      final previous = Set.of(_likedHashes);
      _likedHashes.clear();
      _likedPlaylistTracks.clear();
      for (final song in songs) {
        final hash = _likedHash(song);
        if (hash.isEmpty) continue;
        _likedHashes.add(hash);
        if (_hasPlaylistFileId(song)) _likedPlaylistTracks[hash] = song;
      }
      _syncLikedPlaylistCount(exactCount: _likedHashes.length);
      await Future.wait([
        _persistLikedHashes(generation),
        if (!setEquals(previous, _likedHashes))
          _invalidatePlaylistDetailCache(playlist),
      ]);
      if (generation == _likeSessionGeneration) {
        notifyListeners();
      }
    } catch (error) {
      debugPrint('收藏缓存写入失败：$error');
    }
    return null;
  }

  void _resetAccountState() {
    _sessionCheck = null;
    isRestoring = false;
    _markLocalCredentialsReady();
    _pendingLoginAttempt = null;
    _authAttemptSerial++;
    _likeSessionGeneration++;
    _playlistCacheReads.clear();
    _sessionPlaylists = null;
    _sessionPlaylistEmptyCount = 0;
    _likedStateRevision++;
    _playlistRevision++;
    _likedHashes.clear();
    _likedPlaylistTracks.clear();
    _pendingLikes.clear();
    _vipBackgroundTask.onAccountChanged();
  }

  Future<void> _persistLikedHashes(int generation) async {
    final prefs = await SharedPreferences.getInstance();
    if (generation != _likeSessionGeneration) return;
    await prefs.setString(_likedHashesKey, jsonEncode(_likedHashes.toList()));
  }

  bool _loadLikedHashes(SharedPreferences prefs) {
    final raw = prefs.getString(_likedHashesKey);
    if (raw == null || raw.isEmpty) return false;
    try {
      final list = jsonDecode(raw);
      if (list is List) {
        _likedHashes.addAll(
          list
              .whereType<String>()
              .map((hash) => hash.trim().toLowerCase())
              .where((hash) => hash.isNotEmpty),
        );
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<({List<PlaylistSummary> playlists, bool shouldPersist})>
  _loadUserPlaylistsWithCache(bool Function() current) async {
    const empty = (playlists: <PlaylistSummary>[], shouldPersist: false);
    // 歌单可能超过单页上限（默认页大小 100）：必须翻页拉全，否则自建/收藏
    // 较多的账号只会同步到第一页（issue #209）。
    final fetched = await _api.userPlaylistsAll();
    if (!current()) return empty;

    final userId = _cacheUserId;
    if (userId == null) {
      _sessionPlaylistEmptyCount = fetched.isEmpty
          ? _sessionPlaylistEmptyCount + 1
          : 0;
      if (_sessionPlaylistEmptyCount == 1) {
        return (
          playlists: _sessionPlaylists ?? const <PlaylistSummary>[],
          shouldPersist: false,
        );
      }
      return (playlists: fetched, shouldPersist: true);
    }

    final prefs = await SharedPreferences.getInstance();
    if (!current()) return empty;
    final countKey = _playlistEmptyCountKey(userId);
    final emptyCount = fetched.isEmpty ? (prefs.getInt(countKey) ?? 0) + 1 : 0;
    await prefs.setInt(countKey, emptyCount);
    if (!current()) return empty;
    if (fetched.isNotEmpty) return (playlists: fetched, shouldPersist: true);

    final cached = (await _loadCachedPlaylists(userId, prefs)).data;
    if (!current()) return empty;
    if (cached.isNotEmpty && emptyCount < 2) {
      return (playlists: cached, shouldPersist: false);
    }

    await _cacheService.remove(_playlistCacheKey(userId));
    return empty;
  }

  Future<CacheResult<List<PlaylistSummary>>> _loadCachedPlaylists(
    String userId,
    SharedPreferences prefs,
  ) async {
    const missing = CacheResult<List<PlaylistSummary>>(data: [], isStale: true);
    List<PlaylistSummary> decode(List<dynamic> items) => items
        .whereType<Map<String, dynamic>>()
        .map(PlaylistSummary.fromCache)
        .where((playlist) => playlist.id.isNotEmpty)
        .toList();

    final revision = _playlistRevision;
    final generation = _likeSessionGeneration;
    final cacheKey = _playlistCacheKey(userId);
    final pending = _playlistCacheWrites[cacheKey];
    if (pending != null) await pending;
    var cached = await _cacheService.read<List<PlaylistSummary>>(
      cacheKey,
      decode: (json) => decode(json['playlists'] as List? ?? const []),
      ttl: AppConfig.libraryTtl,
    );
    // 升级时仅新缓存缺失才导入旧摘要。已有新缓存也要移除残留，避免清空后复活。
    final legacyKey = '${_playlistCachePrefix}_$userId';
    if (revision != _playlistRevision || !prefs.containsKey(legacyKey)) {
      return cached ?? missing;
    }
    if (cached == null) {
      try {
        final items = decode(jsonDecode(prefs.getString(legacyKey)!) as List);
        cached = CacheResult(data: items, isStale: true);
      } catch (_) {
        return missing;
      }
      await _saveCachedPlaylists(
        cached.data,
        expectedAccountGeneration: generation,
      );
    }
    if (revision == _playlistRevision) await prefs.remove(legacyKey);
    return cached;
  }

  Future<void> _saveCachedPlaylists(
    List<PlaylistSummary> playlists, {
    int? expectedAccountGeneration,
  }) async {
    final generation = expectedAccountGeneration ?? _likeSessionGeneration;
    if (generation != _likeSessionGeneration) return;
    final userId = _cacheUserId;
    if (userId == null) {
      _sessionPlaylists = playlists;
      return;
    }
    final key = _playlistCacheKey(userId);
    final previous = _playlistCacheWrites[key] ?? Future<void>.value();
    final payload = {'playlists': playlists.map((p) => p.toCache()).toList()};
    Future<void> writePayload() async {
      if (generation != _likeSessionGeneration || userId != _cacheUserId) {
        return;
      }
      await _cacheService.write(key, payload);
    }

    final write = previous.catchError((_) {}).then((_) => writePayload());
    _playlistCacheWrites[key] = write;
    try {
      await write;
    } finally {
      if (identical(_playlistCacheWrites[key], write)) {
        _playlistCacheWrites.remove(key);
      }
    }
  }

  String? get _cacheUserId {
    final id = session?.userId?.trim();
    if (id == null || id.isEmpty || id == '0' || id == 'default') return null;
    return id;
  }

  /// 当前账号的歌单详情缓存键。无有效 UID 时不产生私有歌单缓存键。
  String? get cacheUserId => _cacheUserId;

  String? playlistDetailCacheKey(
    String id, {
    bool album = false,
    bool accountScoped = true,
  }) {
    if (album) return 'cache_album_$id';
    final userId = _cacheUserId;
    if (userId == null) {
      return accountScoped ? null : 'cache_playlist_$id';
    }
    return 'cache_playlist_${userId}_$id';
  }

  // 补齐 UID 后立即把本代快照排在后续同账号写入之前。
  Future<void> _saveRenewedUserId(
    SharedPreferences prefs,
    int generation,
  ) async {
    final userId = _cacheUserId;
    if (userId == null || generation != _likeSessionGeneration) return;
    final pending = _sessionPlaylists;
    final emptyCount = _sessionPlaylistEmptyCount;
    _sessionPlaylists = null;
    _sessionPlaylistEmptyCount = 0;
    await Future.wait([
      prefs.setString(_userIdKey, userId),
      if (pending != null || emptyCount != 0)
        prefs.setInt(_playlistEmptyCountKey(userId), emptyCount),
      if (pending != null)
        _saveCachedPlaylists(pending, expectedAccountGeneration: generation),
    ]);
  }

  String _playlistCacheKey(String userId) => 'cache_user_playlists_$userId';

  String _playlistEmptyCountKey(String userId) =>
      '${_playlistEmptyCountPrefix}_$userId';

  Future<void> _clearSession() async {
    final prefs = await SharedPreferences.getInstance();
    session = null;
    profile = null;
    vipInfo = null;
    playlists = const [];
    _resetAccountState();
    _api.setSession(null);
    final pendingWrites = _playlistCacheWrites.values.toList();
    if (pendingWrites.isNotEmpty) {
      try {
        await Future.wait(pendingWrites);
      } catch (_) {
        // 缓存写入失败不应阻止凭据和用户缓存清理。
      }
    }
    await prefs.remove(_tokenKey);
    await prefs.remove(_t1Key);
    await prefs.remove(_sessionIdKey);
    await prefs.remove(_userIdKey);
    await prefs.remove(_likedHashesKey);
    // 退出时同时清理尚未迁移的旧账号（含空 UID / '0'）与空列表计数。
    for (final key in prefs.getKeys()) {
      if (key == _playlistCachePrefix ||
          key.startsWith('${_playlistCachePrefix}_') ||
          key == _playlistEmptyCountPrefix ||
          key.startsWith('${_playlistEmptyCountPrefix}_')) {
        await prefs.remove(key);
      }
    }
    await _cacheService.clearUserCache(null);
    notifyListeners();
  }

  Future<String?> _run(
    Future<void> Function() action, {
    bool silent = false,
  }) async {
    // 静默登录同步沿用发起时的序号，不能清除后来主动刷新留下的错误。
    final runId = silent ? _runSerial : ++_runSerial;
    if (!silent) {
      isLoading = true;
      errorMessage = null;
      notifyListeners();
    }

    try {
      await action();
      if (runId == _runSerial) {
        errorMessage = null;
      }
      return null;
    } catch (error) {
      final message = _errorText(error);
      if (runId == _runSerial) {
        errorMessage = message;
      }
      return message;
    } finally {
      if (!silent && runId == _runSerial) {
        isLoading = false;
        notifyListeners();
      } else if (silent) {
        notifyListeners();
      }
    }
  }

  String _errorText(Object error) {
    if (error is ApiException) {
      return error.message;
    }
    return error.toString();
  }

  @override
  void dispose() {
    _resetAccountState();
    super.dispose();
  }
}
