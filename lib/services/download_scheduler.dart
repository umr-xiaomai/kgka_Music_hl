import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api_client.dart';
import '../models/download_models.dart';
import '../models/music_models.dart';
import 'download_file_verifier.dart';
import 'download_index.dart';
import 'download_metadata_writer.dart';
import 'download_ownership.dart';
import 'download_service.dart';
import 'music_api.dart';

enum _Admission { skipped, cancelled, failed, enqueued }

typedef _MetadataWaiter = ({String key, Object attempt, Completer<bool> ready});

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
  });

  final DownloadService _service;
  final MusicApi _api;
  final DownloadIndex _index;
  final DownloadFileVerifier _files;
  final VoidCallback onChanged;
  final void Function(String key, double progress)? onProgress;
  final Future<void> Function(String path)? onPathClaimed;
  static const saveLyricsFileKey = 'settings.download_save_lyrics_file';
  final Map<String, Object> _downloadAttempts = {};
  final Map<String, Future<void>> _transferTails = {};
  final pendingFiles = <String>{};
  int _metadataRunning = 0;
  final List<_MetadataWaiter> _metadataWaiters = [];

  /// 重扫重新找回原件时，不再接受此前失败任务的回调。
  void forgetAttempt(String key) {
    _downloadAttempts.remove(key);
    _wakeCancelledMetadataWaiters(key);
  }

  Future<Object?> _beginDownload(Song song, AudioQuality quality) async {
    if (song.source == SongSource.local) return null;
    final key = DownloadIndex.keyFor(song);
    final existing = _index.downloads[key];
    if (existing?.status == DownloadStatus.downloading) return null;
    if (existing?.status == DownloadStatus.downloaded) {
      final check = await _files.check(existing!);
      if (check == null || !identical(_index.downloads[key], existing)) {
        return null;
      }
      if (check.matches) {
        _index.recordStamp(key, existing, check.stamp!);
        return null;
      }
      _index.markUnavailable(key, existing);
    }
    final attempt = Object();
    _downloadAttempts[key] = attempt;
    _index.downloads[key] = DownloadEntry(
      song: song,
      quality: quality,
      status: DownloadStatus.downloading,
    );
    onProgress?.call(key, 0.0);
    onChanged();
    return attempt;
  }

  Future<void> download(Song song, AudioQuality quality) async {
    await _submit(song, quality, waitForTransfer: true);
  }

  void _fail(String key, Song song, AudioQuality quality, String message) {
    _index.downloads[key] = DownloadEntry(
      song: song,
      quality: quality,
      status: DownloadStatus.failed,
      error: message,
    );
    onProgress?.call(key, 0.0);
    onChanged();
  }

  /// 下载降级链：无损 → 320K → 128K。
  /// 请求高质却无资源时逐级回退，记录实际成功档位。
  AudioQuality? _nextLowerQuality(AudioQuality quality) {
    switch (quality) {
      case AudioQuality.lossless:
        return AudioQuality.high;
      case AudioQuality.high:
        return AudioQuality.standard;
      case AudioQuality.standard:
        return null;
    }
  }

  static bool _isNonFallbackTransportError(Object error) {
    if (error is SocketException ||
        error is TimeoutException ||
        error is http.ClientException) {
      return true;
    }
    if (error is ApiException) {
      final code = error.statusCode;
      return code == null || code >= 500;
    }
    return false;
  }

  /// 解析下载地址并自动降级（lossless → high → standard）。
  /// 云盘歌曲走 [MusicApi.cloudSongUrl]（不参与公共音质降级）；
  /// 无地址或音质不可用时尝试下一档；网络断线/超时或网易云明确无版权/VIP试听直接中止。
  Future<({AudioQuality quality, String url})>
  _resolveDownloadUrlWithFallback(Song song, AudioQuality quality) async {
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
    var effectiveQuality = quality;
    while (true) {
      try {
        final playUrl = await _api.songUrl(song, quality: effectiveQuality);
        if (playUrl.url.isNotEmpty) {
          return (quality: effectiveQuality, url: playUrl.url);
        }
      } catch (error) {
        if (_isNonFallbackTransportError(error)) rethrow;
        final fallback = _nextLowerQuality(effectiveQuality);
        if (fallback == null) rethrow;
        debugPrint(
          '[KaMusic][download] ${song.title} ${effectiveQuality.badge} 解析失败，'
          '降级为 ${fallback.badge}',
        );
        effectiveQuality = fallback;
        continue;
      }
      final fallback = _nextLowerQuality(effectiveQuality);
      if (fallback == null) {
        throw Exception('这首歌暂时没有可播放地址');
      }
      debugPrint(
        '[KaMusic][download] ${song.title} ${effectiveQuality.badge} 无地址，'
        '降级为 ${fallback.badge}',
      );
      effectiveQuality = fallback;
    }
  }

  Future<_Admission> _submit(
    Song song,
    AudioQuality quality, {
    required bool waitForTransfer,
  }) async {
    final key = DownloadIndex.keyFor(song);
    final attempt = await _beginDownload(song, quality);
    if (attempt == null) return _Admission.skipped;
    var effectiveQuality = quality;
    try {
      final resolved = await _resolveDownloadUrlWithFallback(song, quality);
      effectiveQuality = resolved.quality;
      if (_downloadAttempts[key] != attempt) return _Admission.cancelled;
      // 用实际成功的档位更新下载条目，避免索引/文件名标记为不可用的档位。
      _index.downloads[key] = DownloadEntry(
        song: song,
        quality: resolved.quality,
        status: DownloadStatus.downloading,
      );
      onProgress?.call(key, 0.0);
      onChanged();
      final transfer = _transfer(song, resolved.quality, resolved.url, attempt);
      if (waitForTransfer) {
        await transfer;
      } else {
        unawaited(transfer);
      }
      return _Admission.enqueued;
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return _Admission.cancelled;
      _fail(key, song, effectiveQuality, error.toString());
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
    Song song,
    AudioQuality quality,
    String url,
    Object attempt,
  ) async {
    final key = DownloadIndex.keyFor(song);
    // A cancelled finalizer must finish its atomic replacement before a retry
    // can download/tag the same path. Only the current attempt may publish it.
    final previous = _transferTails[key];
    final done = Completer<void>();
    _transferTails[key] = done.future;
    try {
      if (previous != null) await previous;
      if (_downloadAttempts[key] != attempt) return;
      await _runTransfer(song, quality, url, attempt);
    } finally {
      done.complete();
      if (identical(_transferTails[key], done.future)) {
        _transferTails.remove(key);
      }
    }
  }

  Future<void> _runTransfer(
    Song song,
    AudioQuality quality,
    String url,
    Object attempt,
  ) async {
    final key = DownloadIndex.keyFor(song);
    String? created;
    Directory? workDir;
    File? verifiedBaseline;
    DownloadOwnership? ownership;
    var published = false;
    try {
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
          if (!isFirstByte && !isComplete && !deltaReached && !intervalReached) {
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
      pendingFiles.add(path);
      late final FileStat initialStat;
      late final File baseline;
      try {
        workDir = await File(path).parent.createTemp('.ka_pending_');
        baseline = File(
          '${workDir.path}${Platform.pathSeparator}${_baseName(path)}',
        );
        // 先建立隔离基线副本证明归属，再通知撤销旧缓存；即使捕获失败或已取消也要撤销冲突缓存。
        initialStat = await DownloadOwnership.stageBaseline(path, baseline);
        verifiedBaseline = baseline;
      } finally {
        try {
          await onPathClaimed?.call(path);
        } catch (error) {
          debugPrint('[Download] 撤销冲突缓存索引失败: $error');
        }
      }
      if (_downloadAttempts[key] != attempt) return;
      // Batch URL resolution queues rapidly. Limit enrichment + cover/tag work
      // independently so it cannot fan out to an entire playlist at once.
      if (!await _acquireMetadataSlot(key, attempt)) return;
      late ({Song song, String lyrics}) metadata;
      late FileStat committedStat;
      late DownloadOwnership committedOwnership;
      try {
        if (_downloadAttempts[key] != attempt) return;
        metadata = await _prepareDownloadMetadata(song);
        if (_downloadAttempts[key] != attempt) return;
        final prefs = await SharedPreferences.getInstance();
        if (_downloadAttempts[key] != attempt) return;
        final saveLyricsFile = prefs.getBool(saveLyricsFileKey) ?? false;
        final preWriteStat = await DownloadOwnership.regularFileStat(path);
        if (_downloadAttempts[key] != attempt) return;
        if (preWriteStat == null ||
            !DownloadOwnership.sameFileStat(initialStat, preWriteStat)) {
          throw StateError('下载文件已被外部修改');
        }
        // 标签写入器从只读基线构造成品，避免再复制整首音频。
        final workAudio = File('${baseline.path}.tagged');
        final result = await _service.writeDownloadMetadata(
          filePath: workAudio.path,
          sourcePath: baseline.path,
          song: metadata.song,
          lyricsText: metadata.lyrics,
          saveLyricsFile: saveLyricsFile,
        );
        if (_downloadAttempts[key] != attempt) return;
        if (result.tagsWritten) {
          final taggedDigest = await DownloadOwnership.commitReplacement(
            path,
            workAudio,
            baseline,
            isAborted: () => _downloadAttempts[key] != attempt,
          );
          if (taggedDigest != null) {
            // rename 成功后先推进可信归属，再判断取消或读取后续 stat。
            committedOwnership = DownloadOwnership.fromDigests(taggedDigest);
            ownership = committedOwnership;
          }
          if (_downloadAttempts[key] != attempt) return;
          if (taggedDigest == null) throw StateError('下载文件已被外部修改');
          final stat = await DownloadOwnership.regularFileStat(path);
          if (_downloadAttempts[key] != attempt) return;
          if (stat == null) throw StateError('下载文件已不可用');
          committedStat = stat;
        } else {
          final verified = await DownloadOwnership.verifyAndCaptureBaseline(
            path,
            baseline,
          );
          if (verified != null) {
            committedOwnership = DownloadOwnership.fromDigests(verified.audio);
            ownership = committedOwnership;
          }
          if (_downloadAttempts[key] != attempt) return;
          if (verified == null) throw StateError('下载文件已被外部修改');
          committedStat = verified.stat;
        }
        final sidecarDigest = result.lyricsSha256;
        if (sidecarDigest != null) {
          final currentStat = await DownloadOwnership.regularFileStat(path);
          if (_downloadAttempts[key] != attempt) return;
          if (currentStat == null ||
              !DownloadOwnership.sameFileStat(committedStat, currentStat)) {
            throw StateError('下载文件已被外部修改');
          }
          final publishedLyrics = await _publishSidecar(
            workAudio.path,
            path,
            sidecarDigest,
            isAborted: () => _downloadAttempts[key] != attempt,
          );
          if (publishedLyrics != null) {
            committedOwnership = committedOwnership.withLyrics(publishedLyrics);
            ownership = committedOwnership;
          }
        }
      } finally {
        if (ownership != null) {
          await _deleteWorkDir(workDir);
          workDir = null;
        }
        _releaseMetadataSlot();
      }
      if (_downloadAttempts[key] != attempt) return;
      final stamp = await _service.downloadStamp(path);
      if (_downloadAttempts[key] != attempt) return;
      if (stamp == null) throw StateError('下载文件已不可用');
      final afterStampStat = await DownloadOwnership.regularFileStat(path);
      if (afterStampStat == null) throw StateError('下载文件已不可用');
      if (!DownloadOwnership.sameFileStat(committedStat, afterStampStat) ||
          (Platform.isWindows &&
              await DownloadOwnership.verifyRegularFile(
                    path,
                    committedOwnership.audio,
                  ) ==
                  null)) {
        throw StateError('下载文件已被外部修改');
      }
      if (_downloadAttempts[key] != attempt) return;
      final completed = DownloadEntry(
        song: metadata.song,
        quality: quality,
        status: DownloadStatus.downloaded,
        progress: 1,
        filePath: path,
        downloadedAt: DateTime.now(),
        ownership: committedOwnership,
      );
      _index.complete(key, stamp, completed);
      published = true;
      onProgress?.call(key, 1.0);
      onChanged();
      try {
        await _index.persistDownloads();
      } catch (_) {
        if (identical(_index.downloads[key], completed)) {
          _index.removeCompleted(key, completed);
          published = false;
          rethrow;
        }
      }
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return;
      _fail(key, song, quality, error.toString());
    } finally {
      if (created != null) {
        try {
          // 未发布的受管文件（取消或失败）仅在证明归属时回收；无法证明时保留。
          final owned = ownership;
          if (!published) {
            if (owned != null) {
              final removedAudio = await owned.remove(created);
              if (!removedAudio) {
                await DownloadOwnership.removeLyrics(created, owned.lyrics);
              }
            } else if (verifiedBaseline != null) {
              await DownloadOwnership.removeMatchingFile(
                created,
                verifiedBaseline,
              );
            }
          }
        } catch (error) {
          debugPrint('[Download] 无法清理未发布文件: $error');
        } finally {
          pendingFiles.remove(created);
        }
      }
      if (workDir != null) {
        await _deleteWorkDir(workDir);
      }
      if (_downloadAttempts[key] == attempt) _downloadAttempts.remove(key);
    }
  }

  static String _baseName(String filePath) {
    final slash = filePath.lastIndexOf(RegExp(r'[/\\]'));
    return slash >= 0 ? filePath.substring(slash + 1) : filePath;
  }

  static Future<void> _deleteWorkDir(Directory dir) async {
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } on FileSystemException catch (error) {
      debugPrint('[Download] 无法清理隔离标签目录: $error');
    }
  }

  /// 仅在目标路径尚无同名 LRC 且任务未取消时，独占发布隔离目录中生成的 LRC。
  static Future<String?> _publishSidecar(
    String workAudioPath,
    String targetAudioPath,
    String digest, {
    required bool Function() isAborted,
  }) async {
    final workLrc = File(DownloadMetadataWriter.lyricsFilePath(workAudioPath));
    if (await FileSystemEntity.type(workLrc.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final sidecar = File(
      DownloadMetadataWriter.lyricsFilePath(targetAudioPath),
    );
    var reserved = false;
    try {
      if (isAborted()) return null;
      await sidecar.create(exclusive: true);
      reserved = true;
      if (isAborted()) return null;
      await workLrc.rename(sidecar.path);
      reserved = false;
      return digest;
    } on FileSystemException catch (error) {
      debugPrint('[Download] 保留已有或无法发布的 LRC: $error');
      return null;
    } finally {
      if (reserved) {
        try {
          await sidecar.delete();
        } on FileSystemException catch (error) {
          debugPrint('[Download] 无法清理占位 LRC: $error');
        }
      }
    }
  }

  Future<bool> _acquireMetadataSlot(String key, Object attempt) async {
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

  Future<({Song song, String lyrics})> _prepareDownloadMetadata(
    Song song,
  ) async {
    var enriched = song;
    try {
      final detail = await _api
          .songDetail(song)
          .timeout(const Duration(seconds: 6));
      if (detail != null) {
        enriched = Song(
          id: song.id,
          title: song.title,
          artist: song.artist,
          hash: song.hash,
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
    } catch (error) {
      debugPrint('[Download] Could not enrich song metadata: $error');
    }
    var text = '';
    try {
      final lyrics = await _api
          .lyrics(enriched)
          .timeout(const Duration(seconds: 8));
      text = downloadLyricsText(lyrics);
    } catch (error) {
      debugPrint('[Download] Could not fetch download lyrics: $error');
    }
    return (song: enriched, lyrics: text);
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

  /// 取消下载。
  Future<void> cancelDownload(Song song) async {
    final downloadKey = DownloadIndex.keyFor(song);
    final entry = _index.downloads[downloadKey];
    if (entry?.status != DownloadStatus.downloading) return;
    final transferKey = _service.cacheKeyFor(entry!.song, entry.quality);
    _downloadAttempts.remove(downloadKey);
    _wakeCancelledMetadataWaiters(downloadKey);
    _index.downloads.remove(downloadKey);
    onProgress?.call(downloadKey, 0.0);
    onChanged();
    await _service.cancel(transferKey);
  }
}
