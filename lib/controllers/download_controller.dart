import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../models/download_models.dart';
import '../models/music_models.dart';
import '../services/audio_file_format.dart';
import '../services/download_file_verifier.dart';
import '../services/download_index.dart';
import '../services/download_ownership.dart';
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
  late final _files = DownloadFileVerifier(_service, _index);

  late final _scheduler = DownloadScheduler(
    _service,
    _api,
    _index,
    _files,
    onChanged: notifyListeners,
    onProgress: _onDownloadProgress,
    onPathClaimed: _onDownloadPathClaimed,
  );

  final Map<String, _ManagedProgressNotifier> _progressNotifiers = {};
  bool _disposed = false;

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
  bool get partialScan => _partialScan || _index.hasUnavailable;
  bool get hasReplacedDownloads => _index.hasReplacedDownloads;

  // 仅保留本次重扫核对过的原索引项和文件状态。用户确认后再读音频摘要。
  Map<DownloadEntry, String> _relinkable = const {};
  int get relinkableCount => _relinkable.length;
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
    if (limitInBytes != -1 &&
        limitInBytes <= 0 &&
        (_activePlayCacheQuality ?? _capture?.quality) !=
            AudioQuality.lossless) {
      await cancelActivePlayCache();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_playCacheLimitKey, limitInBytes);
    notifyListeners();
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
      _playLosslessCacheLimit =
          prefs.getInt(_playLosslessCacheLimitKey) ??
          AppConfig.playLosslessCacheMaxBytes;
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
      // 初始化已在进行中时，等索引恢复后继续执行本次请求的重扫，避免并发启动时误跳过。
      await _downloadIndexReady.future;
    }
    final revision = ++_scanRevision;
    _discoveryDone ??= Completer<void>();
    _relinkable = const {};
    _scanning = true;
    notifyListeners();
    try {
      var stampsChanged = false;
      var checkFailed = false;
      final entries = _index.scanEntries;
      final candidates = <DownloadEntry, String>{};
      final missing = <String, DownloadEntry>{};
      final repeatedDigests = <String>{};
      final seenDigests = <String>{};
      final paths = <String>{};
      final ambiguous = <String>{};
      final toCheck = <MapEntry<String, DownloadEntry>>[];
      for (final item in entries.entries) {
        final entry = item.value;
        if (entry.status != DownloadStatus.downloaded ||
            entry.filePath == null) {
          continue;
        }
        final path = entry.filePath!;
        if (!paths.add(path)) ambiguous.add(path);
        final digest = entry.ownership?.audio ?? entry.playbackSha256;
        if (Platform.isMacOS && digest != null && !seenDigests.add(digest)) {
          repeatedDigests.add(digest);
        }
        toCheck.add(item);
      }
      await _forEachCacheIo(toCheck, (item) async {
        if (revision != _scanRevision) return;
        final key = item.key;
        final entry = item.value;
        final digest = entry.ownership?.audio ?? entry.playbackSha256;
        final check = await _files.check(entry);
        if (revision != _scanRevision) return;
        if (check == null) {
          checkFailed = true;
          return;
        }
        if (!check.matches) {
          _index.markUnavailable(key, entry);
          if (Platform.isMacOS && check.stamp == null && digest != null) {
            missing[digest] = entry;
          }
          if (check.stamp != null &&
              _files.onlyStatusTimeChanged(entry, check.stamp!)) {
            candidates[entry] = check.stamp!;
          }
          return;
        }
        if (_index.restoreAvailable(key, entry)) {
          _scheduler.forgetAttempt(key);
        }
        if (_index.recordStamp(key, entry, check.stamp!)) stampsChanged = true;
      });
      if (revision != _scanRevision) return;
      if (stampsChanged) await _index.persistDownloads();
      final found = await _service.discover(
        _index.occupiedPaths(_scheduler.pendingFiles),
      );
      if (revision != _scanRevision) return;
      _index.replaceDiscovered(found.songs, _scheduler.pendingFiles);
      if (missing.isNotEmpty && !found.partial && !checkFailed) {
        missing.removeWhere(
          (digest, entry) =>
              repeatedDigests.contains(digest) ||
              ambiguous.contains(entry.filePath),
        );
        if (missing.isNotEmpty) {
          await _restoreMovedDownloads(missing, paths, revision);
          if (revision != _scanRevision) return;
        }
      }
      candidates.removeWhere((entry, _) {
        final path = entry.filePath!;
        final local = _index.discovered[path]?.song;
        return local == null ||
            ambiguous.contains(path) ||
            !_files.matchesLegacyTrack(entry, local);
      });
      _relinkable = candidates;
      _partialScan = found.partial || checkFailed;
    } catch (error) {
      if (revision == _scanRevision) _partialScan = true;
      debugPrint('[Download] 扫描失败: $error');
    } finally {
      if (revision == _scanRevision) {
        _scanning = false;
        _discoveryDone?.complete();
        _discoveryDone = null;
        notifyListeners();
      }
    }
  }

  Future<void> _restoreMovedDownloads(
    Map<String, DownloadEntry> missing,
    Set<String> indexedPaths,
    int revision,
  ) async {
    final matches = await _files.findMovedFiles(
      missing,
      _index.discovered.keys
          .where((path) => !indexedPaths.contains(path))
          .toList(),
      isCurrent: () => revision == _scanRevision,
    );
    var changed = false;
    try {
      for (final item in matches.entries) {
        if (revision != _scanRevision) break;
        final entry = missing[item.key]!;
        final file = item.value;
        // 核对期间原件可能已接回、候选文件被改写或新任务已接管路径。
        final original = await _service
            .downloadStamp(entry.filePath!)
            .timeout(DownloadFileVerifier.timeout);
        final current = await _service
            .downloadStamp(file.path)
            .timeout(DownloadFileVerifier.timeout);
        if (original != null ||
            current != file.stamp ||
            revision != _scanRevision ||
            _scheduler.pendingFiles.contains(file.path) ||
            _service.activeDownloadPaths.contains(file.path) ||
            _service.activeCachePaths.contains(file.path)) {
          continue;
        }
        if (_index.restoreMoved(entry, file.path, file.stamp, item.key)) {
          _scheduler.forgetAttempt(DownloadIndex.keyFor(entry.song));
          changed = true;
        }
      }
    } finally {
      if (changed) await _index.persistDownloads();
    }
  }

  /// 只恢复离线播放资格，不改写音频或歌词，也不补发文件删除权。
  Future<int> relinkLegacyDownloads() async {
    if (_scanning || _relinkable.isEmpty) return 0;
    final revision = ++_scanRevision;
    final candidates = _relinkable;
    _scanning = true;
    notifyListeners();
    var restored = 0;
    final applied =
        <
          ({
            DownloadEntry unavailable,
            DownloadEntry? previousDownload,
            DownloadEntry? previousDiscovered,
            String? previousStamp,
          })
        >[];
    try {
      for (final item in candidates.entries) {
        final entry = item.key;
        final digest = await _files.playbackDigest(entry.filePath!, item.value);
        if (revision != _scanRevision) break;
        final key = DownloadIndex.keyFor(entry.song);
        final prevDownload = _index.downloads[key];
        final prevDiscovered = entry.filePath != null
            ? _index.discovered[entry.filePath!]
            : null;
        final prevStamp = _index.stampFor(key);
        if (digest == null || !_index.relink(entry, item.value, digest)) {
          continue;
        }
        applied.add((
          unavailable: entry,
          previousDownload: prevDownload,
          previousDiscovered: prevDiscovered,
          previousStamp: prevStamp,
        ));
        restored++;
      }
      if (restored != 0) {
        try {
          await _index.persistDownloads();
        } catch (_) {
          for (final record in applied.reversed) {
            _index.rollbackRelink(
              originalUnavailable: record.unavailable,
              previousDownload: record.previousDownload,
              previousDiscovered: record.previousDiscovered,
              previousStamp: record.previousStamp,
            );
          }
          rethrow;
        }
      }
      if (revision == _scanRevision) _relinkable = const {};
      return restored;
    } finally {
      if (revision == _scanRevision) {
        _scanning = false;
        notifyListeners();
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
    final downloadKey = DownloadIndex.keyFor(song);
    final download = _index.downloads[downloadKey];
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null) {
      final check = await _files.check(download!);
      if (identical(_index.downloads[downloadKey], download)) {
        if (check != null && check.matches) {
          _index.recordStamp(downloadKey, download, check.stamp!);
          return download.filePath;
        }
        if (check != null) {
          _index.markUnavailable(downloadKey, download);
          notifyListeners();
        }
      }
    }
    // 仅预载失联且有指纹的下载时等待扫描，点歌、切歌不排队。
    if (restoring && Platform.isMacOS) {
      final scan = _discoveryDone;
      if (scan != null && _index.canRecoverMovedFile(downloadKey)) {
        await scan.future;
      }
      // 首次核验期间也可能恰好完成重新关联。
      final updated = _index.downloads[downloadKey];
      if (updated != null && !identical(download, updated)) {
        return localPathFor(song, quality);
      }
    }
    // 其次使用与当前音质一致的播放缓存。
    final cache = _index.playCache[key];
    if (cache != null) {
      final protected = _isProtectedDownloadPath(cache.filePath);
      if (protected is Future<bool> ? await protected : protected) {
        if (identical(_index.playCache[key], cache)) {
          _index.playCache.remove(key);
          notifyListeners();
          await _persistPlayCache();
        }
        return null;
      }
      if (quality == AudioQuality.lossless) {
        String? ext;
        try {
          ext = await audioExtension(File(cache.filePath));
        } on PathNotFoundException {
          // 文件已丢失，和格式错误一样释放缓存键。
        } on FileSystemException {
          return null;
        }
        if (!const {'flac', 'ape', 'wav'}.contains(ext)) {
          if (!identical(_index.playCache[key], cache)) return null;
          try {
            await _removeCachedFile(cache);
          } catch (error) {
            // 已确认内容不符。即使无法回收旧文件，也不能继续占用该曲的缓存键。
            if (identical(_index.playCache[key], cache)) {
              _index.playCache.remove(key);
            }
            debugPrint('[Download] 无法清理失效无损缓存: $error');
          }
          notifyListeners();
          try {
            await _persistPlayCache();
          } catch (error) {
            // 索引会保留待写标记，本次仍可继续在线取链。
            debugPrint('[Download] 更新失效无损缓存索引失败: $error');
          }
          return null;
        }
      }
      final size = await _files.size(cache.filePath);
      if (!identical(_index.playCache[key], cache)) return null;
      if (size != null && size > 0) {
        return cache.filePath;
      }
      if (size == null) return null;
      _index.playCache.remove(key);
      notifyListeners();
      await _persistPlayCache();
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

  /// 用户明确选择仅移除记录。重扫后原音频仍可作为目录音乐播放。
  Future<void> removeDownloadRecord(DownloadEntry entry) async {
    if (entry.discovered || entry.status != DownloadStatus.downloaded) return;
    final key = DownloadIndex.keyFor(entry.song);
    if (!identical(_index.downloads[key], entry)) return;
    _index.removeCompleted(key, entry);
    notifyListeners();
    await _index.persistDownloads();
    await rescanDownloads();
  }

  /// 仅对用户逐首确认的路径生效。旧版文件只做当次比对，不补发归属凭据。
  Future<bool> deleteSelectedFile(
    DownloadEntry entry, {
    required Future<bool> Function(String path) confirm,
  }) async {
    final path = entry.filePath;
    final key = DownloadIndex.keyFor(entry.song);
    bool current() => identical(_index.downloads[key], entry);
    if (entry.discovered ||
        entry.status != DownloadStatus.downloaded ||
        path == null ||
        !current()) {
      throw StateError('下载记录已变化');
    }
    final ownership = entry.ownership;
    final stamp = _index.stampFor(key);
    final digest =
        ownership?.audio ??
        (stamp == null ? null : await _files.playbackDigest(path, stamp));
    if (digest == null ||
        (entry.playbackSha256 != null && entry.playbackSha256 != digest) ||
        (ownership == null && await audioExtension(File(path)) == null) ||
        !current()) {
      throw StateError('无法核对音频');
    }
    if (!await confirm(path)) return false;
    final otherPaths = _index.scanEntries.values
        .where((other) => !identical(other, entry))
        .map((other) => other.filePath)
        .whereType<String>();
    if (await _index.matchesAnyPath(path, otherPaths) ||
        !current() ||
        !await DownloadOwnership.removeVerifiedAudio(
          path,
          digest,
          lyrics: ownership?.lyrics,
          isCurrent: current,
        )) {
      throw StateError('文件或下载记录已变化');
    }
    _index.removeCompleted(key, entry);
    notifyListeners();
    await _index.persistDownloads();
    return true;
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
    Object? firstError;
    try {
      for (final item in entries.entries) {
        final entry = item.value;
        if (!identical(_index.downloads[item.key], entry)) continue;
        try {
          final deleted =
              await entry.ownership?.remove(entry.filePath!) ?? false;
          if (!deleted) retained++;
          _index.removeCompleted(item.key, entry);
        } catch (error) {
          // 单文件权限/占用异常不阻断其余下载项删除，保留该条记录供用户重试。
          firstError ??= error;
          debugPrint('[Download] 删除下载失败 (${entry.filePath}): $error');
        }
      }
    } finally {
      notifyListeners();
      await _index.persistDownloads();
      if (retained > 0) await rescanDownloads();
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
    notifyListeners();
    await _persistPlayCache();
  }

  Iterable<String> _pendingDownloadPaths() {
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
    _pendingDownloadPaths(),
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
    await _service.deleteFile(path);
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
      notifyListeners();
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
  Future<void> clearPlayCache() async {
    if (!_downloadIndexReady.isCompleted) await initialize();
    await cancelActivePlayCache();
    final dirCache = <String, String>{};
    Future<String>? cacheDirFuture;
    Future<String> resolveCacheDir() =>
        cacheDirFuture ??= _service.playCacheDir().then((d) => d.path);
    Object? firstError;
    try {
      await _forEachCacheIo(
        _index.playCache.values.toList(),
        (entry) async {
          try {
            await _removeCachedFile(
              entry,
              dirCache: dirCache,
              resolveCacheDirPath: resolveCacheDir,
            );
          } catch (error) {
            firstError ??= error;
            debugPrint('[Download] 删除播放缓存失败 (${entry.filePath}): $error');
          }
        },
      );
    } finally {
      notifyListeners();
      await _persistPlayCache();
    }
    final error = firstError;
    if (error != null) throw error;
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
      notifyListeners();
      await _persistPlayCache();
    }
  }

  Future<void> _removeCachedFile(
    PlayCacheEntry entry, {
    Map<String, String>? dirCache,
    Future<String> Function()? resolveCacheDirPath,
  }) async {
    if (!identical(_index.playCache[entry.cacheKey], entry)) return;
    await _service.deleteCacheFile(
      entry.filePath,
      isProtected: (path) => _isProtectedDownloadPath(path, dirCache: dirCache),
      resolveCacheDirPath: resolveCacheDirPath,
    );
    if (identical(_index.playCache[entry.cacheKey], entry)) {
      _index.playCache.remove(entry.cacheKey);
    }
  }

  Future<void> _prunePlayCache({Set<String> excludePaths = const {}}) async {
    final dirCache = <String, String>{};
    var changed = await _index.pruneConflictingPlayCache(
      pending: _pendingDownloadPaths(),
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
          observedSizes[entry.filePath] ?? await _service.fileSize(entry.filePath);
      if (size == 0 &&
          !excludePaths.contains(entry.filePath) &&
          identical(_index.playCache[entry.cacheKey], current)) {
        _index.playCache.remove(entry.cacheKey);
        changed = true;
      }
    });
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
