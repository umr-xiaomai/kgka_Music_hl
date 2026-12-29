import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../models/download_models.dart';
import '../models/music_models.dart';
import '../services/download_file_verifier.dart';
import '../services/download_index.dart';
import '../services/download_metadata_writer.dart';
import '../services/download_scheduler.dart';
import '../services/download_service.dart';
import '../services/music_api.dart';
import '../services/playback_capture.dart';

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
  late final _files = DownloadFileVerifier(_service);

  late final _scheduler = DownloadScheduler(
    _service,
    _api,
    _index,
    _files,
    onChanged: _notifyDownloadsChanged,
    onProgress: _onDownloadProgress,
    onPathClaimed: _onDownloadPathClaimed,
  );

  final Map<String, _ManagedProgressNotifier> _progressNotifiers = {};
  final ValueNotifier<int> downloadsRevisionNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> playCacheRevisionNotifier = ValueNotifier<int>(0);
  List<DownloadEntry>? _cachedDownloadEntries;
  List<PlayCacheEntry>? _cachedPlayCacheEntries;
  bool _disposed = false;
  bool _internalDomainNotify = false;

  void _notifyWithoutRevisionBump() {
    if (_disposed) return;
    _internalDomainNotify = true;
    try {
      notifyListeners();
    } finally {
      _internalDomainNotify = false;
    }
  }

  @override
  void notifyListeners() {
    if (!_internalDomainNotify && !_disposed) {
      _cachedDownloadEntries = null;
      _cachedPlayCacheEntries = null;
      downloadsRevisionNotifier.value++;
      playCacheRevisionNotifier.value++;
    }
    super.notifyListeners();
  }

  void _notifyDownloadsChanged() {
    _cachedDownloadEntries = null;
    if (!_disposed) {
      downloadsRevisionNotifier.value++;
      _notifyWithoutRevisionBump();
    }
  }

  void _notifyPlayCacheChanged() {
    _cachedPlayCacheEntries = null;
    if (!_disposed) {
      playCacheRevisionNotifier.value++;
      _notifyWithoutRevisionBump();
    }
  }

  /// 按单曲订阅节流后的下载进度，避免逐 chunk 进度变化触发全局列表重建。
  /// 只读查询，不在 build() 期间同步改写已有 notifier.value；无监听且非下载中时自动回收。
  ValueListenable<double> progressListenableFor(
    Song song, {
    double initial = 0.0,
  }) {
    final key = DownloadIndex.keyFor(song);
    final current = _index.downloads[key]?.progress ?? initial;
    return _progressNotifiers.putIfAbsent(
      key,
      () => _ManagedProgressNotifier(
        current,
        onEmpty: () => _maybeDisposeProgressNotifier(key),
      ),
    );
  }

  void _onDownloadProgress(String key, double progress) {
    if (_disposed) return;
    final notifier = _progressNotifiers[key];
    if (notifier == null) return;
    if (notifier.value != progress) {
      notifier.value = progress;
    }
    _maybeDisposeProgressNotifier(key);
  }

  void _maybeDisposeProgressNotifier(String key) {
    if (_disposed) return;
    final notifier = _progressNotifiers[key];
    if (notifier == null || notifier.hasListeners) return;
    if (_index.downloads[key]?.status == DownloadStatus.downloading) return;
    _progressNotifiers.remove(key);
    notifier.dispose();
  }

  static const _playCacheLimitKey = 'settings.play_cache_limit';
  static const _playLosslessCacheLimitKey =
      'settings.play_lossless_cache_limit';
  static const _downloadTitleFirstKey = 'settings.download_name_title_first';
  static const _cacheIoConcurrency = 8;

  @visibleForTesting
  ({int indexBuilds, int pathComparisons, int canonicalDirChecks})
  get debugCacheProtectionStats => _index.protectionStats;
  int _scanRevision = 0;
  Completer<void>? _discoveryDone;
  bool _scanning = false;
  bool get scanning => _scanning;
  bool _partialScan = false;
  bool get partialScan => _partialScan;
  int get missingDownloadCount => _index.unavailableCount;
  bool get hasMissingDownloads => _index.hasUnavailable;

  int get scanRevision => _scanRevision;
  int get filesRevision => _index.filesRevision;
  Future<void>? _initializationFuture;
  final Completer<void> _downloadIndexReady = Completer<void>();

  int _playCacheLimit = 300 * 1024 * 1024; // 默认 300MB（有损池）
  int get playCacheLimit => _playCacheLimit;

  int _playLosslessCacheLimit = AppConfig.playLosslessCacheMaxBytes;
  int get playLosslessCacheLimit => _playLosslessCacheLimit;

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
    _notifyWithoutRevisionBump();
  }

  /// Embedding is always attempted; this also keeps a portable UTF-8 LRC copy.
  Future<void> setSaveLyricsFile(bool enabled) async {
    _saveLyricsFile = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(DownloadScheduler.saveLyricsFileKey, enabled);
    _notifyWithoutRevisionBump();
  }

  Future<void> setPlayCacheLimit(int limitInBytes) async {
    _playCacheLimit = limitInBytes;
    if (limitInBytes != -1 &&
        limitInBytes <= 0 &&
        (_activePlayCacheQuality ?? _capture?.quality) !=
            AudioQuality.lossless) {
      await cancelActivePlayCache();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_playCacheLimitKey, limitInBytes);
    _notifyWithoutRevisionBump();
    await _prunePlayCache(excludePaths: const {});
  }

  /// 设置无损缓存独立预算（P2）。
  Future<void> setPlayLosslessCacheLimit(int limitInBytes) async {
    _playLosslessCacheLimit = limitInBytes;
    final active = _activePlayCacheQuality ?? _capture?.quality;
    if (limitInBytes != -1 &&
        limitInBytes <= 0 &&
        (active == null || active == AudioQuality.lossless)) {
      await cancelActivePlayCache();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_playLosslessCacheLimitKey, limitInBytes);
    _notifyWithoutRevisionBump();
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
      _playLosslessCacheLimit =
          prefs.getInt(_playLosslessCacheLimitKey) ??
          AppConfig.playLosslessCacheMaxBytes;
      _saveLyricsFile =
          prefs.getBool(DownloadScheduler.saveLyricsFileKey) ?? false;
      _downloadTitleFirst = prefs.getBool(_downloadTitleFirstKey) ?? false;
      _service.titleFirst = _downloadTitleFirst;
      await _index.restore(prefs);
      _cachedDownloadEntries = null;
      _cachedPlayCacheEntries = null;
      if (!_disposed) {
        downloadsRevisionNotifier.value++;
        playCacheRevisionNotifier.value++;
      }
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
    while (_discoveryDone != null) {
      await _discoveryDone!.future;
    }
  }

  /// 切换目录或权限时允许发起新扫描，旧结果不得覆盖新结果。
  Future<void> rescanDownloads() async {
    if (!_downloadIndexReady.isCompleted) {
      if (_initializationFuture == null) {
        await initialize();
        return;
      }
      await _downloadIndexReady.future;
    }
    final revision = ++_scanRevision;
    _discoveryDone ??= Completer<void>();
    _scanning = true;
    _notifyDownloadsChanged();
    try {
      var checkFailed = false;
      final toCheck = _index.scanEntries.entries
          .where(
            (item) =>
                item.value.status == DownloadStatus.downloaded &&
                item.value.filePath != null,
          )
          .toList();
      await _forEachCacheIo(toCheck, (item) async {
        if (revision != _scanRevision) return;
        final valid = await _files.check(
          item.value,
          checkTimeout: DownloadFileVerifier.rescanTimeout,
        );
        if (revision != _scanRevision) return;
        if (valid == null) {
          checkFailed = true;
          return;
        }
        if (!valid) {
          // 仅从可见列表隐藏，绝不自动删除 sidecar 元数据，以便权限/目录恢复后自动还原。
          _index.markUnavailable(item.key, item.value);
          return;
        }
        if (_index.restoreAvailable(item.key, item.value)) {
          _scheduler.forgetAttempt(item.key);
        }
      });
      if (revision != _scanRevision) return;
      final active = _scheduler.pendingFiles;
      final found = await _service.discover(_index.occupiedPaths(active));
      if (revision != _scanRevision) return;
      _index.replaceDiscovered(found.songs, active);
      _partialScan = found.partial || checkFailed;
    } catch (error) {
      if (revision == _scanRevision) _partialScan = true;
      debugPrint('[Download] 扫描失败: $error');
    } finally {
      if (revision == _scanRevision) {
        _scanning = false;
        _discoveryDone?.complete();
        _discoveryDone = null;
        _notifyDownloadsChanged();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _scanRevision++;
    _cacheRevision++;
    unawaited(_capture?.discard());
    _discoveryDone?.complete();
    _discoveryDone = null;
    final notifiers = _progressNotifiers.values.toList(growable: false);
    _progressNotifiers.clear();
    for (final notifier in notifiers) {
      notifier.dispose();
    }
    downloadsRevisionNotifier.dispose();
    playCacheRevisionNotifier.dispose();
    super.dispose();
  }

  // ===== 查询 =====

  /// 返回可播放的本地文件路径。
  ///
  /// 用户主动下载的文件不受当前音质设置限制，始终优先于网络地址；播放缓存
  /// 仍按当前音质匹配。查询前会等待启动索引恢复，并再次校验文件仍然存在。
  Future<String?> localPathFor(
    Song song,
    AudioQuality quality, {
    bool restoring = false,
  }) async {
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
    // 点播仅做轻量存在与音频头检查，不因瞬时错误或时间戳变化降级 sidecar 记录。
    final downloadKey = DownloadIndex.keyFor(song);
    final download = _index.downloads[downloadKey];
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null) {
      final valid = await _files.check(download!);
      if (identical(_index.downloads[downloadKey], download) && valid == true) {
        return download.filePath;
      }
    }
    final cache = _index.playCache[key];
    if (cache == null || !cache.song.matchesPlaybackTrack(song)) return null;
    final check = await _files.checkCache(cache);
    if (!_currentCache(cache)) return null;
    if (check != null && check.matches) return cache.filePath;
    if (check != null) {
      _index.playCache.remove(cache.cacheKey);
      _notifyPlayCacheChanged();
      await _persistPlayCache();
    }
    return null;
  }

  bool _currentCache(PlayCacheEntry entry) =>
      identical(_index.playCache[entry.cacheKey], entry);

  bool isDownloaded(Song song) =>
      entryFor(song)?.status == DownloadStatus.downloaded;

  DownloadEntry? entryFor(Song song) => song.source == SongSource.local
      ? _index.discovered[song.id]
      : _index.downloads[DownloadIndex.keyFor(song)];

  List<Song> get downloadedSongs => downloadEntries
      .where((e) => e.status == DownloadStatus.downloaded)
      .map((e) => e.song)
      .toList();

  List<Song> get discoveredSongs =>
      _index.discovered.values.map((e) => e.song).toList();

  List<DownloadEntry> get downloadEntries =>
      _cachedDownloadEntries ??= List<DownloadEntry>.unmodifiable([
        ..._index.downloads.values,
        ..._index.discovered.values,
      ]);

  List<PlayCacheEntry> get playCacheEntries => _cachedPlayCacheEntries ??=
      List<PlayCacheEntry>.unmodifiable(_index.playCache.values);

  /// 按列表中的音频文件统计，包含原下载目录中仍可播放的记录。
  Future<int> getDownloadDirSize() async {
    await initialize();
    var total = 0;
    final paths = downloadEntries
        .map((e) => e.filePath)
        .whereType<String>()
        .toSet()
        .toList(growable: false);
    await _forEachCacheIo(paths, (path) async {
      final size = await _files.size(path) ?? 0;
      total += size;
    });
    return total;
  }

  /// 统计范围与清理范围一致，不把同目录的其他文件算入缓存。
  Future<int> getPlayCacheDirSize() async {
    await initialize();
    final dirCache = <String, String>{};
    var bytes = 0;
    final paths = _index.playCache.values
        .map((e) => e.filePath)
        .toSet()
        .toList(growable: false);
    await _forEachCacheIo(paths, (path) async {
      final protected = _isProtectedDownloadPath(path, dirCache: dirCache);
      if (protected is Future<bool> ? await protected : protected) {
        return;
      }
      final size = await _files.size(path) ?? 0;
      bytes += size;
    });
    return bytes;
  }

  // ===== 下载操作 =====

  /// 单曲等待传输与标签完成，批量只等待地址解析和入队。
  /// [force] 为 true 时强制重新下载并原子替换已有受管文件。
  Future<void> download(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) async {
    if (song.source == SongSource.local) return;
    if (!_downloadIndexReady.isCompleted) {
      unawaited(initialize());
      await _downloadIndexReady.future;
    }
    await _scheduler.download(song, quality, force: force);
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

  /// 删除一首已下载歌曲（支持受管索引下载与托管根目录中的未关联音频文件）。
  /// 未关联的目录音频仅删除音频本身，不自动删除同名 `.lrc`。
  Future<bool> deleteDownload(Song song, {DownloadEntry? expected}) async {
    if (song.source == SongSource.local || expected?.discovered == true) {
      return _deleteDiscoveredFile(song.id, expected: expected);
    }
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

  Future<bool> _deleteDiscoveredFile(
    String id, {
    DownloadEntry? expected,
  }) async {
    final entry = _index.discovered[id];
    if (entry == null || (expected != null && !identical(entry, expected))) {
      return false;
    }
    final path = entry.filePath;
    if (path == null || path.isEmpty) return false;
    final dirCache = <String, String>{};
    final deleted = await _service.deleteManagedDownloadFile(
      path,
      isProtected: (candidate) =>
          _isProtectedDownloadPath(candidate, dirCache: dirCache),
    );
    if (!deleted) return false;
    _index.removeDiscovered(id, entry);
    _notifyDownloadsChanged();
    return true;
  }

  /// 清理已缺失或失效的下载索引记录，不删除磁盘上的任何文件。
  Future<int> pruneUnavailableDownloads() async {
    if (!_downloadIndexReady.isCompleted) await initialize();
    final removed = _index.clearUnavailable();
    if (removed == 0) return 0;
    _notifyDownloadsChanged();
    await _index.persistDownloads();
    return removed;
  }

  /// 清空当前已完成的下载，返回保留音频的记录数。
  /// 默认仅清理已索引的受管下载；[includeDiscovered] 为 true 时一并清理托管根目录中的其他普通音频文件（不删 `.lrc`）。
  Future<int> clearAllDownloads({bool includeDiscovered = false}) async {
    if (!_downloadIndexReady.isCompleted) await initialize();
    var retained = await _removeDownloads({
      for (final item in _index.downloads.entries)
        if (item.value.status == DownloadStatus.downloaded)
          item.key: item.value,
    }, rescanIfRetained: !includeDiscovered);
    if (!includeDiscovered) return retained;

    Object? firstError;
    final dirCache = <String, String>{};
    try {
      for (final item in _index.discovered.entries.toList()) {
        final entry = item.value;
        if (!identical(_index.discovered[item.key], entry)) continue;
        final path = entry.filePath;
        if (path == null || path.isEmpty) continue;
        try {
          final deleted = await _service.deleteManagedDownloadFile(
            path,
            isProtected: (candidate) =>
                _isProtectedDownloadPath(candidate, dirCache: dirCache),
          );
          if (!deleted) {
            retained++;
            continue;
          }
          _index.removeDiscovered(item.key, entry);
        } catch (error) {
          firstError ??= error;
          if (identical(_index.discovered[item.key], entry)) retained++;
          debugPrint('[Download] 删除目录音频失败 ($path): $error');
        }
      }
    } finally {
      _notifyDownloadsChanged();
      if (retained > 0) await rescanDownloads();
    }
    if (firstError != null) throw firstError;
    return retained;
  }

  Future<int> _removeDownloads(
    Map<String, DownloadEntry> entries, {
    bool rescanIfRetained = true,
  }) async {
    var retained = 0;
    Object? firstError;
    final dirCache = <String, String>{};
    var audioPathCounts = <String, int>{};
    var audioDirsByName = <String, Map<String, int>>{};
    var lyricsPathCounts = <String, int>{};
    var lyricsDirsByName = <String, Map<String, int>>{};
    var indexedRevision = -1;

    void addPathCount(
      Map<String, int> pathCounts,
      Map<String, Map<String, int>> dirsByName,
      String filePath,
    ) {
      final pk = DownloadIndex.pathKey(filePath);
      pathCounts[pk] = (pathCounts[pk] ?? 0) + 1;
      final name = DownloadIndex.baseNameOf(filePath);
      final dirKey = DownloadIndex.dirKeyOf(filePath);
      final dirs = dirsByName[name] ??= <String, int>{};
      dirs[dirKey] = (dirs[dirKey] ?? 0) + 1;
    }

    void removePathCount(
      Map<String, int> pathCounts,
      Map<String, Map<String, int>> dirsByName,
      String filePath,
    ) {
      final pk = DownloadIndex.pathKey(filePath);
      final count = pathCounts[pk];
      if (count != null) {
        if (count <= 1) {
          pathCounts.remove(pk);
        } else {
          pathCounts[pk] = count - 1;
        }
      }
      final name = DownloadIndex.baseNameOf(filePath);
      final dirs = dirsByName[name];
      if (dirs != null) {
        final dirKey = DownloadIndex.dirKeyOf(filePath);
        final dirCount = dirs[dirKey];
        if (dirCount != null) {
          if (dirCount <= 1) {
            dirs.remove(dirKey);
          } else {
            dirs[dirKey] = dirCount - 1;
          }
        }
        if (dirs.isEmpty) dirsByName.remove(name);
      }
    }

    void ensureBatchIndex() {
      if (indexedRevision == _index.filesRevision) return;
      audioPathCounts = <String, int>{};
      audioDirsByName = <String, Map<String, int>>{};
      lyricsPathCounts = <String, int>{};
      lyricsDirsByName = <String, Map<String, int>>{};
      for (final existing in _index.scanEntries.values) {
        final existingPath = existing.filePath;
        if (existingPath == null) continue;
        addPathCount(audioPathCounts, audioDirsByName, existingPath);
        addPathCount(
          lyricsPathCounts,
          lyricsDirsByName,
          DownloadMetadataWriter.lyricsFilePath(existingPath),
        );
      }
      for (final discoveredPath in _index.discovered.keys) {
        addPathCount(
          lyricsPathCounts,
          lyricsDirsByName,
          DownloadMetadataWriter.lyricsFilePath(discoveredPath),
        );
      }
      indexedRevision = _index.filesRevision;
    }

    FutureOr<bool> matchesBatchLyricsAlias(String candidate) {
      final candidateName = DownloadIndex.baseNameOf(candidate);
      final dirCounts = lyricsDirsByName[candidateName];
      if (dirCounts == null || dirCounts.isEmpty) return false;
      final candidateDirKey = DownloadIndex.dirKeyOf(candidate);
      final aliasDirs = <String>[];
      for (final dirEntry in dirCounts.entries) {
        if (dirEntry.value <= 0) continue;
        if (dirEntry.key == candidateDirKey) return true;
        aliasDirs.add(dirEntry.key);
      }
      if (aliasDirs.isEmpty) return false;
      return _index.matchesAnyCanonicalDir(
        candidate,
        aliasDirs,
        dirCache: dirCache,
      );
    }

    FutureOr<bool> isBatchProtectedLyricsPath(String candidate) {
      // 同目录不同格式的音频可能共用一份歌词，清空时由最后一条记录清理。
      ensureBatchIndex();
      final candidateKey = DownloadIndex.pathKey(candidate);
      if ((lyricsPathCounts[candidateKey] ?? 0) > 0) {
        return true;
      }
      final active = _activeDownloadPaths();
      if (active.isNotEmpty) {
        final activeMatch = _index.matchesAnyPath(
          candidate,
          active.map(DownloadMetadataWriter.lyricsFilePath),
          dirCache: dirCache,
        );
        if (activeMatch == true) return true;
        if (activeMatch is Future<bool>) {
          return activeMatch.then(
            (matched) => matched ? true : matchesBatchLyricsAlias(candidate),
          );
        }
      }
      return matchesBatchLyricsAlias(candidate);
    }

    try {
      for (final item in entries.entries) {
        final entry = item.value;
        if (!identical(_index.downloads[item.key], entry)) continue;
        final path = entry.filePath;
        try {
          var hadManagedAudio = false;
          final deleted = path == null
              ? true
              : await _service.deleteManagedDownloadFile(
                  path,
                  isProtected: (candidate) {
                    // 音频缺失也会返回成功，只有受管普通文件才会进入保护检查。
                    hadManagedAudio = true;
                    ensureBatchIndex();
                    final candidateKey = DownloadIndex.pathKey(candidate);
                    final selfKey = DownloadIndex.pathKey(path);
                    final selfCount = candidateKey == selfKey ? 1 : 0;
                    if ((audioPathCounts[candidateKey] ?? 0) > selfCount) {
                      return true;
                    }
                    final candidateName = DownloadIndex.baseNameOf(candidate);
                    final dirCounts = audioDirsByName[candidateName];
                    if (dirCounts == null || dirCounts.isEmpty) return false;
                    final candidateDirKey = DownloadIndex.dirKeyOf(candidate);
                    final selfName = DownloadIndex.baseNameOf(path);
                    final selfDirKey = DownloadIndex.dirKeyOf(path);
                    final aliasDirs = <String>[];
                    for (final dirEntry in dirCounts.entries) {
                      var count = dirEntry.value;
                      if (candidateName == selfName &&
                          dirEntry.key == selfDirKey) {
                        count -= 1;
                      }
                      if (count <= 0) continue;
                      if (dirEntry.key == candidateDirKey) return true;
                      aliasDirs.add(dirEntry.key);
                    }
                    if (aliasDirs.isEmpty) return false;
                    return _index.matchesAnyCanonicalDir(
                      candidate,
                      aliasDirs,
                      dirCache: dirCache,
                    );
                  },
                );
          if (!deleted) {
            retained++;
            continue;
          }
          final revBefore = _index.filesRevision;
          _index.removeCompleted(item.key, entry);
          if (indexedRevision == revBefore && path != null) {
            removePathCount(audioPathCounts, audioDirsByName, path);
            removePathCount(
              lyricsPathCounts,
              lyricsDirsByName,
              DownloadMetadataWriter.lyricsFilePath(path),
            );
            indexedRevision = _index.filesRevision;
          } else {
            indexedRevision = -1;
          }
          if (path != null && hadManagedAudio) {
            await _service.deleteManagedDownloadFile(
              DownloadMetadataWriter.lyricsFilePath(path),
              isProtected: isBatchProtectedLyricsPath,
            );
          }
        } catch (error) {
          firstError ??= error;
          if (identical(_index.downloads[item.key], entry)) retained++;
          debugPrint('[Download] 删除下载失败 ($path): $error');
        }
      }
    } finally {
      _notifyDownloadsChanged();
      await _index.persistDownloads();
      if (rescanIfRetained && retained > 0) await rescanDownloads();
    }
    if (firstError != null) throw firstError;
    return retained;
  }

  // ===== 播放缓存 =====

  PlaybackCapture? _capture;
  String? _activePlayCacheKey;
  AudioQuality? _activePlayCacheQuality;
  int _cacheRevision = 0;
  final Map<int, String> _inflightCachePaths = {};

  Future<void> _persistPlayCache() => _index.persistPlayCache();

  Future<void> _onDownloadPathClaimed(String path) async {
    if (!await _index.evictPlayCacheForPath(path)) return;
    _notifyPlayCacheChanged();
    await _persistPlayCache();
  }

  Iterable<String> _activeDownloadPaths() {
    final pending = _scheduler.pendingFiles;
    final active = _service.activeDownloadPaths;
    if (pending.isEmpty) return active;
    if (active.isEmpty) return pending;
    return [...pending, ...active];
  }

  FutureOr<bool> _isProtectedDownloadPath(
    String path, {
    Map<String, String>? dirCache,
  }) => _index.isProtectedDownloadPath(
    path,
    _activeDownloadPaths(),
    dirCache: dirCache,
  );

  FutureOr<bool> _isRetainedPlayCachePath(
    String path, {
    required int excludingRevision,
  }) {
    final protected = _isProtectedDownloadPath(path);
    if (protected == true) return true;
    final active = <String>[
      for (final entry in _index.playCache.values) entry.filePath,
      for (final item in _inflightCachePaths.entries)
        if (item.key != excludingRevision) item.value,
      ..._service.activeCachePaths,
    ];
    if (protected is Future<bool>) {
      return protected.then((hit) async {
        if (hit) return true;
        return await _index.matchesAnyPath(path, active);
      });
    }
    return _index.matchesAnyPath(path, active);
  }

  Future<void> _forEachCacheIo<T>(
    List<T> items,
    Future<void> Function(T item) action,
  ) async {
    if (items.isEmpty) return;
    final workers = items.length < _cacheIoConcurrency
        ? items.length
        : _cacheIoConcurrency;
    var cursor = 0;
    Future<void> run() async {
      while (cursor < items.length) {
        await action(items[cursor++]);
      }
    }

    await Future.wait([for (var i = 0; i < workers; i++) run()]);
  }

  Future<void> _releaseStalePlayCacheFile(
    String path, {
    required int revision,
  }) async {
    _inflightCachePaths.remove(revision);
    if (await _isRetainedPlayCachePath(path, excludingRevision: revision)) {
      return;
    }
    if (await FileSystemEntity.type(path, followLinks: false) ==
        FileSystemEntityType.link) {
      return;
    }
    if (await _isRetainedPlayCachePath(path, excludingRevision: revision)) {
      return;
    }
    await _service.deleteCacheFile(
      path,
      isProtected: (candidate) =>
          _isRetainedPlayCachePath(candidate, excludingRevision: revision),
    );
  }

  /// 取消当前正在进行的后台播放缓存传输（切歌时调用，避免快速切歌浪费流量）。
  Future<void> cancelActivePlayCache() async {
    final capture = _capture;
    _capture = null;
    final activeKey = _activePlayCacheKey;
    _activePlayCacheKey = null;
    _activePlayCacheQuality = null;
    _cacheRevision++;
    if (activeKey != null) {
      _service.cancelCache(activeKey);
    }
    await capture?.discard();
  }

  /// 播放缓存按音质分池：无损走独立预算，有损共用默认预算。
  /// -1 表示无限制，> 0 表示有上限，<= 0（除 -1 外）表示禁用。
  int _playCacheLimitFor(AudioQuality quality) =>
      quality == AudioQuality.lossless
      ? _playLosslessCacheLimit
      : _playCacheLimit;

  bool _isPlayCacheDisabled(AudioQuality quality) {
    final limit = _playCacheLimitFor(quality);
    return limit != -1 && limit <= 0;
  }

  /// 复用已经为播放请求的字节。这里只允许临时写入，稳定起播后才能发布。
  PlaybackCapture? beginPlaybackCapture(
    Song song,
    AudioQuality quality,
    int length,
  ) {
    final limit = _playCacheLimitFor(quality);
    if (_disposed ||
        !_downloadIndexReady.isCompleted ||
        _isPlayCacheDisabled(quality) ||
        length <= 0 ||
        (limit > 0 && length > limit) ||
        song.source == SongSource.local ||
        _capture != null ||
        _activePlayCacheKey != null ||
        _alreadyStored(song, quality)) {
      return null;
    }
    return _capture = PlaybackCapture(
      song,
      quality,
      length,
      _service.playCacheDir,
    );
  }

  bool _alreadyStored(Song song, AudioQuality quality) {
    final key = _service.cacheKeyFor(song, quality);
    final status = _index.downloads[DownloadIndex.keyFor(song)]?.status;
    return _index.playCache[key] != null ||
        status == DownloadStatus.downloading ||
        status == DownloadStatus.downloaded;
  }

  Future<void> publishPlaybackCapture(PlaybackCapture capture) async {
    try {
      // 等播放流收齐时不占用下载并发名额。清理或换歌使本次接管失效。
      if (await capture.completed == null || !identical(_capture, capture)) {
        return;
      }
      await _cacheForPlayback(capture.song, capture.quality, '', capture);
    } finally {
      if (identical(_capture, capture)) _capture = null;
      await capture.discard();
    }
  }

  /// 后台缓存当前播放歌曲（稳定播放后调用）。url 来自 songUrl 结果。
  Future<void> cacheForPlayback(Song song, AudioQuality quality, String url) =>
      _cacheForPlayback(song, quality, url, null);

  Future<void> _cacheForPlayback(
    Song song,
    AudioQuality quality,
    String url,
    PlaybackCapture? capture,
  ) async {
    if (_disposed ||
        _isPlayCacheDisabled(quality) ||
        song.source == SongSource.local) {
      return;
    }
    if (!_downloadIndexReady.isCompleted) {
      final waitRevision = ++_cacheRevision;
      unawaited(initialize());
      await _downloadIndexReady.future;
      if (waitRevision != _cacheRevision || _isPlayCacheDisabled(quality)) {
        return;
      }
    }
    final key = _service.cacheKeyFor(song, quality);
    if (_alreadyStored(song, quality)) return;
    if (_activePlayCacheKey == key) return;
    final previous = _activePlayCacheKey;
    if (previous != null) _service.cancelCache(previous);
    final revision = ++_cacheRevision;
    _activePlayCacheKey = key;
    _activePlayCacheQuality = quality;

    try {
      final path = capture == null
          ? await _service.cacheForPlayback(
              song: song,
              quality: quality,
              url: url,
            )
          : await _service.publishCapture(capture);
      _inflightCachePaths[revision] = path;
      if (revision != _cacheRevision || _isPlayCacheDisabled(quality)) {
        await _releaseStalePlayCacheFile(path, revision: revision);
        return;
      }
      final size = await _service.fileSize(path);
      if (revision != _cacheRevision || _isPlayCacheDisabled(quality)) {
        await _releaseStalePlayCacheFile(path, revision: revision);
        return;
      }
      if (size <= 0) return;
      if (await _isProtectedDownloadPath(path)) return;
      if (revision != _cacheRevision || _isPlayCacheDisabled(quality)) {
        await _releaseStalePlayCacheFile(path, revision: revision);
        return;
      }
      final latestStatus = _index.downloads[DownloadIndex.keyFor(song)]?.status;
      if (latestStatus == DownloadStatus.downloading ||
          latestStatus == DownloadStatus.downloaded) {
        await _releaseStalePlayCacheFile(path, revision: revision);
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
      _notifyPlayCacheChanged();
      await _persistPlayCache();
      // LRU 清理
      await _prunePlayCache(excludePaths: {path});
    } catch (_) {
      // 播放缓存失败静默忽略
    } finally {
      _inflightCachePaths.remove(revision);
      if (_cacheRevision == revision) {
        _activePlayCacheKey = null;
        _activePlayCacheQuality = null;
      }
    }
  }

  /// 清空所有播放缓存。
  Future<void> clearPlayCache({void Function(int bytes)? onDeleted}) async {
    if (!_downloadIndexReady.isCompleted) await initialize();
    await cancelActivePlayCache();
    final dirCache = <String, String>{};
    Future<String>? cacheDirFuture;
    Future<String> resolveCacheDir() =>
        cacheDirFuture ??= _service.playCacheDir().then((d) => d.path);
    Object? firstError;
    try {
      await _forEachCacheIo(_index.playCache.values.toList(), (entry) async {
        try {
          await _removeCachedFile(
            entry,
            dirCache: dirCache,
            resolveCacheDirPath: resolveCacheDir,
            onDeleted: onDeleted,
          );
        } catch (error) {
          firstError ??= error;
          debugPrint('[Download] 删除播放缓存失败 (${entry.filePath}): $error');
        }
      });
    } finally {
      _notifyPlayCacheChanged();
      await _persistPlayCache();
    }
    final error = firstError;
    if (error != null) throw error;
  }

  Future<PlayCacheUsage> refreshPlayCacheUsage() async {
    await initialize();
    var total = 0;
    var complete = true;
    await _forEachCacheIo(_index.playCache.values.toList(), (entry) async {
      final size = await _files.size(entry.filePath);
      if (size == null) {
        complete = false;
      } else {
        total += size;
      }
    });
    return PlayCacheUsage(total, complete: complete);
  }

  /// 删除单首播放缓存。
  Future<void> deletePlayCache(Song song, AudioQuality quality) async {
    final capture = _capture;
    if (capture != null &&
        capture.quality == quality &&
        capture.song.matchesPlaybackTrack(song)) {
      await cancelActivePlayCache();
    }
    if (!_downloadIndexReady.isCompleted) {
      unawaited(initialize());
      await _downloadIndexReady.future;
    }
    final key = _service.cacheKeyFor(song, quality);
    final entry = _index.playCache[key];
    if (entry != null) {
      await _removeCachedFile(entry);
      _notifyPlayCacheChanged();
      await _persistPlayCache();
    }
  }

  Future<void> _removeCachedFile(
    PlayCacheEntry entry, {
    Map<String, String>? dirCache,
    Future<String> Function()? resolveCacheDirPath,
    void Function(int bytes)? onDeleted,
  }) async {
    if (!identical(_index.playCache[entry.cacheKey], entry)) return;
    await _service.deleteCacheFile(
      entry.filePath,
      isProtected: (path) => _isProtectedDownloadPath(path, dirCache: dirCache),
      resolveCacheDirPath: resolveCacheDirPath,
      onDeleted: onDeleted,
    );
    if (identical(_index.playCache[entry.cacheKey], entry)) {
      _index.playCache.remove(entry.cacheKey);
    }
  }

  Future<void> _prunePlayCache({Set<String> excludePaths = const {}}) async {
    final dirCache = <String, String>{};
    var changed = await _index.pruneConflictingPlayCache(
      activePaths: _activeDownloadPaths(),
      dirCache: dirCache,
    );
    // 无损与有损分池淘汰（P2）：避免无损把有损缓存挤空，反之亦然。
    List<({String cacheKey, String filePath, DateTime cachedAt})> entriesOf(
      bool lossless,
    ) =>
        _index.playCache.values
            .where((e) => (e.quality == AudioQuality.lossless) == lossless)
            .map(
              (e) => (
                cacheKey: e.cacheKey,
                filePath: e.filePath,
                cachedAt: e.cachedAt,
              ),
            )
            .toList()
          ..sort((a, b) => a.cachedAt.compareTo(b.cachedAt));

    final lossless = entriesOf(true);
    final lossy = entriesOf(false);
    final losslessSizes = await _service.prunePlayCache(
      lossless,
      maxBytes: _playLosslessCacheLimit,
      excludePaths: excludePaths,
      isProtected: (path) => _isProtectedDownloadPath(path, dirCache: dirCache),
    );
    final lossySizes = await _service.prunePlayCache(
      lossy,
      maxBytes: _playCacheLimit,
      excludePaths: excludePaths,
      isProtected: (path) => _isProtectedDownloadPath(path, dirCache: dirCache),
    );
    final observedSizes = <String, int>{...losslessSizes, ...lossySizes};
    final entries = [...lossless, ...lossy];

    // 复用 prunePlayCache 已测得的字节数校验索引，避免对每个缓存文件再做第二轮 fileSize。
    await _forEachCacheIo(entries, (entry) async {
      final current = _index.playCache[entry.cacheKey];
      if (current == null || current.filePath != entry.filePath) return;
      final protected = _isProtectedDownloadPath(
        entry.filePath,
        dirCache: dirCache,
      );
      if (protected is Future<bool> ? await protected : protected) {
        if (identical(_index.playCache[entry.cacheKey], current)) {
          _index.playCache.remove(entry.cacheKey);
          changed = true;
        }
        return;
      }
      final size =
          observedSizes[entry.filePath] ??
          await _service.fileSize(entry.filePath);
      if (size == 0 &&
          !excludePaths.contains(entry.filePath) &&
          identical(_index.playCache[entry.cacheKey], current)) {
        _index.playCache.remove(entry.cacheKey);
        changed = true;
      }
    });
    if (changed) {
      _notifyPlayCacheChanged();
      await _persistPlayCache();
    }
  }

  /// 获取当前实际生效的下载目录绝对路径。
  Future<String> getDownloadDirPath() => _service.configuredDownloadPath();

  /// 获取用户自定义的下载目录（若未配置返回 null）。
  Future<String?> getCustomDownloadDir() => _service.getCustomDownloadDir();

  /// 检查重新扫描下载目录时是否需要申请 Android 11+ 的「所有文件访问权限」。
  Future<bool> needsAllFilesAccessForRescan() =>
      _service.needsAllFilesAccessForRescan();

  /// 请求公共存储访问权限（Android 11+ 申请所有文件访问权限）。
  Future<bool> requestPublicStoragePermission() =>
      _service.requestPublicStoragePermission();

  /// 设置或清除用户自定义下载目录。
  Future<void> setCustomDownloadDir(String? path) async {
    await _service.setCustomDownloadDir(path);
    await rescanDownloads();
  }
}

class _ManagedProgressNotifier extends ValueNotifier<double> {
  _ManagedProgressNotifier(super.value, {required this.onEmpty});

  final VoidCallback onEmpty;

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      onEmpty();
    }
  }
}
