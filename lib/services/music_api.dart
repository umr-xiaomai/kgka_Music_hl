import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../core/api_client.dart';
import '../core/bounded_pagination.dart';
import '../models/app_version.dart';
import '../models/music_models.dart';
import 'qq_playlist_service.dart';

typedef _JsonMap = Map<String, dynamic>;

enum _ReadContract { home, playlist, albumShop }

/// 写入可能已生效。界面不能提示直接重试或当作明确拒绝。
class PlaylistWriteUnconfirmed extends ApiException {
  PlaylistWriteUnconfirmed({super.statusCode})
    : super('未能确认歌单操作结果，请先刷新歌单再决定是否重试');
}

class MusicApi {
  MusicApi(this._client);

  static const _registerHint = '若没有账号请先在酷狗音乐概念版App注册';
  static const _errorCodeKeys = ['error_code', 'errorCode', 'errcode'];
  static final Object _songUrlProbeCacheZoneKey = Object();

  /// 在单次取链作用域内缓存已探测与在途的 `(hash, quality)` `/song/url` 结果，
  /// 避免同一次探链内重复请求，同时不让已放弃的旧播放会话阻塞新重试。
  static Future<T> runWithSongUrlProbeCache<T>(Future<T> Function() body) {
    final existing = Zone.current[_songUrlProbeCacheZoneKey];
    if (existing
        is ({
          Map<String, PlayUrl> completed,
          Map<String, Future<PlayUrl>> inflight,
        })) {
      return body();
    }
    return runZoned(
      body,
      zoneValues: {
        _songUrlProbeCacheZoneKey: (
          completed: <String, PlayUrl>{},
          inflight: <String, Future<PlayUrl>>{},
        ),
      },
    );
  }

  /// 酷狗风控要求完成安全验证（滑块/验证码等）时返回的业务错误码。
  static const int verificationRequiredErrorCode = 20028;

  final ApiClient _client;
  final _userId = ValueNotifier<String?>(null);
  final Map<String, Future<Song?>> _inflightSongDetails = {};
  final Set<String> _registeredDeviceSessions = {};
  final Map<String, Future<bool>> _inflightDeviceRegistrations = {};

  /// 从异常（尤其是后端以 HTTP 400 透传的酷狗 JSON）中提取业务错误码。
  static int? extractErrorCode(Object? error) {
    final json = _decodeApiErrorJson(error);
    if (json == null) return null;
    final direct =
        asInt(json['error_code']) ??
        asInt(json['errcode']) ??
        asInt(json['errorCode']);
    if (direct != null) return direct;
    final data = json['data'];
    if (data is Map) {
      final inner = asMap(data);
      return asInt(inner['error_code']) ??
          asInt(inner['errcode']) ??
          asInt(inner['errorCode']);
    }
    return null;
  }

  /// 从异常 JSON 中提取非空的业务错误文案。
  static String? extractErrorMessage(Object? error) {
    final json = _decodeApiErrorJson(error);
    if (json == null) return null;
    String? pick(Map<String, dynamic> map) {
      for (final key in const [
        'error_msg',
        'errmsg',
        'error',
        'message',
        'msg',
      ]) {
        final value = asString(map[key])?.trim();
        if (value != null && value.isNotEmpty) return value;
      }
      return null;
    }

    final direct = pick(json);
    if (direct != null) return direct;
    final data = json['data'];
    return data is Map ? pick(asMap(data)) : null;
  }

  /// 判断异常是否属于酷狗 `20028` 安全验证拦截。
  static bool isVerificationRequiredError(Object? error) =>
      extractErrorCode(error) == verificationRequiredErrorCode;

  static Map<String, dynamic>? _decodeApiErrorJson(Object? error) {
    if (error is! ApiException) return null;
    final raw = error.message.trim();
    if (!raw.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? asMap(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  /// 只在账号归属变化时通知。凭证续期不会切断同账号的听歌计时。
  ValueListenable<String?> get userId => _userId;

  /// 暴露 ApiClient 当前持有的后端 session key（由响应 header 自动保存）。
  String? get clientSessionId => _client.sessionId;

  void setSession(LoginSession? session, {bool isRenewal = false}) {
    if (session == null) {
      _registeredDeviceSessions.clear();
      _inflightDeviceRegistrations.clear();
      _client.clearSession();
      _userId.value = null;
      return;
    }
    if (isRenewal) {
      _client.token = session.token;
      _client.t1 = session.t1;
      final sid = session.sessionId;
      if (sid != null && sid.isNotEmpty) {
        _client.sessionId = sid;
      }
    } else {
      _registeredDeviceSessions.clear();
      _inflightDeviceRegistrations.clear();
      _client.replaceSession(
        token: session.token,
        t1: session.t1,
        sessionId: session.sessionId,
      );
    }
    final id = session.userId?.trim();
    _userId.value = session.isValid && id != null && id.isNotEmpty && id != '0'
        ? id
        : null;
  }

  String? get _deviceRegistrationKey {
    final sid = _client.sessionId?.trim();
    final tok = _client.token?.trim();
    final identity = (sid != null && sid.isNotEmpty)
        ? sid
        : (tok != null && tok.isNotEmpty ? tok : null);
    if (identity == null) return null;
    return '${AppConfig.effectiveBaseUrl}|$identity';
  }

  static bool _isDeviceRegisteredResponse(Object? raw) {
    if (raw is bool) return raw;
    if (raw is String) return raw.trim().toLowerCase() == 'true';
    if (raw is Map) {
      final map = asMap(raw);
      final data = map['data'];
      if (data is bool) return data;
      final status = asInt(map['status']);
      final errorCode = asInt(map['error_code']) ?? asInt(map['errcode']);
      if (status == 1 && (errorCode == null || errorCode == 0)) return true;
    }
    return false;
  }

  /// 初始化当前会话的酷狗设备标识（`GET /register/dev`）。
  Future<bool> registerDevice() async {
    final raw = await _client.get('/register/dev');
    return _isDeviceRegisteredResponse(raw);
  }

  /// 确保当前活跃会话已完成设备标识注册，避免长期以占位 `dfid="-"` 触发风控。
  ///
  /// 同一会话在进程内成功后不再重复请求；失败返回 `false` 供后续重试，
  /// 且在途切号后不会污染新会话缓存。
  Future<bool> ensureDeviceRegistered() {
    final key = _deviceRegistrationKey;
    if (key == null) return Future<bool>.value(false);
    if (_registeredDeviceSessions.contains(key)) {
      return Future<bool>.value(true);
    }
    final existing = _inflightDeviceRegistrations[key];
    if (existing != null) return existing;

    final generation = _client.sessionGeneration;
    late final Future<bool> future;
    future = () async {
      try {
        final ok = await registerDevice();
        if (ok && generation == _client.sessionGeneration) {
          _registeredDeviceSessions.add(key);
          final latestKey = _deviceRegistrationKey;
          if (latestKey != null) {
            _registeredDeviceSessions.add(latestKey);
          }
          return true;
        }
        return false;
      } catch (error) {
        if (kDebugMode) {
          debugPrint('[KA Music][device] registerDevice failed: $error');
        }
        return false;
      } finally {
        if (identical(_inflightDeviceRegistrations[key], future)) {
          _inflightDeviceRegistrations.remove(key);
        }
      }
    }();
    _inflightDeviceRegistrations[key] = future;
    return future;
  }

  Future<void> sendLoginCode(String mobile) async {
    final json = asMap(
      await _client.post('/captcha/sent', query: {'mobile': mobile}),
    );
    if (!_isSuccess(json)) {
      throw ApiException('发送验证码失败，$_registerHint${_failureSuffix(json)}');
    }
  }

  Future<PhoneLoginResult> loginWithPhone({
    required String mobile,
    required String code,
    String? userId,
  }) async {
    final response = await _client.postCandidate(
      '/login/cellphone',
      body: {
        'mobile': mobile,
        'code': code,
        if (userId != null && userId.isNotEmpty) 'userId': userId,
      },
    );
    final json = asMap(response.data);
    if (_requiresUserSelection(json)) {
      final accounts = asList(json['accounts'])
          .whereType<Map>()
          .map((item) => MobileLoginAccount.fromJson(asMap(item)))
          .where((item) => item.userId.isNotEmpty)
          .toList();
      return PhoneLoginResult.accountSelection(
        accounts: accounts,
        message:
            asString(json['message']) ?? asString(json['msg']) ?? '请选择需要登录的账号',
        errorCode: asInt(json['errorCode'] ?? json['error_code']),
      );
    }
    if (!_isSuccess(json)) {
      throw ApiException('登录失败，$_registerHint${_failureSuffix(json)}');
    }
    final session = LoginSession.fromJson(json);
    return PhoneLoginResult.success(
      LoginSession(
        userId: session.userId,
        token: session.token,
        t1: session.t1,
        sessionId: response.sessionId,
      ),
    );
  }

  Future<LoginSession> refreshToken({LoginSession? current}) async {
    final query = <String, Object?>{};
    final useCandidate = current != null;
    final token = useCandidate ? current.token : _client.token;
    final t1 = useCandidate ? current.t1 : _client.t1;
    final currentSessionId = useCandidate
        ? current.sessionId
        : _client.sessionId;
    final userId = current?.userId;
    if (token != null && token.isNotEmpty) {
      query['token'] = token;
    }
    if (userId != null && userId.isNotEmpty && userId != '0') {
      query['userid'] = userId;
    }
    final response = await _client.postCandidate(
      '/login/token',
      query: query,
      token: token,
      t1: t1,
      sessionId: currentSessionId,
    );
    final json = asMap(response.data);
    final session = LoginSession.fromJson(json);
    if (session.token == null || session.token!.isEmpty) {
      throw ApiException('刷新登录凭证失败${_failureSuffix(json)}');
    }
    return LoginSession(
      userId: (session.userId != null && session.userId != '0')
          ? session.userId
          : userId,
      token: session.token,
      t1: (session.t1 != null && session.t1!.isNotEmpty) ? session.t1 : t1,
      sessionId: response.sessionId ?? currentSessionId,
      nickname: current?.nickname,
      avatarUrl: current?.avatarUrl,
    );
  }

  Future<void> logout() async {
    await _client.post('/login/logout');
  }

  Future<QrCodeInfo> getQrCode() async {
    final response = await _client.getCandidate('/login/qr/key');
    return QrCodeInfo.fromJson(
      asMap(response.data),
      sessionId: response.sessionId,
    );
  }

  Future<QrCheckResult> checkQrStatus(String key, {String? sessionId}) async {
    final response = await _client.getCandidate(
      '/login/qr/check',
      query: {'key': key},
      sessionId: sessionId,
    );
    return QrCheckResult.fromJson(
      asMap(response.data),
      sessionId: response.sessionId ?? sessionId,
    );
  }

  Future<UserProfile> userDetail() async {
    final json = asMap(await _client.get('/user/detail'));
    return UserProfile.fromJson(json);
  }

  /// 当前用户歌单（单页）。
  ///
  /// 只取一页；需要完整列表（自建 + 收藏可能超过 100 条）请用
  /// [userPlaylistsAll]。
  Future<List<PlaylistSummary>> userPlaylists({
    int page = 1,
    int pageSize = 30,
  }) async {
    final result = await _fetchUserPlaylistsPage(
      page: page,
      pageSize: pageSize,
    );
    return _orderUserPlaylistsForDisplay(result.items);
  }

  /// 拉取当前用户的全部歌单（自动翻页）。
  ///
  /// 酷狗 `/user/playlist` 单页最多 100 条；歌单较多的账号超过一页时，只取
  /// 第一页会表现为「自建歌单同步不全」（issue #209）。这里按页拉取直到某页
  /// 不足 [pageSize] 或没有新条目（服务端忽略 page 参数时避免死循环），
  /// 合并去重后再统一排序——排序必须放在合并之后，否则每页各自反转会乱序。
  Future<List<PlaylistSummary>> userPlaylistsAll({
    int pageSize = 100,
    int maxPages = 10,
  }) async {
    final session = _client.sessionGeneration;
    final all = <PlaylistSummary>[];
    final seenIds = <String>{};

    bool appendPage(List<PlaylistSummary> items) {
      if (items.isEmpty) return false;
      var added = 0;
      for (final item in items) {
        if (seenIds.add(item.id)) {
          all.add(item);
          added++;
        }
      }
      return items.length >= pageSize && added > 0;
    }

    if (maxPages < 1) return _orderUserPlaylistsForDisplay(all);

    _checkPlaylistSession(session);
    final ({List<PlaylistSummary> items, int? totalCount}) firstPage;
    try {
      firstPage = await _fetchUserPlaylistsPage(page: 1, pageSize: pageSize);
    } catch (_) {
      _checkPlaylistSession(session);
      rethrow;
    }
    _checkPlaylistSession(session);
    if (!appendPage(firstPage.items) || maxPages == 1) {
      return _orderUserPlaylistsForDisplay(all);
    }

    final totalCount = firstPage.totalCount;
    if (totalCount != null && totalCount > 0) {
      final targetPages = math.min((totalCount / pageSize).ceil(), maxPages);
      if (targetPages >= 2) {
        try {
          await runBoundedPageWaves<
            ({List<PlaylistSummary> items, int? totalCount})
          >(
            pages: [for (var p = 2; p <= targetPages; p++) p],
            beforeWave: () => _checkPlaylistSession(session),
            fetchPage: (page) =>
                _fetchUserPlaylistsPage(page: page, pageSize: pageSize),
            onWave: (_, waveResults) {
              _checkPlaylistSession(session);
              for (final pageResult in waveResults) {
                if (!appendPage(pageResult.items)) return false;
              }
              return true;
            },
          );
        } catch (_) {
          _checkPlaylistSession(session);
          rethrow;
        }
      }
      return _orderUserPlaylistsForDisplay(all);
    }

    // 首页未返回 list_count 时退回串行探测。
    for (var page = 2; page <= maxPages; page++) {
      _checkPlaylistSession(session);
      final ({List<PlaylistSummary> items, int? totalCount}) pageResult;
      try {
        pageResult = await _fetchUserPlaylistsPage(
          page: page,
          pageSize: pageSize,
        );
      } catch (_) {
        _checkPlaylistSession(session);
        rethrow;
      }
      _checkPlaylistSession(session);
      if (!appendPage(pageResult.items)) break;
    }
    return _orderUserPlaylistsForDisplay(all);
  }

  void _checkPlaylistSession(int session) {
    if (session != _client.sessionGeneration) throw ApiException('会话已切换');
  }

  // api.json 允许 status 和 error_code 为空，错误码别名仍须逐个校验。
  bool _hasStatusField(Map value, String key, bool nullableStatus) =>
      nullableStatus && (key == 'status' || key == 'error_code')
      ? value[key] != null
      : value.containsKey(key);

  Never _incomplete(String section) => throw ApiException('$section数据不完整，请重试');

  // 先检查代理和音源各自的状态，避免把 HTTP 200 的拒绝当成成功空页。
  Object? _readData(
    Object? response,
    String section, {
    _ReadContract contract = _ReadContract.home,
  }) {
    final playlist = contract == _ReadContract.playlist;
    final data = unwrapData(response);
    Never rejected() => throw ApiException('$section读取失败，请重试');
    Never malformed() => playlist ? _incomplete(section) : rejected();

    for (final value in {response, data}) {
      if (value is List) continue; // 新歌速递支持直接返回数组。
      if (value is! Map) {
        if (!playlist) _incomplete(section);
        if (value == false) rejected();
        continue;
      }
      bool present(String key) =>
          playlist && (key == 'code' || key == 'success')
          ? value[key] != null
          : _hasStatusField(value, key, contract != _ReadContract.albumShop);
      int? number(String key) =>
          present(key) ? asInt(value[key]) ?? malformed() : null;

      final code = number('code');
      if ((number('status') ?? 1) != 1 ||
          value['success'] == false ||
          (code != null && code != 0 && code != 200) ||
          _errorCodeKeys.any((key) => (number(key) ?? 0) != 0)) {
        rejected();
      }
      if (present('success') && value['success'] is! bool) malformed();
    }
    return data;
  }

  List<_JsonMap> _readItems(String section, Object? items, [Object? total]) {
    // 末页之后可以返回空页，空首页则不能和已声明的总数冲突。
    if (items is! List ||
        items.any((item) => item is! _JsonMap) ||
        (items.isEmpty && total != null && asInt(total) != 0)) {
      _incomplete(section);
    }
    return items.cast<_JsonMap>();
  }

  Future<_JsonMap> _playlistData(
    String path,
    Map<String, Object?> query,
  ) async {
    final response = await _client.getEnvelope(path, query);
    return asMap(_readData(response, '歌单', contract: _ReadContract.playlist));
  }

  Future<({List<PlaylistSummary> items, int? totalCount})>
  _fetchUserPlaylistsPage({required int page, required int pageSize}) async {
    final json = await _playlistData('/user/playlist', {
      'page': page,
      'pagesize': pageSize,
    });
    final total = page == 1 ? json['list_count'] : null;
    final rawItems = _readItems('歌单', json['info'], total);
    _debugPlaylistLogObject('raw response', json);
    final currentUserId = asString(json['userid']);
    _debugPlaylistLogObject(
      'raw item fields',
      rawItems
          .map(
            (item) => {
              'name': item['name'],
              'listid': item['listid'],
              'global_collection_id': item['global_collection_id'],
              'count': item['count'],
              'is_def': item['is_def'],
              'is_default': item['is_default'],
              'type': item['type'],
              'userid': item['userid'],
              'list_create_username': item['list_create_username'],
              'list_create_userid': item['list_create_userid'],
              'list_create_gid': item['list_create_gid'],
              'list_create_listid': item['list_create_listid'],
            },
          )
          .toList(),
    );
    final playlists = rawItems
        .map(
          (item) =>
              PlaylistSummary.fromUser(item, currentUserId: currentUserId),
        )
        .where((item) => item.id.isNotEmpty)
        .toList();
    if (rawItems.isNotEmpty && playlists.isEmpty) _incomplete('歌单');
    _debugPlaylistLogObject(
      'parsed item fields',
      playlists
          .map(
            (item) => {
              'title': item.title,
              'id': item.id,
              'songCount': item.songCount,
              'isDefault': item.isDefault,
              'type': item.type,
              'source': item.source,
              'isLikedPlaylist': item.isLikedPlaylist,
              'isCreatedPlaylist': item.isCreatedPlaylist,
              'creatorName': item.creatorName,
              'creatorUserId': item.creatorUserId,
              'currentUserId': item.currentUserId,
              'sourceGlobalId': item.sourceGlobalId,
              'sourceListId': item.sourceListId,
              'hasCollectionSource': item.hasCollectionSource,
            },
          )
          .toList(),
    );
    return (items: playlists, totalCount: page == 1 ? asInt(total) : null);
  }

  Future<List<PlaylistSummary>> recommendedPlaylists({
    int categoryId = 0,
    int page = 1,
  }) async {
    final response = await _client.getEnvelope('/top/playlist', {
      'category_id': categoryId,
      'page': page,
    });
    final json = asMap(_readData(response, '推荐歌单'));
    return asList(json['special_list'])
        .whereType<Map<String, dynamic>>()
        .map(PlaylistSummary.fromRecommend)
        .where((item) => item.id.isNotEmpty)
        .toList();
  }

  Future<DailyRecommend> dailyRecommend() async {
    final response = await _client.getEnvelope('/recommend/songs');
    final data = asMap(_readData(response, '每日推荐'));
    final items = _readItems('每日推荐', data['song_list']);
    final daily = DailyRecommend.fromJson(data);
    if (items.isNotEmpty && daily.songs.isEmpty) _incomplete('每日推荐');
    return daily;
  }

  /// 获取红心 Radio + 根据口味的私人 FM 推荐。
  Future<List<Song>> personalFm({
    String? hash,
    String? songId,
    int? playtime,
    bool isOverplay = false,
  }) async {
    final hasPlaybackFeedback =
        hash != null || songId != null || playtime != null;
    final generation = _client.sessionGeneration;
    final raw = await _client.get('/personal/fm', {
      'mode': 'normal',
      'songPoolId': 0,
      if (hasPlaybackFeedback) ...{
        'hash': hash,
        'songid': songId,
        'playtime': playtime,
        'action': 'play',
        'isOverplay': isOverplay,
        'remainSongCnt': 0,
      },
    });
    if (generation != _client.sessionGeneration) throw ApiException('会话已切换');
    final json = asMap(raw);
    final songs = <Song>[];
    final identities = <String>{};
    for (final item in asList(json['song_list']).whereType<Map>()) {
      final song = Song.fromPersonalFm(asMap(item));
      final identity = song.hash.isNotEmpty ? song.hash : song.id;
      if (identity.isEmpty || !identities.add(identity)) {
        continue;
      }
      songs.add(song);
      if (songs.length == 5) {
        break;
      }
    }
    return songs;
  }

  /// 新歌速递。
  Future<List<Song>> topSongs({int type = 21608, int page = 1}) async {
    final response = await _client.getEnvelope('/top/song', {
      'type': type,
      'page': page,
    });
    final raw = _readData(response, '新歌速递');
    final json = asMap(raw);
    final items = raw is List
        ? raw
        : asList(json['data'] ?? json['song_list'] ?? _firstListValue(json));
    return items
        .whereType<Map<String, dynamic>>()
        .map(Song.fromTopSong)
        .where((song) => song.hash.isNotEmpty)
        .toList();
  }

  /// 排行榜榜单列表（`/rank/list`）。
  ///
  /// 返回酷狗当前的榜单集合，每项带前三首歌曲名用于卡片预览。
  /// 接口失败时向上抛出，由页面展示重试。
  Future<List<RankBoard>> rankBoards() async {
    final raw = await _client.get('/rank/list', {'page': 1});
    final json = asMap(raw);
    final items = raw is List
        ? raw
        : asList(json['info'] ?? json['data'] ?? _firstListValue(json));
    return items
        .whereType<Map<String, dynamic>>()
        .map(RankBoard.fromJson)
        .where((board) => board.id.isNotEmpty)
        .toList();
  }

  /// 排行榜歌曲（`/rank/audio`）。
  ///
  /// [pageSize] 实测可到 500，榜单最多 500 首，一次拉完即可。
  Future<RankSongPage> rankSongs(
    String rankId, {
    int page = 1,
    int pageSize = 100,
  }) async {
    final raw = await _client.get('/rank/audio', {
      'rankid': rankId,
      'page': page,
      'pagesize': pageSize,
    });
    final json = asMap(raw);
    final items = raw is List
        ? raw
        : asList(
            json['songlist'] ??
                json['songs'] ??
                json['data'] ??
                _firstListValue(json),
          );
    final songs = items
        .whereType<Map<String, dynamic>>()
        .map(Song.fromRankAudio)
        .where((song) => song.hash.isNotEmpty)
        .toList();
    return RankSongPage(
      songs: songs,
      total: asInt(json['total']) ?? songs.length,
      rawItemCount: items.length,
    );
  }

  /// 新碟上架。
  Future<List<TopAlbumItem>> topAlbums({
    int page = 1,
    int pageSize = 30,
  }) async {
    final response = await _client.getEnvelope('/top/album', {
      'page': page,
      'pagesize': pageSize,
    });
    final json = asMap(_readData(response, '新碟上架'));
    final data = asMap(json['data'] ?? json);
    final items = asList(data['chn'] ?? json['chn']);
    return items
        .whereType<Map<String, dynamic>>()
        .map(TopAlbumItem.fromJson)
        .where((album) => album.id.isNotEmpty)
        .toList();
  }

  /// 探索发现页的 6 组推荐歌曲。
  ///
  /// 每组推荐独立降级，单个请求失败不会阻断其他推荐或首页加载。
  Future<List<RecommendedSongCard>> recommendedSongCards() async {
    const definitions = <(int, String)>[
      (1, '私人专属好歌'),
      (2, '经典怀旧金曲'),
      (3, '热门好歌精选'),
      (4, '小众宝藏佳作'),
      (5, '潮流尝鲜'),
      (6, 'VIP 专属推荐'),
    ];
    final cards = await Future.wait(
      definitions.map((definition) async {
        try {
          final json = asMap(
            await _client.get('/top/card', {'card_id': definition.$1}),
          );
          final card = RecommendedSongCard.fromJson(
            cardId: definition.$1,
            title: definition.$2,
            json: json,
          );
          return card.songs.isEmpty ? null : card;
        } catch (error, stackTrace) {
          debugPrint(
            'Failed to load recommended song card ${definition.$1}: $error\n'
            '$stackTrace',
          );
          return null;
        }
      }),
    );
    return cards.whereType<RecommendedSongCard>().toList();
  }

  Future<List<AlbumShopItem>> albumShop({
    int page = 1,
    int pageSize = 30,
  }) async {
    final response = await _client.getEnvelope('/album/shop', {
      'page': page,
      'pagesize': pageSize,
    });
    final data = _readData(response, '专辑商店', contract: _ReadContract.albumShop);
    final items = _readItems('专辑商店', asMap(data)['album_list']);
    final albums = items
        .map(AlbumShopItem.fromJson)
        .where((item) => item.mediaId > 0)
        .toList();
    if (items.isNotEmpty && albums.isEmpty) _incomplete('专辑商店');
    return albums;
  }

  Future<List<FmStation>> fmRecommendedStations() async {
    final raw = await _client.get('/fm/recommend');
    final items = raw is List ? raw : asList(asMap(raw)['data']);
    return items
        .whereType<Map>()
        .map((item) => FmStation.fromJson(asMap(item)))
        .where((station) => station.id.isNotEmpty)
        .toList();
  }

  Future<List<FmClassGroup>> fmClassGroups() async {
    final raw = await _client.get('/fm/class');
    final json = asMap(raw);
    return asList(json['class_list'] ?? json['data'])
        .whereType<Map>()
        .map((item) => FmClassGroup.fromJson(asMap(item)))
        .where((group) => group.stations.isNotEmpty)
        .toList();
  }

  Future<List<Song>> fmSongs(
    FmStation station, {
    int offset = -1,
    int size = 20,
  }) async {
    final raw = await _client.get('/fm/songs', {
      'fmid': station.id,
      'type': station.type,
      'offset': offset,
      'size': size,
    });
    final items = raw is List ? raw : asList(asMap(raw)['data']);
    final pages = items
        .whereType<Map>()
        .map((item) => FmSongPage.fromJson(asMap(item)))
        .toList();
    if (pages.isEmpty) {
      return const [];
    }
    return pages.expand((page) => page.songs).toList();
  }

  Future<Map<String, FmImage>> fmImages(List<String> fmids) async {
    final ids = fmids.where((id) => id.isNotEmpty).toSet().join(',');
    if (ids.isEmpty) {
      return const {};
    }
    final raw = await _client.get('/fm/image', {'fmid': ids});
    final items = raw is List ? raw : asList(asMap(raw)['data']);
    return {
      for (final image
          in items
              .whereType<Map>()
              .map((item) => FmImage.fromJson(asMap(item)))
              .where((image) => image.fmid.isNotEmpty))
        image.fmid: image,
    };
  }

  /// 场景音乐模块列表（`/scene/lists`）。
  ///
  /// 每个模块带若干细分标签；点播时用模块 id 与标签 id 取 [sceneSongs]。
  Future<List<SceneModule>> sceneModules() async {
    final raw = await _client.get('/scene/lists');
    _throwIfFailed(raw, '场景音乐暂时不可用');
    final data = raw is List ? raw : asList(asMap(raw)['list']);
    return data
        .whereType<Map>()
        .map((item) => SceneModule.fromJson(asMap(item)))
        .where((module) => module.id.isNotEmpty && module.tags.isNotEmpty)
        .toList();
  }

  /// 场景音乐歌曲列表（`/scene/audio/list`）。
  ///
  /// 该接口不返回总页数或是否有下一页，调用方用「返回条数少于 [pageSize]」
  /// 判断末页。
  Future<List<Song>> sceneSongs({
    required String moduleId,
    required String tagId,
    int page = 1,
    int pageSize = 30,
  }) async {
    final raw = await _client.get('/scene/audio/list', {
      'id': moduleId,
      'module_id': moduleId,
      'tag': tagId,
      'page': page,
      'pagesize': pageSize,
    });
    _throwIfFailed(raw, '场景音乐暂时不可用');
    final list = raw is List ? raw : asList(asMap(raw)['list']);
    return list
        .whereType<Map>()
        .map((item) => Song.fromSearch(asMap(item)))
        .where((song) => song.hash.isNotEmpty)
        .toList();
  }

  /// 获取当前登录用户 VIP 信息。
  Future<UserVipInfo> vipDetail() async {
    final json = asMap(await _client.get('/user/vip/detail'));
    return UserVipInfo.fromJson(json);
  }

  /// 获取服务端继续播放信息。
  Future<LatestListenResult> latestListenSongs({int pageSize = 30}) async {
    final generation = _client.sessionGeneration;
    final json = asMap(
      await _client.post(
        '/lastest/songs/listen',
        query: {'pagesize': pageSize},
      ),
    );
    if (generation != _client.sessionGeneration) throw ApiException('会话已切换');
    return LatestListenResult.fromJson(asMap(json['data']));
  }

  Future<VipReceiveHistory> vipReceiveHistory() async {
    final json = asMap(await _client.get('/youth/month/vip/record'));
    return VipReceiveHistory.fromJson(json);
  }

  Future<OneDayVipResult> dailyVip() async {
    final json = asMap(await _client.get('/youth/day/vip'));
    return OneDayVipResult.fromJson(json);
  }

  Future<UpgradeVipResult> upgradeVipReward() async {
    final json = asMap(await _client.get('/youth/day/vip/upgrade'));
    return UpgradeVipResult.fromJson(json);
  }

  /// 查询服务端听歌等级累计时长（秒）。
  ///
  /// `POST /listen/timeadd` 不带参数时为查询模式，返回 `data.d_sec`
  /// 即服务端累计听歌秒数，用于上报时的基线。未登录或响应无效时返回 null。
  Future<int?> listeningGradeSeconds() async {
    final json = asMap(
      await _client.postEnvelope(
        '/listen/timeadd',
        retry: false,
        timeout: const Duration(seconds: 10),
      ),
    );
    if (!_gradeResponseAccepted(json)) return null;
    final data = asMap(json['data']);
    final raw = data['d_sec'];
    final seconds = raw is num ? raw.toInt() : asInt(raw);
    if (seconds == null || seconds < 0) return null;
    return seconds;
  }

  /// 上报本次新增听歌时长（上报模式）。
  ///
  /// `d_sec` 为服务端基线累计秒数，`diff_sec` 为本次新增秒数，两者必须同时
  /// 传入才会进入上报模式。返回服务端是否接受本次入账。
  Future<bool> reportListeningTime({
    required int baselineSeconds,
    required int deltaSeconds,
  }) async {
    final json = asMap(
      await _client.postEnvelope(
        '/listen/timeadd',
        query: {'d_sec': baselineSeconds, 'diff_sec': deltaSeconds},
        retry: false,
        timeout: const Duration(seconds: 10),
      ),
    );
    return _gradeResponseAccepted(json);
  }

  bool _gradeResponseAccepted(Map<String, dynamic> json) {
    if (json.isEmpty) return false;
    final status = asInt(json['status']);
    if (status != null && (status == 0 || status >= 400)) return false;
    final errorCode = asInt(json['error_code']) ?? asInt(json['errcode']);
    if (errorCode != null && errorCode != 0) return false;
    return true;
  }

  Future<AppVersionInfo> latestAppVersion(AppUpdatePlatform platform) async {
    final json = asMap(
      await _client.get('/mobile/app/versions/latest', {
        'platform': platform.apiValue,
      }),
    );
    return AppVersionInfo.fromJson(json);
  }

  /// 获取歌手专辑列表。
  ///
  /// 只需要首批数据的调用方用这个便捷版本；需要判断「是否还有下一页」
  /// 请用 [artistAlbumsPage]——它保留接口的分页元数据。
  Future<List<ArtistAlbum>> artistAlbums(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    final result = await artistAlbumsPage(id, page: page, pageSize: pageSize);
    return result.albums;
  }

  /// 获取歌手专辑分页（含权威的分页结束判定）。
  ///
  /// 接口同时给出 `total`（专辑总数）与 `extra.page_total`（总页数）。
  /// 不能以「过滤后的条目数 == pageSize」判断分页结束：一页里混入缺少
  /// album_id 的脏数据会让过滤后的数量变小，真实存在的下一页被提前截断。
  Future<ArtistAlbumPage> artistAlbumsPage(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    // 分页元数据（total / extra.page_total）与列表同级，必须用保留外层
    // 结构的请求，否则 ApiClient 会把 data 剥离掉。
    final raw = await _client.getEnvelope('/artist/albums', {
      'id': id,
      'page': page,
      'pagesize': pageSize,
      'sort': 'new',
    });
    final envelope = asMap(raw);
    final payload = envelope['data'] ?? raw;
    final json = asMap(payload);
    final items = payload is List
        ? payload
        : asList(
            json['data'] ??
                json['albums'] ??
                json['list'] ??
                _firstListValue(json),
          );
    final albums = items
        .whereType<Map<String, dynamic>>()
        .map(ArtistAlbum.fromJson)
        .where((album) => album.id.isNotEmpty)
        .toList();

    final extra = asMap(json['extra'] ?? envelope['extra']);
    final pageTotal = _positiveInt(
      extra['page_total'] ??
          extra['pageTotal'] ??
          json['page_total'] ??
          envelope['page_total'],
    );
    final total = _positiveInt(
      json['total'] ?? envelope['total'] ?? extra['total'],
    );
    final bool hasMore;
    if (pageTotal != null) {
      hasMore = page < pageTotal;
    } else if (total != null && pageSize > 0) {
      hasMore = page * pageSize < total;
    } else {
      // 元数据缺失：用过滤前的原始条目数判断「满页」，避免脏数据截断。
      hasMore = pageSize > 0 && items.length >= pageSize;
    }
    return ArtistAlbumPage(albums: albums, hasMore: hasMore, total: total);
  }

  /// 接口分页字段可能是数字或数字字符串；0/负数视为「未提供」。
  int? _positiveInt(Object? value) {
    final parsed = asInt(value);
    return parsed == null || parsed <= 0 ? null : parsed;
  }

  Future<ArtistDetail> artistDetail(String id) async {
    final json = asMap(await _client.get('/artist/detail', {'id': id}));
    return ArtistDetail.fromJson(json, id: id);
  }

  /// 歌手列表（`/singer/list`）：按性别与地区筛选，返回热门 + A–Z 分组。
  ///
  /// [sextype] 取响应 `enu_list.sextypes` 的 key，[type] 取 `types` 的 key；
  /// 「音乐人」入口（musician 非 0）由该接口忽略，调用方应跳过。
  /// 单次载荷可达数百 KB，调用方按筛选条件在内存中复用结果。
  Future<SingerListResult> singerList({
    int sextype = 0,
    int type = 0,
    int hotsize = 10,
  }) async {
    final raw = await _client.getEnvelope('/singer/list', {
      'sextype': sextype,
      'type': type,
      'hotsize': hotsize,
    });
    _throwIfFailed(raw, '歌手列表暂时不可用');
    return SingerListResult.fromJson(asMap(unwrapData(raw)));
  }

  /// 专辑详情（封面 / 发行日期 / 介绍）。
  ///
  /// 歌手页与搜索结果只拿得到专辑列表里的一行，`cover` 等字段常常残缺；
  /// 详情页据此补齐封面并展示专辑介绍。
  Future<AlbumDetail> albumDetail(String id) async {
    final raw = await _client.get('/album/detail', {'id': id});
    // ApiClient 已解包 data，正常是数组；兼容直接返回对象的情况。
    final item = raw is List
        ? (raw.isEmpty ? const <String, dynamic>{} : asMap(raw.first))
        : asMap(raw);
    return AlbumDetail.fromJson(item);
  }

  Future<List<Song>> artistAudios(
    String id, {
    int page = 1,
    int pageSize = 30,
    String sort = 'hot',
  }) async {
    final result = await artistAudiosPage(
      id,
      page: page,
      pageSize: pageSize,
      sort: sort,
    );
    return result.songs;
  }

  Future<SongPage> artistAudiosPage(
    String id, {
    int page = 1,
    int pageSize = 30,
    String sort = 'hot',
  }) async {
    final raw = await _client.get('/artist/audios', {
      'id': id,
      'page': page,
      'pagesize': pageSize,
      'sort': sort,
    });
    _debugArtistLogObject('/artist/audios raw', raw);

    final json = asMap(raw);
    final items = raw is List
        ? raw
        : asList(
            json['data'] ??
                json['songs'] ??
                json['song'] ??
                json['list'] ??
                json['info'] ??
                _firstListValue(json),
          );
    final songs = items
        .whereType<Map<String, dynamic>>()
        .map((item) => Song.fromArtistAudio(item, artistId: id))
        .where((song) => song.hash.isNotEmpty)
        .toList();
    return SongPage(songs: songs, rawItemCount: items.length);
  }

  /// 歌单可能只提供原 Hash。只采用同一首歌明确列出的 320K 资源。
  String? _relatedHighHash(Map<String, dynamic> item, String hash) {
    if (asString(item['hash'])?.toLowerCase() != hash.toLowerCase()) {
      return null;
    }
    for (final raw in asList(item['relate_goods'])) {
      final resource = asMap(raw);
      if (asString(resource['quality']) != AudioQuality.high.apiValue) continue;
      final highHash = asString(resource['hash']);
      if (highHash != null) return highHash;
    }
    return null;
  }

  /// 拉取单曲的完整元信息（专辑名、发行日期、时长、封面）。
  ///
  /// 详情页只持有各入口解析出来的 [Song]，而部分入口（私人 FM、排行榜、
  /// 云盘、推荐卡片等）本身不带专辑与发行信息，直接展示会全是「未知」。
  /// 这里用 `/privilege/lite` 补齐专辑名/时长/封面，再用 `/album/detail`
  /// 补发行日期。任一步失败都返回已拿到的部分，调用方继续用本地字段兜底。
  Future<Song?> songDetail(Song song) {
    if (song.source != SongSource.kugou ||
        song.hash.isEmpty ||
        song.hash.startsWith('ne_')) {
      return Future<Song?>.value(null);
    }
    final key = '${song.hash.toLowerCase()}|${song.albumId ?? ''}';
    final existing = _inflightSongDetails[key];
    if (existing != null) return existing;
    final future = _fetchSongDetail(song);
    _inflightSongDetails[key] = future;
    return future.whenComplete(() {
      if (identical(_inflightSongDetails[key], future)) {
        _inflightSongDetails.remove(key);
      }
    });
  }

  Future<Map<String, dynamic>?> _fetchAlbumDetailMap(String albumId) async {
    try {
      final albumRaw = await _client.get('/album/detail', {'id': albumId});
      return albumRaw is List
          ? (albumRaw.isEmpty
                ? const <String, dynamic>{}
                : asMap(albumRaw.first))
          : asMap(albumRaw);
    } catch (_) {
      // 专辑详情失败不影响其它字段
      return null;
    }
  }

  Future<Song?> _fetchSongDetail(Song song) async {
    final initialAlbumId = song.albumId;
    final hasInitialAlbumId =
        initialAlbumId != null &&
        initialAlbumId.isNotEmpty &&
        initialAlbumId != '0';
    final needsAlbumDetail = song.albumName == null || song.releaseDate == null;

    final Future<dynamic> privilegeFuture = _client.get('/privilege/lite', {
      'hash': song.hash,
      if (hasInitialAlbumId) 'album_id': initialAlbumId,
    });
    final Future<Map<String, dynamic>?>? initialAlbumFuture =
        hasInitialAlbumId && needsAlbumDetail
        ? _fetchAlbumDetailMap(initialAlbumId)
        : null;

    final dynamic raw;
    Map<String, dynamic>? album;
    if (initialAlbumFuture != null) {
      final results = await Future.wait<Object?>([
        privilegeFuture,
        initialAlbumFuture,
      ]);
      raw = results[0];
      album = results[1] as Map<String, dynamic>?;
    } else {
      raw = await privilegeFuture;
    }

    final item = raw is List
        ? (raw.isEmpty ? const <String, dynamic>{} : asMap(raw.first))
        : asMap(raw);
    if (item.isEmpty) return null;

    final info = asMap(item['info']);
    final transParam = asMap(item['trans_param']);
    final rawAlbumId = asString(item['album_id']);
    final albumId = (rawAlbumId == null || rawAlbumId == '0')
        ? song.albumId
        : rawAlbumId;
    var albumName = asString(item['albumname']) ?? song.albumName;
    var releaseDate = song.releaseDate;

    if (albumId != null &&
        albumId.isNotEmpty &&
        albumId != '0' &&
        (albumName == null || releaseDate == null)) {
      if (initialAlbumFuture == null || albumId != initialAlbumId) {
        album = await _fetchAlbumDetailMap(albumId);
      }
      if (album != null && album.isNotEmpty) {
        albumName ??= asString(album['album_name']);
        releaseDate ??= releaseDateFromString(album['publish_date']);
      }
    }

    return Song(
      id: song.id,
      title: song.title,
      artist: asString(item['singername']) ?? song.artist,
      hash: song.hash,
      highHash: song.highHash ?? _relatedHighHash(item, song.hash),
      losslessHash: song.losslessHash,
      albumId: albumId,
      albumAudioId: asString(item['album_audio_id']) ?? song.albumAudioId,
      albumName: albumName,
      coverUrl: normalizeImageUrl(
        asString(transParam['union_cover']) ??
            asString(info['image']) ??
            song.coverUrl,
      ),
      duration: durationFromMilliseconds(info['duration']) ?? song.duration,
      releaseDate: releaseDate,
      artists: song.artists,
      isCloudDrive: song.isCloudDrive,
      source: song.source,
    );
  }

  Future<List<Song>> albumSongs(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    // `/album/songs` 对 pagesize 有上限（超过约 50 直接返回空数组），
    // 所以大页请求要拆成多次小页聚合，否则专辑详情会一首歌都拿不到。
    // album_audio_id 的补查在 albumSongPage 内按页完成，这里不再重复。
    if (pageSize <= _albumSongsMaxPageSize) {
      final songPage = await albumSongPage(id, page: page, pageSize: pageSize);
      return songPage.songs;
    }

    final allSongs = <Song>[];
    final maxPagesNeeded = (pageSize / _albumSongsMaxPageSize).ceil();
    final maxPage = page + maxPagesNeeded - 1;
    await runOpenEndedPageWaves<SongPage>(
      startPage: page,
      maxPage: maxPage,
      fetchPage: (currentPage) => albumSongPage(
        id,
        page: currentPage,
        pageSize: _albumSongsMaxPageSize,
      ),
      onWave: (_, waveResults) {
        for (final songPage in waveResults) {
          if (songPage.songs.isEmpty) return false;
          allSongs.addAll(songPage.songs);
          if (songPage.rawItemCount < _albumSongsMaxPageSize ||
              allSongs.length >= pageSize) {
            return false;
          }
        }
        return true;
      },
    );
    return allSongs.length > pageSize
        ? allSongs.sublist(0, pageSize)
        : allSongs;
  }

  /// 用 `/privilege/lite` 批量补上专辑歌曲的数字 `album_audio_id`。
  ///
  /// `/album/songs` 只返回 `audio_info.hash`，而 `/song/url` 需要数字
  /// `album_audio_id` 才能解析播放地址。不补的话「播放全部」拿不到地址。
  /// 查询失败时保持原样，播放侧会退回只带 hash 的请求。
  Future<List<Song>> _backfillAlbumAudioIds(List<Song> songs) async {
    if (songs.isEmpty) return songs;
    final pending = <String>{};
    for (final song in songs) {
      if (song.hash.isEmpty || song.hasNumericAlbumAudioId) continue;
      pending.add(song.hash);
    }
    if (pending.isEmpty) return songs;

    final hashes = pending.toList(growable: false);
    final batches = <List<String>>[
      for (var start = 0; start < hashes.length; start += _privilegeBatchSize)
        hashes.sublist(
          start,
          math.min(start + _privilegeBatchSize, hashes.length),
        ),
    ];
    final resolved = <String, String>{};
    await runBoundedPageWaves<Map<String, String>>(
      pages: [for (var i = 0; i < batches.length; i++) i],
      fetchPage: (batchIndex) async {
        final batchResolved = <String, String>{};
        try {
          final raw = await _client.get('/privilege/lite', {
            'hash': batches[batchIndex].join(','),
          });
          final items = raw is List ? raw : asList(asMap(raw)['data']);
          for (final item in items) {
            final map = asMap(item);
            final hash = asString(map['hash']);
            final audioId = asString(map['album_audio_id']);
            // 只要数字 ID：hash 形式的值传给 /song/url 同样解析不出地址
            if (hash == null || hash.isEmpty) continue;
            if (audioId == null || int.tryParse(audioId) == null) continue;
            batchResolved.putIfAbsent(hash, () => audioId);
          }
        } catch (_) {
          // 补查失败不影响列表展示
        }
        return batchResolved;
      },
      onWave: (_, waveResults) {
        for (final batchMap in waveResults) {
          for (final entry in batchMap.entries) {
            resolved.putIfAbsent(entry.key, () => entry.value);
          }
        }
        return true;
      },
    );
    if (resolved.isEmpty) return songs;

    return [
      for (final song in songs)
        resolved[song.hash] == null
            ? song
            : song.copyWith(albumAudioId: resolved[song.hash]!),
    ];
  }

  /// `/privilege/lite` 单次批量查询的 hash 数量上限。
  static const _privilegeBatchSize = 50;

  /// `/album/songs` 单页最大条数。
  ///
  /// 实测 50 正常、51 起返回空数组，这里保守取 50。
  static const _albumSongsMaxPageSize = 50;

  Future<SongPage> albumSongPage(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    final raw = await _client.get('/album/songs', {
      'id': id,
      'page': page,
      'pagesize': pageSize.clamp(1, _albumSongsMaxPageSize),
    });
    final json = asMap(raw);
    final items = raw is List
        ? raw
        : asList(
            json['songs'] ??
                json['data'] ??
                json['info'] ??
                _firstListValue(json),
          );
    final songs = items
        .whereType<Map<String, dynamic>>()
        .map(Song.fromAlbum)
        .where((song) => song.hash.isNotEmpty)
        .toList();
    return SongPage(
      songs: await _backfillAlbumAudioIds(songs),
      rawItemCount: items.length,
    );
  }

  Object? _firstListValue(Map<String, dynamic> json) {
    for (final value in json.values) {
      if (value is List) {
        return value;
      }
      if (value is Map) {
        final nested = _firstListValue(asMap(value));
        if (nested != null) {
          return nested;
        }
      }
    }
    return null;
  }

  Future<MusicCommentResponse> musicComments(
    String mixsongid, {
    int page = 1,
    int pageSize = 30,
  }) async {
    final json = asMap(
      await _client.get('/comment/music', {
        'mixsongid': mixsongid,
        'page': page,
        'pagesize': pageSize,
      }),
    );
    return MusicCommentResponse.fromJson(json);
  }

  /// 歌单评论（`/comment/playlist`，按 `global_collection_id` 查询）。
  ///
  /// 走站内后端并附带当前会话；只提供普通评论列表，不提供楼层回复。
  Future<MusicCommentResponse> playlistComments(
    String gid, {
    int page = 1,
    int pageSize = 20,
  }) async {
    final raw = await _client.getEnvelope('/comment/playlist', {
      'id': gid,
      'page': page,
      'pagesize': pageSize,
    });
    _throwIfFailed(raw, '歌单评论暂时不可用');
    return MusicCommentResponse.fromJson(asMap(unwrapData(raw)));
  }

  /// 专辑评论（`/comment/album`，按专辑 id 查询）。
  Future<MusicCommentResponse> albumComments(
    String albumId, {
    int page = 1,
    int pageSize = 20,
  }) async {
    final raw = await _client.getEnvelope('/comment/album', {
      'id': albumId,
      'page': page,
      'pagesize': pageSize,
    });
    _throwIfFailed(raw, '专辑评论暂时不可用');
    return MusicCommentResponse.fromJson(asMap(unwrapData(raw)));
  }

  /// 歌单标签分类（`/playlist/tags`）。
  ///
  /// 返回场景、主题、语种、风格、心情、年代六个大类及子标签；子标签 id
  /// 可直接作为 [recommendedPlaylists] 的 `categoryId`。
  Future<List<PlaylistTagCategory>> playlistTags() async {
    final raw = await _client.getEnvelope('/playlist/tags');
    final data = _requireList(raw, '歌单分类暂时不可用');
    return data
        .whereType<Map>()
        .map((item) => PlaylistTagCategory.fromJson(asMap(item)))
        .where((category) => category.id.isNotEmpty && category.name.isNotEmpty)
        .toList();
  }

  /// 获取相似歌单。
  Future<List<PlaylistSummary>> similarPlaylists(String id) async {
    final raw = await _client.get('/playlist/similar', {'ids': id});
    final json = asMap(raw);
    final groups = asList(
      json['data'],
    ).whereType<Map<String, dynamic>>().toList();
    final items = groups.isEmpty
        ? const <Map<String, dynamic>>[]
        : asList(
            groups.first['collection_list'],
          ).whereType<Map<String, dynamic>>();
    return items
        .map(PlaylistSummary.fromSimilar)
        .where((playlist) => playlist.id.isNotEmpty)
        .toList();
  }

  Future<PlaylistSummary> playlistInfo(String id) async {
    final json = asMap(await _client.get('/playlist/detail', {'ids': id}));
    return PlaylistSummary.fromDetail(json);
  }

  Future<List<Song>> playlistSongs(
    String id, {
    int page = 1,
    int pageSize = 80,
    bool fetchAll = false,
    void Function(List<Song>)? onFirstBatch,
  }) async {
    if (!fetchAll) {
      final songPage = await playlistSongPage(
        id,
        page: page,
        pageSize: pageSize,
      );
      return songPage.songs;
    }

    final rows = await _readPlaylistRows(
      id,
      forExport: false,
      onFirstBatch: onFirstBatch,
    );
    return rows.where((song) => song.hash.isNotEmpty).toList();
  }

  /// 导出保留不可播放和重复的原始行。
  Future<List<Song>> playlistSongsForExport(String id) =>
      _readPlaylistRows(id, forExport: true);

  /// 全量请求先按原始行数校验，再交给收藏、缓存和导入去重。
  Future<List<Song>> _readPlaylistRows(
    String id, {
    required bool forExport,
    void Function(List<Song>)? onFirstBatch,
  }) async {
    final session = _client.sessionGeneration;

    ApiException changed() =>
        ApiException(forExport ? '导出期间歌单已变更，请重试' : '歌单未能完整加载，请重试');

    final seenPages = <String>{};
    const maxPlaybackPages = 100;
    const pageSize = 200;
    final songs = <Song>[];
    int? total;
    int? knownVersion;
    var verifyFirstPage = false;
    var lastPage = 1;
    var dataPages = 1;
    var firstBatchCallback = onFirstBatch;

    bool processPage(int currentPage, _JsonMap data) {
      final items = _trackItems(data, currentPage);
      _checkPlaylistSession(session);
      // 版本是可选证据。只比较能取得的值，只有首页有版本才有复查基准。
      final version = asInt(asMap(data['list_info'])['list_ver']);
      knownVersion ??= version;
      if (version != null && version != knownVersion) throw changed();
      if (currentPage == 1) verifyFirstPage = version != null;

      final count = asInt(data['count']);
      final offset = asInt(data['begin_idx']);
      total ??= count;
      if ((count != null && count != total) ||
          (offset != null && offset != songs.length)) {
        throw ApiException('歌单数据不完整，请重试');
      }
      final start = songs.length;
      for (final item in items) {
        songs.add(Song.fromPlaylist(item));
      }
      if (!forExport && items.isNotEmpty) {
        final pageKey = jsonEncode([
          for (final song in songs.skip(start))
            [song.hash.toLowerCase(), song.id, song.title],
        ]);
        if (!seenPages.add(pageKey)) throw ApiException('歌单分页重复，请重试');
      }
      final expectedTotal = total;
      final finished = expectedTotal != null
          ? songs.length == expectedTotal
          : items.length < pageSize;
      if (!finished &&
          (items.isEmpty ||
              (expectedTotal != null && songs.length > expectedTotal) ||
              (!forExport && currentPage >= maxPlaybackPages))) {
        throw ApiException('歌单数据不完整，请重试');
      }
      lastPage = currentPage;
      dataPages = items.isEmpty ? currentPage - 1 : currentPage;
      final recheck = verifyFirstPage && (forExport ? lastPage : dataPages) > 1;
      // 第一批可播放行可能恰好在末页。即使仍要复查，也能先点歌。
      if (firstBatchCallback != null && (!finished || recheck)) {
        final batch = songs
            .skip(start)
            .where((s) => s.hash.isNotEmpty)
            .toList();
        if (batch.isNotEmpty) {
          firstBatchCallback!(batch);
          firstBatchCallback = null;
          _checkPlaylistSession(session);
        }
      }
      return finished;
    }

    _checkPlaylistSession(session);
    final firstData = await _playlistTrackData(id, 1, pageSize);
    var completed = processPage(1, firstData);

    if (!completed && total != null) {
      final expectedPages = (total! / pageSize).ceil();
      final plannedEnd = forExport
          ? expectedPages
          : math.min(expectedPages, maxPlaybackPages);
      if (plannedEnd >= 2) {
        await runBoundedPageWaves<_JsonMap>(
          pages: [for (var p = 2; p <= plannedEnd; p++) p],
          beforeWave: () => _checkPlaylistSession(session),
          fetchPage: (page) => _playlistTrackData(id, page, pageSize),
          onWave: (wavePages, waveResults) {
            _checkPlaylistSession(session);
            for (var i = 0; i < wavePages.length; i++) {
              if (processPage(wavePages[i], waveResults[i])) {
                completed = true;
                return false;
              }
            }
            return true;
          },
        );
      }
    }

    // 首页缺总数或服务端实际页长小于 pageSize 时，退回串行探测补齐。
    var nextPage = lastPage + 1;
    while (!completed) {
      _checkPlaylistSession(session);
      final data = await _playlistTrackData(id, nextPage, pageSize);
      completed = processPage(nextPage, data);
      nextPage++;
    }

    final recheck = verifyFirstPage && (forExport ? lastPage : dataPages) > 1;
    if (!recheck) return songs;

    // 末次复查可只回元数据，附带曲目时仍校验首页结构。
    final check = await _playlistTrackData(id, 1, 1);
    _checkPlaylistSession(session);
    if (check.containsKey('songs')) _trackItems(check, 1);
    final version = asInt(asMap(check['list_info'])['list_ver']);
    final count = asInt(check['count']);
    if (version != knownVersion ||
        (check['count'] != null && count != songs.length)) {
      throw changed();
    }
    return songs;
  }

  Future<_JsonMap> _playlistTrackData(String id, int page, int pageSize) =>
      _playlistData('/playlist/track/all', {
        'id': id,
        'page': page,
        'pagesize': pageSize,
      });

  List<_JsonMap> _trackItems(_JsonMap data, int page) =>
      _readItems('歌单', data['songs'], page == 1 ? data['count'] : null);

  Future<SongPage> playlistSongPage(
    String id, {
    int page = 1,
    int pageSize = 80,
  }) async {
    final data = await _playlistTrackData(id, page, pageSize);
    final items = _trackItems(data, page);
    final songs = items
        .map(Song.fromPlaylist)
        .where((song) => song.hash.isNotEmpty)
        .toList();
    return SongPage(songs: songs, rawItemCount: items.length);
  }

  Future<PlaylistDetail> playlistDetail(String id) async {
    final results = await Future.wait([
      playlistInfo(id),
      playlistSongs(id, pageSize: 50),
    ]);
    return PlaylistDetail(
      info: results[0] as PlaylistSummary,
      songs: results[1] as List<Song>,
    );
  }

  /// 获取歌曲高潮片段时间信息，无高潮时返回 null。
  ///
  /// 注意：`ApiClient` 在 `_processResponse` 里已经调用过 `unwrapData`，
  /// 把响应里的 `data` 字段解包出来了，所以这里拿到的 raw 直接就是
  /// 片段数组 `[{...}]`，不能再按 `{'data': [...]}` 去取一次，
  /// 否则永远是空（之前所有歌都提示“暂无高潮片段”就是这个原因）。
  Future<SongClimax?> songClimax(String hash) async {
    final raw = await _client.get('/song/climax', {'hash': hash});
    // 兼容两种形态：已解包的数组，或仍带 data 字段的对象
    final list = raw is List ? raw : asList(asMap(raw)['data']);
    for (final item in list) {
      if (item is Map) {
        final climax = SongClimax.fromJson(asMap(item));
        if (climax.isValid) return climax;
      }
    }
    return null;
  }

  /// 歌曲成绩单（`/song/ranking`）：跨音乐平台的上榜记录。
  ///
  /// 该曲没有任何上榜记录时返回 null。
  Future<SongRanking?> songRanking(String albumAudioId) async {
    if (albumAudioId.isEmpty) return null;
    final raw = await _client.getEnvelope('/song/ranking', {
      'album_audio_id': albumAudioId,
    });
    _throwIfFailed(raw, '歌曲成绩单暂时不可用');
    final ranking = SongRanking.fromJson(asMap(unwrapData(raw)));
    return ranking.isEmpty ? null : ranking;
  }

  /// 歌曲收藏数（`/favorite/count`），返回 `mixsongid -> 收藏数`。
  ///
  /// 支持一次查询多首；空列表不发请求，失败时向上抛出由调用方静默处理。
  Future<Map<String, int>> favoriteCounts(List<String> mixSongIds) async {
    final ids = mixSongIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .join(',');
    if (ids.isEmpty) return const {};
    final raw = await _client.getEnvelope('/favorite/count', {
      'mixsongids': ids,
    });
    _throwIfFailed(raw, '收藏数暂时不可用');
    final json = asMap(unwrapData(raw));
    final counts = <String, int>{};
    for (final item in asList(json['list']).whereType<Map>()) {
      final id = asString(item['mixsongid']);
      final count = asInt(item['count']);
      if (id != null && count != null) counts[id] = count;
    }
    return counts;
  }

  /// AI 相似歌曲推荐（`/ai/recommend`）。
  ///
  /// 需要数字 `album_audio_id`；返回列表里既有高相似度曲目也可能混入随机
  /// 推荐，按普通歌曲列表展示即可。
  Future<List<Song>> aiRecommend(String albumAudioId) async {
    if (albumAudioId.isEmpty) return const [];
    final raw = await _client.getEnvelope('/ai/recommend', {
      'album_audio_id': albumAudioId,
    });
    _throwIfFailed(raw, '相似歌曲暂时不可用');
    final json = asMap(unwrapData(raw));
    return asList(json['song_list'])
        .whereType<Map>()
        .map((item) => Song.fromSearch(asMap(item)))
        .where((song) => song.hash.isNotEmpty)
        .toList();
  }

  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    final resource = song.resourceHash(quality);
    final probeScope =
        Zone.current[_songUrlProbeCacheZoneKey]
            as ({
              Map<String, PlayUrl> completed,
              Map<String, Future<PlayUrl>> inflight,
            })?;
    String probeKey(String hash) =>
        '${hash.toLowerCase()}|${quality.apiValue}|${hashOnly ? 1 : 0}|'
        '${hashOnly ? '' : (song.albumId ?? '')}|'
        '${!hashOnly && song.hasNumericAlbumAudioId ? (song.albumAudioId ?? '') : ''}';

    Future<PlayUrl> resolve(String hash) {
      final key = probeKey(hash);
      final cached = probeScope?.completed[key];
      if (cached != null) return Future<PlayUrl>.value(cached);
      final inflight = probeScope?.inflight[key];
      if (inflight != null) return inflight;
      final future = () async {
        // `album_audio_id` 必须是数字 ID；旧缓存里可能残留用 hash 冒充的值，
        // 直接传给 `/song/url` 会让服务端解析失败、返回空地址，这种情况下
        // 省略该参数（只带 hash），避免把整首歌的解析都带坏。
        final json = asMap(
          await _client.get('/song/url', {
            'hash': hash,
            'quality': quality.apiValue,
            if (!hashOnly) ...{
              'album_id': song.albumId,
              if (song.hasNumericAlbumAudioId)
                'album_audio_id': song.albumAudioId,
            },
            'free_part': false,
          }),
        );
        if (asInt(json['errcode'] ?? json['error_code']) ==
            verificationRequiredErrorCode) {
          throw ApiException('酷狗要求验证，请完成验证后重试');
        }
        final result = PlayUrl.fromJson(json);
        probeScope?.completed[key] = result;
        return result;
      }();
      if (probeScope != null) {
        probeScope.inflight[key] = future;
        return future.whenComplete(() {
          if (identical(probeScope.inflight[key], future)) {
            probeScope.inflight.remove(key);
          }
        });
      }
      return future;
    }

    final first = await resolve(resource);
    if (resource.toLowerCase() == song.hash.toLowerCase() ||
        (first.url.isNotEmpty && first.labelFor(quality).isEmpty)) {
      return first;
    }
    final original = await resolve(song.hash);
    if (original.url.isEmpty) return first;
    if (first.url.isNotEmpty &&
        original.labelFor(quality).isNotEmpty &&
        (first.kbps ?? 0) > (original.kbps ?? 0)) {
      return first;
    }
    return original;
  }

  /// 获取云盘歌曲列表（分页）。
  Future<CloudDriveResult> cloudDrive({int page = 1, int pageSize = 30}) async {
    final json = asMap(
      await _client.get('/user/cloud', {'page': page, 'pagesize': pageSize}),
    );
    final info = CloudDriveInfo.fromJson(json);
    final rawItems = asList(json['list']);
    final songs = rawItems
        .whereType<Map<String, dynamic>>()
        .map(CloudDriveSongMeta.fromJson)
        .where((item) => item.song.hash.isNotEmpty)
        .map((item) => item.song)
        .toList();
    return CloudDriveResult(
      info: info,
      songs: songs,
      rawItemCount: rawItems.length,
    );
  }

  /// 获取云盘歌曲的播放地址。
  Future<PlayUrl> cloudSongUrl(Song song) async {
    final json = asMap(
      await _client.get('/user/cloud/url', {
        'hash': song.hash,
        'album_audio_id': song.albumAudioId,
        'audio_id': song.albumAudioId,
        'name': song.title,
      }),
    );
    final url = asString(json['url']) ?? '';
    final hash = asString(json['hash']) ?? song.hash;
    return PlayUrl(url: url, hash: hash);
  }

  /// 解析网易云 / QQ 音乐歌单分享链接，返回歌单名和歌曲名称列表。
  Future<ExternalPlaylistParseResult> parseExternalPlaylist(
    String sourceText,
  ) async {
    final qqUri = QqPlaylistService.shareUri(sourceText);
    if (qqUri != null) {
      final client = http.Client();
      try {
        return await QqPlaylistService(client).load(qqUri);
      } finally {
        client.close();
      }
    }
    final json = asMap(
      await _client.post(
        '/playlist/external/parse',
        body: {'sourceText': sourceText},
        timeout: const Duration(minutes: 2),
      ),
    );
    return ExternalPlaylistParseResult.fromJson(json);
  }

  Future<String?> createPlaylist(String name, {bool private = false}) async {
    final result = await _writePlaylist(
      '/playlist/create',
      query: {'name': name, 'type': private ? 1 : 0},
    );
    // 兼容只确认成功的旧服务。两层明确给出不同标识时不能猜测写入目标。
    final ids = <String>{};
    for (final row in [result, asMap(result['data'])]) {
      for (final key in ['listid', 'listId']) {
        final id = asString(row[key]);
        if (id != null) ids.add(id);
      }
    }
    if (ids.length > 1) throw PlaylistWriteUnconfirmed();
    return ids.firstOrNull;
  }

  Future<void> collectPlaylist({
    required String name,
    required String globalCollectionId,
  }) async {
    await _writePlaylist(
      '/playlist/add',
      query: {'name': name, 'list_create_gid': globalCollectionId},
    );
  }

  Future<void> deletePlaylist(String listId) async {
    await _writePlaylist('/playlist/del', query: {'listid': listId});
  }

  Future<void> addToPlaylist(String listId, Song song) async {
    await addSongsToPlaylist(listId, [song]);
  }

  Future<void> addSongsToPlaylist(String listId, List<Song> songs) async {
    if (songs.isEmpty) return;
    await _writePlaylist(
      '/playlist/tracks/add',
      nullableStatus: true,
      body: {'listId': listId, 'songs': songs.map(_songAddPayload).toList()},
    );
  }

  // listid 可单独作为成功证据，必须符合接口的十进制 int64 格式。
  bool _isPlaylistReceiptId(Object? value) =>
      value is int ||
      (value is String &&
          RegExp(r'^-?(?:0|[1-9]\d*)$').hasMatch(value) &&
          int.tryParse(value, radix: 10) != null);

  // 写入可能已落库，网络中断或 5xx 时不能自动重放。
  Future<Map<String, dynamic>> _writePlaylist(
    String path, {
    Map<String, Object?> query = const {},
    Map<String, Object?>? body,
    bool nullableStatus = false,
  }) async {
    final dynamic result;
    try {
      result = await _client.postEnvelope(
        path,
        query: query,
        body: body,
        retry: false,
      );
    } on http.ClientException {
      throw PlaylistWriteUnconfirmed();
    } on TimeoutException {
      throw PlaylistWriteUnconfirmed();
    } on ApiException catch (error) {
      if (error.isTimeout) {
        throw PlaylistWriteUnconfirmed(statusCode: error.statusCode);
      }
      if ((error.statusCode ?? 0) < 500) rethrow;
      throw PlaylistWriteUnconfirmed(statusCode: error.statusCode);
    }

    // 代理与音源可能各自返回状态。外层成功不代表内层也接受了写入。
    var confirmed = false;
    var malformed = false;
    for (final value in [result, asMap(result)['data']]) {
      if (value == false) throw ApiException('歌单操作失败');
      if (value == true) confirmed = true;
      if (value is! Map) continue;
      final json = asMap(value);
      int? number(String key) {
        if (!_hasStatusField(json, key, nullableStatus)) return null;
        final n = asInt(json[key]);
        if (n == null) malformed = true;
        return n;
      }

      // 未知结果要等两层都检查完，任何明确拒绝都优先于成功或未确认。
      final status = number('status');
      final code = number('code');
      int? rejectedCode;
      for (final key in _errorCodeKeys) {
        final error = number(key);
        if (error == 0) {
          confirmed = true;
        } else if (error != null) {
          rejectedCode = error;
        }
      }
      if ((status != null && status != 1) ||
          json['success'] == false ||
          rejectedCode != null ||
          (code != null && code != 0 && code != 200)) {
        throw ApiException('歌单操作失败${_failureSuffix(json, rejectedCode)}');
      }
      if (json.containsKey('success') && json['success'] is! bool) {
        malformed = true;
      }
      if (status == 1 ||
          json['success'] == true ||
          code == 0 ||
          code == 200 ||
          _isPlaylistReceiptId(json['listid'])) {
        confirmed = true;
      }
    }
    if (malformed || !confirmed) throw PlaylistWriteUnconfirmed();
    return asMap(result);
  }

  Future<void> removeFromPlaylist(String listId, Song song) async {
    await removeSongsFromPlaylist(listId, [song]);
  }

  Future<void> removeSongsFromPlaylist(String listId, List<Song> songs) async {
    if (songs.isEmpty) return;
    if (songs.any((song) => song.id.trim().isEmpty)) {
      throw ApiException('缺少歌单曲目标识，请刷新歌单');
    }
    final fileIds = songs.map((song) => song.id).join(',');
    await _writePlaylist(
      '/playlist/tracks/del',
      nullableStatus: true,
      query: {'listid': listId, 'fileids': fileIds},
    );
  }

  Map<String, Object?> _songAddPayload(Song song) {
    return {
      'name': song.title,
      'hash': song.hash,
      'albumId': song.albumId,
      'mixSongId': song.albumAudioId ?? song.id,
    };
  }

  bool _isSuccess(Map<String, dynamic> json) {
    return asInt(json['status']) == 1;
  }

  bool _requiresUserSelection(Map<String, dynamic> json) {
    final requiresUserSelection = json['requiresUserSelection'];
    if (requiresUserSelection is bool) {
      return requiresUserSelection;
    }
    final errorCode = asInt(json['errorCode'] ?? json['error_code']);
    final accounts = asList(json['accounts']);
    return errorCode == 34175 && accounts.isNotEmpty;
  }

  String _failureSuffix(Map<String, dynamic> json, [int? rejectedCode]) {
    final message =
        asString(json['msg']) ??
        asString(json['message']) ??
        asString(json['errmsg']) ??
        asString(json['error']) ??
        asString(json['error_msg']);
    if (message != null) {
      return '：$message';
    }

    final errorCode =
        rejectedCode?.toString() ??
        asString(json['error_code']) ??
        asString(json['errcode']) ??
        asString(json['code']);
    if (errorCode != null) {
      return '（错误码：$errorCode）';
    }

    return '';
  }

  Future<List<SearchHotCategory>> searchHotKeywords() async {
    final raw = await _client.get('/search/hot');
    final json = asMap(raw);
    // `ApiClient` 已解包 data，热词列表可能直接是数组
    final items = raw is List
        ? raw
        : asList(json['list'] ?? json['data'] ?? json['hot']);
    return items
        .whereType<Map<String, dynamic>>()
        .map(SearchHotCategory.fromJson)
        .toList();
  }

  /// 搜索联想词。
  ///
  /// 响应原始结构是按分组组织的：`data[0].RecordDatas[].HintInfo`，
  /// 但 [ApiClient] 已经把 `data` 解包，所以这里拿到的是分组数组本身；
  /// 仍需兼容未解包的 `{data: [...]}` 与更早的平铺 `music` 结构。
  ///
  /// 后面的 MV、专辑分组会带「歌手 - 专辑」这类内容，混进搜索框会很吵，
  /// 因此只取主分组，主分组为空时才退回其它分组兜底。
  Future<List<String>> searchSuggest(String keywords) async {
    final raw = await _client.get('/search/suggest', {'keywords': keywords});

    final List groups;
    if (raw is List) {
      groups = raw;
    } else {
      final json = asMap(raw);
      if (json['data'] is List) {
        // 未解包的情况
        groups = asList(json['data']);
      } else {
        // 兼容更早的平铺结构
        return asList(json['music'])
            .whereType<Map<String, dynamic>>()
            .map((item) => asString(item['keyword']) ?? '')
            .where((k) => k.isNotEmpty)
            .toList();
      }
    }
    if (groups.isEmpty) return const [];

    List<String> readGroup(Object? group) => asList(asMap(group)['RecordDatas'])
        .whereType<Map>()
        .map((item) => asString(asMap(item)['HintInfo']) ?? '')
        .where((hint) => hint.isNotEmpty)
        .toList();

    final primary = readGroup(groups.first);
    final source = primary.isNotEmpty
        ? primary
        : groups.skip(1).expand(readGroup).toList();

    final result = <String>[];
    final seen = <String>{};
    for (final hint in source) {
      // 同一关键词重复出现时只保留一次
      if (seen.add(hint)) result.add(hint);
    }
    return result;
  }

  // 搜索、发现类接口可能用 HTTP 200 返回失败对象。核对响应外层与解包后的
  // 数据层状态，避免把拒绝或错误页当成正常结果。
  void _throwIfFailed(Object? response, String message) {
    final data = unwrapData(response);
    for (final value in {response, data}) {
      if (value is! Map) continue;
      final status = asInt(value['status']);
      final code = asInt(value['code']);
      final error = asInt(
        value['error_code'] ?? value['errorCode'] ?? value['errcode'],
      );
      if (status == 0 ||
          (status ?? 0) >= 400 ||
          (code ?? 0) >= 300 ||
          (error ?? 0) != 0 ||
          value['success'] == false) {
        throw ApiException(message);
      }
    }
  }

  /// 取出数组响应；失败标志或结构异常都抛出，不能当成零结果。
  List<dynamic> _requireList(Object? response, String failMessage) {
    _throwIfFailed(response, failMessage);
    final data = unwrapData(response);
    if (data is List) return data;
    final json = asMap(data);
    for (final key in const ['list', 'info', 'items']) {
      final value = json[key];
      if (value is List) return value;
    }
    throw const FormatException('缺少结果列表');
  }

  // 两个音源都可能用 HTTP 200 返回失败。先核对响应状态，再读取列表，
  // 避免将拒绝、错误页或缺失字段当成正常的零命中。
  List<dynamic> _searchItems(Object? response, String type) {
    final data = unwrapData(response);
    final nested = asMap(data)['result'];
    final result = nested is Map ? nested : data;
    for (final value in {response, data, result}) {
      if (value is! Map) continue;
      final status = asInt(value['status']);
      final code = asInt(value['code']);
      if (status == 0 ||
          (status ?? 0) >= 400 ||
          (code ?? 0) >= 300 ||
          _errorCodeKeys.any(
            (key) => value[key] != null && asInt(value[key]) != 0,
          ) ||
          value['success'] == false) {
        throw ApiException('搜索服务暂时不可用');
      }
    }
    if (result is List) return result;
    final json = asMap(result);
    final items = json['${type}s'] ?? json[type] ?? json['lists'];
    if (items is List) return items;
    if (asInt(json['${type}Count'] ?? json['total']) == 0) return const [];
    throw const FormatException('缺少搜索结果列表');
  }

  Future<List<Song>> searchSongs(
    String keywords, {
    int page = 1,
    int pageSize = 30,
  }) async {
    final raw = await _client.getEnvelope('/search', {
      'keywords': keywords,
      'page': page,
      'pagesize': pageSize,
      'type': 'song',
    });
    final items = _searchItems(raw, 'song');
    final songs = items
        .whereType<Map<String, dynamic>>()
        .map(Song.fromSearch)
        .where((song) => song.hash.isNotEmpty)
        .toList();
    if (items.isNotEmpty && songs.isEmpty) {
      throw const FormatException('无法解析酷狗歌曲列表');
    }
    return songs;
  }

  /// 搜索专辑（酷狗）。
  ///
  /// 与 [searchSongs] 共用 `/search` 接口，`type=album` 返回专辑列表。
  Future<List<ArtistAlbum>> searchAlbums(
    String keywords, {
    int page = 1,
    int pageSize = 30,
  }) async {
    final raw = await _client.getEnvelope('/search', {
      'keywords': keywords,
      'page': page,
      'pagesize': pageSize,
      'type': 'album',
    });
    final items = _searchItems(raw, 'album');
    final albums = items
        .whereType<Map<String, dynamic>>()
        .map(ArtistAlbum.fromJson)
        .where((album) => album.id.isNotEmpty)
        .toList();
    if (items.isNotEmpty && albums.isEmpty) {
      throw const FormatException('无法解析酷狗专辑列表');
    }
    return albums;
  }

  /// 搜索歌手（酷狗 `/search/author`）。
  ///
  /// 响应直接是数组；失败对象由 [_requireList] 抛出，避免把服务异常显示成
  /// 「没有找到相关歌手」。
  Future<List<SearchArtistItem>> searchArtists(
    String keywords, {
    int page = 1,
  }) => searchAuthors(keywords, page: page);

  /// 搜索歌手（`GET /search/author`），返回含 `Heat` 等信息的 `SearchArtistItem` 列表。
  Future<List<SearchArtistItem>> searchAuthors(
    String keywords, {
    int page = 1,
  }) async {
    final raw = await _client.getEnvelope('/search/author', {
      'keywords': keywords,
      'page': page,
    });
    return _requireList(raw, '搜索服务暂时不可用')
        .whereType<Map>()
        .map((item) => SearchArtistItem.fromJson(asMap(item)))
        .where((artist) => artist.id.isNotEmpty && artist.name.isNotEmpty)
        .toList();
  }

  /// 搜索歌单（酷狗 `/search/special`）。
  Future<List<PlaylistSummary>> searchPlaylists(
    String keywords, {
    int page = 1,
  }) async {
    final raw = await _client.getEnvelope('/search/special', {
      'keywords': keywords,
      'page': page,
    });
    return _requireList(raw, '搜索服务暂时不可用')
        .whereType<Map>()
        .map((item) => PlaylistSummary.fromSearchSpecial(asMap(item)))
        .where((playlist) => playlist.id.isNotEmpty)
        .toList();
  }

  /// 解析网易云歌曲的播放/下载地址（免登录，只覆盖免费全曲）。
  ///
  /// 走独立 wyy 服务器（NeteaseCloudMusicApi 风格）的 `/song/url`：
  /// - 免费全曲返回完整 mp3/flac 直链（匿名解析约 128kbps）；
  /// - VIP/版权曲返回 null 或 30~45 秒试听片段（`freeTrialInfo.end`
  ///   明显小于时长），此时返回 null，调用方按不可播处理，
  ///   不回落到旧的 163 外链（外链对这类曲同样只有试听/404，
  ///   这正是 issue #150「不能听/只有试听」的根因）。
  ///
  /// [quality] 仅影响请求码率 hint：匿名解析通常固定 128k，
  /// 请求 320k/flac 会在返回不符时自动按实际值回填。
  Future<PlayUrl?> neteaseSongUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
  }) async {
    final result = await neteaseSongUrlDetailed(song, quality: quality);
    return result.playUrl;
  }

  /// 解析网易云地址并给出失败分类（VIP/无版权/网络/响应异常）。
  ///
  /// 相比 [neteaseSongUrl] 的 null，调用方据此给出准确提示，不再把网络
  /// 故障、代理异常、无版权都统一报成「VIP/版权曲目」。
  Future<NeteaseSongUrlResult> neteaseSongUrlDetailed(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
  }) async {
    final songId = song.id.isNotEmpty && !song.id.startsWith('ne_')
        ? song.id
        : (song.hash.startsWith('ne_') ? song.hash.substring(3) : song.id);
    if (songId.isEmpty) {
      return const NeteaseSongUrlResult.failure(
        NeteaseUrlFailure.invalidResponse,
      );
    }

    final br = switch (quality) {
      AudioQuality.lossless => 999000,
      AudioQuality.high => 320000,
      AudioQuality.standard => 128000,
    };

    final dynamic raw;
    try {
      final uri = AppConfig.neteaseApi.replace(
        queryParameters: {'id': songId, 'br': '$br'},
        path: '/song/url',
      );
      // getRawEnvelope 保留 {code,data} 外层结构（才能读到失败码），
      // 且不写 ApiClient 的 session 状态：外部代理响应不会污染酷狗登录态。
      raw = await _client.getRawEnvelope(uri);
    } catch (_) {
      return const NeteaseSongUrlResult.failure(NeteaseUrlFailure.network);
    }

    final root = raw is Map ? asMap(raw) : const <String, dynamic>{};
    final code = asInt(root['code'] ?? root['status']);
    if (code != null && code != 200) {
      debugPrint('[KA Music][netease] song/url code=$code');
      return NeteaseSongUrlResult.failure(
        code == 404 || code == -404
            ? NeteaseUrlFailure.unavailable
            : NeteaseUrlFailure.network,
      );
    }
    // 区分「服务明确返回不可用」与「响应结构异常」：
    // data 缺失/空数组 = 服务说没有；data 不是数组、条目不是对象 = 结构异常。
    final dataRaw = raw is Map ? root['data'] : raw;
    if (dataRaw == null) {
      return const NeteaseSongUrlResult.failure(NeteaseUrlFailure.unavailable);
    }
    if (dataRaw is! List) {
      debugPrint(
        '[KA Music][netease] malformed data type: ${dataRaw.runtimeType}',
      );
      return const NeteaseSongUrlResult.failure(
        NeteaseUrlFailure.invalidResponse,
      );
    }
    if (dataRaw.isEmpty) {
      return const NeteaseSongUrlResult.failure(NeteaseUrlFailure.unavailable);
    }
    if (dataRaw.first is! Map) {
      debugPrint('[KA Music][netease] malformed item type');
      return const NeteaseSongUrlResult.failure(
        NeteaseUrlFailure.invalidResponse,
      );
    }

    final item = asMap(dataRaw.first);
    // 成功条目必须能确认「响应对应哪首歌」：缺 ID、非数字、非正数或与
    // 请求不一致，即使地址在白名单内也不能播放（防止代理错位/脏响应）。
    final rawId = item['id'];
    final itemId = asInt(rawId);
    if (rawId == null || itemId == null || itemId <= 0) {
      debugPrint('[KA Music][netease] missing/invalid id: $rawId');
      return const NeteaseSongUrlResult.failure(
        NeteaseUrlFailure.invalidResponse,
      );
    }
    if (itemId.toString() != songId) {
      debugPrint('[KA Music][netease] id mismatch $itemId != $songId');
      return const NeteaseSongUrlResult.failure(
        NeteaseUrlFailure.invalidResponse,
      );
    }
    final itemCode = asInt(item['code'] ?? item['status']);
    if (itemCode != null && itemCode != 200) {
      return const NeteaseSongUrlResult.failure(NeteaseUrlFailure.unavailable);
    }

    final rawUrl = asString(item['url']) ?? '';
    if (rawUrl.isEmpty) {
      return const NeteaseSongUrlResult.failure(NeteaseUrlFailure.unavailable);
    }
    final url = _trustedNeteaseUrl(rawUrl);
    if (url == null) {
      debugPrint('[KA Music][netease] reject untrusted url: $rawUrl');
      return const NeteaseSongUrlResult.failure(
        NeteaseUrlFailure.invalidResponse,
      );
    }
    if (_isNeteaseTrial(item)) {
      return const NeteaseSongUrlResult.failure(NeteaseUrlFailure.vipOrTrial);
    }

    return NeteaseSongUrlResult.success(
      PlayUrl(
        url: url,
        hash: song.hash,
        actualBr: asInt(item['br']),
        actualFormat: asString(item['type']),
      ),
    );
  }

  /// 网易云音频 CDN 允许的域名后缀。
  ///
  /// 只接受自家 CDN；被代理注入的任意外部地址、明文非白名单地址一律拒绝，
  /// 避免把播放器/下载器/缓存指向不可信主机。
  static const _neteaseTrustedHostSuffixes = [
    '.music.126.net',
    '.music.127.net',
    '.126.net',
    '.127.net',
  ];

  /// 校验并规范化网易云音频地址：白名单域名 + HTTPS。
  ///
  /// 网易云 CDN 常返回 http 直链，这里统一升级为 https（同一 CDN 支持）；
  /// 非白名单域名或非 http(s) 协协议返回 null。
  String? _trustedNeteaseUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return null;
    final host = uri.host.toLowerCase();
    final trusted = _neteaseTrustedHostSuffixes.any(
      (suffix) => host == suffix.substring(1) || host.endsWith(suffix),
    );
    if (!trusted) return null;
    return switch (uri.scheme) {
      'https' => uri.toString(),
      'http' => uri.replace(scheme: 'https').toString(),
      _ => null,
    };
  }

  /// 试听片段判定：`freeTrialInfo` 的任一区间字段（start / end /
  /// fragmentType）有效即视为不完整片段。
  ///
  /// 旧实现只看 `end <= 120`，会漏掉 `start > 0`、只带 fragmentType、
  /// 或 end 超过 120 秒的片段。空对象/全零视为完整曲目。
  bool _isNeteaseTrial(Map<String, dynamic> item) {
    final trial = asMap(item['freeTrialInfo']);
    if (trial.isEmpty) return false;
    final start = asInt(trial['start']);
    final end = asInt(trial['end']);
    final fragmentType = asInt(trial['fragmentType']);
    if (fragmentType != null && fragmentType != 0) return true;
    if (start != null && start > 0) return true;
    if (end != null && end > 0) return true;
    return false;
  }

  /// 搜索网易云歌曲。
  ///
  /// 使用独立的网易云 API（`wyy.music.api.hoilai.cn`）：
  /// 1. 调用 `/search?keywords=xxx` 获取歌曲 ID 列表
  /// 2. 调用 `/song/detail?ids=id1,id2,...` 获取歌曲详情（名称、歌手、专辑、封面）
  Future<List<Song>> searchNetEaseSongs(
    String keywords, {
    int limit = 30,
    int offset = 0,
  }) async {
    final baseUri = AppConfig.neteaseApi;

    // 1. 搜索获取歌曲 ID
    final searchUri = baseUri.replace(
      path: '/search',
      queryParameters: {
        'keywords': keywords,
        'limit': '$limit',
        'offset': '$offset',
        'type': '1',
      },
    );
    final searchResponse = await _client.getRawEnvelope(searchUri);
    final matches = _searchItems(searchResponse, 'song');
    if (matches.isEmpty) return const [];
    final ids = matches
        .whereType<Map>()
        .map((item) => asInt(asMap(item)['id']))
        .whereType<int>()
        .where((id) => id > 0)
        .toList();
    if (ids.isEmpty) throw const FormatException('缺少网易云歌曲 ID');

    // 2. 批量获取歌曲详情
    final detailUri = baseUri.replace(
      path: '/song/detail',
      queryParameters: {'ids': ids.join(',')},
    );
    final detailResponse = await _client.getRawEnvelope(detailUri);
    final details = _searchItems(
      detailResponse,
      'song',
    ).whereType<Map<String, dynamic>>().map(NetEaseSong.fromJson);
    // 按搜索首次命中的顺序占位，每个请求 ID 只采用第一条匹配详情。
    final songsById = <int, Song?>{for (final id in ids) id: null};
    for (final detail in details) {
      if (songsById.containsKey(detail.id)) {
        songsById[detail.id] ??= detail.toSong();
      }
    }
    final songs = songsById.values.whereType<Song>().toList();
    if (songs.isEmpty) throw const FormatException('缺少网易云歌曲详情');
    return songs;
  }

  Future<List<LyricLine>> lyrics(Song song) async {
    _debugLyricLog(
      'request song="${song.title}" artist="${song.artist}" hash="${song.hash}" albumAudioId="${song.albumAudioId}" source="${song.source}"',
    );
    if (song.source == SongSource.netease || song.hash.startsWith('ne_')) {
      final neteaseLyrics = await _netEaseLyrics(song);
      if (neteaseLyrics.isNotEmpty) {
        return neteaseLyrics;
      }
    }

    final candidate = await _searchLyricCandidate(song);
    _debugLyricLogObject('selected candidate', candidate);
    if (candidate == null) {
      _debugLyricLog('no lyric candidate found');
      return const [];
    }

    final krcLyrics = await _lyricByFormat(candidate, 'krc');
    if (krcLyrics.isNotEmpty) {
      return krcLyrics;
    }

    return _lyricByFormat(candidate, 'lrc');
  }

  Future<List<LyricLine>> _netEaseLyrics(Song song) async {
    final neteaseId = song.id.isNotEmpty && !song.id.startsWith('ne_')
        ? song.id
        : song.hash.replaceFirst('ne_', '');
    if (neteaseId.isEmpty) return const [];
    try {
      final uri = AppConfig.neteaseApi.replace(
        path: '/lyric',
        queryParameters: {'id': neteaseId},
      );
      final raw = await _client.getRaw(uri);
      final json = asMap(raw);
      final lrc = asString(asMap(json['lrc'])['lyric']);
      final tlyric = asString(asMap(json['tlyric'])['lyric']);
      final romalrc = asString(asMap(json['romalrc'])['lyric']);
      return parseNetEaseLyrics(lrc: lrc, tlyric: tlyric, romalrc: romalrc);
    } catch (_) {
      return const [];
    }
  }

  Future<Map<String, dynamic>?> _searchLyricCandidate(Song song) async {
    if (song.hash.isNotEmpty && !song.hash.startsWith('ne_')) {
      final query = <String, Object?>{
        'hash': song.hash,
        if (song.albumAudioId != null && song.albumAudioId!.isNotEmpty)
          'album_audio_id': song.albumAudioId,
      };
      _debugLyricLogObject('search query', query);
      final searchJson = await _client.get('/search/lyric', query);
      _debugLyricLogObject('search response', searchJson);

      final candidate = _findLyricCandidate(searchJson);
      if (candidate != null) {
        _debugLyricLog('search found candidate by hash');
        return candidate;
      }
    }

    final keywords = '${song.artist} ${song.title}'.trim();
    if (keywords.isNotEmpty && song.title != '未知歌曲') {
      // 最后一次搜索失败交给调用方处理，避免被播放器当作有效空歌词缓存。
      final searchJson = await _client.get('/search/lyric', {
        'keywords': keywords,
      });
      return _findLyricCandidate(searchJson);
    }
    return null;
  }

  Future<List<LyricLine>> _lyricByFormat(
    Map<String, dynamic> candidate,
    String format,
  ) async {
    final id =
        asString(candidate['id']) ??
        asString(candidate['lyrics_id']) ??
        asString(candidate['lyric_id']) ??
        asString(candidate['lyricid']);
    final accessKey =
        asString(candidate['accesskey']) ??
        asString(candidate['access_key']) ??
        asString(candidate['accessKey']);
    if (id == null || accessKey == null) {
      return const [];
    }

    final result = asMap(
      await _client.get('/lyric', {
        'id': id,
        'accesskey': accessKey,
        'fmt': format,
        'decode': true,
      }),
    );
    _debugLyricLogObject('$format lyric response keys', result.keys.toList());

    final candidates = [
      asString(result['decodedContent']),
      asString(result['rawContent']),
      asString(result['content']),
    ].whereType<String>().toList();
    _debugLyricLog('$format content candidate count=${candidates.length}');

    candidates.sort(
      (a, b) => _lyricContentScore(b).compareTo(_lyricContentScore(a)),
    );
    for (var index = 0; index < candidates.length; index++) {
      final content = candidates[index];
      _debugLyricContent(
        '$format content[$index] score=${_lyricContentScore(content)} length=${content.length}',
        content,
      );
      final lines = parseLyrics(content);
      _debugLyricLog('$format content[$index] parsed lines=${lines.length}');
      if (lines.isNotEmpty) {
        return lines;
      }
    }
    _debugLyricLog('$format lyric parsed no lines');
    return const [];
  }

  Map<String, dynamic>? _findLyricCandidate(Object? value) {
    final root = asMap(value);
    final direct = _asLyricCandidate(root);
    if (direct != null) {
      return direct;
    }

    final candidates = [
      root['candidates'],
      root['candidate'],
      root['list'],
      root['lyrics'],
      root['items'],
      root['info'],
      root['data'],
    ];

    for (final candidate in candidates) {
      if (candidate is List && candidate.isNotEmpty) {
        for (final item in candidate) {
          final found = _findLyricCandidate(item);
          if (found != null) {
            return found;
          }
        }
      }
      if (candidate is Map) {
        final found = _findLyricCandidate(candidate);
        if (found != null) {
          return found;
        }
      }
    }

    return null;
  }

  Map<String, dynamic>? _asLyricCandidate(Map<String, dynamic> value) {
    final hasId =
        asString(value['id']) != null ||
        asString(value['lyrics_id']) != null ||
        asString(value['lyric_id']) != null ||
        asString(value['lyricid']) != null;
    final hasAccessKey =
        asString(value['accesskey']) != null ||
        asString(value['access_key']) != null ||
        asString(value['accessKey']) != null;
    return hasId && hasAccessKey ? value : null;
  }
}

List<PlaylistSummary> _orderUserPlaylistsForDisplay(
  List<PlaylistSummary> playlists,
) {
  if (playlists.length <= 2) {
    return playlists;
  }
  return [...playlists.take(2), ...playlists.skip(2).toList().reversed];
}

String _normalizeLyricContent(String content) {
  return content
      .replaceFirst('\uFEFF', '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll(r'\r\n', '\n')
      .replaceAll(r'\n', '\n');
}

List<LyricLine> parseLyrics(String? content) {
  if (content == null || content.trim().isEmpty) {
    return const [];
  }

  final normalized = _normalizeLyricContent(content);
  final variants = _parseLyricVariants(originalContent: normalized);
  final krcLines = _parseKrc(normalized, variants: variants);
  final parsed = krcLines.isNotEmpty
      ? krcLines
      : _mergeSameTimeTranslation(_parseLrc(normalized));
  if (parsed.isEmpty) {
    return const [];
  }

  return _mergeLyricVariants(parsed, variants);
}

List<LyricLine> parseNetEaseLyrics({
  String? lrc,
  String? tlyric,
  String? romalrc,
}) {
  if (lrc == null || lrc.trim().isEmpty) {
    return const [];
  }
  final mainLines = _mergeSameTimeTranslation(
    _parseLrc(_normalizeLyricContent(lrc)),
  );
  if (mainLines.isEmpty) {
    return const [];
  }

  final transByTime = <int, String>{};
  if (tlyric != null && tlyric.trim().isNotEmpty) {
    for (final line in _parseLrc(_normalizeLyricContent(tlyric))) {
      final text = line.text.trim();
      if (text.isNotEmpty) {
        transByTime[line.time.inMilliseconds] = text;
      }
    }
  }

  final romaByTime = <int, String>{};
  if (romalrc != null && romalrc.trim().isNotEmpty) {
    for (final line in _parseLrc(_normalizeLyricContent(romalrc))) {
      final text = line.text.trim();
      if (text.isNotEmpty) {
        romaByTime[line.time.inMilliseconds] = text;
      }
    }
  }

  if (transByTime.isEmpty && romaByTime.isEmpty) {
    return mainLines;
  }

  return _mergeLyricVariants(
    mainLines,
    _ParsedLyricVariants(
      translation: _TimedLyricVariant(byTime: transByTime),
      romanization: _TimedLyricVariant(byTime: romaByTime),
    ),
  );
}

/// 合并同一时间戳的相邻歌词行。
///
/// LRC 歌词常见的“原文 + 翻译”写法是两行共用同一个时间戳，
/// 不合并的话翻译会被当成独立的歌词行（有自己独立的卡拉OK进度），
/// 导致原文瞬间被跳过、翻译进度对不上。这里把第二行并入第一行的
/// [LyricLine.translation]，与 KRC language 标签的处理保持一致。
List<LyricLine> _mergeSameTimeTranslation(List<LyricLine> lines) {
  if (lines.length < 2) {
    return lines;
  }
  final merged = <LyricLine>[];
  for (final line in lines) {
    final last = merged.isNotEmpty ? merged.last : null;
    if (last != null &&
        last.translation == null &&
        last.romanization == null &&
        line.time == last.time &&
        !_sameLyricText(last.text, line.text)) {
      merged[merged.length - 1] = last.copyWith(translation: line.text);
      continue;
    }
    merged.add(line);
  }
  return merged;
}

List<LyricLine> _parseKrc(
  String content, {
  _ParsedLyricVariants variants = const _ParsedLyricVariants(),
}) {
  final lines = <LyricLine>[];
  final offset = _extractOffset(content);
  final lineExpression = RegExp(r'^\[\s*(-?\d+)\s*,\s*(-?\d+)\s*\](.*)$');
  final wordExpression = RegExp(r'<\s*(-?\d+)\s*,\s*(-?\d+)\s*,\s*(-?\d+)\s*>');

  final rawMatchedLines = <RegExpMatch>[];
  for (final rawLine in content.split('\n')) {
    final match = lineExpression.firstMatch(rawLine.trim());
    if (match != null) {
      rawMatchedLines.add(match);
    }
  }

  final totalRawLines = rawMatchedLines.length;
  final transByIndex = variants.translation.byIndex;
  final romaByIndex = variants.romanization.byIndex;
  final hasDirectTransIndex = transByIndex.length == totalRawLines;
  final hasDirectRomaIndex = romaByIndex.length == totalRawLines;

  for (var rawIndex = 0; rawIndex < totalRawLines; rawIndex++) {
    final match = rawMatchedLines[rawIndex];
    final start = int.tryParse(match.group(1) ?? '');
    final duration = int.tryParse(match.group(2) ?? '');
    if (start == null || duration == null) {
      continue;
    }

    final lineBody = match.group(3) ?? '';
    final words = <LyricWord>[];
    final matches = wordExpression.allMatches(lineBody).toList();
    for (var index = 0; index < matches.length; index++) {
      final wordMatch = matches[index];
      final wordStart = int.tryParse(wordMatch.group(1) ?? '') ?? 0;
      final wordDuration = int.tryParse(wordMatch.group(2) ?? '') ?? 0;
      final wordEnd = index + 1 < matches.length
          ? matches[index + 1].start
          : lineBody.length;
      final wordText = lineBody.substring(wordMatch.end, wordEnd);
      if (wordText.isEmpty) {
        continue;
      }
      words.add(
        LyricWord(
          time: Duration(
            milliseconds: (start + wordStart + offset)
                .clamp(0, 1 << 31)
                .toInt(),
          ),
          duration: Duration(
            milliseconds: wordDuration.clamp(0, 1 << 31).toInt(),
          ),
          text: wordText,
        ),
      );
    }

    final displayWords = _trimLyricWords(words);
    final text = displayWords.isEmpty
        ? lineBody.replaceAll(wordExpression, '').trim()
        : displayWords.map((word) => word.text).join();
    if (text.isEmpty) {
      continue;
    }

    String? directTranslation;
    if (hasDirectTransIndex) {
      final candidate = transByIndex[rawIndex].trim();
      if (candidate.isNotEmpty && !_sameLyricText(text, candidate)) {
        directTranslation = candidate;
      }
    }

    String? directRomanization;
    if (hasDirectRomaIndex) {
      final candidate = romaByIndex[rawIndex].trim();
      if (candidate.isNotEmpty && !_sameLyricText(text, candidate)) {
        directRomanization = candidate;
      }
    }

    lines.add(
      LyricLine(
        time: Duration(
          milliseconds: (start + offset).clamp(0, 1 << 31).toInt(),
        ),
        duration: Duration(milliseconds: duration.clamp(0, 1 << 31).toInt()),
        text: text,
        words: displayWords,
        translation: directTranslation,
        romanization: directRomanization,
      ),
    );
  }

  lines.sort((a, b) => a.time.compareTo(b.time));
  return lines;
}

List<LyricWord> _trimLyricWords(List<LyricWord> words) {
  final result = words
      .map(
        (word) => LyricWord(
          time: word.time,
          duration: word.duration,
          text: word.text,
        ),
      )
      .toList();
  while (result.isNotEmpty && result.first.text.trim().isEmpty) {
    result.removeAt(0);
  }
  while (result.isNotEmpty && result.last.text.trim().isEmpty) {
    result.removeLast();
  }
  if (result.isEmpty) {
    return result;
  }
  result[0] = LyricWord(
    time: result[0].time,
    duration: result[0].duration,
    text: result[0].text.trimLeft(),
  );
  final lastIndex = result.length - 1;
  result[lastIndex] = LyricWord(
    time: result[lastIndex].time,
    duration: result[lastIndex].duration,
    text: result[lastIndex].text.trimRight(),
  );
  return result.where((word) => word.text.isNotEmpty).toList();
}

List<LyricLine> _parseLrc(String content) {
  final lines = <LyricLine>[];
  final offset = _extractOffset(content);
  final expression = RegExp(r'\[(\d{1,2}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
  for (final rawLine in content.split('\n')) {
    final matches = expression.allMatches(rawLine).toList();
    if (matches.isEmpty) {
      continue;
    }
    final text = rawLine.replaceAll(expression, '').trim();
    if (text.isEmpty) {
      continue;
    }
    for (final match in matches) {
      final minutes = int.tryParse(match.group(1) ?? '0') ?? 0;
      final seconds = int.tryParse(match.group(2) ?? '0') ?? 0;
      final fraction = match.group(3) ?? '0';
      final milliseconds = fraction.length == 3
          ? int.parse(fraction)
          : int.parse(fraction.padRight(3, '0'));
      lines.add(
        LyricLine(
          time: Duration(
            milliseconds:
                (Duration(
                          minutes: minutes,
                          seconds: seconds,
                          milliseconds: milliseconds,
                        ).inMilliseconds +
                        offset)
                    .clamp(0, 1 << 31)
                    .toInt(),
          ),
          text: text,
        ),
      );
    }
  }

  // 同一时间戳下原文在先、译文在后，合并前必须保留文件顺序。
  mergeSort(lines, compare: (a, b) => a.time.compareTo(b.time));
  return lines;
}

int _extractOffset(String content) {
  final match = RegExp(
    r'^\[offset:([+-]?\d+)\]',
    multiLine: true,
  ).firstMatch(content);
  return int.tryParse(match?.group(1) ?? '') ?? 0;
}

int _lyricContentScore(String content) {
  var score = 0;
  if (RegExp(
    r'^\[\s*-?\d+\s*,\s*-?\d+\s*\].*<',
    multiLine: true,
  ).hasMatch(content)) {
    score += 100;
  }
  if (RegExp(
    r'^\[\s*-?\d+\s*,\s*-?\d+\s*\]',
    multiLine: true,
  ).hasMatch(content)) {
    score += 60;
  }
  if (RegExp(r'\[\d{1,2}:\d{1,2}').hasMatch(content)) {
    score += 40;
  }
  if (content.contains('[language:')) {
    score += 10;
  }
  return score;
}

_ParsedLyricVariants _parseLyricVariants({required String originalContent}) {
  // decodedTranslation 是纯文本，没有行号/时间戳信息，无法与主歌词逐行对应。
  // 翻译/音译只从 decodedContent 中的 [language:...] 标签解析，
  // 其 lyricContent 下标与主歌词行序严格一致。
  final krcVariants = _parseKrcLanguageVariants(originalContent);
  return _ParsedLyricVariants(
    translation: krcVariants.translation,
    romanization: krcVariants.romanization,
  );
}

_ParsedLyricVariants _parseKrcLanguageVariants(String content) {
  final match = RegExp(
    r'^\[language:([A-Za-z0-9+/\-_]+=*)\]',
    multiLine: true,
  ).firstMatch(content);
  final encoded = match?.group(1);
  if (encoded == null || encoded.isEmpty) {
    return const _ParsedLyricVariants();
  }

  try {
    // [language:...] 标签中的 Base64 可能使用 URL-safe 变体，需要转换
    var normalized = encoded.replaceAll('-', '+').replaceAll('_', '/');
    final mod4 = normalized.length % 4;
    if (mod4 > 0) {
      normalized += '=' * (4 - mod4);
    }
    final decoded = utf8.decode(base64.decode(normalized));
    _debugLyricContent('language tag decoded', decoded);
    final json = jsonDecode(decoded);
    final translationByTime = <int, String>{};
    final translationByIndex = <String>[];
    final romanizationByTime = <int, String>{};
    final romanizationByIndex = <String>[];
    _collectKrcLanguageRows(
      json,
      translationByTime: translationByTime,
      translationByIndex: translationByIndex,
      romanizationByTime: romanizationByTime,
      romanizationByIndex: romanizationByIndex,
    );
    _debugLyricLog(
      'language: transByIndex=${translationByIndex.length} transByTime=${translationByTime.length} romanByIndex=${romanizationByIndex.length} romanByTime=${romanizationByTime.length}',
    );
    for (var i = 0; i < translationByIndex.length; i++) {
      final t = translationByIndex[i];
      if (t.isNotEmpty) {
        _debugLyricLog('language trans[$i]: "$t"');
      }
    }
    return _ParsedLyricVariants(
      translation: _TimedLyricVariant(
        byTime: translationByTime,
        byIndex: translationByIndex,
      ),
      romanization: _TimedLyricVariant(
        byTime: romanizationByTime,
        byIndex: romanizationByIndex,
      ),
    );
  } catch (_) {
    return const _ParsedLyricVariants();
  }
}

void _collectKrcLanguageRows(
  Object? value, {
  required Map<int, String> translationByTime,
  required List<String> translationByIndex,
  required Map<int, String> romanizationByTime,
  required List<String> romanizationByIndex,
}) {
  if (value is List) {
    for (final item in value) {
      _collectKrcLanguageRows(
        item,
        translationByTime: translationByTime,
        translationByIndex: translationByIndex,
        romanizationByTime: romanizationByTime,
        romanizationByIndex: romanizationByIndex,
      );
    }
    return;
  }
  if (value is! Map) {
    return;
  }

  final map = asMap(value);
  final sectionType = asInt(map['type']);
  final lyricContent = map['lyricContent'];
  if (lyricContent is List) {
    for (final row in lyricContent) {
      final parsedRow = _parseKrcLanguageRow(row, sectionType);
      if (parsedRow == null) {
        continue;
      }

      final byTime = sectionType == 0 ? romanizationByTime : translationByTime;
      final byIndex = sectionType == 0
          ? romanizationByIndex
          : translationByIndex;

      if (parsedRow.time != null) {
        byTime[parsedRow.time!] = parsedRow.text;
      } else {
        byIndex.add(parsedRow.text);
      }
    }
  }

  for (final child in map.values) {
    if (child is List || child is Map) {
      _collectKrcLanguageRows(
        child,
        translationByTime: translationByTime,
        translationByIndex: translationByIndex,
        romanizationByTime: romanizationByTime,
        romanizationByIndex: romanizationByIndex,
      );
    }
  }
}

({int? time, String text})? _parseKrcLanguageRow(
  Object? row,
  int? sectionType,
) {
  if (row is! List) {
    return null;
  }
  if (row.isEmpty) {
    return (time: null, text: '');
  }

  final time = row.length == 2 && row[0] is num
      ? (row[0] as num).toInt()
      : null;
  if (time != null) {
    final text = asString(row[1]) ?? '';
    return (time: time, text: text);
  }

  final rawParts = row
      .map((item) => item == null ? '' : item.toString())
      .toList();
  final text = sectionType == 0
      ? rawParts.join('').trim()
      : rawParts
            .map((part) => part.trim())
            .where((part) => part.isNotEmpty)
            .join(' ')
            .trim();
  return (time: null, text: text);
}

List<LyricLine> _mergeLyricVariants(
  List<LyricLine> lines,
  _ParsedLyricVariants variants,
) {
  if (variants.isEmpty) {
    return lines;
  }

  final indexedTranslations = _indexedLyricVariants(
    lines,
    variants.translation,
  );
  final indexedRomanizations = _indexedLyricVariants(
    lines,
    variants.romanization,
  );
  final merged = <LyricLine>[];
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    final byTime = variants.translation.byTime[line.time.inMilliseconds];
    final nearest = _nearestLyricVariant(
      line.time.inMilliseconds,
      variants.translation.byTime,
    );
    final indexed = indexedTranslations[index];
    final trans = line.translation ?? byTime ?? nearest ?? indexed;
    final roma =
        line.romanization ??
        variants.romanization.byTime[line.time.inMilliseconds] ??
        _nearestLyricVariant(
          line.time.inMilliseconds,
          variants.romanization.byTime,
        ) ??
        indexedRomanizations[index];
    merged.add(line.copyWith(translation: trans, romanization: roma));
    if (trans != null && trans.isNotEmpty) {
      _debugLyricLog(
        'merge[$index]: "${line.text}" → "$trans" (byTime=$byTime nearest=$nearest indexed=$indexed)',
      );
    }
  }
  return merged;
}

Map<int, String> _indexedLyricVariants(
  List<LyricLine> lines,
  _TimedLyricVariant variant,
) {
  if (variant.byIndex.isEmpty) {
    return const {};
  }

  final result = <int, String>{};

  // 计算偏移量：
  // 如果翻译数组开头有空条目（对应制作人员信息行），则直接按索引对应。
  // 如果没有空条目（翻译只包含实际歌词），则需要偏移。
  final leadingEmpty = variant.byIndex
      .takeWhile((t) => t.trim().isEmpty)
      .length;
  final offset = leadingEmpty > 0
      ? 0
      : (lines.length - variant.byIndex.length).clamp(0, lines.length);

  _debugLyricLog(
    'indexedVariants: lines=${lines.length} variants=${variant.byIndex.length} leadingEmpty=$leadingEmpty offset=$offset',
  );

  for (var i = 0; i < variant.byIndex.length; i++) {
    final lineIndex = i + offset;
    if (lineIndex >= lines.length) break;

    final text = variant.byIndex[i].trim();
    if (text.isEmpty || _sameLyricText(lines[lineIndex].text, text)) {
      continue;
    }
    result[lineIndex] = text;
    _debugLyricLog(
      'indexedVariants[$i→$lineIndex]: "${lines[lineIndex].text}" → "$text"',
    );
  }

  _debugLyricLog('indexedVariants: assigned=${result.length} entries');
  return result;
}

bool _sameLyricText(String a, String b) {
  return _compactLyricText(a) == _compactLyricText(b);
}

String _compactLyricText(String text) {
  final buffer = StringBuffer();
  for (final rune in text.toLowerCase().runes) {
    if (_isHanRune(rune) ||
        _isKanaRune(rune) ||
        _isHangulRune(rune) ||
        _isLatinRune(rune) ||
        (rune >= 0x30 && rune <= 0x39)) {
      buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

bool _isHanRune(int rune) {
  return (rune >= 0x3400 && rune <= 0x4dbf) ||
      (rune >= 0x4e00 && rune <= 0x9fff) ||
      (rune >= 0xf900 && rune <= 0xfaff);
}

bool _isKanaRune(int rune) {
  return (rune >= 0x3040 && rune <= 0x30ff) ||
      (rune >= 0x31f0 && rune <= 0x31ff);
}

bool _isHangulRune(int rune) {
  return (rune >= 0x1100 && rune <= 0x11ff) ||
      (rune >= 0x3130 && rune <= 0x318f) ||
      (rune >= 0xac00 && rune <= 0xd7af);
}

bool _isLatinRune(int rune) {
  return (rune >= 0x41 && rune <= 0x5a) || (rune >= 0x61 && rune <= 0x7a);
}

String? _nearestLyricVariant(int time, Map<int, String> variants) {
  var bestDistance = 1 << 31;
  String? bestText;
  for (final entry in variants.entries) {
    final distance = (entry.key - time).abs();
    if (distance < bestDistance && distance <= 250) {
      bestDistance = distance;
      bestText = entry.value;
    }
  }
  return bestText;
}

class _ParsedLyricVariants {
  const _ParsedLyricVariants({
    this.translation = const _TimedLyricVariant(),
    this.romanization = const _TimedLyricVariant(),
  });

  final _TimedLyricVariant translation;
  final _TimedLyricVariant romanization;

  bool get isEmpty => translation.isEmpty && romanization.isEmpty;
}

class _TimedLyricVariant {
  const _TimedLyricVariant({this.byTime = const {}, this.byIndex = const []});

  final Map<int, String> byTime;
  final List<String> byIndex;

  bool get isEmpty => byTime.isEmpty && byIndex.isEmpty;
}

void _debugLyricLog(String message) {
  if (!AppConfig.debugLyrics || !kDebugMode) {
    return;
  }
  debugPrint('[KA Music][lyrics] $message');
}

void _debugLyricLogObject(String label, Object? value) {
  if (!AppConfig.debugLyrics || !kDebugMode) {
    return;
  }
  final text = const JsonEncoder.withIndent('  ').convert(value);
  _debugLyricContent(label, text);
}

void _debugLyricContent(String label, String content) {
  if (!AppConfig.debugLyrics || !kDebugMode) {
    return;
  }
  debugPrint('[KA Music][lyrics] ==== $label ====');
  const chunkSize = 1800;
  for (var start = 0; start < content.length; start += chunkSize) {
    final end = (start + chunkSize).clamp(0, content.length);
    debugPrint(content.substring(start, end));
  }
  debugPrint('[KA Music][lyrics] ==== end $label ====');
}

void _debugPlaylistLogObject(String label, Object? value) {
  if (!kDebugMode) {
    return;
  }
  final text = const JsonEncoder.withIndent('  ').convert(value);
  debugPrint('[KA Music][playlists] ==== $label ====');
  const chunkSize = 1800;
  for (var start = 0; start < text.length; start += chunkSize) {
    final end = (start + chunkSize).clamp(0, text.length);
    debugPrint(text.substring(start, end));
  }
  debugPrint('[KA Music][playlists] ==== end $label ====');
}

void _debugArtistLogObject(String label, Object? value) {
  if (!kDebugMode) {
    return;
  }
  final text = const JsonEncoder.withIndent('  ').convert(value);
  debugPrint('[KA Music][artist] ==== $label ====');
  const chunkSize = 1800;
  for (var start = 0; start < text.length; start += chunkSize) {
    final end = (start + chunkSize).clamp(0, text.length);
    debugPrint(text.substring(start, end));
  }
  debugPrint('[KA Music][artist] ==== end $label ====');
}

/// 网易云地址解析的失败分类。
///
/// 让调用方能把「VIP/试听」「无版权」「网络/代理故障」「响应异常」
/// 分开提示，而不是统一报成「VIP/版权曲目」。
enum NeteaseUrlFailure {
  /// 成功。
  none,

  /// VIP / 版权曲：只解析到试听片段。
  vipOrTrial,

  /// 无版权、已下架或地区限制（接口无地址 / 明确失败码）。
  unavailable,

  /// 网络或代理服务异常（连接失败、非预期状态码）。
  network,

  /// 响应结构异常、歌曲 ID 不匹配或地址不在可信白名单内。
  invalidResponse,
}

/// `/song/url`（wyy）解析结果：成功时带 [playUrl]，失败时带分类。
class NeteaseSongUrlResult {
  const NeteaseSongUrlResult._(this.playUrl, this.failure);

  const NeteaseSongUrlResult.success(PlayUrl url)
    : this._(url, NeteaseUrlFailure.none);

  const NeteaseSongUrlResult.failure(NeteaseUrlFailure failure)
    : this._(null, failure);

  final PlayUrl? playUrl;
  final NeteaseUrlFailure failure;

  bool get isSuccess => playUrl != null;

  /// 面向用户的失败提示。
  String get userMessage => switch (failure) {
    NeteaseUrlFailure.none => '',
    NeteaseUrlFailure.vipOrTrial => '该歌曲为网易云 VIP/版权曲目，暂不支持播放',
    NeteaseUrlFailure.unavailable => '该歌曲暂无版权或已下架，暂时无法播放',
    NeteaseUrlFailure.network => '网易云音源服务连接失败，请稍后重试',
    NeteaseUrlFailure.invalidResponse => '网易云音源返回异常，请稍后重试',
  };
}
