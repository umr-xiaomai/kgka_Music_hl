import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';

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

class _PathIndexedMap<V> extends MapBase<String, V> {
  _PathIndexedMap(this._pathOf, this._byPathKey);

  final Map<String, V> _inner = {};
  final String Function(String key, V value) _pathOf;
  final Map<String, Set<String>> _byPathKey;

  void _index(String key, V value) {
    final pk = DownloadIndex.pathKey(_pathOf(key, value));
    (_byPathKey[pk] ??= <String>{}).add(key);
  }

  void _unindex(String key, V value) {
    final pk = DownloadIndex.pathKey(_pathOf(key, value));
    final bucket = _byPathKey[pk];
    if (bucket == null) return;
    bucket.remove(key);
    if (bucket.isEmpty) _byPathKey.remove(pk);
  }

  @override
  V? operator [](Object? key) => _inner[key];

  @override
  void operator []=(String key, V value) {
    final previous = _inner[key];
    if (previous != null) _unindex(key, previous);
    _inner[key] = value;
    _index(key, value);
  }

  @override
  void clear() {
    if (_inner.isEmpty) return;
    _inner.clear();
    _byPathKey.clear();
  }

  @override
  Iterable<String> get keys => _inner.keys;
  @override
  Iterable<V> get values => _inner.values;
  @override
  Iterable<MapEntry<String, V>> get entries => _inner.entries;
  @override
  int get length => _inner.length;
  @override
  bool get isEmpty => _inner.isEmpty;
  @override
  bool get isNotEmpty => _inner.isNotEmpty;
  @override
  bool containsKey(Object? key) => _inner.containsKey(key);

  @override
  V? remove(Object? key) {
    final removed = _inner.remove(key);
    if (removed != null && key is String) _unindex(key, removed);
    return removed;
  }
}

/// 下载和播放缓存的轻量索引。
class DownloadIndex {
  static const _downloadsIndexKey = 'ka_music_downloads_index';
  static const _playCacheIndexKey = 'ka_music_play_cache_index';
  static const _playCacheV2Key = 'ka_music_play_cache_index_v2';

  final Map<String, Set<String>> _playCacheByPathKey = {};
  final Map<String, Set<String>> _discoveredByPathKey = {};

  late final Map<String, DownloadEntry> downloads = _TrackedDownloadMap(() {
    _invalidateProtectedIndex();
    _filesRevision++;
  });
  late final Map<String, PlayCacheEntry> playCache =
      _PathIndexedMap<PlayCacheEntry>(
        (_, entry) => entry.filePath,
        _playCacheByPathKey,
      );
  final _unavailable = <String, DownloadEntry>{};
  final _redownloadBackups = <String, DownloadEntry>{};
  late final Map<String, DownloadEntry> discovered =
      _PathIndexedMap<DownloadEntry>((key, _) => key, _discoveredByPathKey);

  int _filesRevision = 0;
  int get filesRevision => _filesRevision;

  int _protectedRevision = 0;
  int _builtProtectedRevision = -1;
  Map<String, List<String>> _protectedByName = const {};
  int _debugIndexBuilds = 0;
  int _debugPathComparisons = 0;
  int _debugCanonicalDirChecks = 0;

  ({int indexBuilds, int pathComparisons, int canonicalDirChecks})
  get protectionStats => (
    indexBuilds: _debugIndexBuilds,
    pathComparisons: _debugPathComparisons,
    canonicalDirChecks: _debugCanonicalDirChecks,
  );

  static String keyFor(Song song) {
    final normalizedHash = song.hash.trim().toLowerCase();
    if (normalizedHash.isNotEmpty) return normalizedHash;
    final albumAudioId = song.albumAudioId?.trim().toLowerCase() ?? '';
    if (albumAudioId.isNotEmpty) return '${song.source.name}:aid:$albumAudioId';
    final id = song.id.trim().toLowerCase();
    if (id.isNotEmpty) return '${song.source.name}:id:$id';
    final title = song.title.trim().toLowerCase();
    final artist = song.artist.trim().toLowerCase();
    if (title.isNotEmpty || artist.isNotEmpty) {
      final album = (song.albumName ?? '').trim().toLowerCase();
      final durationMs = song.duration?.inMilliseconds ?? 0;
      return '${song.source.name}:meta:$title|$artist|$album|$durationMs';
    }
    return '';
  }

  static bool get _caseInsensitivePaths =>
      Platform.isWindows || Platform.isMacOS || Platform.isAndroid;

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

  static String baseNameOf(String path) => _baseName(path);

  static String dirKeyOf(String path) => pathKey(_dirPart(path));

  static String pathKey(String path) {
    final raw = path.isEmpty ? '.' : path;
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

  void _invalidateProtectedIndex() => _protectedRevision++;

  Map<String, List<String>> _protectedIndex() {
    if (_builtProtectedRevision == _protectedRevision) return _protectedByName;
    _debugIndexBuilds++;
    final byName = <String, List<String>>{};
    for (final entry in [
      ...downloads.values,
      ..._unavailable.values,
      ..._redownloadBackups.values,
    ]) {
      final path = entry.filePath;
      if (path != null) (byName[_baseName(path)] ??= <String>[]).add(path);
    }
    _protectedByName = byName;
    _builtProtectedRevision = _protectedRevision;
    return byName;
  }

  Future<String> _canonicalDir(
    String directory,
    Map<String, String>? cache,
  ) async {
    final normalized = pathKey(directory);
    final hit = cache?[normalized];
    if (hit != null) return hit;
    _debugCanonicalDirChecks++;
    try {
      final resolved = pathKey(
        await Directory(normalized).resolveSymbolicLinks(),
      );
      cache?[normalized] = resolved;
      return resolved;
    } on FileSystemException {
      cache?[normalized] = normalized;
      return normalized;
    }
  }

  Object _matchLexical(String path, Iterable<String> candidates) {
    final targetName = _baseName(path);
    String? directory;
    String? normalizedDirectory;
    List<String>? aliases;
    for (final candidate in candidates) {
      _debugPathComparisons++;
      if (candidate == path) return true;
      if (_baseName(candidate) != targetName) continue;
      directory ??= _dirPart(path);
      final otherDirectory = _dirPart(candidate);
      if (directory == otherDirectory) return true;
      normalizedDirectory ??= pathKey(directory);
      final normalizedOther = pathKey(otherDirectory);
      if (normalizedDirectory == normalizedOther) return true;
      (aliases ??= <String>[]).add(normalizedOther);
    }
    return aliases ?? false;
  }

  FutureOr<bool> matchesAnyPath(
    String path,
    Iterable<String> candidates, {
    Map<String, String>? dirCache,
  }) {
    final lexical = _matchLexical(path, candidates);
    if (lexical is bool) return lexical;
    return _matchCanonicalDirs(
      pathKey(_dirPart(path)),
      lexical as List<String>,
      dirCache,
    );
  }

  Future<bool> matchesAnyCanonicalDir(
    String path,
    Iterable<String> candidateDirKeys, {
    Map<String, String>? dirCache,
  }) {
    final list = candidateDirKeys.toList(growable: false);
    if (list.isEmpty) return Future<bool>.value(false);
    return _matchCanonicalDirs(pathKey(_dirPart(path)), list, dirCache);
  }

  Future<bool> _matchCanonicalDirs(
    String directory,
    List<String> candidates,
    Map<String, String>? dirCache,
  ) async {
    final canonical = await _canonicalDir(directory, dirCache);
    for (final candidate in candidates) {
      if (await _canonicalDir(candidate, dirCache) == canonical) return true;
    }
    return false;
  }

  bool get hasUnavailable => _unavailable.isNotEmpty;
  int get unavailableCount => _unavailable.length;
  Map<String, DownloadEntry> get scanEntries => {...downloads, ..._unavailable};

  void setRedownloadBackup(String key, DownloadEntry entry) {
    _redownloadBackups[key] = entry;
    _invalidateProtectedIndex();
  }

  DownloadEntry? takeRedownloadBackup(String key) {
    final removed = _redownloadBackups.remove(key);
    if (removed != null) _invalidateProtectedIndex();
    return removed;
  }

  void clearRedownloadBackup(String key) {
    if (_redownloadBackups.remove(key) != null) {
      _invalidateProtectedIndex();
    }
  }

  FutureOr<bool> isProtectedDownloadPath(
    String path,
    Iterable<String> activePaths, {
    Map<String, String>? dirCache,
  }) {
    final candidates = <String>[
      ...activePaths,
      ...?_protectedIndex()[_baseName(path)],
    ];
    if (candidates.isEmpty) return false;
    return matchesAnyPath(path, candidates, dirCache: dirCache);
  }

  Future<bool> evictPlayCacheForPath(
    String path, {
    Map<String, String>? dirCache,
  }) async {
    if (playCache.isEmpty) return false;
    var removed = false;
    for (final item in playCache.entries.toList()) {
      final entry = item.value;
      if (!identical(playCache[item.key], entry) ||
          _baseName(entry.filePath) != _baseName(path)) {
        continue;
      }
      final match = matchesAnyPath(entry.filePath, [path], dirCache: dirCache);
      if (match is Future<bool> ? await match : match) {
        if (identical(playCache[item.key], entry)) {
          playCache.remove(item.key);
          removed = true;
        }
      }
    }
    return removed;
  }

  Future<bool> pruneConflictingPlayCache({
    Iterable<String> activePaths = const [],
    Map<String, String>? dirCache,
  }) async {
    var changed = false;
    for (final item in playCache.entries.toList()) {
      final entry = item.value;
      if (!identical(playCache[item.key], entry)) continue;
      final protected = isProtectedDownloadPath(
        entry.filePath,
        activePaths,
        dirCache: dirCache,
      );
      if (protected is Future<bool> ? await protected : protected) {
        if (identical(playCache[item.key], entry)) {
          playCache.remove(item.key);
          changed = true;
        }
      }
    }
    return changed;
  }

  Set<String> occupiedPaths(Set<String> activePaths) => {
    ...activePaths,
    ...playCache.values.map((entry) => entry.filePath),
    ...downloads.values.map((entry) => entry.filePath).whereType<String>(),
    ..._redownloadBackups.values
        .map((entry) => entry.filePath)
        .whereType<String>(),
  };

  void replaceDiscovered(List<Song> songs, Set<String> activePaths) {
    final occupied = occupiedPaths(activePaths).map(pathKey).toSet();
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

  bool removeDiscovered(String key, DownloadEntry entry) {
    if (!identical(discovered[key], entry)) return false;
    discovered.remove(key);
    _filesRevision++;
    return true;
  }

  void complete(String key, DownloadEntry entry) {
    final removedUnavailable = _unavailable.remove(key);
    final removedBackup = _redownloadBackups.remove(key);
    if (removedUnavailable != null || removedBackup != null) {
      _invalidateProtectedIndex();
    }
    final path = entry.filePath;
    final targetKey = path == null ? null : pathKey(path);
    if (targetKey != null && discovered.isNotEmpty) {
      final discoveredKeys = _discoveredByPathKey[targetKey]?.toList();
      if (discoveredKeys != null) {
        for (final candidate in discoveredKeys) {
          discovered.remove(candidate);
        }
      }
    }
    downloads[key] = entry;
    if (targetKey != null && playCache.isNotEmpty) {
      final cacheKeys = _playCacheByPathKey[targetKey]?.toList();
      if (cacheKeys != null) {
        for (final cacheKey in cacheKeys) {
          playCache.remove(cacheKey);
        }
      }
    }
  }

  void removeCompleted(String key, DownloadEntry entry) {
    if (identical(downloads[key], entry)) {
      downloads.remove(key);
    }
    if (identical(_unavailable[key], entry)) {
      _unavailable.remove(key);
      _invalidateProtectedIndex();
      _filesRevision++;
    }
    if (identical(_redownloadBackups[key], entry)) {
      _redownloadBackups.remove(key);
      _invalidateProtectedIndex();
    }
  }

  /// 清理全部已缺失/失效的下载索引记录，不涉及磁盘文件操作。
  int clearUnavailable() {
    if (_unavailable.isEmpty) return 0;
    final count = _unavailable.length;
    _unavailable.clear();
    _invalidateProtectedIndex();
    _filesRevision++;
    return count;
  }

  Future<void> restore(SharedPreferences prefs) async {
    for (final item in _indexRows(prefs, _downloadsIndexKey)) {
      try {
        final song = Song.fromCache(
          (item['song'] as Map).cast<String, dynamic>(),
        );
        final quality = AudioQuality.fromApiValue(item['quality'] as String?);
        final filePath = item['filePath'] as String?;
        final key = keyFor(song);
        if (song.source == SongSource.local ||
            filePath == null ||
            filePath.isEmpty ||
            key.isEmpty) {
          continue;
        }
        // 兼容旧版索引中的 playbackStamp 字段：读取时静默忽略，不强制迁移或降级。
        final downloadedAt = item['downloadedAt'] as String?;
        downloads[key] = DownloadEntry(
          song: song,
          quality: quality,
          status: DownloadStatus.downloaded,
          filePath: filePath,
          downloadedAt: downloadedAt == null
              ? null
              : DateTime.tryParse(downloadedAt),
        );
      } catch (error) {
        debugPrint('[Download] 跳过损坏的下载记录: $error');
      }
    }
    if (await _loadPlayCache(prefs)) await persistPlayCache();
  }

  Future<bool> _loadPlayCache(SharedPreferences prefs) async {
    var changed = false;
    final rows = [
      ..._indexRows(prefs, _playCacheIndexKey),
      ..._indexRows(prefs, _playCacheV2Key),
    ];
    for (final item in rows) {
      try {
        final path = item['filePath'] as String?;
        final rawKey = item['cacheKey'] as String?;
        if (path == null || path.isEmpty || rawKey == null || rawKey.isEmpty) {
          continue;
        }
        final song = Song.fromCache(
          (item['song'] as Map).cast<String, dynamic>(),
        );
        final quality = AudioQuality.fromApiValue(item['quality'] as String?);
        final safeHash = song.hash.trim().toLowerCase().replaceAll(
          RegExp(r'[^a-z0-9_-]'),
          '',
        );
        const legacyPrefix =
            'pending'
            ':';
        final normalizedKey = safeHash.isEmpty
            ? rawKey.startsWith(legacyPrefix)
                  ? rawKey.substring(legacyPrefix.length)
                  : rawKey
            : '${safeHash}_${quality.apiValue}';
        final cachedAt =
            DateTime.tryParse(item['cachedAt'] as String? ?? '') ??
            DateTime.now();
        final existing = playCache[normalizedKey];
        if (existing != null && existing.cachedAt.isAfter(cachedAt)) {
          changed = true;
          continue;
        }
        final protected = isProtectedDownloadPath(path, const []);
        if (protected is Future<bool> ? await protected : protected) {
          changed = true;
          continue;
        }
        if (normalizedKey != rawKey || rawKey.startsWith(legacyPrefix)) {
          changed = true;
        }
        playCache[normalizedKey] = PlayCacheEntry(
          cacheKey: normalizedKey,
          song: song,
          quality: quality,
          filePath: path,
          size: (item['size'] as num?)?.toInt() ?? 0,
          cachedAt: cachedAt,
        );
      } catch (error) {
        debugPrint('[Download] 跳过损坏的播放缓存记录: $error');
        changed = true;
      }
    }
    return changed || prefs.containsKey(_playCacheV2Key);
  }

  Iterable<Map<String, dynamic>> _indexRows(
    SharedPreferences prefs,
    String key,
  ) {
    try {
      final decoded = jsonDecode(prefs.getString(key) ?? '[]');
      if (decoded is List) return decoded.whereType<Map<String, dynamic>>();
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

  Future<void> _writeIndex(
    SharedPreferences prefs,
    String key,
    String data,
  ) async {
    final previous = prefs.getString(key);
    try {
      if (!await prefs.setString(key, data)) throw StateError('无法保存索引 $key');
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
    final persisted = <String, DownloadEntry>{
      ..._unavailable,
      for (final item in _redownloadBackups.entries)
        if (item.value.status == DownloadStatus.downloaded)
          item.key: item.value,
      for (final item in downloads.entries)
        if (item.value.status == DownloadStatus.downloaded)
          item.key: item.value,
    };
    final list = persisted.values
        .map(
          (entry) => {
            'song': entry.song.toCache(),
            'quality': entry.quality.apiValue,
            'filePath': entry.filePath,
            'downloadedAt': entry.downloadedAt?.toIso8601String(),
          },
        )
        .toList();
    await _writeIndex(prefs, _downloadsIndexKey, jsonEncode(list));
    if (await pruneConflictingPlayCache()) await persistPlayCache();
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
    final prefs = await SharedPreferences.getInstance();
    final list = playCache.values
        .map(
          (entry) => {
            'cacheKey': entry.cacheKey,
            'song': entry.song.toCache(),
            'quality': entry.quality.apiValue,
            'filePath': entry.filePath,
            'size': entry.size,
            'cachedAt': entry.cachedAt.toIso8601String(),
          },
        )
        .toList();
    await _writeIndex(prefs, _playCacheIndexKey, jsonEncode(list));
    if (prefs.containsKey(_playCacheV2Key)) {
      await _writeIndex(prefs, _playCacheV2Key, '[]');
    }
  }
}
