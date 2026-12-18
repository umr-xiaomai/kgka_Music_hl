import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'download_index.dart';
import 'download_ownership.dart';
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
      final playbackDigest = entry.playbackSha256;
      if (ownership == null && playbackDigest == null) {
        return (matches: previous == null || previous == before, stamp: before);
      }
      if (scanning &&
          previous == before &&
          identical(_index.downloads[key], entry)) {
        return (matches: true, stamp: before);
      }
      final matches = ownership != null
          ? await ownership.matchesAudio(path, timeout)
          : await DownloadOwnership.verifyRegularFile(
                  path,
                  playbackDigest!,
                  idleTimeout: timeout,
                ) !=
                null;
      return (matches: matches && await stamp() == before, stamp: before);
    } catch (error) {
      debugPrint('[Download] 无法核对本地音频: $error');
      return null;
    }
  }

  bool onlyStatusTimeChanged(DownloadEntry entry, String stamp) {
    if (entry.ownership != null || entry.playbackSha256 != null) return false;
    final old = _index.stampFor(DownloadIndex.keyFor(entry.song))?.split(':');
    final now = stamp.split(':');
    return old != null &&
        old.length == 3 &&
        now.length == 3 &&
        [...old, ...now].every((part) => (int.tryParse(part) ?? 0) > 0) &&
        old[0] == now[0] &&
        old[1] == now[1] &&
        old[2] != now[2];
  }

  /// 旧索引给出完整身份和原路径。短标识及两个内嵌标签只能作交叉核对。
  bool matchesLegacyTrack(DownloadEntry entry, Song local) {
    final song = entry.song;
    if (local.id != entry.filePath ||
        local.artist == '本地音乐' ||
        local.title != song.title.trim() ||
        local.artist != song.artist.trim()) {
      return false;
    }
    final name = _service.fileNameFor(song, entry.quality);
    final start = name.lastIndexOf('[');
    if (start < 0 ||
        name.lastIndexOf('.') <= start ||
        !local.id.contains('.')) {
      return false;
    }
    final suffix = name.substring(start, name.lastIndexOf('.'));
    final stem = local.id.substring(0, local.id.lastIndexOf('.'));
    if (stem.endsWith('/${local.title}')) return false;
    return stem.replaceFirst(RegExp(r' \(\d+\)$'), '').endsWith(suffix);
  }

  Future<String?> legacyPlaybackDigest(
    DownloadEntry entry,
    String expected,
  ) async {
    final path = entry.filePath!;
    try {
      if (await _service.downloadStamp(path).timeout(timeout) != expected) {
        return null;
      }
      final digest = await DownloadOwnership.digestRegularFile(
        path,
      ).timeout(const Duration(seconds: 60));
      if (await _service.downloadStamp(path).timeout(timeout) != expected) {
        return null;
      }
      return digest;
    } catch (_) {
      // 读取失败、路径变更或符号链接仍只读，保留原记录。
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
