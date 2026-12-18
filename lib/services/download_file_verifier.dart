import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/download_models.dart';
import 'download_index.dart';
import 'download_service.dart';

/// 只读取文件。保留或撤下下载记录由调用方在核对请求时序后决定。
class DownloadFileVerifier {
  DownloadFileVerifier(this._service, this._index);

  final DownloadIndex _index;

  final DownloadService _service;
  static const timeout = Duration(milliseconds: 400);

  // null 表示读取异常，不能因此丢弃原记录。目录扫描只复核变化的
  // 文件；实际点播、确认重复下载和恢复原件时必须核对已有摘要。
  Future<({bool matches, String? stamp})?> check(
    DownloadEntry entry, {
    bool scanning = false,
  }) async {
    final path = entry.filePath!;
    Future<String?> stamp() => _service.downloadStamp(path).timeout(timeout);
    try {
      final before = await stamp();
      if (before == null) return (matches: false, stamp: null);
      final key = DownloadIndex.keyFor(entry.song);
      final previous = _index.stampFor(key);
      final ownership = entry.ownership;
      if (ownership == null) {
        return (matches: previous == null || previous == before, stamp: before);
      }
      if (scanning &&
          previous == before &&
          identical(_index.downloads[key], entry)) {
        return (matches: true, stamp: before);
      }
      final matches = await ownership.matchesAudio(path, timeout);
      return (matches: matches && await stamp() == before, stamp: before);
    } catch (error) {
      debugPrint('[Download] 无法核对本地音频: $error');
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
        '[KA Music][playback] local-file check failed; use network source: '
        '$error',
      );
      return null;
    }
  }
}
