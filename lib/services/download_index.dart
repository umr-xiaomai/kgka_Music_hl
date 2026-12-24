import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'download_ownership.dart';

class _TrackedDownloadMap extends MapBase<String, DownloadEntry> {
  _TrackedDownloadMap(this._onPathChanged);

  final Map<String, DownloadEntry> _inner = {};
  final VoidCallback _onPathChanged;

  @override
  DownloadEntry? operator [](Object? key) => _inner[key];

  @override
  void operator []=(String key, DownloadEntry value) {
    final previous = _inner[key];
    _inner[key] = value;
    if (previous?.filePath != value.filePath) _onPathChanged();
  }

  @override
  void clear() {
    if (_inner.isEmpty) return;
    _inner.clear();
    _onPathChanged();
  }

  @override
  Iterable<String> get keys => _inner.keys;

  @override
  Iterable<DownloadEntry> get values => _inner.values;

  @override
  Iterable<MapEntry<String, DownloadEntry>> get entries => _inner.entries;

  @override
  int get length => _inner.length;

  @override
  bool get isEmpty => _inner.isEmpty;

  @override
  bool get isNotEmpty => _inner.isNotEmpty;

  @override
  bool containsKey(Object? key) => _inner.containsKey(key);

  @override
  DownloadEntry? remove(Object? key) {
    final removed = _inner.remove(key);
    if (removed?.filePath != null) _onPathChanged();
    return removed;
  }
}

/// 管理下载、暂不可用记录、目录发现和缓存的归属及持久化。
/// 目录发现项不写回索引，未完成的重试也不能挤掉原来暂不可用的记录。
class DownloadIndex {
  static const _downloadsIndexKey = 'ka_music_downloads_index';
  static const _playCacheIndexKey = 'ka_music_play_cache_index';
  static const _canonicalDirTimeout = Duration(milliseconds: 400);
  late final Map<String, DownloadEntry> downloads = _TrackedDownloadMap(() {
    _invalidateProtectedIndex();
    _filesRevision++;
  }); // key = hash
  final Map<String, PlayCacheEntry> playCache = {}; // key = hash_quality
  // 暂不可用的索引仍参与持久化，外部发现的歌曲只保留在内存中。
  final _unavailable = <String, DownloadEntry>{};
  final discovered = <String, DownloadEntry>{};
  // 只有文件集合变化才刷新本地音乐，下载进度通知不触发重新合并。
  int _filesRevision = 0;
  int get filesRevision => _filesRevision;
  // 首次观察旧记录时只保存变更线索，绝不补写 ownership。
  final _playbackStamps = <String, String>{};
  bool _playCacheDirty = false;

  // 按文件名索引的受保护下载路径（含已完成与暂不可用），按变更序号惰性刷新。
  int _protectedRevision = 0;
  int _builtProtectedRevision = -1;
  Map<String, List<String>> _protectedByName = const {};

  // 测试用结构性指标，用于验证避免 O(下载×缓存) 全表扫描与重复磁盘解析。
  int _debugIndexBuilds = 0;
  int _debugPathComparisons = 0;
  int _debugCanonicalDirChecks = 0;

  ({int indexBuilds, int pathComparisons, int canonicalDirChecks})
  get protectionStats => (
    indexBuilds: _debugIndexBuilds,
    pathComparisons: _debugPathComparisons,
    canonicalDirChecks: _debugCanonicalDirChecks,
  );

  void _invalidateProtectedIndex() => _protectedRevision++;

  Map<String, List<String>> _protectedIndex() {
    if (_builtProtectedRevision == _protectedRevision) {
      return _protectedByName;
    }
    _debugIndexBuilds++;
    final byName = <String, List<String>>{};
    for (final entry in downloads.values) {
      final path = entry.filePath;
      if (path != null) (byName[_baseName(path)] ??= <String>[]).add(path);
    }
    for (final entry in _unavailable.values) {
      final path = entry.filePath;
      if (path != null) (byName[_baseName(path)] ??= <String>[]).add(path);
    }
    _protectedByName = byName;
    _builtProtectedRevision = _protectedRevision;
    return byName;
  }

  static String keyFor(Song song) => song.hash.trim().toLowerCase();

  static bool get _caseInsensitivePaths =>
      Platform.isWindows || Platform.isMacOS || Platform.isAndroid;

  static String pathKey(String path) =>
      _caseInsensitivePaths ? path.toLowerCase() : path;

  static int _lastSep(String path) => Platform.isWindows
      ? math.max(path.lastIndexOf('\\'), path.lastIndexOf('/'))
      : path.lastIndexOf('/');

  static String _baseName(String path) {
    final name = path.substring(_lastSep(path) + 1);
    return _caseInsensitivePaths ? name.toLowerCase() : name;
  }

  static String _dirPart(String path) {
    final cut = _lastSep(path);
    if (cut < 0) return '';
    return cut == 0 ? Platform.pathSeparator : path.substring(0, cut);
  }

  static String _normalizeDir(String dir) {
    final raw = dir.isEmpty ? '.' : dir;
    try {
      var normalized = Directory(raw).absolute.uri.normalizePath().toFilePath();
      if (normalized.length > 1 &&
          normalized.endsWith(Platform.pathSeparator)) {
        normalized = normalized.substring(0, normalized.length - 1);
      }
      return _caseInsensitivePaths ? normalized.toLowerCase() : normalized;
    } catch (_) {
      return _caseInsensitivePaths ? raw.toLowerCase() : raw;
    }
  }

  Future<String> _canonicalDir(
    String normDir,
    Map<String, String>? cache, {
    Duration? timeout,
  }) async {
    final hit = cache?[normDir];
    if (hit != null) return hit;
    _debugCanonicalDirChecks++;

    Future<String> resolve() async {
      final sep = Platform.pathSeparator;
      final tail = <String>[];
      var current = Directory(normDir);
      while (true) {
        final path = current.path;
        final cached = cache?[path];
        if (cached != null) {
          return tail.isEmpty
              ? cached
              : _normalizeDir('$cached$sep${tail.reversed.join(sep)}');
        }
        try {
          final resolved = _normalizeDir(await current.resolveSymbolicLinks());
          cache?[path] = resolved;
          return tail.isEmpty
              ? resolved
              : _normalizeDir('$resolved$sep${tail.reversed.join(sep)}');
        } on FileSystemException {
          final parent = current.parent;
          if (parent.path == path) return normDir;
          tail.add(path.substring(_lastSep(path) + 1));
          current = parent;
        }
      }
    }

    final result = timeout == null
        ? await resolve()
        : await resolve().timeout(timeout, onTimeout: () => normDir);
    cache?[normDir] = result;
    return result;
  }

  /// 返回 `true` 表示词法命中，`false` 表示无同名候选；
  /// 返回 `List<String>` 表示存在同名但词法目录不同的候选目录，需按需解析符号链接。
  Object _matchLexical(String path, Iterable<String> candidates) {
    final targetName = _baseName(path);
    String? dirA;
    String? normA;
    List<String>? symlinkDirs;
    for (final candidate in candidates) {
      _debugPathComparisons++;
      if (candidate == path) return true;
      if (_baseName(candidate) != targetName) continue;
      dirA ??= _dirPart(path);
      final dirB = _dirPart(candidate);
      if (dirA == dirB) return true;
      normA ??= _normalizeDir(dirA);
      final normB = _normalizeDir(dirB);
      if (normA == normB) return true;
      (symlinkDirs ??= <String>[]).add(normB);
    }
    return symlinkDirs ?? false;
  }

  /// 单一路径归属判断：先按文件名零 I/O 过滤，仅在文件名相同且词法目录不同时
  /// 按目录规范化并缓存符号链接解析结果。
  FutureOr<bool> matchesAnyPath(
    String path,
    Iterable<String> candidates, {
    Map<String, String>? dirCache,
    Duration? timeout,
  }) {
    final lexical = _matchLexical(path, candidates);
    if (lexical is bool) return lexical;
    return _matchCanonicalDirs(
      _normalizeDir(_dirPart(path)),
      lexical as List<String>,
      dirCache: dirCache,
      timeout: timeout,
    );
  }

  Future<bool> _matchCanonicalDirs(
    String normA,
    List<String> candidateDirs, {
    Map<String, String>? dirCache,
    Duration? timeout,
  }) async {
    final canonA = await _canonicalDir(normA, dirCache, timeout: timeout);
    for (final normB in candidateDirs) {
      if (await _canonicalDir(normB, dirCache, timeout: timeout) == canonA) {
        return true;
      }
    }
    return false;
  }

  bool get hasReplacedDownloads => _unavailable.values.any(
    (entry) => discovered.containsKey(entry.filePath),
  );

  bool canRecoverMovedFile(String key) {
    final entry = _unavailable[key];
    return entry?.ownership?.audio != null || entry?.playbackSha256 != null;
  }

  bool get hasUnavailable => _unavailable.isNotEmpty;
  Map<String, DownloadEntry> get scanEntries => {...downloads, ..._unavailable};
  String? stampFor(String key) => _playbackStamps[key];

  /// O(1) 按文件名查受保护下载路径（进行中、已完成和暂不可用）；常见无同名冲突时零扫描、零 I/O。
  FutureOr<bool> isProtectedDownloadPath(
    String path,
    Iterable<String> pending, {
    Map<String, String>? dirCache,
    Duration? timeout,
  }) {
    List<String>? symlinkDirs;
    if (pending.isNotEmpty) {
      final pendingMatch = _matchLexical(path, pending);
      if (pendingMatch == true) return true;
      if (pendingMatch is List<String>) symlinkDirs = pendingMatch;
    }
    final candidates = _protectedIndex()[_baseName(path)];
    if (candidates != null) {
      final match = _matchLexical(path, candidates);
      if (match == true) return true;
      if (match is List<String>) {
        (symlinkDirs ??= <String>[]).addAll(match);
      }
    }
    if (symlinkDirs == null) return false;
    return _matchCanonicalDirs(
      _normalizeDir(_dirPart(path)),
      symlinkDirs,
      dirCache: dirCache,
      timeout: timeout,
    );
  }

  /// 剔除与 [path] 指向同一文件（含目录别名）的缓存索引项。
  Future<bool> evictPlayCacheForPath(
    String path, {
    Map<String, String>? dirCache,
  }) async {
    if (playCache.isEmpty) return false;
    final targetName = _baseName(path);
    final localDirCache = dirCache ?? <String, String>{};
    var removed = false;
    for (final item in playCache.entries.toList()) {
      final entry = item.value;
      if (!identical(playCache[item.key], entry)) continue;
      if (_baseName(entry.filePath) != targetName) continue;
      final matched = matchesAnyPath(entry.filePath, [
        path,
      ], dirCache: localDirCache);
      if (matched is Future<bool> ? await matched : matched) {
        if (identical(playCache[item.key], entry)) {
          playCache.remove(item.key);
          removed = true;
        }
      }
    }
    return removed;
  }

  /// 复用受保护文件名索引批量剔除冲突缓存项，无文件名冲突时 O(缓存数)、零磁盘 I/O。
  Future<bool> pruneConflictingPlayCache({
    Iterable<String> pending = const [],
    Map<String, String>? dirCache,
  }) async {
    if (playCache.isEmpty) return false;
    final localDirCache = dirCache ?? <String, String>{};
    var changed = false;
    for (final item in playCache.entries.toList()) {
      final entry = item.value;
      if (!identical(playCache[item.key], entry)) continue;
      final matched = isProtectedDownloadPath(
        entry.filePath,
        pending,
        dirCache: localDirCache,
      );
      if (matched is Future<bool> ? await matched : matched) {
        if (identical(playCache[item.key], entry)) {
          playCache.remove(item.key);
          changed = true;
        }
      }
    }
    return changed;
  }

  Set<String> occupiedPaths(Set<String> pending) => {
    ...pending,
    ...playCache.values.map((e) => e.filePath),
    ...downloads.values.map((e) => e.filePath).whereType<String>(),
  };

  void replaceDiscovered(List<Song> songs, Set<String> pending) {
    // 扫描期间可能有任务开始或完成，按此时的路径再次排除。
    final occupied = occupiedPaths(pending).map(pathKey).toSet();
    _filesRevision++;
    discovered.clear();
    for (final song in songs) {
      if (occupied.contains(pathKey(song.id))) continue;
      discovered[song.id] = DownloadEntry(
        song: song,
        quality: AudioQuality.standard,
        status: DownloadStatus.downloaded,
        filePath: song.id,
        discovered: true,
      );
    }
  }

  void markUnavailable(String key, DownloadEntry entry) {
    if (!identical(downloads[key], entry)) return;
    _unavailable[key] = entry;
    downloads.remove(key);
    _invalidateProtectedIndex();
  }

  bool restoreAvailable(String key, DownloadEntry entry) {
    if (!identical(_unavailable[key], entry) ||
        downloads[key]?.status == DownloadStatus.downloading) {
      return false;
    }
    downloads[key] = entry;
    _unavailable.remove(key);
    _invalidateProtectedIndex();
    return true;
  }

  bool recordStamp(String key, DownloadEntry entry, String stamp) {
    if (!identical(downloads[key], entry) || _playbackStamps[key] == stamp) {
      return false;
    }
    _playbackStamps[key] = stamp;
    return true;
  }

  bool relink(DownloadEntry entry, String stamp, String digest) {
    final key = keyFor(entry.song);
    final existing = downloads[key];
    if (!identical(_unavailable[key], entry) ||
        existing?.status == DownloadStatus.downloading ||
        existing?.status == DownloadStatus.downloaded ||
        !discovered.containsKey(entry.filePath) ||
        entry.ownership != null ||
        entry.playbackSha256 != null) {
      return false;
    }
    complete(key, stamp, entry.copyWith(playbackSha256: digest));
    return true;
  }

  /// 持久化失败时回滚一次 [relink] 变更，恢复原 `_unavailable`、先前 `downloads` 与 `discovered` 项。
  void rollbackRelink({
    required DownloadEntry originalUnavailable,
    required DownloadEntry? previousDownload,
    required DownloadEntry? previousDiscovered,
    required String? previousStamp,
  }) {
    final key = keyFor(originalUnavailable.song);
    _unavailable[key] = originalUnavailable;
    if (previousDownload != null) {
      downloads[key] = previousDownload;
    } else {
      downloads.remove(key);
    }
    if (previousStamp != null) {
      _playbackStamps[key] = previousStamp;
    } else {
      _playbackStamps.remove(key);
    }
    final path = originalUnavailable.filePath;
    if (path != null && previousDiscovered != null) {
      discovered[path] = previousDiscovered;
    }
    _invalidateProtectedIndex();
    _filesRevision++;
  }

  /// 新路径只能继承歌曲身份和播放摘要，不能继承原路径的音频或歌词删除权。
  bool restoreMoved(
    DownloadEntry entry,
    String path,
    String stamp,
    String digest,
  ) {
    final key = keyFor(entry.song);
    if (!identical(_unavailable[key], entry) ||
        downloads[key]?.status == DownloadStatus.downloading ||
        !discovered.containsKey(path) ||
        path == entry.filePath ||
        digest != (entry.ownership?.audio ?? entry.playbackSha256)) {
      return false;
    }
    complete(
      key,
      stamp,
      DownloadEntry(
        song: entry.song,
        quality: entry.quality,
        status: DownloadStatus.downloaded,
        filePath: path,
        downloadedAt: entry.downloadedAt,
        playbackSha256: digest,
      ),
    );
    return true;
  }

  void complete(String key, String stamp, DownloadEntry entry) {
    final removedUnavailable = _unavailable.remove(key);
    if (removedUnavailable != null) _invalidateProtectedIndex();
    _playbackStamps[key] = stamp;
    final path = entry.filePath;
    if (path != null && discovered.remove(path) == null && _caseInsensitivePaths) {
      final targetKey = pathKey(path);
      discovered.removeWhere((k, _) => pathKey(k) == targetKey);
    }
    downloads[key] = entry;
    if (path != null && playCache.isNotEmpty) {
      final before = playCache.length;
      playCache.removeWhere(
        (_, item) => _matchLexical(item.filePath, [path]) == true,
      );
      if (playCache.length != before) _playCacheDirty = true;
    }
  }

  void removeCompleted(String key, DownloadEntry entry) {
    if (identical(downloads[key], entry)) {
      downloads.remove(key);
      _playbackStamps.remove(key);
    }
    if (identical(_unavailable[key], entry)) {
      _unavailable.remove(key);
      _invalidateProtectedIndex();
    }
  }

  Future<void> restore(SharedPreferences prefs) async {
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
        final key = keyFor(song);
        final stamp = item['playbackStamp'];
        if (stamp is String && stamp.isNotEmpty) _playbackStamps[key] = stamp;
        downloads[key] = DownloadEntry(
          song: song,
          quality: quality,
          status: DownloadStatus.downloaded,
          filePath: filePath,
          ownership: DownloadOwnership.fromCache(item['ownership']),
          playbackSha256: item['playbackSha256'] as String?,
          downloadedAt: downloadedAtStr != null
              ? DateTime.tryParse(downloadedAtStr)
              : null,
        );
      } catch (error) {
        debugPrint('[Download] 跳过损坏的下载记录: $error');
      }
    }
    if (await _loadPlayCache(prefs)) await persistPlayCache();
  }

  // 同一路径不能同时归下载和可清理缓存管理。冲突项必须从缓存索引持久移除，
  // 否则移除旧下载记录并重启后，下一次清缓存仍可能误删保留的文件。
  // 复用受保护文件名索引，仅在文件名冲突时才解析目录（并按目录缓存），无冲突时零磁盘 I/O。
  Future<bool> _loadPlayCache(SharedPreferences prefs) async {
    final dirCache = <String, String>{};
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
        final matched = isProtectedDownloadPath(
          path,
          const [],
          dirCache: dirCache,
          timeout: _canonicalDirTimeout,
        );
        if (matched is Future<bool> ? await matched : matched) {
          conflict = true;
          continue;
        }
        final song = Song.fromCache(item['song'] as Map<String, dynamic>);
        final quality = AudioQuality.fromApiValue(item['quality'] as String?);
        final safeHash = song.hash
            .trim()
            .toLowerCase()
            .replaceAll(RegExp(r'[^a-z0-9_-]'), '');
        final normalizedKey = safeHash.isNotEmpty
            ? '${safeHash}_${quality.apiValue}'
            : cacheKey.toLowerCase();
        if (normalizedKey != cacheKey) {
          conflict = true;
        }
        final cachedAt =
            DateTime.tryParse(item['cachedAt'] as String? ?? '') ??
            DateTime.now();
        final existing = playCache[normalizedKey];
        if (existing != null && existing.cachedAt.isAfter(cachedAt)) {
          conflict = true;
          continue;
        }
        playCache[normalizedKey] = PlayCacheEntry(
          cacheKey: normalizedKey,
          song: song,
          quality: quality,
          filePath: path,
          size: (item['size'] as int?) ?? 0,
          cachedAt: cachedAt,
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

  Future<void> _downloadsPersistTail = Future<void>.value();
  Future<void> _playCachePersistTail = Future<void>.value();

  Future<void> persistDownloads() {
    final next = _downloadsPersistTail.then(
      (_) => _persistDownloadsNow(),
      onError: (_) => _persistDownloadsNow(),
    );
    _downloadsPersistTail = next.catchError((_) {});
    return next;
  }

  // SharedPreferences 先改进程内缓存，再返回平台提交结果。只还原本次写入的键，
  // 避免全局 reload 覆盖同时写入的其他设置。
  Future<void> _writeIndex(SharedPreferences prefs, String key, String data) async {
    final previous = prefs.getString(key);
    try {
      if (!await prefs.setString(key, data)) {
        throw StateError('无法保存索引 $key');
      }
    } catch (_) {
      try {
        if (previous == null) {
          await prefs.remove(key);
        } else {
          await prefs.setString(key, previous);
        }
      } catch (error) {
        debugPrint('[Download] 还原索引失败: $error');
      }
      rethrow;
    }
  }

  Future<void> _persistDownloadsNow() async {
    final prefs = await SharedPreferences.getInstance();
    final list = [..._unavailable.values, ...downloads.values]
        .where((e) => e.status == DownloadStatus.downloaded)
        .map(
          (e) => {
            'song': e.song.toCache(),
            'quality': e.quality.apiValue,
            'filePath': e.filePath,
            'downloadedAt': e.downloadedAt?.toIso8601String(),
            if (e.ownership != null) 'ownership': e.ownership!.toCache(),
            'playbackSha256': ?e.playbackSha256,
            'playbackStamp': ?_playbackStamps[keyFor(e.song)],
          },
        )
        .toList();
    await _writeIndex(prefs, _downloadsIndexKey, jsonEncode(list));
    try {
      final pruned = await pruneConflictingPlayCache();
      if (pruned || _playCacheDirty) {
        _playCacheDirty = false;
        await persistPlayCache();
      }
    } catch (error) {
      _playCacheDirty = true;
      debugPrint('[Download] 同步清理冲突缓存索引失败: $error');
    }
  }

  Future<void> persistPlayCache() {
    final next = _playCachePersistTail.then(
      (_) => _persistPlayCacheNow(),
      onError: (_) => _persistPlayCacheNow(),
    );
    _playCachePersistTail = next.catchError((_) {});
    return next;
  }

  Future<void> _persistPlayCacheNow() async {
    _playCacheDirty = false;
    final prefs = await SharedPreferences.getInstance();
    final list = playCache.values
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
    try {
      await _writeIndex(prefs, _playCacheIndexKey, jsonEncode(list));
    } catch (_) {
      _playCacheDirty = true;
      rethrow;
    }
  }
}
