class LoginSession {
  const LoginSession({
    this.userId,
    this.token,
    this.t1,
    this.sessionId,
    this.nickname,
    this.avatarUrl,
  });

  final String? userId;
  final String? token;
  final String? t1;
  final String? sessionId;
  final String? nickname;
  final String? avatarUrl;

  bool get isValid =>
      (token != null && token!.isNotEmpty) ||
      (sessionId != null && sessionId!.isNotEmpty);

  factory LoginSession.fromJson(Map<String, dynamic> json) {
    return LoginSession(
      userId: asString(json['userid']),
      token: asString(json['token']),
      t1: asString(json['t1']),
    );
  }
}

class PhoneLoginResult {
  const PhoneLoginResult._({
    this.session,
    this.accounts = const [],
    this.message,
    this.errorCode,
  });

  const PhoneLoginResult.success(LoginSession session)
    : this._(session: session);

  const PhoneLoginResult.accountSelection({
    required List<MobileLoginAccount> accounts,
    String? message,
    int? errorCode,
  }) : this._(accounts: accounts, message: message, errorCode: errorCode);

  final LoginSession? session;
  final List<MobileLoginAccount> accounts;
  final String? message;
  final int? errorCode;

  bool get requiresUserSelection => accounts.isNotEmpty;
}

class MobileLoginAccount {
  const MobileLoginAccount({
    required this.userId,
    this.nickname,
    this.avatarUrl,
    this.appId,
    this.username,
  });

  final String userId;
  final String? nickname;
  final String? avatarUrl;
  final int? appId;
  final String? username;

  String get displayName => nickname?.trim().isNotEmpty == true
      ? nickname!.trim()
      : username?.trim().isNotEmpty == true
      ? username!.trim()
      : '账号 $userId';

  String? get subtitle {
    final values = [
      username?.trim(),
      if (appId != null) 'AppID $appId',
    ].whereType<String>().where((value) => value.isNotEmpty).toList();
    if (values.isEmpty) {
      return null;
    }
    return values.join(' · ');
  }

  factory MobileLoginAccount.fromJson(Map<String, dynamic> json) {
    return MobileLoginAccount(
      userId: asString(json['userId'] ?? json['userid']) ?? '',
      nickname: asString(json['nickname']),
      avatarUrl: normalizeImageUrl(asString(json['pic'] ?? json['avatar'])),
      appId: asInt(json['appId'] ?? json['appid']),
      username: asString(json['username']),
    );
  }
}

enum AudioQuality {
  standard('128', '标准音质', '128K'),
  high('320', '高品音质', '320K'),
  lossless('flac', '无损音质', 'FLAC');

  const AudioQuality(this.apiValue, this.label, this.badge);

  final String apiValue;
  final String label;
  final String badge;

  static AudioQuality fromApiValue(String? value) {
    for (final quality in AudioQuality.values) {
      if (quality.apiValue == value) {
        return quality;
      }
    }
    return AudioQuality.standard;
  }
}

class UserProfile {
  const UserProfile({required this.nickname, this.avatarUrl});

  final String nickname;
  final String? avatarUrl;

  factory UserProfile.fromJson(Map<String, dynamic> json) {
    return UserProfile(
      nickname: asString(json['nickname']) ?? 'KA Music 用户',
      avatarUrl: normalizeImageUrl(asString(json['pic'])),
    );
  }

  Map<String, dynamic> toCache() => {
    'nickname': nickname,
    'avatarUrl': avatarUrl,
  };

  factory UserProfile.fromCache(Map<String, dynamic> json) {
    return UserProfile(
      nickname: asString(json['nickname']) ?? 'KA Music 用户',
      avatarUrl: asString(json['avatarUrl']),
    );
  }
}

class VipReceiveItem {
  const VipReceiveItem({this.day, this.receiveVip, this.vipType});

  final String? day;
  final int? receiveVip;
  final String? vipType;

  factory VipReceiveItem.fromJson(Map<String, dynamic> json) {
    return VipReceiveItem(
      day: asString(json['day']),
      receiveVip: asInt(json['receive_vip']),
      vipType: asString(json['vip_type']),
    );
  }
}

class VipReceiveHistory {
  const VipReceiveHistory({
    this.month,
    this.serverTime,
    this.items = const [],
    this.status,
    this.errorCode,
  });

  final String? month;
  final int? serverTime;
  final List<VipReceiveItem> items;
  final int? status;
  final int? errorCode;

  factory VipReceiveHistory.fromJson(Map<String, dynamic> json) {
    return VipReceiveHistory(
      month: asString(json['month']),
      serverTime: asInt(json['server_time']),
      items: asList(json['list'])
          .whereType<Map>()
          .map((item) => VipReceiveItem.fromJson(asMap(item)))
          .toList(),
      status: asInt(json['status']),
      errorCode: asInt(json['error_code']),
    );
  }
}

class OneDayVipResult {
  const OneDayVipResult({this.status, this.errorCode});

  final int? status;
  final int? errorCode;

  factory OneDayVipResult.fromJson(Map<String, dynamic> json) {
    return OneDayVipResult(
      status: asInt(json['status']),
      errorCode: asInt(json['error_code']),
    );
  }
}

class UpgradeVipResult {
  const UpgradeVipResult({this.status, this.errorCode});

  final int? status;
  final int? errorCode;

  factory UpgradeVipResult.fromJson(Map<String, dynamic> json) {
    return UpgradeVipResult(
      status: asInt(json['status']),
      errorCode: asInt(json['error_code']),
    );
  }
}

class PlaylistSummary {
  const PlaylistSummary({
    required this.id,
    required this.title,
    this.subtitle,
    this.coverUrl,
    this.songCount,
    this.playCount,
    this.isDefault,
    this.creatorName,
    this.creatorUserId,
    this.currentUserId,
    this.sourceGlobalId,
    this.sourceListId,
    this.type,
    this.source,
    this.listId,
    this.musiclibId,
  });

  final String id;
  final String title;
  final String? subtitle;
  final String? coverUrl;
  final int? songCount;
  final int? playCount;
  final int? isDefault;
  final String? creatorName;
  final String? creatorUserId;
  final String? currentUserId;
  final String? sourceGlobalId;
  final String? sourceListId;

  /// API `type` field: 0 = 用户创建, 1 = 收藏的歌单
  final int? type;

  /// API `source` field: 1 = 自建, 2 = 来自音乐库
  final int? source;

  /// Raw numeric playlist ID for track add/remove operations
  final String? listId;

  /// Album id for collected albums from `/user/playlist`
  final String? musiclibId;

  bool get isLikedPlaylist => isDefault == 2 || title.trim() == '我喜欢';

  bool get isCollectedAlbum =>
      !isLikedPlaylist && (sourceGlobalId == null || sourceGlobalId!.isEmpty);

  String? get albumId {
    if (!isCollectedAlbum) {
      return null;
    }
    if (musiclibId?.isNotEmpty == true) {
      return musiclibId;
    }
    if (sourceListId?.isNotEmpty == true) {
      return sourceListId;
    }
    return null;
  }

  bool get isCreatedPlaylist {
    if (isCollectedAlbum) {
      return false;
    }
    if (type == 0) {
      return true;
    }
    if (type == 1) {
      return false;
    }
    if (isDefault == 0 || isDefault == 1) {
      return true;
    }
    return currentUserId != null &&
        creatorUserId != null &&
        currentUserId == creatorUserId;
  }

  bool get hasCollectionSource {
    return (sourceGlobalId != null && sourceGlobalId!.isNotEmpty) ||
        (sourceListId != null && sourceListId!.isNotEmpty);
  }

  factory PlaylistSummary.fromAlbum(ArtistAlbum album, {String? artistName}) {
    final author = album.authorName?.trim();
    final creator = author == null || author.isEmpty ? artistName : author;
    return PlaylistSummary(
      id: album.id,
      title: album.name,
      subtitle: creator,
      creatorName: creator,
      coverUrl: album.coverUrl,
    );
  }

  factory PlaylistSummary.fromRecommend(Map<String, dynamic> json) {
    final globalCollectionId = asString(json['global_collection_id']);
    final id = globalCollectionId ?? asString(json['specialid']) ?? '';
    return PlaylistSummary(
      id: id,
      title: asString(json['specialname']) ?? '未命名歌单',
      subtitle: asString(json['nickname']) ?? asString(json['intro']),
      coverUrl: normalizeImageUrl(asString(json['flexible_cover'])),
      playCount: asInt(json['play_count']),
      songCount: asInt(json['song_count']) ?? asInt(json['songcount']),
      // 标记来源 ID，避免被 isCollectedAlbum 误判为收藏专辑，
      // 否则 PlaylistDetailPage 会走专辑加载分支导致歌曲列表为空。
      sourceGlobalId: globalCollectionId ?? id,
    );
  }

  factory PlaylistSummary.fromSimilar(Map<String, dynamic> json) {
    final globalCollectionId = asString(json['global_collection_id']) ?? '';
    return PlaylistSummary(
      id: globalCollectionId,
      title: asString(json['collection_name']) ?? '未知歌单',
      coverUrl: normalizeImageUrl(
        asString(json['flexible_cover']) ?? asString(json['cover']),
      ),
      songCount: asInt(json['song_count']) ?? asInt(json['count']),
      playCount: asInt(json['heat']),
      creatorName: asString(json['user_name']),
      sourceGlobalId: globalCollectionId.isNotEmpty ? globalCollectionId : null,
    );
  }

  /// 搜索结果里的歌单（`/search/special`）。
  ///
  /// 该接口用 `gid` 表示 `global_collection_id`、`img` 给封面，字段命名与
  /// `/top/playlist` 的 `special_list` 不同，因此单独映射。`sourceGlobalId`
  /// 始终有值，避免歌单详情页把它误判成收藏专辑。
  factory PlaylistSummary.fromSearchSpecial(Map<String, dynamic> json) {
    final globalCollectionId = asString(json['gid']);
    final id = globalCollectionId ?? asString(json['specialid']) ?? '';
    return PlaylistSummary(
      id: id,
      title: asString(json['specialname']) ?? '未命名歌单',
      subtitle: asString(json['nickname']) ?? asString(json['intro']),
      coverUrl: normalizeImageUrl(asString(json['img'])),
      songCount: asInt(json['song_count']),
      playCount: asInt(json['total_play_count']) ?? asInt(json['play_count']),
      creatorName: asString(json['nickname']),
      sourceGlobalId: globalCollectionId ?? id,
    );
  }

  factory PlaylistSummary.fromUser(
    Map<String, dynamic> json, {
    String? currentUserId,
  }) {
    final creatorName = asString(json['list_create_username']);
    final sourceGlobalId = asString(json['list_create_gid']);
    final sourceListId = asString(json['list_create_listid']);
    return PlaylistSummary(
      id:
          sourceGlobalId ??
          asString(json['global_collection_id']) ??
          asString(json['listid']) ??
          '',
      title: asString(json['name']) ?? '我的歌单',
      subtitle: creatorName,
      coverUrl: normalizeImageUrl(asString(json['pic'])),
      songCount: asInt(json['count']),
      isDefault: asInt(json['is_def']) ?? asInt(json['is_default']),
      creatorName: creatorName,
      creatorUserId: asString(json['list_create_userid']),
      currentUserId: currentUserId,
      sourceGlobalId: sourceGlobalId,
      sourceListId: sourceListId,
      type: asInt(json['type']),
      source: asInt(json['source']),
      listId: asString(json['listid']),
      musiclibId: asString(json['musiclib_id']),
    );
  }

  factory PlaylistSummary.fromDetail(Map<String, dynamic> json) {
    final globalCollectionId = asString(json['global_collection_id']);
    return PlaylistSummary(
      id: globalCollectionId ?? asString(json['listid']) ?? '',
      title: asString(json['name']) ?? '歌单',
      subtitle:
          asString(json['list_create_username']) ?? asString(json['intro']),
      coverUrl: normalizeImageUrl(asString(json['pic'])),
      songCount: asInt(json['count']),
      playCount: asInt(json['heat']),
      creatorName: asString(json['list_create_username']),
      creatorUserId: asString(json['list_create_userid']),
      sourceGlobalId: asString(json['list_create_gid']) ?? globalCollectionId,
      sourceListId: asString(json['list_create_listid']),
    );
  }

  factory PlaylistSummary.fromCache(Map<String, dynamic> json) {
    return PlaylistSummary(
      id: asString(json['id']) ?? '',
      title: asString(json['title']) ?? '我的歌单',
      subtitle: asString(json['subtitle']),
      coverUrl: asString(json['coverUrl']),
      songCount: asInt(json['songCount']),
      playCount: asInt(json['playCount']),
      isDefault: asInt(json['isDefault']),
      creatorName: asString(json['creatorName']),
      creatorUserId: asString(json['creatorUserId']),
      currentUserId: asString(json['currentUserId']),
      sourceGlobalId: asString(json['sourceGlobalId']),
      sourceListId: asString(json['sourceListId']),
      type: asInt(json['type']),
      source: asInt(json['source']),
      listId: asString(json['listId']),
      musiclibId: asString(json['musiclibId']),
    );
  }

  Map<String, dynamic> toCache() {
    return {
      'id': id,
      'title': title,
      'subtitle': subtitle,
      'coverUrl': coverUrl,
      'songCount': songCount,
      'playCount': playCount,
      'isDefault': isDefault,
      'creatorName': creatorName,
      'creatorUserId': creatorUserId,
      'currentUserId': currentUserId,
      'sourceGlobalId': sourceGlobalId,
      'sourceListId': sourceListId,
      'type': type,
      'source': source,
      'listId': listId,
      'musiclibId': musiclibId,
    };
  }

  /// 仅替换封面的副本（专辑详情补齐封面后用）。
  PlaylistSummary copyWithCover(String? coverUrl) {
    return PlaylistSummary(
      id: id,
      title: title,
      subtitle: subtitle,
      coverUrl: coverUrl ?? this.coverUrl,
      songCount: songCount,
      playCount: playCount,
      isDefault: isDefault,
      creatorName: creatorName,
      creatorUserId: creatorUserId,
      currentUserId: currentUserId,
      sourceGlobalId: sourceGlobalId,
      sourceListId: sourceListId,
      type: type,
      source: source,
      listId: listId,
      musiclibId: musiclibId,
    );
  }

  /// 仅替换歌曲数量的副本（收藏/导入后即时同步计数）。
  PlaylistSummary copyWithSongCount(int? songCount) {
    return PlaylistSummary(
      id: id,
      title: title,
      subtitle: subtitle,
      coverUrl: coverUrl,
      songCount: songCount,
      playCount: playCount,
      isDefault: isDefault,
      creatorName: creatorName,
      creatorUserId: creatorUserId,
      currentUserId: currentUserId,
      sourceGlobalId: sourceGlobalId,
      sourceListId: sourceListId,
      type: type,
      source: source,
      listId: listId,
      musiclibId: musiclibId,
    );
  }
}

/// 歌曲来源平台。
enum SongSource {
  /// 酷狗音乐（默认）
  kugou,

  /// 网易云音乐
  netease,

  /// 本地音乐
  local,
}

class Song {
  const Song({
    required this.id,
    required this.title,
    required this.artist,
    required this.hash,
    this.highHash,
    this.losslessHash,
    this.albumId,
    this.albumAudioId,
    this.albumName,
    this.coverUrl,
    this.duration,
    this.releaseDate,
    this.artists = const [],
    this.isCloudDrive = false,
    this.source = SongSource.kugou,
    this.needsVip = false,
  });

  final String id;
  final String title;
  final String artist;
  final String hash;
  final String? highHash;
  final String? losslessHash;

  // 资源 Hash 仅用于取链。收藏、队列、下载和歌词仍按原歌曲身份关联。
  String resourceHash(AudioQuality quality) => switch (quality) {
    AudioQuality.standard => hash,
    AudioQuality.high => highHash ?? hash,
    AudioQuality.lossless => losslessHash ?? hash,
  };

  static String? _hashValue(Object? value) {
    if (value is! String && value is! num) return null;
    final hash = asString(value)?.trim();
    return hash == null || hash.isEmpty ? null : hash;
  }

  static String _qualityFallback(Map<String, dynamic> json) =>
      _hashValue(json['hash_320']) ?? _hashValue(json['hash_flac']) ?? '';

  static String? _variant(Map<String, dynamic> json, bool lossless) {
    final keys = lossless
        ? const ['hash_flac', 'hashflac', 'losslessHash']
        : const ['hash_320', '320hash', 'highHash'];
    for (final row in [json, asMap(json['audio_info'])]) {
      for (final key in keys) {
        final value = _hashValue(row[key]);
        if (value != null) return value;
      }
      final nested = _hashValue(asMap(row[lossless ? 'SQ' : 'HQ'])['Hash']);
      if (nested != null) return nested;
    }
    return null;
  }

  final String? albumId;
  final String? albumAudioId;
  final String? albumName;
  final String? coverUrl;

  /// 该曲是否需要账号权益（VIP/付费）才能获取完整音频。
  ///
  /// 目前仅网易云源填充（网易 fee：1=VIP 曲，4=付费专辑，8=免费无版权
  /// 视为不可用而非 VIP）：UI 在列表条目上显示「VIP」角标，下载/播放
  /// 前即可预判。酷狗源的费用语义不同，保持 false。
  final bool needsVip;
  final Duration? duration;

  /// 发行日期（精确到日）。
  ///
  /// - 酷狗：`PublishDate`，本身就是 `2003-07-31` 这种日期字符串
  /// - 网易云：歌曲层 `publishTime`，毫秒时间戳，实测是当天 00:00（北京时间）
  ///
  /// 接口没给时为空，界面显示「未知」。
  final DateTime? releaseDate;

  /// 发行年份（[releaseDate] 的便捷取值）。
  int? get releaseYear => releaseDate?.year;

  /// `album_audio_id` 是否是 `/song/url` 需要的数字 ID。
  ///
  /// 专辑列表接口只返回 hash，旧缓存里也可能残留 hash 冒充的 ID，
  /// 这两种情况都必须当成「没有数字 ID」处理。
  bool get hasNumericAlbumAudioId {
    final id = albumAudioId;
    if (id == null || id.isEmpty) return false;
    return int.tryParse(id) != null;
  }

  final List<ArtistRef> artists;

  /// 判断队列项和列表里的曲目是否指向同一首歌。
  bool matchesPlaybackTrack(Song other) {
    if (identical(this, other)) return true;
    if (source != other.source) return false;
    if (hash.isNotEmpty && other.hash.isNotEmpty) {
      return source == SongSource.kugou
          ? hash.toLowerCase() == other.hash.toLowerCase()
          : hash == other.hash;
    }
    final audioId = albumAudioId;
    if (audioId != null &&
        audioId.isNotEmpty &&
        other.albumAudioId?.isNotEmpty == true) {
      return audioId == other.albumAudioId;
    }
    return id.isNotEmpty && id == other.id;
  }

  /// 标记是否为云盘歌曲。云盘歌曲的播放地址需通过 `/user/cloud/url` 获取。
  final bool isCloudDrive;

  /// 歌曲来源平台。
  final SongSource source;

  factory Song.fromSearch(Map<String, dynamic> json) {
    final songId =
        asString(json['MixSongID']) ??
        asString(json['mixsongid']) ??
        asString(json['songid']) ??
        asString(json['audio_id']) ??
        asString(json['fileid']) ??
        asString(json['album_audio_id']);

    final hash =
        _hashValue(json['FileHash']) ??
        _hashValue(json['hash']) ??
        _qualityFallback(json);
    final imageUrl =
        asString(json['Image']) ??
        asString(json['sizable_cover']) ??
        asString(json['img']) ??
        asString(json['cover']) ??
        asString(asMap(json['trans_param'])['union_cover']);
    final artists = parseArtists(
      json,
      fallbackName:
          asString(json['SingerName']) ??
          asString(json['author_name']) ??
          asString(json['singername']) ??
          asString(json['singer_name']),
    );
    final artistName = artists.map((artist) => artist.name).join(' / ');
    // 首选：OriSongName 为不带歌手的原始歌名，Suffix 为「(Live)」等版本
    // 后缀；后缀为空时直接使用歌名本身，避免多余空格。
    // 兜底：最近播放等接口或非标内容（播客/电台）可能缺失上述字段，
    // 此时回退到 FileName 等备选字段，并剥离「歌手 - 」形式的歌手前缀。
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : asString(json['SingerName']) ??
              asString(json['author_name']) ??
              asString(json['singername']) ??
              asString(json['singer_name']) ??
              '未知艺人';
    final oriSongName = asString(json['OriSongName']);
    final suffix = asString(json['Suffix']) ?? '';
    var title = oriSongName == null || oriSongName.isEmpty
        ? null
        : (suffix.isNotEmpty ? '$oriSongName $suffix' : oriSongName);
    title ??=
        asString(json['FileName']) ??
        asString(json['songname']) ??
        asString(json['name']) ??
        asString(json['audio_name']);
    if (title != null) {
      title = stripArtistNamePrefix(title, resolvedArtist);
    }

    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: songId ?? hash,
      title: title ?? '未知歌曲',
      artist: resolvedArtist,
      hash: hash,
      albumId: asString(json['AlbumID']) ?? asString(json['album_id']),
      albumAudioId: songId,
      albumName: asString(json['AlbumName']) ?? asString(json['album_name']),
      coverUrl: normalizeImageUrl(imageUrl),
      artists: artists,
      releaseDate: releaseDateFromSongJson(json),
      duration:
          durationFromSeconds(json['Duration']) ??
          durationFromMilliseconds(json['timelen']) ??
          durationFromMilliseconds(json['timelength']) ??
          durationFromSeconds(json['time_length']) ??
          durationFromSeconds(json['duration']),
    );
  }

  factory Song.fromTopSong(Map<String, dynamic> json) {
    final hash = _hashValue(json['hash']) ?? _qualityFallback(json);
    final audioId =
        asString(json['audio_id']) ?? asString(json['album_audio_id']);
    final author = asString(json['author_name']) ?? '未知艺人';
    final rawTitle =
        asString(json['songname']) ?? asString(json['filename']) ?? '未知歌曲';
    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: audioId ?? hash,
      title: stripArtistNamePrefix(rawTitle, author),
      artist: author,
      hash: hash,
      albumId: asString(json['album_id']),
      albumAudioId: asString(json['album_audio_id']),
      albumName: asString(json['album_name']),
      coverUrl: normalizeImageUrl(asString(json['album_sizable_cover'])),
      duration: durationFromMilliseconds(json['timelength']),
      releaseDate: releaseDateFromSongJson(json),
      artists: parseArtists(json, fallbackName: author),
    );
  }

  /// 排行榜歌曲（`/rank/audio` 的 `songlist` 项）。
  ///
  /// 结构与其它接口不同：音源信息在 `audio_info`（`hash_128` / `duration_128`），
  /// 降级信息在 `deprecated`，专辑封面在 `album_info.sizable_cover`。
  factory Song.fromRankAudio(Map<String, dynamic> json) {
    final audioInfo = asMap(json['audio_info']);
    final deprecated = asMap(json['deprecated']);
    final albumInfo = asMap(json['album_info']);
    final transParam = asMap(json['trans_param']);
    final authorName = asString(json['author_name']);
    final artists = parseArtists(json, fallbackName: authorName);
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : (authorName ?? '未知艺人');
    final rawTitle = asString(json['songname']) ?? '未知歌曲';
    final hash =
        asString(audioInfo['hash_128']) ?? asString(deprecated['hash']) ?? '';

    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id:
          asString(json['audio_id']) ??
          asString(json['album_audio_id']) ??
          hash,
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: hash,
      albumId: asString(json['album_id']),
      albumAudioId: asString(json['album_audio_id']),
      albumName: asString(albumInfo['album_name']),
      coverUrl: normalizeImageUrl(
        asString(albumInfo['sizable_cover']) ??
            asString(transParam['union_cover']),
      ),
      duration:
          durationFromMilliseconds(audioInfo['duration_128']) ??
          durationFromMilliseconds(deprecated['duration']),
      releaseDate: releaseDateFromSongJson(json),
      artists: artists,
    );
  }

  /// 推荐歌曲（/top/card）中的歌曲。
  factory Song.fromTopCard(Map<String, dynamic> json) {
    final songId = asString(json['songid']);
    final mixSongId = asString(json['mixsongid']);
    final authorName = asString(json['author_name']);
    final artists = parseArtists(json, fallbackName: authorName);
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : authorName ?? '未知艺人';
    final rawTitle = asString(json['songname']) ?? '未知歌曲';
    final hash = asString(json['hash']) ?? '';
    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: mixSongId ?? songId ?? hash,
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: hash,
      albumId: asString(json['album_id']),
      albumAudioId: asString(json['album_audio_id']) ?? mixSongId ?? songId,
      albumName: asString(json['album_name']),
      coverUrl: normalizeImageUrl(asString(json['sizable_cover'])),
      artists: artists,
      // /top/card 的 time_length 是带小数的秒数（如 259.16）。
      duration:
          durationFromTopCardSeconds(json['time_length']) ??
          durationFromSeconds(json['time_length']) ??
          durationFromMilliseconds(json['timelen']),
      releaseDate: releaseDateFromSongJson(json),
    );
  }

  factory Song.fromDaily(Map<String, dynamic> json) {
    final songId = asString(json['songid']) ?? asString(json['audio_id']);
    final hash = _hashValue(json['hash']);
    final artists = parseArtists(
      json,
      fallbackName: asString(json['author_name']),
    );
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : asString(json['author_name']) ?? '未知艺人';
    final rawTitle =
        asString(json['songname']) ?? asString(json['audio_name']) ?? '未知歌曲';
    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: asString(json['mixsongid']) ?? songId ?? hash ?? '',
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: hash ?? _qualityFallback(json),
      albumId: asString(json['album_id']),
      albumAudioId:
          asString(json['album_audio_id']) ??
          asString(json['mixsongid']) ??
          songId,
      albumName: asString(json['album_name']),
      coverUrl: normalizeImageUrl(asString(json['sizable_cover'])),
      artists: artists,
      duration:
          durationFromTopCardSeconds(json['time_length']) ??
          durationFromSeconds(json['time_length']) ??
          durationFromMilliseconds(json['timelen']) ??
          durationFromMilliseconds(json['timelength']),
      releaseDate: releaseDateFromSongJson(json),
    );
  }

  factory Song.fromPersonalFm(Map<String, dynamic> json) {
    final songId = asString(json['songid']);
    final mixSongId = asString(json['mixsongid']);
    final authorName = asString(json['author_name']);
    final artists = parseArtists(json, fallbackName: authorName);
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : authorName ?? '未知艺人';
    final rawTitle = asString(json['songname']) ?? '未知歌曲';
    final transParam = asMap(json['trans_param']);
    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: songId ?? mixSongId ?? asString(json['hash']) ?? '',
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: asString(json['hash']) ?? '',
      albumId: asString(json['album_id']),
      albumAudioId: mixSongId ?? songId,
      coverUrl: normalizeImageUrl(asString(transParam['union_cover'])),
      artists: artists,
      duration: durationFromSeconds(json['time_length']),
      releaseDate: releaseDateFromSongJson(json),
    );
  }

  factory Song.fromPlaylist(Map<String, dynamic> json) {
    final artists = parseArtists(json);
    final artist = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artist.isNotEmpty ? artist : '未知艺人';
    final rawTitle =
        asString(json['name']) ?? asString(json['audio_name']) ?? '未知歌曲';
    final albumInfo = json['albuminfo'];
    final albumMap = albumInfo is Map<String, dynamic> ? albumInfo : null;

    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: asString(json['fileid']) ?? asString(json['hash']) ?? '',
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: asString(json['hash']) ?? '',
      albumId: asString(json['album_id']) ?? asString(albumMap?['album_id']),
      albumAudioId:
          asString(json['mixsongid']) ??
          asString(json['album_audio_id']) ??
          asString(json['audio_id']),
      albumName:
          asString(albumMap?['album_name']) ?? asString(json['album_name']),
      coverUrl: normalizeImageUrl(
        asString(json['cover']) ??
            asString(albumMap?['sizable_cover']) ??
            asString(albumMap?['cover']),
      ),
      artists: artists,
      duration: durationFromMilliseconds(json['timelen']),
      releaseDate: releaseDateFromSongJson(json),
    );
  }

  factory Song.fromArtistAudio(Map<String, dynamic> json, {String? artistId}) {
    var artists = parseArtists(
      json,
      fallbackName: asString(json['author_name']),
    );
    final authorName = asString(json['author_name']);
    if (artistId != null &&
        artistId.isNotEmpty &&
        authorName != null &&
        artists.every((artist) => artist.id.isEmpty)) {
      artists = [ArtistRef(id: artistId, name: authorName)];
    }
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : authorName ?? '未知艺人';
    final rawTitle =
        asString(json['audio_name']) ?? asString(json['name']) ?? '未知歌曲';
    final transParam = asMap(json['trans_param']);

    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id:
          asString(json['album_audio_id']) ??
          asString(json['audio_id']) ??
          asString(json['hash']) ??
          '',
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: asString(json['hash']) ?? '',
      albumId: asString(json['album_id']),
      albumAudioId: asString(json['album_audio_id']),
      albumName: asString(json['album_name']),
      coverUrl: normalizeImageUrl(
        asString(transParam['union_cover']) ??
            asString(json['sizable_cover']) ??
            asString(json['cover']),
      ),
      artists: artists,
      releaseDate: releaseDateFromSongJson(json),
      duration:
          durationFromMilliseconds(json['timelength']) ??
          durationFromMilliseconds(json['timelen']),
    );
  }

  factory Song.fromFm(Map<String, dynamic> json) {
    final hash = _hashValue(json['hash']);
    final audioId =
        asString(json['album_audio_id']) ??
        asString(json['audio_id']) ??
        asString(json['sid']);
    final displayName =
        asString(json['audio_name']) ??
        asString(json['songname']) ??
        asString(json['name']);
    final splitName = _splitSongDisplayName(displayName);
    final artists = parseArtists(
      json,
      fallbackName:
          asString(json['author_name']) ??
          asString(json['SingerName']) ??
          splitName.artist,
    );
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final transParam = asMap(json['trans_param']);

    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: audioId ?? hash ?? '',
      title: splitName.title ?? displayName ?? '未知歌曲',
      artist: artistName.isNotEmpty ? artistName : splitName.artist ?? '未知艺人',
      hash:
          hash ??
          _hashValue(json['FileHash']) ??
          _hashValue(json['320hash']) ??
          _qualityFallback(json),
      albumId: asString(json['album_id']),
      albumAudioId: audioId,
      albumName: asString(json['album_name']),
      coverUrl: normalizeImageUrl(
        asString(transParam['union_cover']) ??
            asString(json['sizable_cover']) ??
            asString(json['cover']) ??
            asString(json['imgurl']),
      ),
      artists: artists,
      releaseDate: releaseDateFromSongJson(json),
      duration:
          durationFromMilliseconds(json['time']) ??
          durationFromMilliseconds(json['320time']) ??
          durationFromMilliseconds(json['timelen']) ??
          durationFromMilliseconds(json['timelength']),
    );
  }

  factory Song.fromAlbum(Map<String, dynamic> json) {
    final base = asMap(json['base']);
    final audioInfo = asMap(json['audio_info']);
    final albumInfo = asMap(json['album_info']);
    final authorsRaw = asList(
      json['authors'],
    ).whereType<Map<String, dynamic>>();
    final artists = authorsRaw
        .map(
          (item) => ArtistRef(
            id: asString(item['author_id']) ?? '',
            name: asString(item['author_name']) ?? '',
          ),
        )
        .where((artist) => artist.name.isNotEmpty)
        .toList();
    final artistName = artists.map((artist) => artist.name).join(' / ');
    final resolvedArtist = artistName.isNotEmpty
        ? artistName
        : asString(base['author_name']) ?? '未知艺人';
    final rawTitle = asString(base['audio_name']) ?? '未知歌曲';

    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id:
          asString(audioInfo['hash']) ??
          asString(base['album_id']) ??
          asString(json['id']) ??
          '',
      title: stripArtistNamePrefix(rawTitle, resolvedArtist),
      artist: resolvedArtist,
      hash: asString(audioInfo['hash']) ?? '',
      albumId: asString(base['album_id']),
      // 注意：`/album/songs` 只返回 `audio_info.hash`，没有数字 `album_audio_id`。
      // 不能用 hash 顶替：`/song/url` 会把它当成 album_audio_id 传下去，
      // 导致专辑歌曲解析不出播放地址。缺失时留空，由调用方按 hash 回填或省略。
      albumAudioId: asString(json['album_audio_id']),
      albumName: asString(albumInfo['album_name']),
      coverUrl: normalizeImageUrl(asString(albumInfo['cover'])),
      artists: artists,
      duration: durationFromMilliseconds(audioInfo['duration']),
      releaseDate: releaseDateFromSongJson(json),
    );
  }

  /// 补全取链信息，保留原歌曲和歌单条目的身份。
  Song copyWith({String? albumAudioId, String? highHash}) {
    return Song(
      id: id,
      title: title,
      artist: artist,
      hash: hash,
      highHash: highHash ?? this.highHash,
      losslessHash: losslessHash,
      albumId: albumId,
      albumAudioId: albumAudioId ?? this.albumAudioId,
      albumName: albumName,
      coverUrl: coverUrl,
      duration: duration,
      releaseDate: releaseDate,
      artists: artists,
      isCloudDrive: isCloudDrive,
      source: source,
      needsVip: needsVip,
    );
  }

  Map<String, dynamic> toCache() => {
    'id': id,
    'title': title,
    'artist': artist,
    'hash': hash,
    if (highHash != null) 'highHash': highHash,
    if (losslessHash != null) 'losslessHash': losslessHash,
    'albumId': albumId,
    'albumAudioId': albumAudioId,
    'albumName': albumName,
    'coverUrl': coverUrl,
    'durationMs': duration?.inMilliseconds,
    // 发行日期必须持久化：否则重启后从缓存恢复的歌曲会显示「未知」
    'releaseDate': releaseDate?.toIso8601String(),
    'artists': artists
        .map((a) => {'id': a.id, 'name': a.name, 'avatarUrl': a.avatarUrl})
        .toList(),
    if (isCloudDrive) 'isCloudDrive': true,
    // 音源必须持久化：否则重启后网易云/本地歌曲会被当成酷狗歌曲，
    // 恢复队列后点「下一首」拿不到播放地址，表现为无法切歌。
    'source': source.name,
    if (needsVip) 'needsVip': true,
  };

  factory Song.fromCache(Map<String, dynamic> json) {
    final cachedSource = asString(json['source']);
    return Song(
      highHash: _variant(json, false),
      losslessHash: _variant(json, true),
      id: asString(json['id']) ?? '',
      title: asString(json['title']) ?? '未知歌曲',
      artist: asString(json['artist']) ?? '未知艺人',
      hash: asString(json['hash']) ?? '',
      albumId: asString(json['albumId']),
      albumAudioId: asString(json['albumAudioId']),
      albumName: asString(json['albumName']),
      coverUrl: asString(json['coverUrl']),
      duration: durationFromMilliseconds(json['durationMs']),
      releaseDate: _releaseDateFromCache(json),
      artists: asList(json['artists'])
          .whereType<Map<String, dynamic>>()
          .map(
            (a) => ArtistRef(
              id: asString(a['id']) ?? '',
              name: asString(a['name']) ?? '',
              avatarUrl: asString(a['avatarUrl']),
            ),
          )
          .where((artist) => artist.name.isNotEmpty)
          .toList(),
      isCloudDrive: json['isCloudDrive'] == true,
      source: SongSource.values.firstWhere(
        (value) => value.name == cachedSource,
        orElse: () => SongSource.kugou,
      ),
      needsVip: json['needsVip'] == true,
    );
  }
}

class FmStation {
  const FmStation({
    required this.id,
    required this.name,
    required this.type,
    this.classId,
    this.className,
    this.description,
    this.bannerUrl,
    this.imageUrl,
    this.previewSongs = const [],
  });

  final String id;
  final String name;
  final int type;
  final String? classId;
  final String? className;
  final String? description;
  final String? bannerUrl;
  final String? imageUrl;
  final List<Song> previewSongs;

  String get subtitle {
    if (description != null && description!.isNotEmpty) {
      return description!;
    }
    if (className != null && className!.isNotEmpty) {
      return className!;
    }
    if (previewSongs.isNotEmpty) {
      return previewSongs.first.title;
    }
    return '电台';
  }

  String? get artworkUrl =>
      imageUrl ?? bannerUrl ?? previewSongs.firstOrNull?.coverUrl;

  factory FmStation.fromJson(Map<String, dynamic> json, {String? classId}) {
    final songs = asList(json['rcmdlist'] ?? json['songlist'])
        .whereType<Map>()
        .map((item) => Song.fromFm(asMap(item)))
        .where((song) => song.hash.isNotEmpty)
        .toList();
    return FmStation(
      id: asString(json['fmid']) ?? '',
      name: asString(json['fmname']) ?? '未命名电台',
      type: asInt(json['fmtype']) ?? asInt(json['type']) ?? 2,
      classId: asString(json['classid']) ?? classId,
      className: asString(json['classname']),
      description: asString(json['description']),
      bannerUrl: normalizeImageUrl(asString(json['banner'])),
      imageUrl: normalizeImageUrl(asString(json['imgurl'])),
      previewSongs: songs,
    );
  }

  FmStation mergeImage(FmImage image) {
    return FmStation(
      id: id,
      name: name,
      type: type,
      classId: classId,
      className: className,
      description: description,
      bannerUrl: image.bannerUrl ?? bannerUrl,
      imageUrl: image.imageUrl ?? imageUrl,
      previewSongs: previewSongs,
    );
  }
}

class FmClassGroup {
  const FmClassGroup({
    required this.id,
    required this.name,
    required this.stations,
  });

  final String id;
  final String name;
  final List<FmStation> stations;

  factory FmClassGroup.fromJson(Map<String, dynamic> json) {
    final id = asString(json['classid']) ?? '';
    final stations = asList(json['fmlist'])
        .whereType<Map>()
        .map((item) => FmStation.fromJson(asMap(item), classId: id))
        .where((station) => station.id.isNotEmpty)
        .toList();
    final firstClassName = stations
        .map((station) => station.className)
        .whereType<String>()
        .where((name) => name.isNotEmpty)
        .firstOrNull;

    return FmClassGroup(
      id: id,
      name: asString(json['classname']) ?? firstClassName ?? '分类 $id',
      stations: stations,
    );
  }
}

class FmSongPage {
  const FmSongPage({
    required this.fmid,
    required this.type,
    required this.offset,
    required this.size,
    required this.songs,
  });

  final String fmid;
  final int type;
  final int offset;
  final int size;
  final List<Song> songs;

  factory FmSongPage.fromJson(Map<String, dynamic> json) {
    return FmSongPage(
      fmid: asString(json['fmid']) ?? '',
      type: asInt(json['fmtype']) ?? 2,
      offset: asInt(json['offset']) ?? -1,
      size: asInt(json['size']) ?? 0,
      songs: asList(json['songs'])
          .whereType<Map>()
          .map((item) => Song.fromFm(asMap(item)))
          .where((song) => song.hash.isNotEmpty)
          .toList(),
    );
  }
}

class FmImage {
  const FmImage({
    required this.fmid,
    this.fmtype,
    this.imageUrl,
    this.bannerUrl,
  });

  final String fmid;
  final int? fmtype;
  final String? imageUrl;
  final String? bannerUrl;

  factory FmImage.fromJson(Map<String, dynamic> json) {
    return FmImage(
      fmid: asString(json['fmid']) ?? '',
      fmtype: asInt(json['fmtype']),
      imageUrl: normalizeImageUrl(asString(json['imgurl'])),
      bannerUrl: normalizeImageUrl(asString(json['banner'])),
    );
  }
}

class _SongDisplayName {
  const _SongDisplayName({this.artist, this.title});

  final String? artist;
  final String? title;
}

final RegExp _artistSplitRegExp = RegExp(r'\s*[/、,，&]\s*');
final RegExp _songDisplaySeparatorRegExp = RegExp(r'\s[-–—]\s');
final RegExp _releaseDateFullRegExp = RegExp(
  r'^(\d{4})\s*[-/.年]\s*(\d{1,2})\s*[-/.月]\s*(\d{1,2})',
);
final RegExp _releaseDateYearOnlyRegExp = RegExp(r'^(\d{4})$');
final RegExp _cloudAudioExtRegExp = RegExp(
  r'\.(mp3|flac|ape|wav|aac|m4a|ogg|wma|opus)$',
  caseSensitive: false,
);

DateTime? _releaseDateFromCache(Map<String, dynamic> json) {
  final cached = json['releaseDate'];
  if (cached is String && cached.isNotEmpty) {
    final parsed = DateTime.tryParse(cached);
    if (parsed != null) return parsed;
  }
  return releaseDateFromSongJson(json);
}

/// 从「歌手 - 歌名」格式的歌曲名中剥离歌手前缀，如「汪峰 - 春天里」→「春天里」。
///
/// 仅当前缀与已知歌手名一致时才剥离，避免误伤歌名本身含连字符的歌曲。
/// 多个歌手时兼容「汪峰 / 李荣浩」「汪峰、李荣浩」等分隔写法。
String stripArtistNamePrefix(String title, String artistName) {
  if (artistName.isEmpty || artistName == '未知艺人') {
    return title;
  }
  // 绝大多数歌名不含连字符分隔符，直接跳过正则编译与匹配。
  if (!title.contains('-') && !title.contains('–') && !title.contains('—')) {
    return title;
  }
  final names = artistName
      .split(_artistSplitRegExp)
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty)
      .toList();
  final candidates = <String>[
    RegExp.escape(artistName.trim()),
    if (names.isNotEmpty) names.map(RegExp.escape).join(r'\s*[/、&_,，–—-]?\s*'),
  ];
  for (final candidate in candidates) {
    final match = RegExp(
      '^$candidate\\s*[-–—]\\s*',
      caseSensitive: false,
    ).firstMatch(title);
    if (match != null && match.end < title.length) {
      return title.substring(match.end).trimLeft();
    }
  }
  return title;
}

_SongDisplayName _splitSongDisplayName(String? value) {
  if (value == null) {
    return const _SongDisplayName();
  }

  final match = _songDisplaySeparatorRegExp.firstMatch(value);
  if (match == null) {
    return _SongDisplayName(title: value);
  }

  final artist = value.substring(0, match.start).trim();
  final title = value.substring(match.end).trim();
  return _SongDisplayName(
    artist: artist.isEmpty ? null : artist,
    title: title.isEmpty ? value : title,
  );
}

class PlaylistDetail {
  const PlaylistDetail({required this.info, required this.songs});

  final PlaylistSummary info;
  final List<Song> songs;
}

class SongPage {
  const SongPage({required this.songs, required this.rawItemCount});

  final List<Song> songs;
  final int rawItemCount;
}

/// 排行榜歌曲分页结果。
class RankSongPage {
  const RankSongPage({
    required this.songs,
    required this.total,
    required this.rawItemCount,
  });

  final List<Song> songs;

  /// 榜单歌曲总数（服务端给的 `total`）。
  final int total;
  final int rawItemCount;
}

class ArtistRef {
  const ArtistRef({required this.id, required this.name, this.avatarUrl});

  final String id;
  final String name;
  final String? avatarUrl;
}

/// 歌手介绍的一个分段（`/artist/detail` 的 `long_intro` 项）。
class ArtistIntroSection {
  const ArtistIntroSection({required this.title, required this.content});

  final String title;
  final String content;
}

class ArtistDetail {
  const ArtistDetail({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.birthday,
    this.intro,
    this.sections = const [],
  });

  final String id;
  final String name;
  final String? avatarUrl;
  final String? birthday;

  /// 短简介（`intro`）。
  final String? intro;

  /// 长文本分段（`long_intro`：简介 / 基本资料 / 演艺经历 …）。
  final List<ArtistIntroSection> sections;

  /// 供页面展示的完整介绍。
  ///
  /// `intro` 是长文本第一段「简介」的摘要，两处都展示会明显重复，
  /// 所以有短简介时跳过同名的「简介」分段。
  String? get introText {
    final parts = <String>[];
    final short = intro?.trim();
    final hasShort = short != null && short.isNotEmpty;
    if (hasShort) parts.add(short);
    for (final section in sections) {
      final content = section.content.trim();
      if (content.isEmpty) continue;
      if (hasShort && section.title.trim() == '简介') continue;
      final title = section.title.trim();
      parts.add(title.isEmpty ? content : '$title\n$content');
    }
    if (parts.isEmpty) return null;
    return parts.join('\n\n');
  }

  factory ArtistDetail.fromJson(
    Map<String, dynamic> json, {
    required String id,
  }) {
    return ArtistDetail(
      id: id,
      name: asString(json['author_name']) ?? '未知歌手',
      avatarUrl: normalizeImageUrl(
        asString(json['sizable_avatar']) ?? asString(json['avatar']),
      ),
      birthday: asString(json['birthday']),
      intro: asString(json['intro']),
      sections: asList(json['long_intro'])
          .whereType<Map>()
          .map(
            (item) => ArtistIntroSection(
              title: asString(asMap(item)['title']) ?? '',
              content: asString(asMap(item)['content']) ?? '',
            ),
          )
          .where((section) => section.content.isNotEmpty)
          .toList(),
    );
  }
}

List<ArtistRef> parseArtists(
  Map<String, dynamic> json, {
  String? fallbackName,
}) {
  final artists = <ArtistRef>[];
  void addFromMap(Map<String, dynamic> item) {
    final id =
        asString(item['id']) ??
        asString(item['author_id']) ??
        asString(item['AuthorID']) ??
        asString(item['AuthorId']) ??
        asString(item['singerid']) ??
        asString(item['singer_id']) ??
        asString(item['SingerId']) ??
        asString(item['SingerID']) ??
        asString(item['singer_id_new']) ??
        asString(item['encode_singer_id']) ??
        asString(item['singerId']) ??
        asString(item['authorId']);
    final name =
        asString(item['name']) ??
        asString(item['author_name']) ??
        asString(item['SingerName']) ??
        asString(item['singername']) ??
        asString(item['singer_name']) ??
        asString(item['singerName']) ??
        asString(item['authorName']);
    if (id == null || id.isEmpty || name == null || name.isEmpty) {
      return;
    }
    if (artists.any((artist) => artist.id == id)) {
      return;
    }
    artists.add(
      ArtistRef(
        id: id,
        name: name,
        avatarUrl: normalizeImageUrl(
          asString(item['sizable_avatar']) ?? asString(item['avatar']),
        ),
      ),
    );
  }

  for (final key in const [
    'singerinfo',
    'authors',
    'author',
    'singers',
    'Singers',
  ]) {
    final value = json[key];
    if (value is List) {
      for (final item in value.whereType<Map<String, dynamic>>()) {
        addFromMap(item);
      }
    } else if (value is Map<String, dynamic>) {
      addFromMap(value);
    }
  }

  addFromMap(json);

  if (artists.isEmpty && fallbackName != null && fallbackName.isNotEmpty) {
    final names = fallbackName
        .split(_artistSplitRegExp)
        .where((name) => name.trim().isNotEmpty);
    for (final name in names) {
      artists.add(ArtistRef(id: '', name: name.trim()));
    }
  }
  return artists;
}

class DailyRecommend {
  const DailyRecommend({
    required this.title,
    this.subtitle,
    this.coverUrl,
    required this.songs,
  });

  final String title;
  final String? subtitle;
  final String? coverUrl;
  final List<Song> songs;

  factory DailyRecommend.fromJson(Map<String, dynamic> json) {
    final date = asString(json['creation_date']);
    return DailyRecommend(
      title: date == null ? '每日推荐' : '每日推荐 $date',
      subtitle: asString(json['sub_title']),
      coverUrl: normalizeImageUrl(asString(json['cover_img_url'])),
      songs: asList(json['song_list'])
          .whereType<Map<String, dynamic>>()
          .map(Song.fromDaily)
          .where((song) => song.hash.isNotEmpty)
          .toList(),
    );
  }

  Map<String, dynamic> toCache() => {
    'title': title,
    'subtitle': subtitle,
    'coverUrl': coverUrl,
    'songs': songs.map((s) => s.toCache()).toList(),
  };

  factory DailyRecommend.fromCache(Map<String, dynamic> json) {
    return DailyRecommend(
      title: asString(json['title']) ?? '每日推荐',
      subtitle: asString(json['subtitle']),
      coverUrl: asString(json['coverUrl']),
      songs: asList(json['songs'])
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .where((song) => song.hash.isNotEmpty)
          .toList(),
    );
  }
}

class AlbumShopItem {
  const AlbumShopItem({
    required this.albumName,
    required this.singerName,
    required this.mediaId,
    required this.topicId,
    this.pic,
    this.price,
    this.buyNum,
  });

  final String albumName;
  final String singerName;
  final int mediaId;
  final int topicId;
  final String? pic;
  final int? price; // 分为单位
  final int? buyNum;

  String? get coverUrl => normalizeImageUrl(pic);

  String get priceText {
    if (price == null) return '';
    final yuan = price! / 100;
    return yuan == yuan.roundToDouble()
        ? '¥${yuan.round()}'
        : '¥${yuan.toStringAsFixed(2)}';
  }

  factory AlbumShopItem.fromJson(Map<String, dynamic> json) {
    return AlbumShopItem(
      albumName: asString(json['album_name']) ?? '未知专辑',
      singerName: asString(json['singer_name']) ?? '未知歌手',
      mediaId: asInt(json['media_id']) ?? 0,
      topicId: asInt(json['topic_id']) ?? 0,
      pic: asString(json['pic']),
      price: asInt(json['price']),
      buyNum: asInt(json['buy_num']),
    );
  }

  Map<String, dynamic> toCache() => {
    'albumName': albumName,
    'singerName': singerName,
    'mediaId': mediaId,
    'topicId': topicId,
    'pic': pic,
    'price': price,
    'buyNum': buyNum,
  };

  factory AlbumShopItem.fromCache(Map<String, dynamic> json) {
    return AlbumShopItem(
      albumName: asString(json['albumName']) ?? '未知专辑',
      singerName: asString(json['singerName']) ?? '未知歌手',
      mediaId: asInt(json['mediaId']) ?? 0,
      topicId: asInt(json['topicId']) ?? 0,
      pic: asString(json['pic']),
      price: asInt(json['price']),
      buyNum: asInt(json['buyNum']),
    );
  }
}

class PlayUrl {
  const PlayUrl({
    required this.url,
    required this.hash,
    this.actualBr,
    this.actualFormat,
  });

  final String url;
  final String hash;

  /// 服务端实际返回的码率（如 128 / 320 / 999+）。
  /// 为 null 表示接口未提供或未解析；服务端可能把请求的无损降级为 320K/128K，
  /// UI 需以实际值展示，避免「假无损」。
  final int? actualBr;

  /// 服务端实际返回的格式（如 "mp3" / "flac"）。
  final String? actualFormat;

  /// 根据实际码率推断人类可读的音质档位。
  String get actualQualityLabel => actualBr == null
      ? ''
      : qualityLabelFor(br: actualBr, format: actualFormat, requested: null);

  /// 无损格式不按码率降档，缺少格式时不由码率推断编码。
  String labelFor(AudioQuality requested) =>
      qualityLabelFor(br: actualBr, format: actualFormat, requested: requested);

  /// 统一的实际档位推导（供控制器直接调用，免去临时构造对象）。
  ///
  /// - 有码率：按码率分档（网易云 `/song/url` 会返回 br）。
  /// - 无码率、有格式：仅在**请求无损却拿到非无损容器**时才提示，
  ///   否则返回空串——避免把「320K → MP3」这类无差别情况显示成降级。
  static String qualityLabelFor({
    int? br,
    String? format,
    AudioQuality? requested,
  }) {
    int? normalizedBr = br;
    // 网易云 /song/url 返回的 br 单位是 bps（128000 / 320000 / 999000），
    // 归一到 Kbps 后再分档，避免 128000 被误判为 FLAC。
    if (normalizedBr != null && normalizedBr >= 10000) {
      normalizedBr = normalizedBr ~/ 1000;
    }
    final fmt = format?.toLowerCase();
    if (fmt == 'flac' || fmt == 'ape' || fmt == 'wav') {
      return requested == null ? fmt!.toUpperCase() : '';
    }
    if (normalizedBr != null && normalizedBr > 0) {
      final label = '${normalizedBr}K';
      if (requested == AudioQuality.standard ||
          (requested == AudioQuality.high && normalizedBr >= 320)) {
        return '';
      }
      return label;
    }
    if (requested != AudioQuality.lossless) return '';
    return fmt == 'mp3' || fmt == 'aac' ? fmt!.toUpperCase() : '';
  }

  bool get isLossy =>
      const {'mp3', 'aac'}.contains(actualFormat?.toLowerCase());

  /// 部分地址只标注码率。明确的无损格式即使码率很低也保留。
  bool get isStandardBitrate =>
      (kbps ?? 320) <= 128 &&
      !const {'flac', 'ape', 'wav'}.contains(actualFormat?.toLowerCase());

  /// 预热地址只缓存原档，遇到替代音源时留给实际播放按偏好选档。
  bool get isLosslessSubstitute => isLossy || isStandardBitrate;

  int? get kbps {
    final value = actualBr;
    if (value == null || value <= 0) return null;
    return value >= 10000 ? value ~/ 1000 : value;
  }

  /// 从播放直链后缀推断容器格式。
  ///
  /// 酷狗 `/song/url` 的响应只有 url/hash/priv_status，没有格式字段，
  /// 只能靠直链后缀判断，用于识别「请求无损却被降级成 mp3」的情况。
  static String? formatFromUrl(String url) {
    if (url.isEmpty) return null;
    final path = Uri.tryParse(url)?.path ?? url;
    final dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) return null;
    final ext = path.substring(dot + 1).toLowerCase();
    return switch (ext) {
      'flac' => 'flac',
      'mp3' => 'mp3',
      'aac' => 'aac',
      'm4a' || 'mp4' => 'm4a',
      'wav' => 'wav',
      'ape' => 'ape',
      _ => null,
    };
  }

  factory PlayUrl.fromJson(Map<String, dynamic> json) {
    final urls = asList(json['url']).whereType<String>().toList();
    final url = urls.isNotEmpty ? urls.first : '';
    final declared = asString(
      json['ext'] ?? json['format'] ?? json['type'],
    )?.toLowerCase();
    return PlayUrl(
      url: url,
      hash: asString(json['hash']) ?? '',
      actualBr: asInt(json['br'] ?? json['bitrate']),
      actualFormat:
          const {'flac', 'ape', 'mp3', 'wav', 'aac', 'm4a'}.contains(declared)
          ? declared
          : formatFromUrl(url),
    );
  }
}

class LyricLine {
  const LyricLine({
    required this.time,
    required this.text,
    this.duration,
    this.translation,
    this.romanization,
    this.words = const [],
  });

  final Duration time;
  final String text;
  final Duration? duration;
  final String? translation;
  final String? romanization;
  final List<LyricWord> words;

  LyricLine copyWith({String? translation, String? romanization}) {
    return LyricLine(
      time: time,
      text: text,
      duration: duration,
      translation: translation ?? this.translation,
      romanization: romanization ?? this.romanization,
      words: words,
    );
  }

  int activeWordIndex(Duration position) {
    if (words.isEmpty) {
      return -1;
    }
    var active = -1;
    for (var index = 0; index < words.length; index++) {
      final word = words[index];
      if (position >= word.time) {
        active = index;
      } else {
        break;
      }
    }
    return active;
  }

  Map<String, dynamic> toCache() => {
    'timeMs': time.inMilliseconds,
    'text': text,
    'durationMs': duration?.inMilliseconds,
    'translation': translation,
    'romanization': romanization,
    'words': words.map((w) => w.toCache()).toList(),
  };

  factory LyricLine.fromCache(Map<String, dynamic> json) {
    return LyricLine(
      time: Duration(milliseconds: asInt(json['timeMs']) ?? 0),
      text: asString(json['text']) ?? '',
      duration: durationFromMilliseconds(json['durationMs']),
      translation: asString(json['translation']),
      romanization: asString(json['romanization']),
      words: (json['words'] as List? ?? const [])
          .whereType<Map>()
          .map((w) => LyricWord.fromCache(asMap(w)))
          .toList(),
    );
  }
}

class LyricWord {
  const LyricWord({
    required this.time,
    required this.duration,
    required this.text,
  });

  final Duration time;
  final Duration duration;
  final String text;

  Map<String, dynamic> toCache() => {
    'timeMs': time.inMilliseconds,
    'durationMs': duration.inMilliseconds,
    'text': text,
  };

  factory LyricWord.fromCache(Map<String, dynamic> json) {
    return LyricWord(
      time: Duration(milliseconds: asInt(json['timeMs']) ?? 0),
      duration: Duration(milliseconds: asInt(json['durationMs']) ?? 0),
      // Spaces may be timed KRC words; trimming them changes cached lyrics.
      text: json['text']?.toString() ?? '',
    );
  }
}

class CommentLikeInfo {
  const CommentLikeInfo({this.count, this.haslike, this.likenum});

  final int? count;
  final bool? haslike;
  final int? likenum;

  factory CommentLikeInfo.fromJson(Map<String, dynamic> json) {
    return CommentLikeInfo(
      count: asInt(json['count']),
      haslike: json['haslike'] is bool ? json['haslike'] : null,
      likenum: asInt(json['likenum']),
    );
  }
}

class CommentVipInfo {
  const CommentVipInfo({this.vipType, this.mType, this.userType});

  final int? vipType;
  final int? mType;
  final int? userType;

  factory CommentVipInfo.fromJson(Map<String, dynamic> json) {
    return CommentVipInfo(
      vipType: asInt(json['vip_type']),
      mType: asInt(json['m_type']),
      userType: asInt(json['user_type']),
    );
  }
}

class CommentImage {
  const CommentImage({this.url, this.width, this.height});

  final String? url;
  final int? width;
  final int? height;

  factory CommentImage.fromJson(Map<String, dynamic> json) {
    return CommentImage(
      url: normalizeImageUrl(asString(json['url'])),
      width: asInt(json['width']),
      height: asInt(json['height']),
    );
  }
}

class CommentUserDetail {
  const CommentUserDetail({
    this.medalType,
    this.medalRollWord,
    this.wordV3,
    this.pendantName,
    this.pendantUrl,
  });

  final String? medalType;
  final String? medalRollWord;
  final String? wordV3;
  final String? pendantName;
  final String? pendantUrl;

  factory CommentUserDetail.fromJson(Map<String, dynamic> json) {
    return CommentUserDetail(
      medalType: asString(json['medal_type']),
      medalRollWord: asString(json['medal_roll_word']),
      wordV3: asString(json['word_v3']),
      pendantName: asString(json['pendant_name']),
      pendantUrl: normalizeImageUrl(asString(json['pendant_url'])),
    );
  }
}

class CommentTailInfo {
  const CommentTailInfo({this.id, this.name});

  final String? id;
  final String? name;

  factory CommentTailInfo.fromJson(Map<String, dynamic> json) {
    return CommentTailInfo(
      id: asString(json['id']),
      name: asString(json['name']),
    );
  }
}

class CommentHotWord {
  const CommentHotWord({this.content, this.count});

  final String? content;
  final int? count;

  factory CommentHotWord.fromJson(Map<String, dynamic> json) {
    return CommentHotWord(
      content: asString(json['content']),
      count: asInt(json['count']),
    );
  }
}

class CommentClassifyItem {
  const CommentClassifyItem({this.id, this.label, this.icon, this.cnt});

  final int? id;
  final String? label;
  final String? icon;
  final int? cnt;

  factory CommentClassifyItem.fromJson(Map<String, dynamic> json) {
    return CommentClassifyItem(
      id: asInt(json['id']),
      label: asString(json['label']),
      icon: asString(json['icon']),
      cnt: asInt(json['cnt']),
    );
  }
}

class CommentTag {
  const CommentTag({this.name, this.type, this.count});

  final String? name;
  final String? type;
  final int? count;

  factory CommentTag.fromJson(Map<String, dynamic> json) {
    return CommentTag(
      name: asString(json['name']),
      type: asString(json['type']),
      count: asInt(json['count']),
    );
  }
}

class CommentConfig {
  const CommentConfig({this.emptyTip, this.inputHint});

  final String? emptyTip;
  final String? inputHint;

  factory CommentConfig.fromJson(Map<String, dynamic> json) {
    return CommentConfig(
      emptyTip: asString(json['emptyTip']),
      inputHint: asString(json['input_hint']),
    );
  }
}

class CommentSongScore {
  const CommentSongScore({this.scoreUserCount, this.songScore});

  final int? scoreUserCount;
  final double? songScore;

  factory CommentSongScore.fromJson(Map<String, dynamic> json) {
    return CommentSongScore(
      scoreUserCount: asInt(json['score_user_count']),
      songScore: (json['song_score'] is num)
          ? (json['song_score'] as num).toDouble()
          : double.tryParse(asString(json['song_score']) ?? ''),
    );
  }
}

class MusicCommentItem {
  const MusicCommentItem({
    required this.id,
    this.content,
    this.addtime,
    this.replyNum,
    this.userId,
    this.userName,
    this.userPic,
    this.userSex,
    this.like,
    this.images,
    this.location,
    this.hash,
    this.score,
    this.vipinfo,
    this.udetail,
    this.machineTail,
    this.tail,
  });

  final int id;
  final String? content;
  final String? addtime;
  final int? replyNum;
  final int? userId;
  final String? userName;
  final String? userPic;
  final int? userSex;
  final CommentLikeInfo? like;
  final List<CommentImage>? images;
  final String? location;
  final String? hash;
  final int? score;
  final CommentVipInfo? vipinfo;
  final CommentUserDetail? udetail;
  final String? machineTail;
  final CommentTailInfo? tail;

  factory MusicCommentItem.fromJson(Map<String, dynamic> json) {
    return MusicCommentItem(
      id: asInt(json['id']) ?? 0,
      content: asString(json['content']),
      addtime: asString(json['addtime']),
      replyNum: asInt(json['reply_num']),
      userId: asInt(json['user_id']),
      userName: asString(json['user_name']),
      userPic: normalizeImageUrl(asString(json['user_pic'])),
      userSex: asInt(json['user_sex']),
      like: json['like'] is Map
          ? CommentLikeInfo.fromJson(asMap(json['like']))
          : null,
      images: json['images'] is List
          ? asList(json['images'])
                .whereType<Map>()
                .map((e) => CommentImage.fromJson(asMap(e)))
                .toList()
          : null,
      location: asString(json['location']),
      hash: asString(json['hash']),
      score: asInt(json['score']),
      vipinfo: json['vipinfo'] is Map
          ? CommentVipInfo.fromJson(asMap(json['vipinfo']))
          : null,
      udetail: json['udetail'] is Map
          ? CommentUserDetail.fromJson(asMap(json['udetail']))
          : null,
      machineTail: asString(json['machine_tail']),
      tail: json['tail'] is Map
          ? CommentTailInfo.fromJson(asMap(json['tail']))
          : null,
    );
  }
}

class MusicCommentResponse {
  const MusicCommentResponse({
    this.msg,
    this.message,
    this.childrenid,
    this.count,
    this.combineCount,
    this.currentPage,
    this.maxPage,
    this.list,
    this.hotWordList,
    this.classifyList,
    this.tag,
    this.config,
    this.songScore,
    this.status,
    this.errorCode,
  });

  final String? msg;
  final String? message;
  final String? childrenid;
  final int? count;
  final int? combineCount;
  final int? currentPage;
  final int? maxPage;
  final List<MusicCommentItem>? list;
  final List<CommentHotWord>? hotWordList;
  final List<CommentClassifyItem>? classifyList;
  final List<CommentTag>? tag;
  final CommentConfig? config;
  final CommentSongScore? songScore;
  final int? status;
  final int? errorCode;

  factory MusicCommentResponse.fromJson(Map<String, dynamic> json) {
    return MusicCommentResponse(
      msg: asString(json['msg']),
      message: asString(json['message']),
      childrenid: asString(json['childrenid']),
      count: asInt(json['count']),
      combineCount: asInt(json['combine_count']),
      currentPage: asInt(json['current_page']),
      maxPage: asInt(json['maxPage']),
      list: json['list'] is List
          ? asList(json['list'])
                .whereType<Map>()
                .map((e) => MusicCommentItem.fromJson(asMap(e)))
                .toList()
          : null,
      hotWordList: json['hot_word_list'] is List
          ? asList(json['hot_word_list'])
                .whereType<Map>()
                .map((e) => CommentHotWord.fromJson(asMap(e)))
                .toList()
          : null,
      classifyList: json['classify_list'] is List
          ? asList(json['classify_list'])
                .whereType<Map>()
                .map((e) => CommentClassifyItem.fromJson(asMap(e)))
                .toList()
          : null,
      tag: json['tag'] is List
          ? asList(json['tag'])
                .whereType<Map>()
                .map((e) => CommentTag.fromJson(asMap(e)))
                .toList()
          : null,
      config: json['config'] is Map
          ? CommentConfig.fromJson(asMap(json['config']))
          : null,
      songScore: json['song_score'] is Map
          ? CommentSongScore.fromJson(asMap(json['song_score']))
          : null,
      status: asInt(json['status']),
      errorCode: asInt(json['error_code']),
    );
  }
}

class SearchHotKeyword {
  const SearchHotKeyword({required this.keyword, this.reason});

  final String keyword;
  final String? reason;

  factory SearchHotKeyword.fromJson(Map<String, dynamic> json) {
    return SearchHotKeyword(
      keyword: asString(json['keyword']) ?? '',
      reason: asString(json['reason']),
    );
  }
}

class SearchHotCategory {
  const SearchHotCategory({required this.name, required this.keywords});

  final String name;
  final List<SearchHotKeyword> keywords;

  factory SearchHotCategory.fromJson(Map<String, dynamic> json) {
    return SearchHotCategory(
      name: asString(json['name']) ?? '',
      keywords: asList(json['keywords'])
          .whereType<Map<String, dynamic>>()
          .map(SearchHotKeyword.fromJson)
          .toList(),
    );
  }
}

class QrCodeInfo {
  const QrCodeInfo({required this.key, required this.imageUrl, this.sessionId});

  final String key;
  final String imageUrl;
  final String? sessionId;

  factory QrCodeInfo.fromJson(Map<String, dynamic> json, {String? sessionId}) {
    return QrCodeInfo(
      key: asString(json['qrcode']) ?? '',
      imageUrl: asString(json['qrcode_img']) ?? '',
      sessionId: sessionId,
    );
  }
}

class QrCheckResult {
  const QrCheckResult({
    required this.status,
    this.token,
    this.userId,
    this.sessionId,
    this.nickname,
    this.avatar,
  });

  final int status;
  final String? token;
  final String? userId;
  final String? sessionId;
  final String? nickname;
  final String? avatar;

  // 酷狗二维码状态码：0=已过期, 1=等待扫码, 2=已扫码待确认, 4=登录成功
  bool get isWaitingForScan => status == 1;
  bool get isWaitingForConfirm => status == 2;
  bool get isExpired => status == 0;
  bool get isSuccess => status == 4 && token != null && token!.isNotEmpty;

  factory QrCheckResult.fromJson(
    Map<String, dynamic> json, {
    String? sessionId,
  }) {
    return QrCheckResult(
      status: asInt(json['status']) ?? 0,
      token: asString(json['token']),
      userId: asString(json['userid']),
      sessionId: sessionId,
      nickname: asString(json['nickname']),
      avatar: asString(json['pic']),
    );
  }
}

String? asString(Object? value) {
  if (value == null) {
    return null;
  }
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

int? asInt(Object? value) {
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  return int.tryParse(value.toString());
}

List<dynamic> asList(Object? value) {
  if (value is List) {
    return value;
  }
  return const [];
}

Map<String, dynamic> asMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

Duration? durationFromSeconds(Object? value) {
  final seconds = asInt(value);
  return seconds == null ? null : Duration(seconds: seconds);
}

Duration? durationFromTopCardSeconds(Object? value) {
  if (value == null) {
    return null;
  }
  final seconds = value is num
      ? value.toDouble()
      : double.tryParse(value.toString());
  return seconds == null
      ? null
      : Duration(milliseconds: (seconds * 1000).round());
}

Duration? durationFromMilliseconds(Object? value) {
  final milliseconds = asInt(value);
  return milliseconds == null ? null : Duration(milliseconds: milliseconds);
}

/// 从歌曲 JSON 里提取发行日期，兼容各接口的不同命名。
///
/// 酷狗不同接口的字段名不一致：
/// - `/search`：`PublishDate`（`2003-07-31`）
/// - 歌单 / 专辑 / 排行榜：`publish_date`，或在 `albuminfo.publish_time` 里
/// - 部分接口只有 `publish_time`
DateTime? releaseDateFromSongJson(Map<String, dynamic> json) {
  // 直接日期字符串
  for (final key in const [
    'PublishDate',
    'publish_date',
    'publishDate',
    'release_date',
    'releaseDate',
  ]) {
    final parsed = releaseDateFromString(json[key]);
    if (parsed != null) return parsed;
  }

  // 毫秒 / 秒时间戳
  for (final key in const ['publish_time', 'publishTime', 'release_time']) {
    final parsed = releaseDateFromMillis(json[key], allowSeconds: true);
    if (parsed != null) return parsed;
  }

  // 专辑信息里可能带日期
  final albumInfo = json['albuminfo'];
  if (albumInfo is Map) {
    final albumDate =
        releaseDateFromString(albumInfo['publish_time']) ??
        releaseDateFromMillis(albumInfo['publish_time'], allowSeconds: true) ??
        releaseDateFromString(albumInfo['publish_date']);
    if (albumDate != null) return albumDate;
  }

  return null;
}

/// 从日期字符串里解析出发行日期（精确到日）。
///
/// 兼容酷狗 `PublishDate` 的几种形态：`2003-07-31`、`2003/07/31`、
/// `2003年07月31日`，以及只给年份的 `2003`。
/// 解析不出来时返回 null，界面显示「未知」，不用当前日期兜底。
DateTime? releaseDateFromString(Object? value) {
  final text = asString(value)?.trim();
  if (text == null || text.isEmpty) return null;

  // 2003-07-31 / 2003/07/31 / 2003.07.31 / 2003年07月31日
  final full = _releaseDateFullRegExp.firstMatch(text);
  if (full != null) {
    final year = int.tryParse(full.group(1)!);
    final month = int.tryParse(full.group(2)!);
    final day = int.tryParse(full.group(3)!);
    if (year != null && month != null && day != null) {
      final date = DateTime(year, month, day);
      // 防止 2003-02-31 这种非法日期被 DateTime 自动进位
      if (date.year == year && date.month == month && date.day == day) {
        return date;
      }
      return null;
    }
  }

  // 只有年份
  final yearOnly = _releaseDateYearOnlyRegExp.firstMatch(text);
  if (yearOnly != null) {
    final year = int.tryParse(yearOnly.group(1)!);
    if (year != null && year > 0) return DateTime(year, 1, 1);
  }

  final parsed = DateTime.tryParse(text);
  return parsed;
}

/// 从毫秒时间戳解析发行日期。
///
/// 网易云 `publishTime` 是北京时间当天 00:00 的毫秒值
/// （例如 `1059580800000` = 2003-07-31 00:00 +08:00）。
/// 这里固定按 UTC+8 换算，否则设备在其它时区（如 UTC）会被算成前一天。
DateTime? releaseDateFromMillis(Object? value, {bool allowSeconds = false}) {
  var ms = asInt(value);
  if (ms == null || ms <= 0) return null;
  // 有些接口给的是秒级时间戳（10 位），按毫秒处理会跑到 1970 年
  if (allowSeconds && ms < 100000000000) {
    ms = ms * 1000;
  }
  const beijingOffset = Duration(hours: 8);
  final beijing = DateTime.fromMillisecondsSinceEpoch(
    ms,
    isUtc: true,
  ).add(beijingOffset);
  return DateTime(beijing.year, beijing.month, beijing.day);
}

String? normalizeImageUrl(String? url, {int size = 480}) {
  if (url == null) {
    return null;
  }
  var normalized = url;
  if (normalized.contains('{')) {
    final sizeStr = '$size';
    normalized = normalized
        .replaceAll('{size}', sizeStr)
        .replaceAll('{SIZE}', sizeStr);
  }
  // 网易云图片 CDN 是 http 直链，iOS 的 ATS 会直接拦掉，统一升级为 https。
  if (normalized.startsWith('http://') &&
      normalized.contains('music.126.net')) {
    normalized = 'https://${normalized.substring(7)}';
  }
  return normalized;
}

/// 从若干候选字段里挑第一个「能直接当图片地址用」的值。
///
/// 酷狗的 `cover` / `img` 字段有时只有文件名，拼不出可用地址；
/// 这里跳过这类裸文件名，避免把 URL 传给 Image 后必然加载失败。
String? _firstUrl(
  Object? first, [
  Object? second,
  Object? third,
  Object? fourth,
]) {
  for (final value in [first, second, third, fourth]) {
    final text = asString(value);
    if (text == null) continue;
    if (text.startsWith('//')) return 'https:$text';
    if (text.startsWith('http://') || text.startsWith('https://')) {
      return text;
    }
  }
  return null;
}

String formatDuration(Duration? duration) {
  if (duration == null) {
    return '--:--';
  }
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  return '$minutes:$seconds';
}

/// 云盘容量信息。
class CloudDriveInfo {
  const CloudDriveInfo({
    this.totalCount,
    this.usedBytes,
    this.availableBytes,
    this.maxBytes,
  });

  final int? totalCount;
  final int? usedBytes;
  final int? availableBytes;
  final int? maxBytes;

  double get usageRatio {
    final used = usedBytes ?? 0;
    final max = maxBytes ?? 0;
    if (max <= 0) return 0;
    return (used / max).clamp(0.0, 1.0);
  }

  factory CloudDriveInfo.fromJson(Map<String, dynamic> json) {
    return CloudDriveInfo(
      totalCount: asInt(json['list_count']),
      usedBytes: asInt(json['used_size']),
      availableBytes: asInt(json['availble_size'] ?? json['available_size']),
      maxBytes: asInt(json['max_size']),
    );
  }
}

/// 云盘歌曲分页结果。
class CloudDriveResult {
  const CloudDriveResult({
    required this.info,
    required this.songs,
    this.rawItemCount,
  });

  final CloudDriveInfo info;
  final List<Song> songs;
  final int? rawItemCount;

  /// 接口本页返回的原始条目数（过滤空 hash 前），用于准确判断是否还有下一页。
  int get itemCount => rawItemCount ?? songs.length;
}

/// 云盘歌曲的额外元数据（文件大小、比特率、扩展名等）。
class CloudDriveSongMeta {
  const CloudDriveSongMeta({
    required this.song,
    this.fileSize,
    this.bitrate,
    this.fileExt,
    this.addedAt,
  });

  final Song song;
  final int? fileSize;
  final int? bitrate;
  final String? fileExt;
  final DateTime? addedAt;

  factory CloudDriveSongMeta.fromJson(Map<String, dynamic> json) {
    final albumInfo = asMap(json['album_info']);
    final authorsRaw = asList(
      json['authors'],
    ).whereType<Map<String, dynamic>>();
    final artists = authorsRaw
        .map(
          (item) => ArtistRef(
            id: asString(item['author_id']) ?? '',
            name: asString(item['author_name']) ?? '',
            avatarUrl: normalizeImageUrl(asString(item['sizable_avatar'])),
          ),
        )
        .where((artist) => artist.name.isNotEmpty)
        .toList();
    final authorName = asString(json['author_name']);
    if (artists.isEmpty && authorName != null && authorName.isNotEmpty) {
      final names = authorName
          .split(_artistSplitRegExp)
          .where((name) => name.trim().isNotEmpty);
      for (final name in names) {
        artists.add(ArtistRef(id: '', name: name.trim()));
      }
    }
    final artistName = artists.map((artist) => artist.name).join(' / ');

    // 云盘歌曲的 name 字段通常是上传时的文件名（如 "xxx.mp3"），这里移除后缀。
    final ext = asString(json['ext']);
    final rawName =
        asString(json['name']) ?? asString(json['audio_name']) ?? '';
    final cleanName = _stripCloudFileExtension(rawName, ext);

    final song = Song(
      id:
          asString(json['audio_id']) ??
          asString(json['album_audio_id']) ??
          asString(json['hash']) ??
          '',
      title: cleanName.isNotEmpty ? cleanName : '未知歌曲',
      artist: artistName.isNotEmpty ? artistName : authorName ?? '未知艺人',
      hash: asString(json['hash']) ?? asString(json['hash_std']) ?? '',
      albumId: asString(albumInfo['album_id']),
      albumAudioId:
          asString(json['album_audio_id']) ?? asString(json['audio_id']),
      albumName: asString(albumInfo['album_name']),
      coverUrl: normalizeImageUrl(asString(albumInfo['sizable_cover'])),
      artists: artists,
      duration: durationFromMilliseconds(json['timelen']),
      isCloudDrive: true,
    );

    final addTime = asInt(json['add_time']);
    return CloudDriveSongMeta(
      song: song,
      fileSize: asInt(json['size']),
      bitrate: asInt(json['bitrate']),
      fileExt: ext,
      addedAt: addTime == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(addTime * 1000),
    );
  }
}

/// 移除云盘歌曲文件名的后缀。
///
/// 优先按服务端返回的 `ext` 字段移除；若无则按常见音频后缀兜底。
String _stripCloudFileExtension(String name, String? ext) {
  var result = name.trim();
  if (result.isEmpty) return result;

  // 按服务端返回的 ext 移除（ext 可能带或不带点）
  if (ext != null && ext.isNotEmpty) {
    final normalizedExt = ext.startsWith('.') ? ext : '.$ext';
    if (result.toLowerCase().endsWith(normalizedExt.toLowerCase())) {
      result = result.substring(0, result.length - normalizedExt.length);
    }
  }

  // 兜底：移除常见音频文件后缀
  final match = _cloudAudioExtRegExp.firstMatch(result);
  if (match != null) {
    result = result.substring(0, match.start);
  }

  return result.trim();
}

/// 网易云音乐搜索结果项。
class NetEaseSong {
  const NetEaseSong({
    required this.id,
    required this.name,
    required this.artists,
    required this.album,
    required this.duration,
    this.publishTime,
    this.fee,
  });

  final int id;
  final String name;
  final List<NetEaseArtist> artists;
  final NetEaseAlbum album;
  final Duration duration;

  /// 网易云收费类型：0=免费，1=VIP，4=需购买专辑，8=免费但无版权。
  final int? fee;

  /// 是否需要账号权益才有完整音频（fee 为 1/4 时）。fee=8 是无版权，
  /// 表现是解析不到完整 URL（neteaseSongUrl 返回 null），不用 VIP 标。
  bool get needsVip => fee == 1 || fee == 4;

  /// 发行时间（毫秒时间戳）。
  ///
  /// 网易云把它放在歌曲层 `publishTime`，不在 `al` 里（`al.publishTime` 恒为空）。
  final int? publishTime;

  /// 转换为 [Song]，标记来源为网易云。
  Song toSong() {
    final artistName = artists.map((a) => a.name).join(' / ');
    return Song(
      id: '$id',
      title: name,
      artist: artistName.isNotEmpty ? artistName : '未知艺人',
      hash: 'ne_$id',
      albumId: '${album.id}',
      albumAudioId: '$id',
      albumName: album.name,
      coverUrl: normalizeImageUrl(album.picUrl),
      duration: duration,
      releaseDate: releaseDateFromMillis(publishTime),
      artists: artists
          .map((a) => ArtistRef(id: '${a.id}', name: a.name))
          .where((a) => a.name.isNotEmpty)
          .toList(),
      source: SongSource.netease,
      needsVip: needsVip,
    );
  }

  factory NetEaseSong.fromJson(Map<String, dynamic> json) {
    return NetEaseSong(
      id: asInt(json['id']) ?? 0,
      name: asString(json['name']) ?? '未知歌曲',
      artists: asList(json['ar'])
          .whereType<Map>()
          .map((item) => NetEaseArtist.fromJson(asMap(item)))
          .where((a) => a.name.isNotEmpty)
          .toList(),
      album: NetEaseAlbum.fromJson(asMap(json['al'])),
      duration: durationFromMilliseconds(json['dt']) ?? Duration.zero,
      publishTime: asInt(json['publishTime']),
      // 详情接口的 fee 在歌曲层；部分代理也放到 privilege.fee，两处都认。
      fee: asInt(json['fee']) ?? asInt(asMap(json['privilege'])['fee']),
    );
  }
}

class NetEaseArtist {
  const NetEaseArtist({required this.id, required this.name});

  final int id;
  final String name;

  factory NetEaseArtist.fromJson(Map<String, dynamic> json) {
    return NetEaseArtist(
      id: asInt(json['id']) ?? 0,
      name: asString(json['name']) ?? '',
    );
  }
}

class NetEaseAlbum {
  const NetEaseAlbum({required this.id, required this.name, this.picUrl});

  final int id;
  final String name;
  final String? picUrl;

  factory NetEaseAlbum.fromJson(Map<String, dynamic> json) {
    return NetEaseAlbum(
      id: asInt(json['id']) ?? 0,
      name: asString(json['name']) ?? '未知专辑',
      picUrl: asString(json['picUrl']),
    );
  }
}

class ExternalPlaylistTrack {
  const ExternalPlaylistTrack({
    required this.title,
    this.artist = '',
    this.duration,
    this.sourceId,
    this.album,
  });

  final String title;
  final String artist;
  final Duration? duration;
  final String? sourceId;
  final String? album;
  String get displayName => artist.isEmpty ? title : '$artist - $title';

  static ExternalPlaylistTrack? tryFromJson(Map<String, dynamic> json) {
    final title = (asString(json['title']) ?? asString(json['name']))?.trim();
    if (title == null || title.isEmpty) return null;
    var artist = (asString(json['artist']) ?? asString(json['singer']) ?? '')
        .trim();
    if (artist.isEmpty && json['artists'] is List) {
      artist = asList(json['artists'])
          .map(
            (item) =>
                item is Map ? asString(asMap(item)['name']) : asString(item),
          )
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .join(' / ');
    }
    Duration? duration;
    final rawMs = asInt(json['durationMs']) ?? asInt(json['dt']);
    if (rawMs != null && rawMs > 0) {
      duration = Duration(milliseconds: rawMs);
    } else {
      final rawDuration = asInt(json['duration']) ?? asInt(json['interval']);
      if (rawDuration != null && rawDuration > 0) {
        // Heuristic: values >= 10000 are milliseconds (e.g. NetEase dt), smaller values are seconds.
        duration = rawDuration >= 10000
            ? Duration(milliseconds: rawDuration)
            : Duration(seconds: rawDuration);
      }
    }
    final sourceId =
        asString(json['sourceId']) ??
        asString(json['mid']) ??
        asString(json['id']);
    final albumRaw = json['album'];
    final album = albumRaw is Map
        ? asString(asMap(albumRaw)['name'])
        : (asString(albumRaw) ?? asString(json['albumName']));
    return ExternalPlaylistTrack(
      title: title,
      artist: artist,
      duration: duration,
      sourceId: sourceId,
      album: album,
    );
  }
}

/// 网易云 / QQ 音乐歌单分享链接解析结果。
class ExternalPlaylistParseResult {
  const ExternalPlaylistParseResult({
    required this.sourcePlatform,
    required this.playlistName,
    required this.songNames,
    this.tracks = const [],
    this.totalSongCount,
    this.skippedCount = 0,
  });

  final String sourcePlatform;
  final String playlistName;
  final List<String> songNames;
  final List<ExternalPlaylistTrack> tracks;
  final int? totalSongCount;
  final int skippedCount;

  List<ExternalPlaylistTrack> get importTracks => tracks.isNotEmpty
      ? tracks
      : songNames.map((name) => ExternalPlaylistTrack(title: name)).toList();

  factory ExternalPlaylistParseResult.fromJson(Map<String, dynamic> json) {
    final rawTracks = asList(json['tracks']);
    final parsedTracks = <ExternalPlaylistTrack>[];
    var skippedUntitled = 0;
    for (final item in rawTracks) {
      if (item is Map) {
        final track = ExternalPlaylistTrack.tryFromJson(asMap(item));
        if (track != null) {
          parsedTracks.add(track);
        } else {
          skippedUntitled++;
        }
      } else if (item is String && item.trim().isNotEmpty) {
        parsedTracks.add(ExternalPlaylistTrack(title: item.trim()));
      } else {
        skippedUntitled++;
      }
    }
    final rawSongNames = asList(json['songNames'])
        .map((item) => item?.toString().trim() ?? '')
        .where((name) => name.isNotEmpty)
        .toList();
    final songNames = rawSongNames.isNotEmpty
        ? rawSongNames
        : parsedTracks.map((t) => t.title).toList();
    final explicitSkipped = asInt(json['skippedCount']);
    final skippedCount = explicitSkipped != null && explicitSkipped >= 0
        ? explicitSkipped
        : skippedUntitled;
    return ExternalPlaylistParseResult(
      sourcePlatform: asString(json['sourcePlatform']) ?? '',
      playlistName: asString(json['playlistName']) ?? '未命名歌单',
      songNames: songNames,
      tracks: parsedTracks,
      totalSongCount: asInt(json['totalSongCount']),
      skippedCount: skippedCount,
    );
  }
}

/// 歌手专辑（/artist/albums）。
class ArtistAlbum {
  const ArtistAlbum({
    required this.id,
    required this.name,
    this.coverUrl,
    this.authorName,
    this.publishDate,
    this.intro,
  });

  final String id;
  final String name;
  final String? coverUrl;
  final String? authorName;
  final String? publishDate;
  final String? intro;

  factory ArtistAlbum.fromJson(Map<String, dynamic> json) {
    return ArtistAlbum(
      // `/artist/albums` 用 album_id/id，搜索 `/search type=album` 用 albumid。
      id:
          asString(json['album_id']) ??
          asString(json['id']) ??
          asString(json['albumid']) ??
          '',
      name:
          asString(json['album_name']) ??
          asString(json['name']) ??
          asString(json['albumname']) ??
          '未知专辑',
      // `cover` / `img` 里常常只是文件名（如 20260319xxxx.jpg），
      // 直接当 URL 用会全部加载失败；只有 `sizable_cover` 等字段是完整地址。
      coverUrl: normalizeImageUrl(
        _firstUrl(
          json['sizable_cover'],
          json['flexible_cover'],
          json['cover'],
          json['img'],
        ),
      ),
      authorName: asString(json['author_name']) ?? asString(json['singer']),
      publishDate:
          asString(json['publish_date']) ?? asString(json['publish_time']),
      intro: asString(json['intro']),
    );
  }
}

/// 歌手专辑分页结果。
///
/// 分页是否结束由接口元数据（`total` / `extra.page_total`）判定，不能用
/// 「过滤后的条目数 == pageSize」：一页里混入缺少 album_id 的脏数据时，
/// 过滤后的数量会小于 pageSize，真实存在的下一页被提前截断。
class ArtistAlbumPage {
  const ArtistAlbumPage({
    this.albums = const [],
    this.hasMore = false,
    this.total,
  });

  final List<ArtistAlbum> albums;
  final bool hasMore;

  /// 专辑总数（接口未提供时为 null）。
  final int? total;
}

/// 专辑详情（`/album/detail`）。
class AlbumDetail {
  const AlbumDetail({
    required this.id,
    required this.name,
    this.coverUrl,
    this.authorName,
    this.publishDate,
    this.intro,
  });

  final String id;
  final String name;
  final String? coverUrl;
  final String? authorName;
  final String? publishDate;
  final String? intro;

  factory AlbumDetail.fromJson(Map<String, dynamic> json) {
    return AlbumDetail(
      id: asString(json['album_id']) ?? asString(json['id']) ?? '',
      name: asString(json['album_name']) ?? '未知专辑',
      coverUrl: normalizeImageUrl(
        _firstUrl(json['sizable_cover'], json['cover'], json['flexible_cover']),
      ),
      authorName: asString(json['author_name']),
      publishDate: asString(json['publish_date']),
      intro: asString(json['intro']),
    );
  }
}

/// 业务线 VIP 信息（/user/vip/detail 的 busi_vip 项）。
class BusiVipInfo {
  const BusiVipInfo({
    required this.isVip,
    this.productType,
    this.busiType,
    this.vipBeginTime,
    this.vipEndTime,
    this.vipClearday,
  });

  final bool isVip;
  final String? productType;
  final String? busiType;
  final String? vipBeginTime;
  final String? vipEndTime;
  final String? vipClearday;

  factory BusiVipInfo.fromJson(Map<String, dynamic> json) {
    return BusiVipInfo(
      isVip: (asInt(json['is_vip']) ?? 0) == 1 || json['isVip'] == true,
      productType: asString(json['product_type'] ?? json['productType']),
      busiType: asString(json['busi_type'] ?? json['busiType']),
      vipBeginTime: asString(json['vip_begin_time'] ?? json['vipBeginTime']),
      vipEndTime: asString(json['vip_end_time'] ?? json['vipEndTime']),
      vipClearday: asString(json['vip_clearday'] ?? json['vipClearday']),
    );
  }

  Map<String, dynamic> toCache() => {
    'is_vip': isVip ? 1 : 0,
    'product_type': productType,
    'busi_type': busiType,
    'vip_begin_time': vipBeginTime,
    'vip_end_time': vipEndTime,
    'vip_clearday': vipClearday,
  };
}

/// 当前登录用户 VIP 信息（/user/vip/detail）。
class UserVipInfo {
  const UserVipInfo({
    this.userId,
    this.isVip = 0,
    this.vipType,
    this.busiVip = const [],
    this.isSuperVip = false,
    this.isConceptVip = false,
  });

  final String? userId;
  final int isVip;
  final int? vipType;
  final List<BusiVipInfo> busiVip;
  final bool isSuperVip;
  final bool isConceptVip;

  bool get hasActiveConceptVip =>
      isConceptVip || busiVip.any((b) => b.isVip && b.busiType == 'concept');

  bool get hasActiveSuperVip =>
      isSuperVip || busiVip.any((b) => b.isVip && b.productType == 'svip');

  bool get hasActiveVip =>
      isVip == 1 ||
      hasActiveConceptVip ||
      hasActiveSuperVip ||
      busiVip.any((b) => b.isVip);

  bool get isVipActive => hasActiveVip;

  String get displayLabel {
    if (hasActiveSuperVip) return '豪华VIP';
    if (hasActiveConceptVip) return '概念版VIP';
    if (hasActiveVip) return '畅听VIP';
    return '暂未开通 VIP';
  }

  String? get primaryEndTime {
    for (final item in busiVip) {
      if (item.isVip &&
          item.busiType == 'concept' &&
          item.vipEndTime != null &&
          item.vipEndTime!.isNotEmpty) {
        return item.vipEndTime;
      }
    }
    for (final item in busiVip) {
      if (item.isVip &&
          item.vipEndTime != null &&
          item.vipEndTime!.isNotEmpty) {
        return item.vipEndTime;
      }
    }
    return null;
  }

  factory UserVipInfo.fromJson(Map<String, dynamic> json) {
    return UserVipInfo(
      userId: asString(json['userid'] ?? json['userId']),
      isVip: asInt(json['is_vip'] ?? json['isVip']) ?? 0,
      vipType: asInt(json['vip_type'] ?? json['vipType']),
      busiVip: asList(json['busi_vip'] ?? json['busiVip'])
          .whereType<Map>()
          .map((item) => BusiVipInfo.fromJson(asMap(item)))
          .toList(),
      isSuperVip: json['isSuperVip'] == true,
      isConceptVip: json['isConceptVip'] == true,
    );
  }

  Map<String, dynamic> toCache() => {
    'userid': userId,
    'is_vip': isVip,
    'vip_type': vipType,
    'busi_vip': busiVip.map((e) => e.toCache()).toList(),
    'isSuperVip': isSuperVip,
    'isConceptVip': isConceptVip,
  };
}

/// 歌曲高潮片段信息（/song/climax）。
class SongClimax {
  const SongClimax({
    required this.startTime,
    required this.endTime,
    required this.hash,
  });

  final Duration startTime;
  final Duration endTime;
  final String hash;

  bool get isValid => endTime > startTime && endTime > Duration.zero;

  factory SongClimax.fromJson(Map<String, dynamic> json) {
    return SongClimax(
      startTime: Duration(milliseconds: asInt(json['start_time']) ?? 0),
      endTime: Duration(milliseconds: asInt(json['end_time']) ?? 0),
      hash: asString(json['hash']) ?? '',
    );
  }
}

/// 排行榜（`/rank/list`）中的一个榜单。
class RankBoard {
  const RankBoard({
    required this.id,
    required this.name,
    this.coverUrl,
    this.classify = 0,
    this.previewSongs = const [],
  });

  /// 酷狗榜单 id，如 `8888`（TOP500）。
  final String id;
  final String name;
  final String? coverUrl;

  /// 榜单分组：1 热门、2 地区、3 特色、4 全球、5 曲风。
  final int classify;

  /// 榜单前三首，用于卡片预览。
  final List<String> previewSongs;

  factory RankBoard.fromJson(Map<String, dynamic> json) {
    final rawId = asString(json['rankid']) ?? '';
    return RankBoard(
      id: rawId,
      name: asString(json['rankname']) ?? '未知榜单',
      coverUrl: normalizeImageUrl(
        asString(json['img_9']) ??
            asString(json['img_1']) ??
            asString(json['imgurl']),
      ),
      classify: asInt(json['classify']) ?? 0,
      previewSongs: asList(json['songinfo'])
          .whereType<Map<String, dynamic>>()
          .map((item) => asString(item['name']))
          .whereType<String>()
          .toList(growable: false),
    );
  }
}

/// 新碟上架（/top/album）。
class TopAlbumItem {
  const TopAlbumItem({
    required this.id,
    required this.name,
    this.singerName,
    this.coverUrl,
    this.publishTime,
    this.songCount,
  });

  final String id;
  final String name;
  final String? singerName;
  final String? coverUrl;
  final String? publishTime;
  final int? songCount;

  factory TopAlbumItem.fromJson(Map<String, dynamic> json) {
    return TopAlbumItem(
      id: asString(json['albumid']) ?? '',
      name: asString(json['albumname']) ?? '未知专辑',
      singerName: asString(json['singername']),
      coverUrl: normalizeImageUrl(asString(json['imgurl'])),
      publishTime: asString(json['publishtime']),
      songCount: asInt(json['songcount']),
    );
  }
}

/// 首页“推荐歌曲”（/top/card）。
class RecommendedSongCard {
  const RecommendedSongCard({
    required this.cardId,
    required this.title,
    required this.songs,
    this.description,
    this.coverUrl,
  });

  final int cardId;
  final String title;
  final String? description;
  final String? coverUrl;
  final List<Song> songs;

  String get songSummary {
    if (songs.isEmpty) return '推荐歌曲';
    final first = songs.first;
    return '${first.title} · ${first.artist}';
  }

  factory RecommendedSongCard.fromJson({
    required int cardId,
    required String title,
    required Map<String, dynamic> json,
  }) {
    final songs = asList(json['song_list'])
        .whereType<Map<String, dynamic>>()
        .map(Song.fromTopCard)
        .where((song) => song.hash.isNotEmpty)
        .toList();
    return RecommendedSongCard(
      cardId: cardId,
      title: title,
      description: asString(json['rec_desc']),
      coverUrl: songs.isEmpty ? null : songs.first.coverUrl,
      songs: songs,
    );
  }

  Map<String, dynamic> toCache() => {
    'cardId': cardId,
    'title': title,
    'description': description,
    'coverUrl': coverUrl,
    'songs': songs.map((song) => song.toCache()).toList(),
  };

  factory RecommendedSongCard.fromCache(Map<String, dynamic> json) {
    return RecommendedSongCard(
      cardId: asInt(json['cardId']) ?? 0,
      title: asString(json['title']) ?? '推荐歌曲',
      description: asString(json['description']),
      coverUrl: asString(json['coverUrl']),
      songs: asList(json['songs'])
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .where((song) => song.hash.isNotEmpty)
          .toList(),
    );
  }
}

/// 服务端继续播放信息（/lastest/songs/listen）。
class LatestListenResult {
  const LatestListenResult({
    this.userId,
    this.songs = const [],
    this.cursor = 0,
    this.hasMore = false,
  });

  final String? userId;
  final List<Song> songs;
  final int cursor;
  final bool hasMore;

  factory LatestListenResult.fromJson(Map<String, dynamic> json) {
    return LatestListenResult(
      userId: asString(json['userid']),
      songs: asList(json['songs'])
          .whereType<Map<String, dynamic>>()
          .map(Song.fromSearch)
          .where((song) => song.hash.isNotEmpty)
          .toList(),
      cursor: asInt(json['cursor']) ?? 0,
      hasMore: (asInt(json['has_more']) ?? 0) == 1,
    );
  }
}

/// `/search/author` 返回的歌手搜索结果。
class SearchArtistItem {
  const SearchArtistItem({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.songCount,
    this.albumCount,
    this.mvCount,
    this.fansCount,
    this.heat,
  });

  final String id;
  final String name;
  final String? avatarUrl;
  final int? songCount;
  final int? albumCount;
  final int? mvCount;
  final int? fansCount;
  final int? heat;

  factory SearchArtistItem.fromJson(Map<String, dynamic> json) {
    return SearchArtistItem(
      id: asString(json['AuthorId']) ?? asString(json['author_id']) ?? '',
      name:
          asString(json['AuthorName']) ??
          asString(json['author_name']) ??
          '未知歌手',
      avatarUrl: normalizeImageUrl(
        asString(json['Avatar']) ??
            asString(json['FirstFrameImage']) ??
            asString(json['avatar']),
      ),
      songCount: asInt(json['AudioCount']) ?? asInt(json['songcount']),
      albumCount: asInt(json['AlbumCount']) ?? asInt(json['albumcount']),
      mvCount: asInt(json['VideoCount']) ?? asInt(json['mvcount']),
      fansCount: asInt(json['FansNum']) ?? asInt(json['fanscount']),
      heat: asInt(json['Heat']) ?? asInt(json['heat']),
    );
  }

  /// 打开歌手详情页所需的引用对象。
  ArtistRef toArtistRef() =>
      ArtistRef(id: id, name: name, avatarUrl: avatarUrl);
}

/// 歌单标签（`/playlist/tags` 的子标签）。
class PlaylistTagItem {
  const PlaylistTagItem({required this.id, required this.name});

  final String id;
  final String name;

  factory PlaylistTagItem.fromJson(Map<String, dynamic> json) {
    return PlaylistTagItem(
      id: asString(json['tag_id']) ?? '',
      name: asString(json['tag_name']) ?? '',
    );
  }
}

/// 歌单标签大类（场景 / 主题 / 语种 / 风格 / 心情 / 年代）。
class PlaylistTagCategory {
  const PlaylistTagCategory({
    required this.id,
    required this.name,
    this.children = const [],
  });

  final String id;
  final String name;
  final List<PlaylistTagItem> children;

  factory PlaylistTagCategory.fromJson(Map<String, dynamic> json) {
    return PlaylistTagCategory(
      id: asString(json['tag_id']) ?? '',
      name: asString(json['tag_name']) ?? '',
      children: asList(json['son'])
          .whereType<Map>()
          .map((item) => PlaylistTagItem.fromJson(asMap(item)))
          .where((item) => item.id.isNotEmpty && item.name.isNotEmpty)
          .toList(),
    );
  }
}

/// 单首歌在某个音乐平台的上榜信息（`/song/ranking`）。
class SongRankingEntry {
  const SongRankingEntry({
    required this.platform,
    required this.platformName,
    this.platformLogo,
    this.lastTime,
    this.rankingNum,
    this.rankingTimes,
  });

  final int platform;
  final String platformName;
  final String? platformLogo;

  /// 最近上榜日期（`yyyy-MM-dd`）。
  final String? lastTime;

  /// 当前排名（越小越靠前）。
  final int? rankingNum;

  /// 累计上榜次数。
  final int? rankingTimes;

  factory SongRankingEntry.fromJson(Map<String, dynamic> json) {
    return SongRankingEntry(
      platform: asInt(json['platform']) ?? 0,
      platformName: asString(json['platform_name']) ?? '未知平台',
      platformLogo: _firstUrl(json['platform_logo']),
      lastTime: asString(json['last_time']),
      rankingNum: asInt(json['ranking_num']),
      rankingTimes: asInt(json['ranking_times']),
    );
  }
}

/// 歌曲成绩单：各音乐平台的上榜汇总（`/song/ranking`）。
class SongRanking {
  const SongRanking({
    this.entries = const [],
    this.platformNum,
    this.platformTotal,
    this.title,
    this.description,
  });

  final List<SongRankingEntry> entries;

  /// 已上榜的平台数。
  final int? platformNum;

  /// 统计覆盖的平台总数。
  final int? platformTotal;

  /// 接口给的概览标题，如「已上榜 5/17」。
  final String? title;

  /// 接口给的补充说明。
  final String? description;

  bool get isEmpty => entries.isEmpty;

  factory SongRanking.fromJson(Map<String, dynamic> json) {
    return SongRanking(
      entries: asList(json['info'])
          .whereType<Map>()
          .map((item) => SongRankingEntry.fromJson(asMap(item)))
          .where((entry) => entry.platformName.isNotEmpty)
          .toList(),
      platformNum: asInt(json['platform_num']),
      platformTotal: asInt(json['platform_total']),
      title: asString(json['title1']),
      description: asString(json['title2']),
    );
  }
}

/// 场景音乐里的一个细分标签（`/scene/lists` 的 `music_tag.module_extra`）。
class SceneTag {
  const SceneTag({required this.tagId, required this.name, this.pic});

  final String tagId;
  final String name;
  final String? pic;

  factory SceneTag.fromJson(Map<String, dynamic> json) {
    return SceneTag(
      tagId: asString(json['tag_id']) ?? '',
      name: asString(json['tag_name']) ?? '',
      pic: normalizeImageUrl(_firstUrl(json['pic']), size: 300),
    );
  }
}

/// 场景音乐模块（如「催眠/纯音/雨声」「DJ/流行/嗨歌」）。
class SceneModule {
  const SceneModule({
    required this.id,
    required this.label,
    this.title,
    this.intro,
    this.icon,
    this.pic,
    this.bgPic,
    this.backgroundColor,
    this.tags = const [],
  });

  /// 接口的 `music_tag.module_id`，`/scene/audio/list` 的 `id`/`module_id`。
  final String id;

  /// 展示用名称（`label`，缺省时回退 `title`）。
  final String label;
  final String? title;
  final String? intro;
  final String? icon;
  final String? pic;

  /// 场景横版全出血海报图（`bg_pic`，约 720×470 / 1.53:1）。
  final String? bgPic;

  /// 模块主色（接口给的十六进制字符串，可能缺失或非法）。
  final String? backgroundColor;

  final List<SceneTag> tags;

  /// 首页场景卡片优先使用横版全出血海报 `bg_pic`，缺失时回退 `pic`。
  String? get posterUrl {
    final bg = bgPic?.trim();
    if (bg != null && bg.isNotEmpty) return bg;
    final fallback = pic?.trim();
    return fallback != null && fallback.isNotEmpty ? fallback : null;
  }

  factory SceneModule.fromJson(Map<String, dynamic> json) {
    final musicTag = asMap(json['music_tag']);
    final moduleId =
        asString(musicTag['module_id']) ?? asString(json['scene_id']) ?? '';
    final bgPic = _firstUrl(json['bg_pic']);
    return SceneModule(
      id: moduleId,
      label:
          asString(json['label']) ??
          asString(json['title']) ??
          asString(json['scene_name']) ??
          '场景',
      title: asString(json['title']),
      intro: asString(json['intro']),
      icon: _firstUrl(json['icon']),
      pic: _firstUrl(json['pic']) ?? bgPic,
      bgPic: bgPic,
      backgroundColor: asString(json['color']),
      tags: asList(musicTag['module_extra'])
          .whereType<Map>()
          .map((item) => SceneTag.fromJson(asMap(item)))
          .where((tag) => tag.tagId.isNotEmpty && tag.name.isNotEmpty)
          .toList(),
    );
  }
}

/// 歌手列表的筛选选项（`/singer/list` 的 `enu_list`）。
class SingerFilterOption {
  const SingerFilterOption({
    required this.key,
    required this.label,
    this.musician,
  });

  final int key;
  final String label;

  /// 非 0 表示「音乐人」这类特殊入口。
  final int? musician;

  bool get isMusician => (musician ?? 0) != 0;

  factory SingerFilterOption.fromJson(Map<String, dynamic> json) {
    return SingerFilterOption(
      key: asInt(json['key']) ?? 0,
      label: asString(json['value']) ?? '',
      musician: asInt(json['musician']),
    );
  }
}

/// 歌手列表里的一个歌手（`/singer/list`）。
class SingerListItem {
  const SingerListItem({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.songCount,
    this.albumCount,
    this.mvCount,
    this.fansCount,
  });

  final String id;
  final String name;
  final String? avatarUrl;
  final int? songCount;
  final int? albumCount;
  final int? mvCount;
  final int? fansCount;

  factory SingerListItem.fromJson(Map<String, dynamic> json) {
    return SingerListItem(
      id: asString(json['singerid']) ?? asString(json['author_id']) ?? '',
      name:
          asString(json['singername']) ??
          asString(json['author_name']) ??
          '未知歌手',
      avatarUrl: normalizeImageUrl(
        asString(json['imgurl']) ??
            asString(asMap(json['dycover'])['first_frame_image']),
      ),
      songCount: asInt(json['songcount']),
      albumCount: asInt(json['albumcount']),
      mvCount: asInt(json['mvcount']),
      fansCount: asInt(json['fanscount']),
    );
  }

  ArtistRef toArtistRef() =>
      ArtistRef(id: id, name: name, avatarUrl: avatarUrl);
}

/// 一组歌手：热门或某个字母（`/singer/list` 的 `info` 项）。
class SingerListGroup {
  const SingerListGroup({required this.title, this.singers = const []});

  final String title;
  final List<SingerListItem> singers;

  factory SingerListGroup.fromJson(Map<String, dynamic> json) {
    return SingerListGroup(
      title: asString(json['title']) ?? '热门',
      singers: asList(json['singer'])
          .whereType<Map>()
          .map((item) => SingerListItem.fromJson(asMap(item)))
          .where((singer) => singer.id.isNotEmpty && singer.name.isNotEmpty)
          .toList(),
    );
  }
}

/// `/singer/list` 的完整结果：歌手分组与筛选项。
class SingerListResult {
  const SingerListResult({
    this.groups = const [],
    this.types = const [],
    this.sexTypes = const [],
  });

  final List<SingerListGroup> groups;

  /// 地区 / 类型筛选（`type` 参数）。
  final List<SingerFilterOption> types;

  /// 性别筛选（`sextype` 参数）。
  final List<SingerFilterOption> sexTypes;

  factory SingerListResult.fromJson(Map<String, dynamic> json) {
    final enu = asMap(json['enu_list']);
    return SingerListResult(
      groups: asList(json['info'])
          .whereType<Map>()
          .map((item) => SingerListGroup.fromJson(asMap(item)))
          .where((group) => group.singers.isNotEmpty)
          .toList(),
      types: asList(enu['types'])
          .whereType<Map>()
          .map((item) => SingerFilterOption.fromJson(asMap(item)))
          .where((option) => option.label.isNotEmpty)
          .toList(),
      sexTypes: asList(enu['sextypes'])
          .whereType<Map>()
          .map((item) => SingerFilterOption.fromJson(asMap(item)))
          .where((option) => option.label.isNotEmpty)
          .toList(),
    );
  }
}
