import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import '../services/download_file_verifier.dart';
import '../services/download_index.dart';
import '../services/download_scheduler.dart';
import '../services/download_service.dart';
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

  late final _scheduler = DownloadScheduler(
    _service,
    _api,
    _index,
    _files,
    onChanged: notifyListeners,
  );

  static const _playCacheLimitKey = 'settings.play_cache_limit';
  static const _downloadTitleFirstKey = 'settings.download_name_title_first';
  int _scanRevision = 0;
  bool _scanning = false;
  bool get scanning => _scanning;
  bool _partialScan = false;
  bool get partialScan => _partialScan || _index.hasUnavailable;
  bool get hasReplacedDownloads => _index.hasReplacedDownloads;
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
    await prefs.setBool(DownloadScheduler.saveLyricsFileKey, enabled);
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
      _saveLyricsFile =
          prefs.getBool(DownloadScheduler.saveLyricsFileKey) ?? false;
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
        if (_index.restoreAvailable(key, entry)) {
          _scheduler.forgetAttempt(key);
        }
        if (_index.recordStamp(key, entry, check.stamp!)) stampsChanged = true;
      }
      if (stampsChanged) await _index.persistDownloads();
      final found = await _service.discover(
        _index.occupiedPaths(_scheduler.pendingFiles),
      );
      if (revision != _scanRevision) return;
      _index.replaceDiscovered(found.songs, _scheduler.pendingFiles);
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

  /// 单曲等待传输与标签完成，批量只等待地址解析和入队。
  Future<void> download(Song song, AudioQuality quality) async {
    if (song.source == SongSource.local) return;
    if (!_downloadIndexReady.isCompleted) {
      unawaited(initialize());
      await _downloadIndexReady.future;
    }
    await _scheduler.download(song, quality);
  }

  Future<BatchDownloadResult> enqueueBatch(
    List<Song> songs,
    AudioQuality quality,
  ) async {
    if (!_downloadIndexReady.isCompleted &&
        songs.any((song) => song.source != SongSource.local)) {
      unawaited(initialize());
      await _downloadIndexReady.future;
    }
    return _scheduler.enqueueBatch(songs, quality);
  }

  void removeFailed(Song song) => _scheduler.removeFailed(song);

  Future<void> cancelDownload(Song song) => _scheduler.cancelDownload(song);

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
