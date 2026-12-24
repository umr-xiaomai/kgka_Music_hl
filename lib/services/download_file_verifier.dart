import 'dart:async';
import 'dart:io' show Platform;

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

  // null 表示读取异常，保留原记录。只有仍可用、状态未变的同一条记录
  // 才能复用上次核对结果。删除始终独立核对下载时的归属凭据。
  Future<({bool matches, String? stamp})?> check(DownloadEntry entry) async {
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
      // Windows 上原地改写再还原修改时间时，FileStat.changed 也可能不变。
      // 这时即使大小和时间都吻合，也要核对下载或重新关联时保存的摘要。
      if ((kIsWeb || !Platform.isWindows) &&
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

  static final RegExp _dupSuffixRegExp = RegExp(r' \(\d+\)$');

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
    return stem.replaceFirst(_dupSuffixRegExp, '').endsWith(suffix);
  }

  Future<String?> playbackDigest(String path, String expected) async {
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

  /// 只在存在带摘要的失联记录时核对文件。字节数用于缩小范围，
  /// 匹配必须基于完整内容；多个副本或读取不完整时不自动选路径。
  Future<Map<String, ({String path, String stamp})>> findMovedFiles(
    Map<String, DownloadEntry> missing,
    Iterable<String> paths, {
    required bool Function() isCurrent,
  }) async {
    final sizes = <int>{};
    for (final entry in missing.values) {
      final stamp = _index.stampFor(DownloadIndex.keyFor(entry.song));
      final size = int.tryParse(stamp?.split(':').first ?? '');
      if (size == null || size <= 0) {
        sizes.clear();
        break;
      }
      sizes.add(size);
    }
    final unique = <String, ({String path, String stamp})>{};
    final seen = <String>{};
    for (final path in paths) {
      if (!isCurrent()) return {};
      final stamp = await _service.downloadStamp(path).timeout(timeout);
      if (stamp == null) return {};
      if (sizes.isNotEmpty &&
          !sizes.contains(int.tryParse(stamp.split(':').first))) {
        continue;
      }
      final digest = await playbackDigest(path, stamp);
      if (digest == null) return {};
      if (!missing.containsKey(digest)) continue;
      if (seen.add(digest)) {
        unique[digest] = (path: path, stamp: stamp);
      } else {
        unique.remove(digest);
      }
    }
    return unique;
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
