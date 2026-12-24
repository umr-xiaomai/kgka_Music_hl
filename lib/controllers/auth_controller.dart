import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../core/api_client.dart';
import '../models/music_models.dart';
import '../services/cache_service.dart';
import '../services/music_api.dart';
import '../services/vip_background_task.dart';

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

  Future<void> _runForAccount(Future<void> Function() action) => _run(() async {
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
    final generation = _likeSessionGeneration;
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
          _invalidatePlaylistDetailCache(playlist),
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
    final ids = <String>{playlist.id, targetListId}
      ..removeWhere((id) => id.isEmpty);

    for (final id in ids) {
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

  Future<void> _invalidatePlaylistDetailCache(PlaylistSummary playlist) async {
    final ids = <String>{playlist.id, playlist.listId ?? ''}
      ..removeWhere((id) => id.isEmpty);
    for (final id in ids) {
      await _cacheService.remove('cache_playlist_$id');
      await _cacheService.remove('cache_playlist_${id}_full');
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
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final generation = _likeSessionGeneration;
    String? createdId;
    await _runForAccount(() async {
      createdId = await _api.createPlaylist(trimmed, private: private);
      try {
        await _refreshPlaylistSummaries(generation);
      } catch (error) {
        debugPrint('歌单已创建，列表刷新失败：$error');
      }
    });
    return createdId;
  }

  Future<void> collectPlaylist(PlaylistSummary playlist) async {
    final generation = _likeSessionGeneration;
    await _runForAccount(() async {
      await _api.collectPlaylist(
        name: playlist.title,
        globalCollectionId: playlist.id,
      );
      try {
        await _refreshPlaylistSummaries(generation);
      } catch (error) {
        debugPrint('歌单已收藏，列表刷新失败：$error');
      }
    });
  }

  Future<void> refreshImportedPlaylist(PlaylistSummary playlist) async {
    final generation = _likeSessionGeneration;
    await _invalidatePlaylistDetailCache(playlist);
    await _run(() async {
      await _refreshPlaylistSummaries(generation);
      final currentLiked = likedPlaylist;
      final isLikedTarget =
          playlist.isLikedPlaylist ||
          (currentLiked != null &&
              (currentLiked.id == playlist.id ||
                  (playlist.listId != null &&
                      currentLiked.listId == playlist.listId)));
      if (generation == _likeSessionGeneration && isLikedTarget) {
        await _syncLikedSongs();
      }
    }, silent: true);
  }

  Future<void> deleteOrUncollectPlaylist(PlaylistSummary playlist) async {
    final target = findUserPlaylist(playlist) ?? playlist;
    if (target.isLikedPlaylist) {
      throw ApiException('「我喜欢」歌单不支持删除');
    }
    final listId = _playlistListId(target);
    if (listId == null) throw ApiException('缺少歌单标识，请刷新歌单');
    final generation = _likeSessionGeneration;
    await _runForAccount(() async {
      await _api.deletePlaylist(listId);
      if (generation != _likeSessionGeneration) return;
      _playlistRevision++;
      // 已确认删除，即使删掉最后一项也不能用空列表保护逻辑恢复旧缓存。
      playlists = playlists.where((p) => _playlistListId(p) != listId).toList();
      try {
        await _saveCachedPlaylists(playlists);
        if (generation != _likeSessionGeneration) return;
        await _invalidatePlaylistDetailCache(target);
      } catch (error) {
        debugPrint('歌单已删除，本地缓存更新失败：$error');
      }
    });
  }

  Future<void> addSongToPlaylist(PlaylistSummary playlist, Song song) async {
    if (song.source != SongSource.kugou) {
      throw ApiException(
        song.source == SongSource.local
            ? '本地歌曲暂不支持添加到歌单'
            : '其他平台歌曲暂不支持添加到歌单',
      );
    }
    final listId = _playlistListId(playlist);
    if (listId == null) throw ApiException('缺少歌单标识，请刷新歌单');
    final generation = _likeSessionGeneration;
    await _runForAccount(() async {
      if (playlist.isLikedPlaylist) {
        await _setLiked(playlist, song, liked: true);
      } else {
        await _api.addToPlaylist(listId, song);
        try {
          await _invalidatePlaylistDetailCache(playlist);
        } catch (error) {
          debugPrint('歌曲已添加，歌单缓存清理失败：$error');
        }
      }
      try {
        await _refreshPlaylistSummaries(generation);
      } catch (error) {
        debugPrint('歌曲已添加，歌单列表刷新失败：$error');
      }
    });
  }

  Future<void> removeSongFromPlaylist(
    PlaylistSummary playlist,
    Song song,
  ) async {
    final target = findUserPlaylist(playlist) ?? playlist;
    final listId = _playlistListId(target);
    if (listId == null) throw ApiException('缺少歌单标识，请刷新歌单');
    final generation = _likeSessionGeneration;
    await _runForAccount(() async {
      if (target.isLikedPlaylist) {
        await _setLiked(target, song, liked: false, playlistTrack: song);
      } else {
        await _api.removeFromPlaylist(listId, song);
        try {
          await _invalidatePlaylistDetailCache(target);
        } catch (error) {
          debugPrint('歌曲已移除，歌单缓存清理失败：$error');
        }
      }
      try {
        await _refreshPlaylistSummaries(generation);
      } catch (error) {
        debugPrint('歌曲已移除，歌单列表刷新失败：$error');
      }
    });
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
      if (storedUserId != null &&
          storedUserId.isNotEmpty &&
          storedUserId != '0') {
        final (user, vip, lists) = await (
          _cacheService.read<UserProfile>(
            _userCacheKey,
            decode: UserProfile.fromCache,
            ttl: AppConfig.userProfileTtl,
          ),
          _cacheService.read<UserVipInfo>(
            _vipCacheKey,
            decode: UserVipInfo.fromJson,
            ttl: AppConfig.userProfileTtl,
          ),
          _loadCachedPlaylists(),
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
      await prefs.setString(_tokenKey, refreshed.token ?? '');
      if (generation != _likeSessionGeneration) return;
      await prefs.setString(_t1Key, refreshed.t1 ?? '');
      if (generation != _likeSessionGeneration) return;
      final effectiveSessionId = refreshed.sessionId;
      if (effectiveSessionId != null && effectiveSessionId.isNotEmpty) {
        await prefs.setString(_sessionIdKey, effectiveSessionId);
        if (generation != _likeSessionGeneration) return;
      }
      if (refreshed.userId != null &&
          refreshed.userId!.isNotEmpty &&
          refreshed.userId != '0') {
        await prefs.setString(_userIdKey, refreshed.userId!);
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
          (session?.userId == null ||
              session!.userId!.isEmpty ||
              session!.userId == '0')) {
        session = LoginSession(
          userId: latestVip.userId,
          token: session?.token,
          t1: session?.t1,
          sessionId: session?.sessionId ?? _api.clientSessionId,
          nickname: session?.nickname,
          avatarUrl: session?.avatarUrl,
        );
        _api.setSession(session, isRenewal: true);
        final prefs = await SharedPreferences.getInstance();
        if (generation != _likeSessionGeneration) return;
        await prefs.setString(_userIdKey, latestVip.userId!);
      }
      if (generation != _likeSessionGeneration) return;
      await _cacheService.write(_vipCacheKey, latestVip.toCache());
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
    await _cacheService.write(_userCacheKey, latestProfile.toCache());
  }

  Future<void> refreshLibrary() =>
      _runForAccount(() => _refreshLibrary(_likeSessionGeneration));

  Future<void> _refreshLibrary(int generation) async {
    await _refreshPlaylistSummaries(generation);
    if (generation == _likeSessionGeneration) await _syncLikedSongs();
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

  Future<void> _refreshPlaylistSummaries(int generation) async {
    if (generation != _likeSessionGeneration) return;
    final revision = ++_playlistRevision;
    final fetched = await _loadUserPlaylistsWithCache(revision);
    if (revision == _playlistRevision) playlists = fetched;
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

  Future<void> _syncLikedSongs() async {
    final playlist = likedPlaylist;
    if (playlist == null) return;
    final revision = _likedStateRevision;
    final generation = _likeSessionGeneration;

    try {
      final songs = await _api.playlistSongs(playlist.id, fetchAll: true);
      // 较早开始的刷新不能覆盖之后已确认的操作或切换账号后的状态。
      if (revision != _likedStateRevision ||
          playlist.id != likedPlaylist?.id ||
          playlist.listId != likedPlaylist?.listId) {
        return;
      }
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
    } catch (_) {
      // 已恢复的缓存或当前内存中的收藏状态仍可用。
    }
  }

  void _resetAccountState() {
    _sessionCheck = null;
    isRestoring = false;
    _markLocalCredentialsReady();
    _pendingLoginAttempt = null;
    _authAttemptSerial++;
    _likeSessionGeneration++;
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

  Future<List<PlaylistSummary>> _loadUserPlaylistsWithCache(int revision) async {
    final prefs = await SharedPreferences.getInstance();
    if (revision != _playlistRevision) return const [];
    // 歌单可能超过单页上限（默认页大小 100）：必须翻页拉全，否则自建/收藏
    // 较多的账号只会同步到第一页（issue #209）。
    final fetched = await _api.userPlaylistsAll();
    if (revision != _playlistRevision) return const [];

    if (fetched.isNotEmpty) {
      await prefs.setInt(_playlistEmptyCountKey, 0);
      if (revision != _playlistRevision) return const [];
      await _saveCachedPlaylists(fetched);
      return fetched;
    }

    final emptyCount = (prefs.getInt(_playlistEmptyCountKey) ?? 0) + 1;
    await prefs.setInt(_playlistEmptyCountKey, emptyCount);
    if (revision != _playlistRevision) return const [];

    final cached = (await _loadCachedPlaylists()).data;
    if (revision != _playlistRevision) return const [];
    if (cached.isNotEmpty && emptyCount < 2) {
      return cached;
    }

    // 清理旧 key 与 CacheService 索引
    final cacheKey = _playlistCacheKeyV2;
    await prefs.remove(_playlistCacheKey);
    if (revision != _playlistRevision) return const [];
    await _cacheService.remove(cacheKey);
    return const [];
  }

  Future<CacheResult<List<PlaylistSummary>>> _loadCachedPlaylists() async {
    const missing = CacheResult<List<PlaylistSummary>>(data: [], isStale: true);
    final legacyKey = _playlistCacheKey;
    // 优先读 CacheService（统一管理），回退旧 key（兼容旧版本）
    final cached = await _cacheService.read<List<PlaylistSummary>>(
      _playlistCacheKeyV2,
      decode: (json) => (json['playlists'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PlaylistSummary.fromCache)
          .where((playlist) => playlist.id.isNotEmpty)
          .toList(),
      ttl: AppConfig.libraryTtl,
    );
    if (cached != null) {
      return cached;
    }
    // 回退旧 key
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(legacyKey);
    if (raw == null || raw.isEmpty) {
      return missing;
    }
    try {
      final json = jsonDecode(raw);
      if (json is! List) {
        return missing;
      }
      final playlists = json
          .whereType<Map>()
          .map((item) => PlaylistSummary.fromCache(asMap(item)))
          .where((playlist) => playlist.id.isNotEmpty)
          .toList();
      return CacheResult(data: playlists, isStale: true);
    } catch (_) {
      return missing;
    }
  }

  Future<void> _saveCachedPlaylists(List<PlaylistSummary> playlists) async {
    // 双写：CacheService（统一管理）+ 旧 key（兼容）
    final revision = _playlistRevision;
    final legacyKey = _playlistCacheKey;
    await _cacheService.write(_playlistCacheKeyV2, {
      'playlists': playlists.map((p) => p.toCache()).toList(),
    });
    final prefs = await SharedPreferences.getInstance();
    if (revision != _playlistRevision) return;
    await prefs.setString(
      legacyKey,
      jsonEncode(playlists.map((playlist) => playlist.toCache()).toList()),
    );
  }

  String get _cacheUserSegment {
    final id = session?.userId?.trim();
    if (id == null || id.isEmpty || id == '0') return 'default';
    return id;
  }

  String get _playlistCacheKey {
    return '${_playlistCachePrefix}_$_cacheUserSegment';
  }

  String get _playlistEmptyCountKey {
    return '${_playlistEmptyCountPrefix}_$_cacheUserSegment';
  }

  String get _userCacheKey => 'cache_user_$_cacheUserSegment';

  String get _vipCacheKey => 'cache_vip_$_cacheUserSegment';

  String get _playlistCacheKeyV2 => 'cache_user_playlists_$_cacheUserSegment';

  Future<void> _clearSession() async {
    final prefs = await SharedPreferences.getInstance();
    session = null;
    profile = null;
    vipInfo = null;
    playlists = const [];
    _resetAccountState();
    _api.setSession(null);
    await prefs.remove(_tokenKey);
    await prefs.remove(_t1Key);
    await prefs.remove(_sessionIdKey);
    await prefs.remove(_userIdKey);
    await prefs.remove(_likedHashesKey);
    // 按前缀清理全部歌单缓存与空列表计数键（含旧版空 UID / '0' 键）。
    for (final key in prefs.getKeys().toList()) {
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

  Future<void> _run(
    Future<void> Function() action, {
    bool silent = false,
  }) async {
    final runId = silent ? null : ++_runSerial;
    if (!silent) {
      isLoading = true;
      errorMessage = null;
      notifyListeners();
    }

    try {
      await action();
      if (silent || runId == _runSerial) {
        errorMessage = null;
      }
    } catch (error) {
      if (silent || runId == _runSerial) {
        errorMessage = _errorText(error);
      }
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
