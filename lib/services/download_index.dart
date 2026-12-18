import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'download_ownership.dart';

/// 管理下载、暂不可用记录、目录发现和缓存的归属及持久化。
/// 目录发现项不写回索引，未完成的重试也不能挤掉原来暂不可用的记录。
class DownloadIndex {
  static const _downloadsIndexKey = 'ka_music_downloads_index';
  static const _playCacheIndexKey = 'ka_music_play_cache_index';
  final Map<String, DownloadEntry> downloads = {}; // key = hash
  final Map<String, PlayCacheEntry> playCache = {}; // key = hash_quality
  // 暂不可用的索引仍参与持久化，外部发现的歌曲只保留在内存中。
  final _unavailable = <String, DownloadEntry>{};
  final discovered = <String, DownloadEntry>{};
  // 首次观察旧记录时只保存变更线索，绝不补写 ownership。
  final _playbackStamps = <String, String>{};
  static String keyFor(Song song) => song.hash.trim().toLowerCase();

  bool get hasReplacedDownloads => _unavailable.values.any(
    (entry) => discovered.containsKey(entry.filePath),
  );

  bool get hasUnavailable => _unavailable.isNotEmpty;
  Map<String, DownloadEntry> get scanEntries => {...downloads, ..._unavailable};
  String? stampFor(String key) => _playbackStamps[key];

  Set<String> occupiedPaths(Set<String> pending) => {
    ...pending,
    ...playCache.values.map((e) => e.filePath),
    ...downloads.values.map((e) => e.filePath).whereType<String>(),
  };

  void replaceDiscovered(List<Song> songs, Set<String> pending) {
    // 扫描期间可能有任务开始或完成，按此时的路径再次排除。
    final occupied = occupiedPaths(pending);
    discovered.clear();
    for (final song in songs) {
      if (occupied.contains(song.id)) continue;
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
  }

  bool restoreAvailable(String key, DownloadEntry entry) {
    if (!identical(_unavailable[key], entry) ||
        downloads[key]?.status == DownloadStatus.downloading) {
      return false;
    }
    downloads[key] = entry;
    _unavailable.remove(key);
    return true;
  }

  bool recordStamp(String key, DownloadEntry entry, String stamp) {
    if (!identical(downloads[key], entry) || _playbackStamps[key] == stamp) {
      return false;
    }
    _playbackStamps[key] = stamp;
    return true;
  }

  void complete(String key, String stamp, DownloadEntry entry) {
    _unavailable.remove(key);
    _playbackStamps[key] = stamp;
    discovered.remove(entry.filePath);
    downloads[key] = entry;
  }

  void removeCompleted(String key, DownloadEntry entry) {
    if (identical(downloads[key], entry)) {
      downloads.remove(key);
      _playbackStamps.remove(key);
    }
    if (identical(_unavailable[key], entry)) _unavailable.remove(key);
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
          downloadedAt: downloadedAtStr != null
              ? DateTime.tryParse(downloadedAtStr)
              : null,
        );
      } catch (error) {
        debugPrint('[Download] 跳过损坏的下载记录: $error');
      }
    }
    if (_loadPlayCache(prefs)) await persistPlayCache();
  }

  // 同一路径不能同时归下载和可清理缓存管理。冲突项必须从缓存索引持久移除，
  // 否则移除旧下载记录并重启后，下一次清缓存仍可能误删保留的文件。
  bool _loadPlayCache(SharedPreferences prefs) {
    final managed = downloads.values.map((e) => e.filePath).toSet();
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
        playCache[cacheKey] = PlayCacheEntry(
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

  Future<void> persistDownloads() async {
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
            'playbackStamp': ?_playbackStamps[keyFor(e.song)],
          },
        )
        .toList();
    await prefs.setString(_downloadsIndexKey, jsonEncode(list));
  }

  Future<void> persistPlayCache() async {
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
    await prefs.setString(_playCacheIndexKey, jsonEncode(list));
  }
}
