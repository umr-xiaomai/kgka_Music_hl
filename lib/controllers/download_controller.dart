import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import '../services/download_file_verifier.dart';
import '../services/download_index.dart';
import '../services/download_ownership.dart';
import '../services/download_service.dart';
import '../services/download_metadata_writer.dart';
import '../services/music_api.dart';

export '../models/download_models.dart';

/// 下载与播放缓存控制器。
///
/// 管理用户主动下载（持久目录）和播放缓存（临时目录）。
/// 下载状态通过 [DownloadStatus] + [entryFor] 查询，UI 用 AnimatedBuilder 监听。
class DownloadController extends ChangeNotifier {
  DownloadController(this._service, this._api);

  final DownloadService _service;
  final MusicApi _api;
  final _index = DownloadIndex();
  late final _files = DownloadFileVerifier(_service, _index);

  static const _playCacheLimitKey = 'settings.play_cache_limit';
  static const _saveLyricsFileKey = 'settings.download_save_lyrics_file';
  static const _downloadTitleFirstKey = 'settings.download_name_title_first';
  final Map<String, Object> _downloadAttempts = {};
  final Map<String, Future<void>> _transferTails = {};
  int _scanRevision = 0;
  bool _scanning = false;
  bool get scanning => _scanning;
  bool _partialScan = false;
  bool get partialScan => _partialScan || _index.hasUnavailable;
  bool get hasReplacedDownloads => _index.hasReplacedDownloads;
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
      await _index.restore(prefs);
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
      final entries = _index.scanEntries;
      for (final item in entries.entries) {
        final entry = item.value;
        if (entry.status != DownloadStatus.downloaded ||
            entry.filePath == null) {
          continue;
        }
        final key = item.key;
        final check = await _files.check(entry, scanning: true);
        if (revision != _scanRevision) return;
        if (check == null) {
          checkFailed = true;
          continue;
        }
        if (!check.matches) {
          _index.markUnavailable(key, entry);
          continue;
        }
        if (_index.restoreAvailable(key, entry)) _downloadAttempts.remove(key);
        if (_index.recordStamp(key, entry, check.stamp!)) stampsChanged = true;
      }
      if (stampsChanged) await _index.persistDownloads();
      final found = await _service.discover(
        _index.occupiedPaths(_pendingFiles),
      );
      if (revision != _scanRevision) return;
      _index.replaceDiscovered(found.songs, _pendingFiles);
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

  @override
  void dispose() {
    _scanRevision++;
    super.dispose();
  }

  // ===== 查询 =====

  /// 返回可播放的本地文件路径。
  ///
  /// 用户主动下载的文件不受当前音质设置限制，始终优先于网络地址；播放缓存
  /// 仍按当前音质匹配。查询前会等待启动索引恢复，并再次校验文件仍然存在。
  Future<String?> localPathFor(Song song, AudioQuality quality) async {
    unawaited(initialize());
    if (!_downloadIndexReady.isCompleted) {
      try {
        await _downloadIndexReady.future.timeout(DownloadFileVerifier.timeout);
      } on TimeoutException {
        debugPrint(
          '[KA Music][playback] download-index timeout; use network source',
        );
        return null;
      }
    }
    if (song.source == SongSource.local) {
      return (await _files.size(song.id) ?? 0) > 0 ? song.id : null;
    }
    final key = _service.cacheKeyFor(song, quality);
    // 手动下载优先：即使当前切换了音质，也直接播放已有的完整本地文件。
    final downloadKey = DownloadIndex.keyFor(song);
    final download = _index.downloads[downloadKey];
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null) {
      final check = await _files.check(download!);
      if (identical(_index.downloads[downloadKey], download)) {
        if (check?.matches == true) return download.filePath;
        if (check != null) {
          _index.markUnavailable(downloadKey, download);
          notifyListeners();
        }
      }
    }
    // 其次使用与当前音质一致的播放缓存。
    final cache = _index.playCache[key];
    if (cache != null) {
      final size = await _files.size(cache.filePath);
      if (size != null && size > 0) {
        return cache.filePath;
      }
      if (size == null) return null;
      _index.playCache.remove(key);
      notifyListeners();
      await _index.persistPlayCache();
    }
    return null;
  }

  bool isDownloaded(Song song) =>
      entryFor(song)?.status == DownloadStatus.downloaded;

  DownloadEntry? entryFor(Song song) => song.source == SongSource.local
      ? _index.discovered[song.id]
      : _index.downloads[DownloadIndex.keyFor(song)];

  List<Song> get downloadedSongs => downloadEntries
      .where((e) => e.status == DownloadStatus.downloaded)
      .map((e) => e.song)
      .toList();

  List<DownloadEntry> get downloadEntries => [
    ..._index.downloads.values,
    ..._index.discovered.values,
  ];

  List<PlayCacheEntry> get playCacheEntries => _index.playCache.values.toList();

  /// 按列表中的音频文件统计，包含原下载目录中仍可播放的记录。
  Future<int> getDownloadDirSize() async {
    await initialize();
    var total = 0;
    final paths = downloadEntries
        .map((e) => e.filePath)
        .whereType<String>()
        .toSet();
    for (final path in paths) {
      total += await _files.size(path) ?? 0;
    }
    return total;
  }

  /// 统计范围与清理范围一致，不把同目录的其他文件算入缓存。
  Future<int> getPlayCacheDirSize() async {
    await initialize();
    var bytes = 0;
    for (final path in _index.playCache.values.map((e) => e.filePath).toSet()) {
      bytes += await _files.size(path) ?? 0;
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
    final key = DownloadIndex.keyFor(song);
    final existing = _index.downloads[key];
    if (existing?.status == DownloadStatus.downloading) return null;
    if (existing?.status == DownloadStatus.downloaded) {
      final check = await _files.check(existing!);
      if (check?.matches != false ||
          !identical(_index.downloads[key], existing)) {
        return null;
      }
      _index.markUnavailable(key, existing);
    }
    final attempt = Object();
    _downloadAttempts[key] = attempt;
    _index.downloads[key] = DownloadEntry(
      song: song,
      quality: quality,
      status: DownloadStatus.downloading,
    );
    notifyListeners();
    return attempt;
  }

  /// 用户主动下载歌曲。
  Future<void> download(Song song, AudioQuality quality) async {
    final key = DownloadIndex.keyFor(song);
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
      _index.downloads[key] = DownloadEntry(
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
        final key = DownloadIndex.keyFor(song);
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
            _index.downloads[key] = DownloadEntry(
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
          _index.downloads[key] = DownloadEntry(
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
    final key = DownloadIndex.keyFor(song);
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
    final key = DownloadIndex.keyFor(song);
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
          final entry = _index.downloads[key];
          if (_downloadAttempts[key] == attempt &&
              entry?.status == DownloadStatus.downloading) {
            _index.downloads[key] = entry!.copyWith(progress: progress);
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
      _index.complete(
        key,
        stamp,
        DownloadEntry(
          song: metadata.song,
          quality: quality,
          status: DownloadStatus.downloaded,
          progress: 1,
          filePath: path,
          downloadedAt: DateTime.now(),
          ownership: ownership,
        ),
      );
      notifyListeners();
      await _index.persistDownloads();
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return;
      _index.downloads[key] = DownloadEntry(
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
    final key = DownloadIndex.keyFor(song);
    final entry = _index.downloads[key];
    if (entry?.status != DownloadStatus.failed) return;
    _index.downloads.remove(key);
    _downloadAttempts.remove(key);
    notifyListeners();
  }

  /// 取消下载。
  Future<void> cancelDownload(Song song) async {
    final downloadKey = DownloadIndex.keyFor(song);
    final entry = _index.downloads[downloadKey];
    if (entry?.status != DownloadStatus.downloading) return;
    final transferKey = _service.cacheKeyFor(song, entry!.quality);
    _downloadAttempts.remove(downloadKey);
    _index.downloads.remove(downloadKey);
    notifyListeners();
    await _service.cancel(transferKey);
  }

  /// 返回是否实际删除音频。旧索引没有归属凭据，仅移除记录。
  Future<bool> deleteDownload(Song song, {DownloadEntry? expected}) async {
    if (song.source == SongSource.local) return false;
    final key = DownloadIndex.keyFor(song);
    final entry = _index.downloads[key];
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
      for (final item in _index.downloads.entries)
        if (item.value.status == DownloadStatus.downloaded)
          item.key: item.value,
    });
  }

  Future<int> _removeDownloads(Map<String, DownloadEntry> entries) async {
    var retained = 0;
    try {
      for (final item in entries.entries) {
        final entry = item.value;
        if (!identical(_index.downloads[item.key], entry)) continue;
        final deleted = await entry.ownership?.remove(entry.filePath!) ?? false;
        if (!deleted) retained++;
        _index.removeCompleted(item.key, entry);
      }
    } finally {
      notifyListeners();
      await _index.persistDownloads();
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
    if (_index.playCache[key] != null) return;
    final downloadStatus = _index.downloads[DownloadIndex.keyFor(song)]?.status;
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
        if (_index.playCache[key]?.filePath != path &&
            _activePlayCacheKey != key) {
          await _service.deleteFile(path);
        }
        return;
      }
      _index.playCache[key] = PlayCacheEntry(
        cacheKey: key,
        song: song,
        quality: quality,
        filePath: path,
        size: size,
        cachedAt: DateTime.now(),
      );
      notifyListeners();
      await _index.persistPlayCache();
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
      for (final entry in _index.playCache.values.toList()) {
        await _removeCachedFile(entry);
      }
    } finally {
      notifyListeners();
      await _index.persistPlayCache();
    }
  }

  /// 删除单首播放缓存。
  Future<void> deletePlayCache(Song song, AudioQuality quality) async {
    final key = _service.cacheKeyFor(song, quality);
    final entry = _index.playCache[key];
    if (entry != null) {
      await _removeCachedFile(entry);
      notifyListeners();
      await _index.persistPlayCache();
    }
  }

  Future<void> _removeCachedFile(PlayCacheEntry entry) async {
    if (!identical(_index.playCache[entry.cacheKey], entry)) return;
    await _service.deleteCacheFile(entry.filePath);
    if (identical(_index.playCache[entry.cacheKey], entry)) {
      _index.playCache.remove(entry.cacheKey);
    }
  }

  Future<void> _prunePlayCache({Set<String> excludePaths = const {}}) async {
    final entries =
        _index.playCache.values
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
          _index.playCache[entry.cacheKey]?.filePath == entry.filePath) {
        _index.playCache.remove(entry.cacheKey);
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
      await _index.persistPlayCache();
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
