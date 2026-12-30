import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/json_codec_offload.dart';
import '../models/music_models.dart';

/// 播放统计数据。
///
/// 包含累计播放次数、累计听歌时长、最常听歌手/歌曲 Top 10、首次播放时间。
/// 通过 [toJson]/[fromJson] 持久化到 SharedPreferences。
class PlaybackStats {
  const PlaybackStats({
    this.totalPlays = 0,
    this.totalListenTime = Duration.zero,
    this.artistPlayCount = const {},
    this.songPlayCount = const {},
    this.artistLabels = const {},
    this.songLabels = const {},
    this.firstPlayDate,
    this.prefetchAttempts = 0,
    this.prefetchHits = 0,
    this.adaptiveDowngrades = 0,
  });

  /// 累计播放次数（每次调用 recordPlay +1）。
  final int totalPlays;

  /// 累计听歌时长。
  final Duration totalListenTime;

  /// 歌手实体键（或旧版歌手名） -> 播放次数。
  final Map<String, int> artistPlayCount;

  /// 歌曲实体键（或旧版歌曲标题） -> 播放次数。
  final Map<String, int> songPlayCount;

  /// 歌手实体键 -> 展示名。
  final Map<String, String> artistLabels;

  /// 歌曲实体键 -> 展示名。
  final Map<String, String> songLabels;

  /// 首次播放时间（本地统计）。
  final DateTime? firstPlayDate;

  /// 下一首预取尝试次数（本地埋点，不外传）。
  final int prefetchAttempts;

  /// 预取命中次数（切歌时直接复用预热地址）。
  final int prefetchHits;

  /// 自适应降档次数（移动网络/蓝牙把无损降为 320K）。
  final int adaptiveDowngrades;

  /// 预取命中率（0~1）；未尝试过返回 null。
  double? get prefetchHitRate =>
      prefetchAttempts == 0 ? null : prefetchHits / prefetchAttempts;

  /// 返回歌手展示名（旧版直接以名称作键时原样返回）。
  String artistLabelFor(String key) => artistLabels[key] ?? key;

  /// 返回歌曲展示名（旧版直接以标题作键时原样返回）。
  String songLabelFor(String key) => songLabels[key] ?? key;

  PlaybackStats copyWith({
    int? totalPlays,
    Duration? totalListenTime,
    Map<String, int>? artistPlayCount,
    Map<String, int>? songPlayCount,
    Map<String, String>? artistLabels,
    Map<String, String>? songLabels,
    DateTime? firstPlayDate,
    int? prefetchAttempts,
    int? prefetchHits,
    int? adaptiveDowngrades,
  }) {
    return PlaybackStats(
      totalPlays: totalPlays ?? this.totalPlays,
      totalListenTime: totalListenTime ?? this.totalListenTime,
      artistPlayCount: artistPlayCount ?? this.artistPlayCount,
      songPlayCount: songPlayCount ?? this.songPlayCount,
      artistLabels: artistLabels ?? this.artistLabels,
      songLabels: songLabels ?? this.songLabels,
      firstPlayDate: firstPlayDate ?? this.firstPlayDate,
      prefetchAttempts: prefetchAttempts ?? this.prefetchAttempts,
      prefetchHits: prefetchHits ?? this.prefetchHits,
      adaptiveDowngrades: adaptiveDowngrades ?? this.adaptiveDowngrades,
    );
  }

  static Map<String, String> _parseLabels(Object? raw) {
    if (raw is! Map) return const {};
    final result = <String, String>{};
    for (final entry in raw.entries) {
      final k = entry.key?.toString();
      final v = entry.value?.toString();
      if (k != null && k.isNotEmpty && v != null && v.isNotEmpty) {
        result[k] = v;
      }
    }
    return Map<String, String>.unmodifiable(result);
  }

  factory PlaybackStats.fromJson(Map<String, dynamic> json) {
    final totalListenMs =
        json['totalListenMs'] as int? ??
        ((json['totalListenSeconds'] as int? ?? 0) * 1000);
    return PlaybackStats(
      totalPlays: json['totalPlays'] as int? ?? 0,
      totalListenTime: Duration(milliseconds: totalListenMs),
      artistPlayCount: Map<String, int>.unmodifiable(
        Map<String, int>.from(json['artistPlayCount'] as Map? ?? const {}),
      ),
      songPlayCount: Map<String, int>.unmodifiable(
        Map<String, int>.from(json['songPlayCount'] as Map? ?? const {}),
      ),
      artistLabels: _parseLabels(json['artistLabels']),
      songLabels: _parseLabels(json['songLabels']),
      firstPlayDate: json['firstPlayDate'] != null
          ? DateTime.fromMillisecondsSinceEpoch(json['firstPlayDate'] as int)
          : null,
      prefetchAttempts: json['prefetchAttempts'] as int? ?? 0,
      prefetchHits: json['prefetchHits'] as int? ?? 0,
      adaptiveDowngrades: json['adaptiveDowngrades'] as int? ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
    'totalPlays': totalPlays,
    'totalListenMs': totalListenTime.inMilliseconds,
    'artistPlayCount': artistPlayCount,
    'songPlayCount': songPlayCount,
    if (artistLabels.isNotEmpty) 'artistLabels': artistLabels,
    if (songLabels.isNotEmpty) 'songLabels': songLabels,
    'firstPlayDate': firstPlayDate?.millisecondsSinceEpoch,
    'prefetchAttempts': prefetchAttempts,
    'prefetchHits': prefetchHits,
    'adaptiveDowngrades': adaptiveDowngrades,
  };

  /// 格式化听歌时长为 "x小时y分钟"、"y分钟" 或 "z秒"。
  ///
  /// 不足 1 分钟时显示秒数：只显示「不足1分钟」会让用户以为统计没有增长。
  String get formattedListenTime {
    final h = totalListenTime.inHours;
    final m = totalListenTime.inMinutes.remainder(60);
    if (h > 0) return '$h小时$m分钟';
    if (m > 0) return '$m分钟';
    final seconds = totalListenTime.inSeconds;
    if (seconds > 0) return '$seconds秒';
    return '0秒';
  }

  static List<MapEntry<String, int>> _topN(Map<String, int> counts, int limit) {
    if (counts.isEmpty || limit <= 0) return const [];
    final top = <MapEntry<String, int>>[];
    for (final entry in counts.entries) {
      if (top.length < limit || entry.value > top.last.value) {
        var insertAt = top.length;
        while (insertAt > 0 && entry.value > top[insertAt - 1].value) {
          insertAt--;
        }
        if (insertAt < limit) {
          top.insert(insertAt, entry);
          if (top.length > limit) {
            top.removeLast();
          }
        }
      }
    }
    return top;
  }

  /// 最常听歌手 Top 10（O(N) 局部选择，避免全量排序）。
  List<MapEntry<String, int>> get topArtists => _topN(artistPlayCount, 10);

  /// 最常听歌曲 Top 10（O(N) 局部选择，避免全量排序）。
  List<MapEntry<String, int>> get topSongs => _topN(songPlayCount, 10);
}

/// 播放统计服务。
///
/// 提供本地播放统计的记录与查询：每次播放记 +1，每上报一次听歌时长同步累加。
///
/// 读取—修改—写回必须是串行的：切歌的 [recordPlay]、15 秒一次的时长落盘、
/// 暂停结算可能同时触发，并发执行会互相覆盖、把更新丢掉。
class PlaybackStatsService {
  PlaybackStatsService({this.listenFlushDelay = defaultListenFlushDelay});

  static const _key = 'playback_stats';

  /// 连续播放期间听歌时长的合并落盘间隔，避免每 15 秒全量序列化写入 SharedPreferences。
  static const Duration defaultListenFlushDelay = Duration(seconds: 60);

  final Duration listenFlushDelay;

  /// 尚未落盘的听歌时长缓冲（由 [addListenTime] with `immediate: false` 累加）。
  Duration _pendingListenTime = Duration.zero;
  Timer? _listenFlushTimer;

  /// 读写共用队列。SharedPreferences 在平台确认前就会改内存值，
  /// 此时打开统计页须等本次写入成功或回滚后再读取。
  static Future<void>? _operationChain;

  /// 按原始持久化字符串缓存已解码的统计对象，避免重复 jsonDecode。
  static String? _cachedRaw;
  static PlaybackStats? _cachedStats;

  /// 当前尚未落盘的缓冲听歌时长（用于诊断与测试）。
  Duration get pendingListenTime => _pendingListenTime;

  /// 读取当前统计；若有待合并的听歌时长会先尽力落盘再读取。无数据时返回空的 [PlaybackStats]。
  Future<PlaybackStats> getStats() async {
    if (_pendingListenTime > Duration.zero) {
      try {
        await flush();
      } catch (_) {}
    }
    return _serialize(_readStats);
  }

  Future<PlaybackStats> _readStats() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) {
      _cachedRaw = null;
      _cachedStats = null;
      return const PlaybackStats();
    }
    if (raw == _cachedRaw && _cachedStats != null) {
      return _cachedStats!;
    }
    try {
      final json = await JsonCodecOffload.decodeJson(raw);
      if (json is Map<String, dynamic>) {
        final parsed = PlaybackStats.fromJson(json);
        _cachedRaw = raw;
        _cachedStats = parsed;
        return parsed;
      }
    } catch (_) {}
    return const PlaybackStats();
  }

  static final _artistSplitRegExp = RegExp(r'\s*[/、,，&;；]\s*');

  /// 返回歌曲在播放统计中的规范实体键。
  static String songKeyFor(Song song) => _songEntity(song).key;

  /// 返回歌曲在播放统计中对应的所有歌手实体键。
  static List<String> artistKeysFor(Song song) => [
    for (final entry in _artistEntities(song)) entry.key,
  ];

  static ({String key, String label}) _songEntity(Song song) {
    final title = song.title.trim().isEmpty ? '未知歌曲' : song.title.trim();
    final artist = song.artist.trim();
    final label = (artist.isEmpty || artist == '未知艺人' || artist == '未知歌手')
        ? title
        : '$title - $artist';
    final source = song.source.name;
    final hash = song.hash.trim();
    if (hash.isNotEmpty) {
      final normalizedHash = song.source == SongSource.kugou
          ? hash.toLowerCase()
          : hash;
      return (key: '$source:$normalizedHash', label: label);
    }
    final id = song.id.trim();
    if (id.isNotEmpty) {
      return (key: '$source:$id', label: label);
    }
    return (key: '$source:${title.toLowerCase()}', label: label);
  }

  static List<({String key, String label})> _artistEntities(Song song) {
    final seen = <String>{};
    final result = <({String key, String label})>[];

    void addArtist(String id, String rawName) {
      final name = rawName.trim();
      if (name.isEmpty) return;
      final trimmedId = id.trim();
      final key = trimmedId.isNotEmpty
          ? 'id:$trimmedId'
          : 'name:${name.toLowerCase()}';
      if (seen.add(key)) {
        result.add((key: key, label: name));
      }
    }

    if (song.artists.isNotEmpty) {
      for (final artist in song.artists) {
        addArtist(artist.id, artist.name);
      }
    } else {
      final raw = song.artist.trim();
      if (raw.isNotEmpty) {
        for (final part in raw.split(_artistSplitRegExp)) {
          addArtist('', part);
        }
      }
    }
    if (result.isEmpty) {
      result.add((key: 'name:未知艺人', label: '未知艺人'));
    }
    return result;
  }

  /// 记录一次播放：完整保留全部歌手与歌曲累计次数，不截断历史明细，并顺带吸收待落盘听歌时长。
  Future<void> recordPlay(Song song) {
    final songEntry = _songEntity(song);
    final artistEntries = _artistEntities(song);
    _cancelListenFlushTimer();
    final absorbedListenTime = _pendingListenTime;
    _pendingListenTime = Duration.zero;
    return _serialize(() async {
      try {
        final stats = await _readStats();
        final artistCount = Map<String, int>.of(stats.artistPlayCount);
        final songCount = Map<String, int>.of(stats.songPlayCount);
        final artistLabels = Map<String, String>.of(stats.artistLabels);
        final songLabels = Map<String, String>.of(stats.songLabels);

        for (final artist in artistEntries) {
          artistCount[artist.key] = (artistCount[artist.key] ?? 0) + 1;
          artistLabels[artist.key] = artist.label;
        }
        songCount[songEntry.key] = (songCount[songEntry.key] ?? 0) + 1;
        songLabels[songEntry.key] = songEntry.label;

        await _save(
          stats.copyWith(
            totalPlays: stats.totalPlays + 1,
            totalListenTime: stats.totalListenTime + absorbedListenTime,
            artistPlayCount: Map<String, int>.unmodifiable(artistCount),
            songPlayCount: Map<String, int>.unmodifiable(songCount),
            artistLabels: Map<String, String>.unmodifiable(artistLabels),
            songLabels: Map<String, String>.unmodifiable(songLabels),
            firstPlayDate: stats.firstPlayDate ?? DateTime.now(),
          ),
        );
      } catch (_) {
        if (absorbedListenTime > Duration.zero) {
          _pendingListenTime += absorbedListenTime;
          _scheduleListenFlush();
        }
        rethrow;
      }
    });
  }

  /// 累加听歌时长。
  ///
  /// - [immediate] 为 `false` 时仅在内存合并缓冲并按 [listenFlushDelay] 延迟批量落盘，
  ///   消除连续播放时每 15 秒一次的全量 JSON 序列化与写入放大；
  /// - [immediate] 为 `true`（默认）时立刻将本次增量连同缓冲一并落盘。
  Future<void> addListenTime(Duration duration, {bool immediate = true}) {
    if (duration <= Duration.zero) return Future<void>.value();
    if (!immediate) {
      _pendingListenTime += duration;
      _scheduleListenFlush();
      return Future<void>.value();
    }
    _cancelListenFlushTimer();
    final buffered = _pendingListenTime;
    _pendingListenTime = Duration.zero;
    return _persistListenTime(duration + buffered, restoreOnError: buffered);
  }

  /// 立刻将尚未落盘的缓冲听歌时长写入持久化存储。
  Future<void> flush() {
    _cancelListenFlushTimer();
    final delta = _pendingListenTime;
    if (delta <= Duration.zero) return Future<void>.value();
    _pendingListenTime = Duration.zero;
    return _persistListenTime(delta, restoreOnError: delta);
  }

  /// 取消待落盘定时器，并尽力将剩余缓冲听歌时长写入持久化存储。
  Future<void> dispose() {
    _cancelListenFlushTimer();
    if (_pendingListenTime <= Duration.zero) {
      return Future<void>.value();
    }
    return flush().catchError((_) {});
  }

  Future<void> _persistListenTime(
    Duration totalDelta, {
    required Duration restoreOnError,
  }) {
    return _serialize(() async {
      try {
        final stats = await _readStats();
        await _save(
          stats.copyWith(totalListenTime: stats.totalListenTime + totalDelta),
        );
      } catch (_) {
        if (restoreOnError > Duration.zero) {
          _pendingListenTime += restoreOnError;
          _scheduleListenFlush();
        }
        rethrow;
      }
    });
  }

  void _scheduleListenFlush() {
    if (_listenFlushTimer != null) return;
    _listenFlushTimer = Timer(listenFlushDelay, () {
      _listenFlushTimer = null;
      unawaited(flush().catchError((_) {}));
    });
  }

  void _cancelListenFlushTimer() {
    _listenFlushTimer?.cancel();
    _listenFlushTimer = null;
  }

  /// 记录音质相关埋点（预取尝试/命中、自适应降档）。仅本地累加，顺带吸收待落盘听歌时长。
  Future<void> recordQualityOutcome({
    int prefetchAttempts = 0,
    int prefetchHits = 0,
    int adaptiveDowngrades = 0,
  }) {
    if (prefetchAttempts == 0 && prefetchHits == 0 && adaptiveDowngrades == 0) {
      return Future<void>.value();
    }
    _cancelListenFlushTimer();
    final absorbedListenTime = _pendingListenTime;
    _pendingListenTime = Duration.zero;
    return _serialize(() async {
      try {
        final stats = await _readStats();
        await _save(
          stats.copyWith(
            totalListenTime: stats.totalListenTime + absorbedListenTime,
            prefetchAttempts: stats.prefetchAttempts + prefetchAttempts,
            prefetchHits: stats.prefetchHits + prefetchHits,
            adaptiveDowngrades: stats.adaptiveDowngrades + adaptiveDowngrades,
          ),
        );
      } catch (_) {
        if (absorbedListenTime > Duration.zero) {
          _pendingListenTime += absorbedListenTime;
          _scheduleListenFlush();
        }
        rethrow;
      }
    });
  }

  /// 清空统计。
  Future<void> clear() {
    _cancelListenFlushTimer();
    return _serialize(() async {
      final prefs = await SharedPreferences.getInstance();
      await _removePref(prefs, _key);
      _pendingListenTime = Duration.zero;
      _cachedRaw = null;
      _cachedStats = null;
    });
  }

  static Future<T> _serialize<T>(Future<T> Function() operation) {
    final prev = _operationChain;
    final result = prev == null
        ? Future<T>.sync(operation)
        : prev.then((_) => operation());
    // 失败仍由调用方处理，后续读写可以在回滚后继续。
    final tail = result.then<void>((_) {}, onError: (Object _) {});
    _operationChain = tail;
    tail.whenComplete(() {
      if (identical(_operationChain, tail)) {
        _operationChain = null;
      }
    });
    return result;
  }

  // SharedPreferences 先改进程内缓存，再返回平台提交结果；写入被拒绝时只还原当前键，
  // 保持内存缓存与真实持久化状态一致。
  Future<void> _writePref(
    SharedPreferences prefs,
    String key,
    String data,
  ) async {
    final previous = prefs.getString(key);
    try {
      if (!await prefs.setString(key, data)) {
        throw StateError('无法保存播放统计 $key');
      }
    } catch (_) {
      try {
        if (previous == null) {
          await prefs.remove(key);
        } else {
          await prefs.setString(key, previous);
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _removePref(SharedPreferences prefs, String key) async {
    final previous = prefs.getString(key);
    try {
      if (!await prefs.remove(key)) {
        throw StateError('无法清除播放统计 $key');
      }
    } catch (_) {
      if (previous != null) {
        try {
          await prefs.setString(key, previous);
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<void> _save(PlaybackStats stats) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = await JsonCodecOffload.encodeJson(stats.toJson());
    await _writePref(prefs, _key, encoded);
    _cachedRaw = encoded;
    _cachedStats = stats;
  }
}
