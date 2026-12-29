import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/foundation.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'audio_file_format.dart';
import 'download_index.dart';
import 'download_service.dart';

/// 下载与播放缓存的基础文件检查工具。
class DownloadFileVerifier {
  DownloadFileVerifier(this._service, this._index);

  final DownloadService _service;
  final DownloadIndex _index;
  static const timeout = Duration(milliseconds: 400);
  static const rescanTimeout = Duration(seconds: 3);

  static bool _stampMatches(String? previous, String current) {
    if (previous == null || previous == current) return true;
    // 兼容旧版 3 段式 `size:mtime:ctime` 索引，在重扫刷新前不误判为变更。
    return previous.startsWith('$current:');
  }

  Future<({bool matches, int size})?> checkCache(PlayCacheEntry entry) async {
    final bytes = await size(entry.filePath);
    if (bytes == null) return null;
    try {
      if (bytes <= 0 ||
          bytes != entry.size ||
          !await _service.isCacheFile(entry.filePath).timeout(timeout)) {
        return (matches: false, size: bytes);
      }
      final ext = await audioExtension(File(entry.filePath)).timeout(timeout);
      if (ext == null ||
          (entry.quality == AudioQuality.lossless &&
              !const {'flac', 'ape', 'wav'}.contains(ext))) {
        return (matches: false, size: bytes);
      }
      return (matches: true, size: bytes);
    } catch (error) {
      debugPrint('[Download] 暂时无法检查播放缓存: $error');
      return null;
    }
  }

  Future<({bool matches, String? stamp})?> check(
    DownloadEntry entry, {
    Duration? checkTimeout,
    bool allowStampRefresh = false,
  }) async {
    final path = entry.filePath;
    if (path == null) return null;
    final effectiveTimeout = checkTimeout ?? timeout;
    try {
      final stamp = await _service
          .downloadStamp(path)
          .timeout(effectiveTimeout);
      if (stamp == null) return (matches: false, stamp: null);
      // 手动下载记录的是请求音质，上游可能将无损降级为 MP3。
      if (await audioExtension(File(path)).timeout(effectiveTimeout) == null) {
        return (matches: false, stamp: stamp);
      }
      if (allowStampRefresh) {
        return (matches: true, stamp: stamp);
      }
      final previous = _index.stampFor(DownloadIndex.keyFor(entry.song));
      return (matches: _stampMatches(previous, stamp), stamp: stamp);
    } catch (error) {
      debugPrint('[Download] 无法检查本地音频: $error');
      return null;
    }
  }

  Future<int?> size(String path) async {
    try {
      return await _service.fileSize(path).timeout(timeout);
    } on TimeoutException {
      debugPrint(
        '[KA Music][playback] local-file check timeout; use network source',
      );
      return null;
    } catch (error) {
      debugPrint(
        '[KA Music][playback] local-file check failed; use network source: $error',
      );
      return null;
    }
  }
}
