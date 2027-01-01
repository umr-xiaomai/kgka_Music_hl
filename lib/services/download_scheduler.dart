import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'cover_service.dart';
import 'download_file_verifier.dart';
import 'download_index.dart';
import 'download_metadata_writer.dart';
import 'download_service.dart';
import 'kugou_quality.dart';
import 'music_api.dart';

enum _Admission { skipped, cancelled, failed, enqueued }

/// 同一次下载的高品取链和标签写入共用详情，重试时重新获取。
class _DownloadAttempt {
  _DownloadAttempt(this.song, this._api, {this.previousCompleted});

  final Song song;
  final MusicApi _api;
  final DownloadEntry? previousCompleted;
  late final Future<Song?> detail = _loadDetail();

  Future<Song?> _loadDetail() async {
    try {
      return await _api.songDetail(song).timeout(const Duration(seconds: 6));
    } catch (error) {
      debugPrint('[Download] Could not enrich song metadata: $error');
      return null;
    }
  }
}

typedef _MetadataWaiter = ({
  String key,
  _DownloadAttempt attempt,
  Completer<bool> ready,
});

/// 负责手动下载任务的生命周期。同曲重试串行，旧任务不能发布结果。
class DownloadScheduler {
  DownloadScheduler(
    this._service,
    this._api,
    this._index,
    this._files, {
    required this.onChanged,
    this.onProgress,
    this.onPathClaimed,
    Future<Uint8List?> Function(String url)? fetchCover,
  }) : _fetchCover = fetchCover ?? CoverService.instance.downloadCover;

  final DownloadService _service;
  final MusicApi _api;
  final DownloadIndex _index;
  final DownloadFileVerifier _files;
  final VoidCallback onChanged;
  final void Function(String key, double progress)? onProgress;
  final Future<void> Function(String path)? onPathClaimed;
  final Future<Uint8List?> Function(String url) _fetchCover;
  static const saveLyricsFileKey = 'settings.download_save_lyrics_file';
  final Map<String, _DownloadAttempt> _downloadAttempts = {};
  final Map<String, Future<void>> _transferTails = {};
  final pendingFiles = <String>{};
  int _metadataRunning = 0;
  final List<_MetadataWaiter> _metadataWaiters = [];

  /// 重扫重新找回原件时，不再接受此前失败任务的回调。
  void forgetAttempt(String key) {
    _downloadAttempts.remove(key);
    _wakeCancelledMetadataWaiters(key);
  }

  Future<_DownloadAttempt?> _beginDownload(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) async {
    if (song.source == SongSource.local) return null;
    final key = DownloadIndex.keyFor(song);
    if (key.isEmpty) return null;
    final existing = _index.downloads[key];
    if (existing?.status == DownloadStatus.downloading) return null;
    DownloadEntry? previousCompleted;
    if (existing?.status == DownloadStatus.downloaded) {
      final valid = await _files.check(existing!);
      if (!identical(_index.downloads[key], existing)) return null;
      if (!force) {
        if (valid == null || valid) return null;
      } else if (valid != false) {
        previousCompleted = existing;
      }
    }
    final attempt = _DownloadAttempt(
      song,
      _api,
      previousCompleted: previousCompleted,
    );
    _downloadAttempts[key] = attempt;
    if (previousCompleted != null) {
      _index.setRedownloadBackup(key, previousCompleted);
    }
    _index.downloads[key] = DownloadEntry(
      song: song,
      quality: quality,
      status: DownloadStatus.downloading,
      filePath: previousCompleted?.filePath,
    );
    onProgress?.call(key, 0.0);
    onChanged();
    return attempt;
  }

  Future<void> download(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) async {
    await _submit(song, quality, waitForTransfer: true, force: force);
  }

  void _fail(
    String key,
    _DownloadAttempt attempt,
    AudioQuality quality,
    String message,
  ) {
    final backup =
        attempt.previousCompleted ?? _index.takeRedownloadBackup(key);
    if (backup != null) {
      _index.clearRedownloadBackup(key);
      _index.downloads[key] = backup;
      onProgress?.call(key, 1.0);
      onChanged();
      return;
    }
    _index.downloads[key] = DownloadEntry(
      song: attempt.song,
      quality: quality,
      status: DownloadStatus.failed,
      error: message,
    );
    onProgress?.call(key, 0.0);
    onChanged();
  }

  /// 酷狗按无损 → 高品 → 标准取链。云盘和网易云各用自己的地址接口。
  Future<({AudioQuality quality, String url})> _resolveDownloadUrlWithFallback(
    _DownloadAttempt attempt,
    AudioQuality quality,
  ) async {
    final song = attempt.song;
    if (song.isCloudDrive) {
      final playUrl = await _api.cloudSongUrl(song);
      if (playUrl.url.isEmpty) {
        throw Exception('云盘歌曲暂时没有可下载地址');
      }
      return (quality: quality, url: playUrl.url);
    }
    if (song.source == SongSource.netease) {
      // 网易云 wyy /song/url 的 br 仅是码率 hint，VIP/无版权/网络异常对所有档位等价，
      // 无需做 3 次重复请求。
      final playUrl = await _resolveNeteaseDownloadUrl(song, quality);
      return (quality: quality, url: playUrl.url);
    }
    final key = DownloadIndex.keyFor(song);
    final (playUrl, tier) = await _api.resolveKugou(
      song,
      quality,
      loadDetail: () => attempt.detail,
      cancelled: () => _downloadAttempts[key] != attempt,
    );
    if (playUrl.url.isEmpty) throw Exception('这首歌暂时没有可播放地址');
    if (tier == AudioQuality.lossless && playUrl.isLosslessSubstitute) {
      throw Exception('无损音源不可用，请选择其他下载音质');
    }
    final actual = playUrl.isStandardBitrate ? AudioQuality.standard : tier;
    return (quality: actual, url: playUrl.url);
  }

  Future<_Admission> _submit(
    Song song,
    AudioQuality quality, {
    required bool waitForTransfer,
    bool force = false,
  }) async {
    final key = DownloadIndex.keyFor(song);
    final attempt = await _beginDownload(song, quality, force: force);
    if (attempt == null) return _Admission.skipped;
    var effectiveQuality = quality;
    try {
      final resolved = await _resolveDownloadUrlWithFallback(attempt, quality);
      effectiveQuality = resolved.quality;
      if (_downloadAttempts[key] != attempt) return _Admission.cancelled;
      // 用实际成功的档位更新下载条目，避免索引/文件名标记为不可用的档位。
      _index.downloads[key] = DownloadEntry(
        song: song,
        quality: resolved.quality,
        status: DownloadStatus.downloading,
        filePath: attempt.previousCompleted?.filePath,
      );
      onProgress?.call(key, 0.0);
      onChanged();
      final transfer = _transfer(attempt, resolved.quality, resolved.url);
      if (waitForTransfer) {
        await transfer;
      } else {
        unawaited(transfer);
      }
      return _Admission.enqueued;
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return _Admission.cancelled;
      _fail(key, attempt, effectiveQuality, error.toString());
      return _Admission.failed;
    }
  }

  /// 批量下载：把一组歌曲一次性加入现有下载队列。
  ///
  /// - 已下载、正在下载的歌曲自动跳过；
  /// - 播放地址解析失败或无地址的歌曲进入失败列表，可单独重试；
  /// - 地址解析采用有限并发（4 路），避免一次性发起大量请求；
  /// - 传输并发、进度和断点续传由 [DownloadService] 管理。
  Future<BatchDownloadResult> enqueueBatch(
    List<Song> songs,
    AudioQuality quality,
  ) async {
    const urlConcurrency = 4;
    var enqueued = 0;
    var skipped = 0;
    var failed = 0;
    var cancelled = 0;
    var cursor = 0;

    Future<void> worker() async {
      while (cursor < songs.length) {
        final result = await _submit(
          songs[cursor++],
          quality,
          waitForTransfer: false,
        );
        switch (result) {
          case _Admission.skipped:
            skipped++;
          case _Admission.cancelled:
            cancelled++;
          case _Admission.failed:
            failed++;
          case _Admission.enqueued:
            enqueued++;
        }
      }
    }

    final workerCount = songs.length < urlConcurrency
        ? songs.length
        : urlConcurrency;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    return BatchDownloadResult(
      enqueued: enqueued,
      skipped: skipped,
      failed: failed,
      cancelled: cancelled,
    );
  }

  /// 文件传输（播放地址已解析）。成功后写入已下载索引，失败进入失败列表。
  Future<void> _transfer(
    _DownloadAttempt attempt,
    AudioQuality quality,
    String url,
  ) async {
    final key = DownloadIndex.keyFor(attempt.song);
    // A cancelled finalizer must finish its atomic replacement before a retry
    // can download/tag the same path. Only the current attempt may publish it.
    final previous = _transferTails[key];
    final done = Completer<void>();
    _transferTails[key] = done.future;
    try {
      if (previous != null) await previous;
      if (_downloadAttempts[key] != attempt) return;
      await _runTransfer(attempt, quality, url);
    } finally {
      done.complete();
      if (identical(_transferTails[key], done.future)) {
        _transferTails.remove(key);
      }
    }
  }

  FutureOr<bool> _isPathUsedByOtherDownload(
    String candidate, {
    required String excludingKey,
  }) {
    final otherPaths = <String>[
      for (final item in _index.scanEntries.entries)
        if (item.key != excludingKey && item.value.filePath != null)
          item.value.filePath!,
    ];
    if (otherPaths.isEmpty) return false;
    return _index.matchesAnyPath(candidate, otherPaths);
  }

  FutureOr<bool> _isLyricsUsedByOtherTrack(
    String candidateLrc, {
    required String excludingKey,
  }) {
    final otherLrcs = <String>[
      for (final item in _index.scanEntries.entries)
        if (item.key != excludingKey && item.value.filePath != null)
          DownloadMetadataWriter.lyricsFilePath(item.value.filePath!),
      for (final discoveredPath in _index.discovered.keys)
        DownloadMetadataWriter.lyricsFilePath(discoveredPath),
    ];
    if (otherLrcs.isEmpty) return false;
    return _index.matchesAnyPath(candidateLrc, otherLrcs);
  }

  Future<void> _runTransfer(
    _DownloadAttempt attempt,
    AudioQuality quality,
    String url,
  ) async {
    final song = attempt.song;
    final key = DownloadIndex.keyFor(song);
    final oldPath = attempt.previousCompleted?.filePath;
    String? created;
    String? pendingPath;
    var published = false;
    var preserveCreated = false;
    try {
      // 传输启动时即并发拉取详情、歌词与封面，避免落盘后在 3 槽元数据信号量内串行等待网络。
      final metadataFuture = _prepareDownloadMetadata(attempt);
      unawaited(metadataFuture);
      var lastEmitMs = 0;
      var lastEmitProgress = -1.0;
      var notifiedStart = false;
      final path = await _service.download(
        song: song,
        quality: quality,
        url: url,
        onProgress: (received, total) {
          final progress = total > 0 ? received / total : 0.0;
          final entry = _index.downloads[key];
          if (_downloadAttempts[key] != attempt ||
              entry?.status != DownloadStatus.downloading) {
            return;
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final isFirstByte = !notifiedStart && progress > 0;
          final isComplete = progress >= 1.0 && lastEmitProgress < 1.0;
          final deltaReached = (progress - lastEmitProgress).abs() >= 0.01;
          final intervalReached = nowMs - lastEmitMs >= 100;
          if (!isFirstByte &&
              !isComplete &&
              !deltaReached &&
              !intervalReached) {
            return;
          }
          lastEmitMs = nowMs;
          lastEmitProgress = progress;
          _index.downloads[key] = entry!.copyWith(progress: progress);
          onProgress?.call(key, progress);
          if (isFirstByte) {
            notifiedStart = true;
            onChanged();
          } else if (onProgress == null) {
            onChanged();
          }
        },
      );
      created = path;
      pendingPath = path;
      pendingFiles.add(path);
      try {
        await onPathClaimed?.call(path);
      } catch (error) {
        debugPrint('[Download] 清理冲突缓存索引失败: $error');
      }
      if (_downloadAttempts[key] != attempt) return;
      final landedStamp = await _service.downloadStamp(path);
      if (_downloadAttempts[key] != attempt) return;
      if (landedStamp == null) throw StateError('下载文件已不可用');
      if (!await _acquireMetadataSlot(key, attempt)) return;
      try {
        if (_downloadAttempts[key] != attempt) return;
        final metadata = await metadataFuture;
        if (_downloadAttempts[key] != attempt) return;
        final currentStamp = await _service.downloadStamp(path);
        if (_downloadAttempts[key] != attempt) return;
        if (currentStamp == null) throw StateError('下载文件已不可用');
        if (currentStamp != landedStamp) {
          preserveCreated = true;
          _fail(key, attempt, quality, '下载文件已被外部修改');
          return;
        }
        final prefs = await SharedPreferences.getInstance();
        if (_downloadAttempts[key] != attempt) return;
        final saveLyricsFile = prefs.getBool(saveLyricsFileKey) ?? false;
        await _service.writeDownloadMetadata(
          filePath: path,
          song: metadata.song,
          lyricsText: metadata.lyrics,
          saveLyricsFile: saveLyricsFile,
          coverBytes: metadata.coverBytes,
        );
        if (_downloadAttempts[key] != attempt) return;
        if (await _service.fileSize(path) <= 0) {
          if (_downloadAttempts[key] != attempt) return;
          throw StateError('下载文件已不可用');
        }
        if (_downloadAttempts[key] != attempt) return;
        var finalPath = path;
        if (oldPath != null &&
            oldPath.isNotEmpty &&
            DownloadIndex.pathKey(oldPath) != DownloadIndex.pathKey(path)) {
          final dot = path.lastIndexOf('.');
          final stagedExt = dot >= 0 ? path.substring(dot + 1) : '';
          final expectedName = _service.fileNameFor(song, quality);
          final expectedDot = expectedName.lastIndexOf('.');
          final expectedStem = expectedDot >= 0
              ? expectedName.substring(0, expectedDot)
              : expectedName;
          final expectedPath =
              '${File(path).parent.path}${Platform.pathSeparator}$expectedStem.$stagedExt';
          if (DownloadIndex.pathKey(oldPath) ==
              DownloadIndex.pathKey(expectedPath)) {
            final swapped = await _service.replaceManagedDownloadFile(
              stagedPath: path,
              targetPath: oldPath,
              isProtected: (candidate) =>
                  _isPathUsedByOtherDownload(candidate, excludingKey: key),
            );
            if (swapped) {
              finalPath = oldPath;
              created = null;
              final stagedLrc = DownloadMetadataWriter.lyricsFilePath(path);
              final targetLrc = DownloadMetadataWriter.lyricsFilePath(oldPath);
              if (_downloadAttempts[key] != attempt) {
                if (DownloadIndex.pathKey(stagedLrc) !=
                        DownloadIndex.pathKey(targetLrc) &&
                    await FileSystemEntity.type(
                          stagedLrc,
                          followLinks: false,
                        ) ==
                        FileSystemEntityType.file) {
                  await _service.deleteManagedDownloadFile(stagedLrc);
                }
                return;
              }
              if (await FileSystemEntity.type(stagedLrc, followLinks: false) ==
                  FileSystemEntityType.file) {
                if (_downloadAttempts[key] != attempt) {
                  if (DownloadIndex.pathKey(stagedLrc) !=
                      DownloadIndex.pathKey(targetLrc)) {
                    await _service.deleteManagedDownloadFile(stagedLrc);
                  }
                  return;
                }
                final lrcSwapped = await _service.replaceManagedDownloadFile(
                  stagedPath: stagedLrc,
                  targetPath: targetLrc,
                  isProtected: (candidate) =>
                      _isLyricsUsedByOtherTrack(candidate, excludingKey: key),
                );
                if (!lrcSwapped) {
                  await _service.deleteManagedDownloadFile(stagedLrc);
                }
                if (_downloadAttempts[key] != attempt) return;
              }
            } else if (_downloadAttempts[key] != attempt) {
              return;
            }
          }
        }
        if (_downloadAttempts[key] != attempt) return;
        final completed = DownloadEntry(
          song: metadata.song,
          quality: quality,
          status: DownloadStatus.downloaded,
          progress: 1,
          filePath: finalPath,
          downloadedAt: DateTime.now(),
        );
        _index.complete(key, completed);
        onProgress?.call(key, 1.0);
        onChanged();
        try {
          await _index.persistDownloads();
          published = true;
        } catch (_) {
          if (identical(_index.downloads[key], completed)) {
            _index.removeCompleted(key, completed);
          }
          rethrow;
        }
        if (_downloadAttempts[key] != attempt ||
            !identical(_index.downloads[key], completed)) {
          return;
        }
        // 扩展名或音质标签变化时，新记录已落盘后再清理旧托管文件及其未共用的同名歌词。
        if (oldPath != null &&
            oldPath.isNotEmpty &&
            DownloadIndex.pathKey(oldPath) !=
                DownloadIndex.pathKey(finalPath)) {
          try {
            final removedOld = await _service.deleteManagedDownloadFile(
              oldPath,
              isProtected: (candidate) =>
                  _isPathUsedByOtherDownload(candidate, excludingKey: key),
            );
            if (removedOld) {
              final oldLrc = DownloadMetadataWriter.lyricsFilePath(oldPath);
              final newLrc = DownloadMetadataWriter.lyricsFilePath(finalPath);
              if (DownloadIndex.pathKey(oldLrc) !=
                  DownloadIndex.pathKey(newLrc)) {
                await _service.deleteManagedDownloadFile(
                  oldLrc,
                  isProtected: (candidate) =>
                      _isLyricsUsedByOtherTrack(candidate, excludingKey: key),
                );
              }
            }
          } catch (error) {
            debugPrint('[Download] 清理旧版下载文件失败 ($oldPath): $error');
          }
        }
      } finally {
        _releaseMetadataSlot();
      }
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return;
      _fail(key, attempt, quality, error.toString());
    } finally {
      try {
        if (created != null && !published && !preserveCreated) {
          await _service.deleteManagedDownloadFile(created);
        }
      } catch (error) {
        debugPrint('[Download] 无法清理未发布文件: $error');
      } finally {
        if (pendingPath != null) {
          pendingFiles.remove(pendingPath);
        }
      }
      if (_downloadAttempts[key] == attempt) _downloadAttempts.remove(key);
    }
  }

  Future<bool> _acquireMetadataSlot(
    String key,
    _DownloadAttempt attempt,
  ) async {
    if (_downloadAttempts[key] != attempt) return false;
    if (_metadataRunning < 3) {
      _metadataRunning++;
      return true;
    }
    final ready = Completer<bool>();
    _metadataWaiters.add((key: key, attempt: attempt, ready: ready));
    return ready.future;
  }

  void _releaseMetadataSlot() {
    while (_metadataWaiters.isNotEmpty) {
      final next = _metadataWaiters.removeAt(0);
      if (next.ready.isCompleted) continue;
      if (_downloadAttempts[next.key] != next.attempt) {
        next.ready.complete(false);
        continue;
      }
      next.ready.complete(true);
      return;
    }
    _metadataRunning--;
  }

  void _wakeCancelledMetadataWaiters(String key) {
    _metadataWaiters.removeWhere((waiter) {
      if (waiter.key != key) return false;
      if (!waiter.ready.isCompleted) {
        waiter.ready.complete(false);
      }
      return true;
    });
  }

  Future<String> _fetchLyricsText(Song song) async {
    try {
      final lyrics = await _api
          .lyrics(song)
          .timeout(const Duration(seconds: 8));
      return downloadLyricsText(lyrics);
    } catch (error) {
      debugPrint('[Download] Could not fetch download lyrics: $error');
      return '';
    }
  }

  Future<Uint8List?> _fetchCoverBytes(String? url) async {
    if (url == null || url.isEmpty) return null;
    try {
      return await _fetchCover(url);
    } catch (error) {
      debugPrint('[Download] Could not fetch download cover: $error');
      return null;
    }
  }

  Future<({Song song, String lyrics, Uint8List? coverBytes})>
  _prepareDownloadMetadata(_DownloadAttempt attempt) async {
    final song = attempt.song;
    final initialResults = await Future.wait<Object?>([
      attempt.detail,
      _fetchLyricsText(song),
      _fetchCoverBytes(song.coverUrl),
    ]);

    final detail = initialResults[0] as Song?;
    var text = initialResults[1] as String;
    var coverBytes = initialResults[2] as Uint8List?;

    var enriched = song;
    if (detail != null) {
      enriched = Song(
        id: song.id,
        title: song.title,
        artist: song.artist,
        hash: song.hash,
        highHash: detail.highHash ?? song.highHash,
        losslessHash: song.losslessHash,
        albumId: detail.albumId ?? song.albumId,
        albumAudioId: detail.albumAudioId ?? song.albumAudioId,
        albumName: detail.albumName?.isNotEmpty == true
            ? detail.albumName
            : song.albumName,
        coverUrl: detail.coverUrl?.isNotEmpty == true
            ? detail.coverUrl
            : song.coverUrl,
        duration: detail.duration ?? song.duration,
        releaseDate: detail.releaseDate ?? song.releaseDate,
        artists: song.artists,
        source: song.source,
        isCloudDrive: song.isCloudDrive,
        needsVip: song.needsVip,
      );
    }

    final needsCoverRetry =
        enriched.coverUrl?.isNotEmpty == true &&
        enriched.coverUrl != song.coverUrl;
    final needsLyricsRetry =
        (song.albumAudioId == null || song.albumAudioId!.isEmpty) &&
        enriched.albumAudioId?.isNotEmpty == true &&
        text.isEmpty;

    if (needsCoverRetry || needsLyricsRetry) {
      final retryResults = await Future.wait<Object?>([
        if (needsCoverRetry)
          _fetchCoverBytes(enriched.coverUrl)
        else
          Future<Uint8List?>.value(coverBytes),
        if (needsLyricsRetry)
          _fetchLyricsText(enriched)
        else
          Future<String>.value(text),
      ]);
      final updatedCover = retryResults[0] as Uint8List?;
      if (updatedCover != null) coverBytes = updatedCover;
      final updatedLyrics = retryResults[1] as String;
      if (updatedLyrics.isNotEmpty) text = updatedLyrics;
    }

    return (song: enriched, lyrics: text, coverBytes: coverBytes);
  }

  /// 网易云歌曲下载地址：与播放同走 wyy `/song/url`。
  ///
  /// 旧实现直接把 `ne_` hash 送给酷狗端点 `/song/url`，必然解析失败
  /// （表现为网易云歌曲点下载一律报「没有可播放地址」）。此处按源分流；
  /// VIP/版权曲、无版权、网络异常分别给出明确失败原因。
  Future<PlayUrl> _resolveNeteaseDownloadUrl(
    Song song,
    AudioQuality quality,
  ) async {
    final result = await _api.neteaseSongUrlDetailed(song, quality: quality);
    final url = result.playUrl;
    if (url == null || url.url.isEmpty) {
      throw Exception(result.userMessage);
    }
    return url;
  }

  /// 移除一条失败记录（从失败列表清除）。
  void removeFailed(Song song) {
    final key = DownloadIndex.keyFor(song);
    final entry = _index.downloads[key];
    if (entry?.status != DownloadStatus.failed) return;
    _index.downloads.remove(key);
    _downloadAttempts.remove(key);
    onChanged();
  }

  /// 取消下载。若是重新下载已有曲目，取消后恢复原有的有效已完成记录。
  Future<void> cancelDownload(Song song) async {
    final downloadKey = DownloadIndex.keyFor(song);
    final entry = _index.downloads[downloadKey];
    if (entry?.status != DownloadStatus.downloading) return;
    final transferKey = _service.cacheKeyFor(entry!.song, entry.quality);
    final attempt = _downloadAttempts.remove(downloadKey);
    _wakeCancelledMetadataWaiters(downloadKey);
    final backup =
        attempt?.previousCompleted ?? _index.takeRedownloadBackup(downloadKey);
    if (backup != null) {
      _index.clearRedownloadBackup(downloadKey);
      _index.downloads[downloadKey] = backup;
      onProgress?.call(downloadKey, 1.0);
    } else {
      _index.downloads.remove(downloadKey);
      onProgress?.call(downloadKey, 0.0);
    }
    onChanged();
    await _service.cancel(transferKey);
  }
}
