import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/music_models.dart';
import '../services/download_ownership.dart';
import '../services/download_service.dart';
import '../services/download_metadata_writer.dart';
import '../services/music_api.dart';

/// 下载状态枚举。
enum DownloadStatus { notDownloaded, downloading, downloaded, failed }

/// 批量下载结果统计。
class BatchDownloadResult {
  const BatchDownloadResult({
    required this.enqueued,
    required this.skipped,
    required this.failed,
    this.cancelled = 0,
  });

  /// 成功加入下载队列的歌曲数。
  final int enqueued;

  /// 跳过的歌曲数（已下载或已在下载中）。
  final int skipped;

  /// 加入队列失败（无播放地址/网络错误）的歌曲数。
  final int failed;

  /// 已开始解析，但在提交传输前被取消的歌曲数。
  final int cancelled;

  int get total => enqueued + skipped + failed + cancelled;
}

/// 下载条目。
class DownloadEntry {
  const DownloadEntry({
    required this.song,
    required this.quality,
    required this.status,
    this.progress = 0,
    this.filePath,
    this.error,
    this.downloadedAt,
    this.discovered = false,
    this.ownership,
  });

  final Song song;
  final AudioQuality quality;
  final DownloadStatus status;
  final double progress;
  final String? filePath;
  final String? error;
  final DateTime? downloadedAt;
  final bool discovered;
  final DownloadOwnership? ownership;

  DownloadEntry copyWith({
    DownloadStatus? status,
    double? progress,
    String? filePath,
    String? error,
    DateTime? downloadedAt,
  }) {
    return DownloadEntry(
      song: song,
      quality: quality,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      filePath: filePath ?? this.filePath,
      error: error,
      downloadedAt: downloadedAt ?? this.downloadedAt,
      discovered: discovered,
      ownership: ownership,
    );
  }
}

/// 播放缓存条目。
class PlayCacheEntry {
  const PlayCacheEntry({
    required this.cacheKey,
    required this.song,
    required this.quality,
    required this.filePath,
    required this.size,
    required this.cachedAt,
  });

  final String cacheKey;
  final Song song;
  final AudioQuality quality;
  final String filePath;
  final int size;
  final DateTime cachedAt;
}

/// 下载与播放缓存控制器。
///
/// 管理用户主动下载（持久目录）和播放缓存（临时目录）。
/// 下载状态通过 [DownloadStatus] + [entryFor] 查询，UI 用 AnimatedBuilder 监听。
class DownloadController extends ChangeNotifier {
  DownloadController(this._service, this._api);

  final DownloadService _service;
  final MusicApi _api;

  static const _downloadsIndexKey = 'ka_music_downloads_index';
  static const _playCacheIndexKey = 'ka_music_play_cache_index';
  static const _playCacheLimitKey = 'settings.play_cache_limit';
  static const _saveLyricsFileKey = 'settings.download_save_lyrics_file';
  static const _downloadTitleFirstKey = 'settings.download_name_title_first';
  static const _playbackFileCheckTimeout = Duration(milliseconds: 400);

  final Map<String, DownloadEntry> _downloads = {}; // key = hash
  final Map<String, PlayCacheEntry> _playCache = {}; // key = hash_quality
  final Map<String, Object> _downloadAttempts = {};
  final Map<String, Future<void>> _transferTails = {};
  // 暂不可用的索引仍参与持久化，外部发现的歌曲只保留在内存中。
  final _unavailable = <String, DownloadEntry>{};
  final _discovered = <String, DownloadEntry>{};
  // 首次观察旧记录时只保存变更线索，绝不补写 ownership。
  final _playbackStamps = <String, String>{};
  int _scanRevision = 0;
  bool _scanning = false;
  bool get scanning => _scanning;
  bool _partialScan = false;
  bool get partialScan => _partialScan || _unavailable.isNotEmpty;
  bool get hasReplacedDownloads => _unavailable.values.any(
    (entry) => _discovered.containsKey(entry.filePath),
  );
  final _pendingFiles = <String>{};
  int _metadataRunning = 0;
  final List<Completer<void>> _metadataWaiters = [];
  Future<void>? _initializationFuture;
  final Completer<void> _downloadIndexReady = Completer<void>();

  int _playCacheLimit = 300 * 1024 * 1024; // 默认 300MB
  int get playCacheLimit => _playCacheLimit;

  bool _saveLyricsFile = false;
  bool get saveLyricsFile => _saveLyricsFile;

  bool _downloadTitleFirst = false;

  /// 下载文件名顺序：false =「歌手-歌曲名」（默认），true =「歌曲名-歌手」。
  bool get downloadTitleFirst => _downloadTitleFirst;

  Future<void> setDownloadTitleFirst(bool enabled) async {
    if (_downloadTitleFirst == enabled) return;
    _downloadTitleFirst = enabled;
    _service.titleFirst = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_downloadTitleFirstKey, enabled);
    notifyListeners();
  }

  /// Embedding is always attempted; this also keeps a portable UTF-8 LRC copy.
  Future<void> setSaveLyricsFile(bool enabled) async {
    _saveLyricsFile = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_saveLyricsFileKey, enabled);
    notifyListeners();
  }

  Future<void> setPlayCacheLimit(int limitInBytes) async {
    _playCacheLimit = limitInBytes;
    if (limitInBytes == 0) await cancelActivePlayCache();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_playCacheLimitKey, limitInBytes);
    notifyListeners();
    await _prunePlayCache(excludePaths: const {});
  }

  /// 启动时加载索引并校验文件存在性。
  Future<void> initialize() {
    return _initializationFuture ??= _initialize();
  }

  Future<void> _initialize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _playCacheLimit = prefs.getInt(_playCacheLimitKey) ?? (300 * 1024 * 1024);
      _saveLyricsFile = prefs.getBool(_saveLyricsFileKey) ?? false;
      _downloadTitleFirst = prefs.getBool(_downloadTitleFirstKey) ?? false;
      _service.titleFirst = _downloadTitleFirst;
      await _loadDownloads();
      if (_loadPlayCache(prefs)) await _persistPlayCache();
    } catch (error) {
      debugPrint('[KA Music] Failed to restore download index: $error');
    } finally {
      if (!_downloadIndexReady.isCompleted) {
        _downloadIndexReady.complete();
      }
    }

    // 下载索引已经可供播放查询后，再在后台校验磁盘文件。部分旧版本保存的
    // 沙盒路径在覆盖安装后可能变成慢 I/O；它不能继续阻塞点歌或下一曲。
    final scan = rescanDownloads();

    // 首次播放前只解码索引；文件检查和 LRU 不阻塞点歌。
    try {
      await _prunePlayCache(excludePaths: const {});
    } catch (error) {
      debugPrint('[KA Music] Failed to restore play cache: $error');
    }
    await scan;
  }

  Future<void> _loadDownloads() async {
    final prefs = await SharedPreferences.getInstance();
    for (final item in _indexRows(prefs, _downloadsIndexKey)) {
      try {
        final song = Song.fromCache(
          (item['song'] as Map).cast<String, dynamic>(),
        );
        final quality = AudioQuality.fromApiValue(item['quality'] as String?);
        final filePath = item['filePath'] as String?;
        if (song.source == SongSource.local ||
            filePath == null ||
            filePath.isEmpty ||
            song.hash.trim().isEmpty) {
          continue;
        }
        final downloadedAtStr = item['downloadedAt'] as String?;
        final key = _downloadKey(song);
        final stamp = item['playbackStamp'];
        if (stamp is String && stamp.isNotEmpty) _playbackStamps[key] = stamp;
        _downloads[key] = DownloadEntry(
          song: song,
          quality: quality,
          status: DownloadStatus.downloaded,
          filePath: filePath,
          ownership: DownloadOwnership.fromCache(item['ownership']),
          downloadedAt: downloadedAtStr != null
              ? DateTime.tryParse(downloadedAtStr)
              : null,
        );
      } catch (error) {
        debugPrint('[Download] 跳过损坏的下载记录: $error');
      }
    }
  }

  /// 切换目录或权限时允许发起新扫描，旧结果不得覆盖新结果。
  Future<void> rescanDownloads() async {
    if (!_downloadIndexReady.isCompleted) {
      await initialize();
      return;
    }
    final revision = ++_scanRevision;
    _scanning = true;
    notifyListeners();
    try {
      var stampsChanged = false;
      var checkFailed = false;
      final entries = {..._downloads, ..._unavailable};
      for (final item in entries.entries) {
        final entry = item.value;
        if (entry.status != DownloadStatus.downloaded ||
            entry.filePath == null) {
          continue;
        }
        final key = item.key;
        final check = await _checkDownload(key, entry, scanning: true);
        if (revision != _scanRevision) return;
        if (check == null) {
          checkFailed = true;
          continue;
        }
        if (!check.matches) {
          _markUnavailable(key, entry);
          continue;
        }
        if (identical(_unavailable[key], entry) &&
            _downloads[key]?.status != DownloadStatus.downloading) {
          _downloads[key] = entry;
          _downloadAttempts.remove(key);
          _unavailable.remove(key);
        }
        if (identical(_downloads[key], entry) &&
            _playbackStamps[key] != check.stamp) {
          _playbackStamps[key] = check.stamp!;
          stampsChanged = true;
        }
      }
      if (stampsChanged) await _persistDownloads();
      final found = await _service.discover({
        ..._pendingFiles,
        ..._playCache.values.map((e) => e.filePath),
        ..._downloads.values.map((e) => e.filePath).whereType<String>(),
      });
      if (revision != _scanRevision) return;
      final occupied = {
        ..._pendingFiles,
        ..._playCache.values.map((e) => e.filePath),
        ..._downloads.values.map((e) => e.filePath),
      };
      _discovered.clear();
      for (final song in found.songs) {
        if (occupied.contains(song.id)) continue;
        _discovered[song.id] = DownloadEntry(
          song: song,
          quality: AudioQuality.standard,
          status: DownloadStatus.downloaded,
          filePath: song.id,
          discovered: true,
        );
      }
      _partialScan = found.partial || checkFailed;
    } catch (error) {
      if (revision == _scanRevision) _partialScan = true;
      debugPrint('[Download] 扫描失败: $error');
    } finally {
      if (revision == _scanRevision) {
        _scanning = false;
        notifyListeners();
      }
    }
  }

  void _markUnavailable(String key, DownloadEntry entry) {
    if (!identical(_downloads[key], entry)) return;
    _unavailable[key] = entry;
    _downloads.remove(key);
  }

  @override
  void dispose() {
    _scanRevision++;
    super.dispose();
  }

  // 同一路径不能同时归下载和可清理缓存管理。冲突项必须从缓存索引持久移除，
  // 否则移除旧下载记录并重启后，下一次清缓存仍可能误删保留的文件。
  bool _loadPlayCache(SharedPreferences prefs) {
    final managed = _downloads.values.map((e) => e.filePath).toSet();
    var conflict = false;
    for (final item in _indexRows(prefs, _playCacheIndexKey)) {
      try {
        final cacheKey = item['cacheKey'] as String?;
        final path = item['filePath'] as String?;
        if (path == null ||
            path.isEmpty ||
            cacheKey == null ||
            cacheKey.isEmpty) {
          continue;
        }
        if (managed.contains(path)) {
          conflict = true;
          continue;
        }
        _playCache[cacheKey] = PlayCacheEntry(
          cacheKey: cacheKey,
          song: Song.fromCache(item['song'] as Map<String, dynamic>),
          quality: AudioQuality.fromApiValue(item['quality'] as String?),
          filePath: path,
          size: (item['size'] as int?) ?? 0,
          cachedAt:
              DateTime.tryParse(item['cachedAt'] as String? ?? '') ??
              DateTime.now(),
        );
      } catch (error) {
        debugPrint('[Download] 跳过损坏的播放缓存记录: $error');
      }
    }
    return conflict;
  }

  Iterable<Map<String, dynamic>> _indexRows(
    SharedPreferences prefs,
    String key,
  ) {
    try {
      final list = jsonDecode(prefs.getString(key) ?? '[]');
      if (list is List) return list.whereType<Map<String, dynamic>>();
    } catch (error) {
      debugPrint('[Download] 索引读取失败 $key: $error');
    }
    return const [];
  }

  Future<void> _persistDownloads() async {
    final prefs = await SharedPreferences.getInstance();
    final list = [..._unavailable.values, ..._downloads.values]
        .where((e) => e.status == DownloadStatus.downloaded)
        .map(
          (e) => {
            'song': e.song.toCache(),
            'quality': e.quality.apiValue,
            'filePath': e.filePath,
            'downloadedAt': e.downloadedAt?.toIso8601String(),
            if (e.ownership != null) 'ownership': e.ownership!.toCache(),
            'playbackStamp': ?_playbackStamps[_downloadKey(e.song)],
          },
        )
        .toList();
    await prefs.setString(_downloadsIndexKey, jsonEncode(list));
  }

  Future<void> _persistPlayCache() async {
    final prefs = await SharedPreferences.getInstance();
    final list = _playCache.values
        .map(
          (e) => {
            'cacheKey': e.cacheKey,
            'song': e.song.toCache(),
            'quality': e.quality.apiValue,
            'filePath': e.filePath,
            'size': e.size,
            'cachedAt': e.cachedAt.toIso8601String(),
          },
        )
        .toList();
    await prefs.setString(_playCacheIndexKey, jsonEncode(list));
  }

  // ===== 查询 =====

  String _downloadKey(Song song) => song.hash.trim().toLowerCase();

  /// 返回可播放的本地文件路径。
  ///
  /// 用户主动下载的文件不受当前音质设置限制，始终优先于网络地址；播放缓存
  /// 仍按当前音质匹配。查询前会等待启动索引恢复，并再次校验文件仍然存在。
  Future<String?> localPathFor(Song song, AudioQuality quality) async {
    unawaited(initialize());
    if (!_downloadIndexReady.isCompleted) {
      try {
        await _downloadIndexReady.future.timeout(_playbackFileCheckTimeout);
      } on TimeoutException {
        debugPrint(
          '[KA Music][playback] download-index timeout; use network source',
        );
        return null;
      }
    }
    if (song.source == SongSource.local) {
      return (await _fileSizeForPlayback(song.id) ?? 0) > 0 ? song.id : null;
    }
    final key = _service.cacheKeyFor(song, quality);
    // 手动下载优先：即使当前切换了音质，也直接播放已有的完整本地文件。
    final downloadKey = _downloadKey(song);
    final download = _downloads[downloadKey];
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null) {
      final check = await _checkDownload(downloadKey, download!);
      if (identical(_downloads[downloadKey], download)) {
        if (check?.matches == true) return download.filePath;
        if (check != null) {
          _markUnavailable(downloadKey, download);
          notifyListeners();
        }
      }
    }
    // 其次使用与当前音质一致的播放缓存。
    final cache = _playCache[key];
    if (cache != null) {
      final size = await _fileSizeForPlayback(cache.filePath);
      if (size != null && size > 0) {
        return cache.filePath;
      }
      if (size == null) return null;
      _playCache.remove(key);
      notifyListeners();
      await _persistPlayCache();
    }
    return null;
  }

  // null 表示读取异常，不能因此丢弃原记录。目录扫描只复核变化的
  // 文件；实际点播、确认重复下载和恢复原件时必须核对已有摘要。
  Future<({bool matches, String? stamp})?> _checkDownload(
    String key,
    DownloadEntry entry, {
    bool scanning = false,
  }) async {
    final path = entry.filePath!;
    Future<String?> stamp() =>
        _service.downloadStamp(path).timeout(_playbackFileCheckTimeout);
    try {
      final before = await stamp();
      if (before == null) return (matches: false, stamp: null);
      final previous = _playbackStamps[key];
      final ownership = entry.ownership;
      if (ownership == null) {
        return (matches: previous == null || previous == before, stamp: before);
      }
      if (scanning && previous == before && identical(_downloads[key], entry)) {
        return (matches: true, stamp: before);
      }
      final matches = await ownership.matchesAudio(
        path,
        _playbackFileCheckTimeout,
      );
      return (matches: matches && await stamp() == before, stamp: before);
    } catch (error) {
      debugPrint('[Download] 无法核对本地音频: $error');
      return null;
    }
  }

  Future<int?> _fileSizeForPlayback(String path) async {
    try {
      return await _service.fileSize(path).timeout(_playbackFileCheckTimeout);
    } on TimeoutException {
      debugPrint(
        '[KA Music][playback] local-file check timeout; use network source',
      );
      return null;
    } catch (error) {
      debugPrint(
        '[KA Music][playback] local-file check failed; use network source: '
        '$error',
      );
      return null;
    }
  }

  bool isDownloaded(Song song) =>
      entryFor(song)?.status == DownloadStatus.downloaded;

  DownloadEntry? entryFor(Song song) => song.source == SongSource.local
      ? _discovered[song.id]
      : _downloads[_downloadKey(song)];

  List<Song> get downloadedSongs => downloadEntries
      .where((e) => e.status == DownloadStatus.downloaded)
      .map((e) => e.song)
      .toList();

  List<DownloadEntry> get downloadEntries => [
    ..._downloads.values,
    ..._discovered.values,
  ];

  List<PlayCacheEntry> get playCacheEntries => _playCache.values.toList();

  /// 按列表中的音频文件统计，包含原下载目录中仍可播放的记录。
  Future<int> getDownloadDirSize() async {
    await initialize();
    var total = 0;
    final paths = downloadEntries
        .map((e) => e.filePath)
        .whereType<String>()
        .toSet();
    for (final path in paths) {
      total += await _fileSizeForPlayback(path) ?? 0;
    }
    return total;
  }

  /// 统计范围与清理范围一致，不把同目录的其他文件算入缓存。
  Future<int> getPlayCacheDirSize() async {
    await initialize();
    var bytes = 0;
    for (final path in _playCache.values.map((e) => e.filePath).toSet()) {
      bytes += await _fileSizeForPlayback(path) ?? 0;
    }
    return bytes;
  }

  // ===== 下载操作 =====

  Future<Object?> _beginDownload(Song song, AudioQuality quality) async {
    if (song.source == SongSource.local) return null;
    if (!_downloadIndexReady.isCompleted) {
      unawaited(initialize());
      await _downloadIndexReady.future;
    }
    final key = _downloadKey(song);
    final existing = _downloads[key];
    if (existing?.status == DownloadStatus.downloading) return null;
    if (existing?.status == DownloadStatus.downloaded) {
      final check = await _checkDownload(key, existing!);
      if (check?.matches != false || !identical(_downloads[key], existing)) {
        return null;
      }
      _markUnavailable(key, existing);
    }
    final attempt = Object();
    _downloadAttempts[key] = attempt;
    _downloads[key] = DownloadEntry(
      song: song,
      quality: quality,
      status: DownloadStatus.downloading,
    );
    notifyListeners();
    return attempt;
  }

  /// 用户主动下载歌曲。
  Future<void> download(Song song, AudioQuality quality) async {
    final key = _downloadKey(song);
    final attempt = await _beginDownload(song, quality);
    if (attempt == null) return;
    try {
      final playUrl = song.source == SongSource.netease
          ? await _resolveNeteaseDownloadUrl(song, quality)
          : await _api.songUrl(song, quality: quality);
      if (_downloadAttempts[key] != attempt) return;
      if (playUrl.url.isEmpty) {
        throw Exception('这首歌暂时没有可播放地址');
      }
      await _transfer(song, quality, playUrl.url, attempt);
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return;
      _downloads[key] = DownloadEntry(
        song: song,
        quality: quality,
        status: DownloadStatus.failed,
        error: error.toString(),
      );
      notifyListeners();
    }
  }

  /// 批量下载：把一组歌曲一次性加入现有下载队列。
  ///
  /// - 已下载、正在下载的歌曲自动跳过；
  /// - 播放地址解析失败或无地址的歌曲进入失败列表，可单独重试；
  /// - 地址解析采用有限并发（4 路），避免一次性发起大量请求；
  /// - 文件传输复用 [DownloadService] 的并发队列（上限
  ///   [AppConfig.maxConcurrentDownloads]），支持进度与断点续传。
  Future<BatchDownloadResult> enqueueBatch(
    List<Song> songs,
    AudioQuality quality,
  ) async {
    const urlConcurrency = 4;
    var enqueued = 0;
    var skipped = 0;
    var failed = 0;
    var cancelled = 0;
    var cursor = 0;

    Future<void> worker() async {
      while (cursor < songs.length) {
        final song = songs[cursor++];
        final key = _downloadKey(song);
        final attempt = await _beginDownload(song, quality);
        if (attempt == null) {
          skipped++;
          continue;
        }
        try {
          final playUrl = song.source == SongSource.netease
              ? await _resolveNeteaseDownloadUrl(song, quality)
              : await _api.songUrl(song, quality: quality);
          if (_downloadAttempts[key] != attempt) {
            cancelled++;
            continue;
          }
          if (playUrl.url.isEmpty) {
            _downloads[key] = DownloadEntry(
              song: song,
              quality: quality,
              status: DownloadStatus.failed,
              error: '这首歌暂时没有可播放地址',
            );
            notifyListeners();
            failed++;
            continue;
          }
          enqueued++;
          unawaited(_transfer(song, quality, playUrl.url, attempt));
        } catch (error) {
          if (_downloadAttempts[key] != attempt) {
            cancelled++;
            continue;
          }
          _downloads[key] = DownloadEntry(
            song: song,
            quality: quality,
            status: DownloadStatus.failed,
            error: error.toString(),
          );
          notifyListeners();
          failed++;
        }
      }
    }

    final workerCount = songs.length < urlConcurrency
        ? songs.length
        : urlConcurrency;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    return BatchDownloadResult(
      enqueued: enqueued,
      skipped: skipped,
      failed: failed,
      cancelled: cancelled,
    );
  }

  /// 文件传输（播放地址已解析）。成功后写入已下载索引，失败进入失败列表。
  Future<void> _transfer(
    Song song,
    AudioQuality quality,
    String url,
    Object attempt,
  ) async {
    final key = _downloadKey(song);
    // A cancelled finalizer must finish its atomic replacement before a retry
    // can download/tag the same path. Only the current attempt may publish it.
    final previous = _transferTails[key];
    final done = Completer<void>();
    _transferTails[key] = done.future;
    try {
      if (previous != null) await previous;
      if (_downloadAttempts[key] != attempt) return;
      await _runTransfer(song, quality, url, attempt);
    } finally {
      done.complete();
      if (identical(_transferTails[key], done.future)) {
        _transferTails.remove(key);
      }
    }
  }

  Future<void> _runTransfer(
    Song song,
    AudioQuality quality,
    String url,
    Object attempt,
  ) async {
    final key = _downloadKey(song);
    String? created;
    String? lyricsSha256;
    DownloadOwnership? ownership;
    try {
      final path = await _service.download(
        song: song,
        quality: quality,
        url: url,
        onProgress: (received, total) {
          final progress = total > 0 ? received / total : 0.0;
          final entry = _downloads[key];
          if (_downloadAttempts[key] == attempt &&
              entry?.status == DownloadStatus.downloading) {
            _downloads[key] = entry!.copyWith(progress: progress);
            notifyListeners();
          }
        },
      );
      created = path;
      _pendingFiles.add(path);
      if (_downloadAttempts[key] != attempt) return;
      // Batch URL resolution queues rapidly. Limit enrichment + cover/tag work
      // independently so it cannot fan out to an entire playlist at once.
      await _acquireMetadataSlot();
      late ({Song song, String lyrics}) metadata;
      try {
        if (_downloadAttempts[key] != attempt) return;
        metadata = await _prepareDownloadMetadata(song);
        if (_downloadAttempts[key] != attempt) return;
        final prefs = await SharedPreferences.getInstance();
        if (_downloadAttempts[key] != attempt) return;
        final result = await _service.writeDownloadMetadata(
          filePath: path,
          song: metadata.song,
          lyricsText: metadata.lyrics,
          saveLyricsFile: prefs.getBool(_saveLyricsFileKey) ?? false,
        );
        lyricsSha256 = result.lyricsSha256;
        ownership = await DownloadOwnership.capture(path, lyricsSha256);
      } finally {
        _releaseMetadataSlot();
      }
      final stamp = await _service.downloadStamp(path);
      if (_downloadAttempts[key] != attempt) return;
      if (stamp == null) throw StateError('下载文件已不可用');
      _unavailable.remove(key);
      _playbackStamps[key] = stamp;
      _discovered.remove(path);
      _downloads[key] = DownloadEntry(
        song: metadata.song,
        quality: quality,
        status: DownloadStatus.downloaded,
        progress: 1,
        filePath: path,
        downloadedAt: DateTime.now(),
        ownership: ownership,
      );
      notifyListeners();
      await _persistDownloads();
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return;
      _downloads[key] = DownloadEntry(
        song: song,
        quality: quality,
        status: DownloadStatus.failed,
        error: error.toString(),
      );
      notifyListeners();
    } finally {
      if (created != null) {
        try {
          // 服务层只返回本次新建的路径；取消后回收本次文件，保留之前的下载。
          if (_downloadAttempts[key] != attempt) {
            if (ownership != null) {
              await ownership.remove(created);
            } else {
              await _service.deleteFile(created);
              await DownloadOwnership.removeLyrics(created, lyricsSha256);
            }
          }
        } on Exception catch (error) {
          debugPrint('[Download] 无法清理已取消文件: $error');
        } finally {
          _pendingFiles.remove(created);
        }
      }
      if (_downloadAttempts[key] == attempt) _downloadAttempts.remove(key);
    }
  }

  Future<void> _acquireMetadataSlot() async {
    if (_metadataRunning < 3) {
      _metadataRunning++;
      return;
    }
    final ready = Completer<void>();
    _metadataWaiters.add(ready);
    await ready.future;
  }

  void _releaseMetadataSlot() {
    if (_metadataWaiters.isNotEmpty) {
      _metadataWaiters.removeAt(0).complete();
    } else {
      _metadataRunning--;
    }
  }

  Future<({Song song, String lyrics})> _prepareDownloadMetadata(
    Song song,
  ) async {
    var enriched = song;
    try {
      final detail = await _api
          .songDetail(song)
          .timeout(const Duration(seconds: 6));
      if (detail != null) {
        enriched = Song(
          id: song.id,
          title: song.title,
          artist: song.artist,
          hash: song.hash,
          albumId: detail.albumId ?? song.albumId,
          albumAudioId: detail.albumAudioId ?? song.albumAudioId,
          albumName: detail.albumName?.isNotEmpty == true
              ? detail.albumName
              : song.albumName,
          coverUrl: detail.coverUrl?.isNotEmpty == true
              ? detail.coverUrl
              : song.coverUrl,
          duration: detail.duration ?? song.duration,
          releaseDate: detail.releaseDate ?? song.releaseDate,
          artists: song.artists,
          source: song.source,
          isCloudDrive: song.isCloudDrive,
          needsVip: song.needsVip,
        );
      }
    } catch (error) {
      debugPrint('[Download] Could not enrich song metadata: $error');
    }
    var text = '';
    try {
      final lyrics = await _api
          .lyrics(enriched)
          .timeout(const Duration(seconds: 8));
      text = downloadLyricsText(lyrics);
    } catch (error) {
      debugPrint('[Download] Could not fetch download lyrics: $error');
    }
    return (song: enriched, lyrics: text);
  }

  /// 网易云歌曲下载地址：与播放同走 wyy `/song/url`。
  ///
  /// 旧实现直接把 `ne_` hash 送给酷狗端点 `/song/url`，必然解析失败
  /// （表现为网易云歌曲点下载一律报「没有可播放地址」）。此处按源分流；
  /// VIP/版权曲、无版权、网络异常分别给出明确失败原因。
  Future<PlayUrl> _resolveNeteaseDownloadUrl(
    Song song,
    AudioQuality quality,
  ) async {
    final result = await _api.neteaseSongUrlDetailed(song, quality: quality);
    final url = result.playUrl;
    if (url == null || url.url.isEmpty) {
      throw Exception(result.userMessage);
    }
    return url;
  }

  /// 移除一条失败记录（从失败列表清除）。
  void removeFailed(Song song) {
    final key = _downloadKey(song);
    final entry = _downloads[key];
    if (entry?.status != DownloadStatus.failed) return;
    _downloads.remove(key);
    _downloadAttempts.remove(key);
    notifyListeners();
  }

  /// 取消下载。
  Future<void> cancelDownload(Song song) async {
    final downloadKey = _downloadKey(song);
    final entry = _downloads[downloadKey];
    if (entry?.status != DownloadStatus.downloading) return;
    final transferKey = _service.cacheKeyFor(song, entry!.quality);
    _downloadAttempts.remove(downloadKey);
    _downloads.remove(downloadKey);
    notifyListeners();
    await _service.cancel(transferKey);
  }

  /// 返回是否实际删除音频。旧索引没有归属凭据，仅移除记录。
  Future<bool> deleteDownload(Song song, {DownloadEntry? expected}) async {
    if (song.source == SongSource.local) return false;
    final key = _downloadKey(song);
    final entry = _downloads[key];
    if (entry == null ||
        entry.status != DownloadStatus.downloaded ||
        (expected != null && !identical(entry, expected))) {
      return false;
    }
    final retained = await _removeDownloads({key: entry});
    return retained == 0;
  }

  /// 清空当前已完成的下载，返回保留音频的记录数。
  Future<int> clearAllDownloads() async {
    if (!_downloadIndexReady.isCompleted) await initialize();
    return _removeDownloads({
      for (final item in _downloads.entries)
        if (item.value.status == DownloadStatus.downloaded)
          item.key: item.value,
    });
  }

  Future<int> _removeDownloads(Map<String, DownloadEntry> entries) async {
    var retained = 0;
    try {
      for (final item in entries.entries) {
        final entry = item.value;
        if (!identical(_downloads[item.key], entry)) continue;
        final deleted = await entry.ownership?.remove(entry.filePath!) ?? false;
        if (!deleted) retained++;
        if (identical(_downloads[item.key], entry)) {
          _downloads.remove(item.key);
          _playbackStamps.remove(item.key);
        }
        if (identical(_unavailable[item.key], entry)) {
          _unavailable.remove(item.key);
        }
      }
    } finally {
      notifyListeners();
      await _persistDownloads();
      if (retained > 0) await rescanDownloads();
    }
    return retained;
  }

  // ===== 播放缓存 =====

  String? _activePlayCacheKey;
  int _cacheRevision = 0;

  /// 取消当前正在进行的后台播放缓存传输（切歌时调用，避免快速切歌浪费流量）。
  Future<void> cancelActivePlayCache() async {
    final activeKey = _activePlayCacheKey;
    if (activeKey == null) return;
    _activePlayCacheKey = null;
    _cacheRevision++;
    _service.cancelCache(activeKey);
  }

  /// 后台缓存当前播放歌曲（稳定播放后调用）。url 来自 songUrl 结果。
  Future<void> cacheForPlayback(
    Song song,
    AudioQuality quality,
    String url,
  ) async {
    if (_playCacheLimit == 0 || song.source == SongSource.local) return;
    final key = _service.cacheKeyFor(song, quality);
    // 已有缓存或已下载/正在下载则跳过
    if (_playCache[key] != null) return;
    final downloadStatus = _downloads[_downloadKey(song)]?.status;
    if (downloadStatus == DownloadStatus.downloading ||
        downloadStatus == DownloadStatus.downloaded) {
      return;
    }

    if (_activePlayCacheKey == key) return;
    final previous = _activePlayCacheKey;
    if (previous != null) _service.cancelCache(previous);
    final revision = ++_cacheRevision;
    _activePlayCacheKey = key;

    try {
      final path = await _service.cacheForPlayback(
        song: song,
        quality: quality,
        url: url,
      );
      final size = await _service.fileSize(path);
      if (size <= 0) return;
      if (revision != _cacheRevision || _playCacheLimit == 0) {
        if (_playCache[key]?.filePath != path && _activePlayCacheKey != key) {
          await _service.deleteFile(path);
        }
        return;
      }
      _playCache[key] = PlayCacheEntry(
        cacheKey: key,
        song: song,
        quality: quality,
        filePath: path,
        size: size,
        cachedAt: DateTime.now(),
      );
      notifyListeners();
      await _persistPlayCache();
      // LRU 清理
      await _prunePlayCache(excludePaths: {path});
    } catch (_) {
      // 播放缓存失败静默忽略
    } finally {
      if (_cacheRevision == revision) {
        _activePlayCacheKey = null;
      }
    }
  }

  /// 清空所有播放缓存。
  Future<void> clearPlayCache() async {
    if (!_downloadIndexReady.isCompleted) await initialize();
    await cancelActivePlayCache();
    try {
      for (final entry in _playCache.values.toList()) {
        await _removeCachedFile(entry);
      }
    } finally {
      notifyListeners();
      await _persistPlayCache();
    }
  }

  /// 删除单首播放缓存。
  Future<void> deletePlayCache(Song song, AudioQuality quality) async {
    final key = _service.cacheKeyFor(song, quality);
    final entry = _playCache[key];
    if (entry != null) {
      await _removeCachedFile(entry);
      notifyListeners();
      await _persistPlayCache();
    }
  }

  Future<void> _removeCachedFile(PlayCacheEntry entry) async {
    if (!identical(_playCache[entry.cacheKey], entry)) return;
    await _service.deleteCacheFile(entry.filePath);
    if (identical(_playCache[entry.cacheKey], entry)) {
      _playCache.remove(entry.cacheKey);
    }
  }

  Future<void> _prunePlayCache({Set<String> excludePaths = const {}}) async {
    final entries =
        _playCache.values
            .map(
              (e) => (
                cacheKey: e.cacheKey,
                filePath: e.filePath,
                cachedAt: e.cachedAt,
              ),
            )
            .toList()
          ..sort((a, b) => a.cachedAt.compareTo(b.cachedAt));

    await _service.prunePlayCache(
      entries,
      maxBytes: _playCacheLimit,
      excludePaths: excludePaths,
    );

    // 清理后校验索引，移除已删除的条目
    var changed = false;
    for (final entry in entries) {
      final size = await _service.fileSize(entry.filePath);
      if (size == 0 &&
          !excludePaths.contains(entry.filePath) &&
          _playCache[entry.cacheKey]?.filePath == entry.filePath) {
        _playCache.remove(entry.cacheKey);
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
      await _persistPlayCache();
    }
  }

  /// 获取当前实际生效的下载目录绝对路径。
  Future<String> getDownloadDirPath() => _service.configuredDownloadPath();

  /// 获取用户自定义的下载目录（若未配置返回 null）。
  Future<String?> getCustomDownloadDir() => _service.getCustomDownloadDir();

  /// 设置或清除用户自定义下载目录。
  Future<void> setCustomDownloadDir(String? path) async {
    await _service.setCustomDownloadDir(path);
    await rescanDownloads();
  }
}
