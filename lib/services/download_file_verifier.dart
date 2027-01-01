import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/foundation.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'audio_file_format.dart';
import 'download_service.dart';

/// 下载与播放缓存的基础文件检查工具。
class DownloadFileVerifier {
  DownloadFileVerifier(this._service);

  final DownloadService _service;
  static const timeout = Duration(milliseconds: 400);
  static const rescanTimeout = Duration(seconds: 3);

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

  /// 轻量检查已下载文件是否存在、非空且音频头可读；超时或瞬时 I/O 异常返回 null。
  Future<bool?> check(DownloadEntry entry, {Duration? checkTimeout}) async {
    final path = entry.filePath;
    if (path == null || path.isEmpty) return false;
    final effectiveTimeout = checkTimeout ?? timeout;
    try {
      final bytes = await _service.fileSize(path).timeout(effectiveTimeout);
      if (bytes <= 0) return false;
      // 手动下载记录的是请求音质，上游可能将无损降级为 MP3。
      return await audioExtension(File(path)).timeout(effectiveTimeout) != null;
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
