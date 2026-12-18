import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_models.dart';
import '../models/music_models.dart';
import 'download_file_verifier.dart';
import 'download_index.dart';
import 'download_metadata_writer.dart';
import 'download_ownership.dart';
import 'download_service.dart';
import 'music_api.dart';

enum _Admission { skipped, cancelled, failed, enqueued }

/// 负责手动下载任务的生命周期。同曲重试串行，旧任务不能发布结果。
class DownloadScheduler {
  DownloadScheduler(
    this._service,
    this._api,
    this._index,
    this._files, {
    required this.onChanged,
  });

  final DownloadService _service;
  final MusicApi _api;
  final DownloadIndex _index;
  final DownloadFileVerifier _files;
  final VoidCallback onChanged;
  static const saveLyricsFileKey = 'settings.download_save_lyrics_file';
  final Map<String, Object> _downloadAttempts = {};
  final Map<String, Future<void>> _transferTails = {};
  final pendingFiles = <String>{};
  int _metadataRunning = 0;
  final List<Completer<void>> _metadataWaiters = [];

  /// 重扫重新找回原件时，不再接受此前失败任务的回调。
  void forgetAttempt(String key) => _downloadAttempts.remove(key);

  Future<Object?> _beginDownload(Song song, AudioQuality quality) async {
    if (song.source == SongSource.local) return null;
    final key = DownloadIndex.keyFor(song);
    final existing = _index.downloads[key];
    if (existing?.status == DownloadStatus.downloading) return null;
    if (existing?.status == DownloadStatus.downloaded) {
      final check = await _files.check(existing!);
      if (check?.matches != false ||
          !identical(_index.downloads[key], existing)) {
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
    onChanged();
  }

  Future<_Admission> _submit(
    Song song,
    AudioQuality quality, {
    required bool waitForTransfer,
  }) async {
    final key = DownloadIndex.keyFor(song);
    final attempt = await _beginDownload(song, quality);
    if (attempt == null) return _Admission.skipped;
    try {
      final playUrl = song.source == SongSource.netease
          ? await _resolveNeteaseDownloadUrl(song, quality)
          : await _api.songUrl(song, quality: quality);
      if (_downloadAttempts[key] != attempt) return _Admission.cancelled;
      if (playUrl.url.isEmpty) {
        const message = '这首歌暂时没有可播放地址';
        // 单曲保留既有异常文本，批量失败列表使用简短提示。
        if (waitForTransfer) throw Exception(message);
        _fail(key, song, quality, message);
        return _Admission.failed;
      }
      final transfer = _transfer(song, quality, playUrl.url, attempt);
      if (waitForTransfer) {
        await transfer;
      } else {
        unawaited(transfer);
      }
      return _Admission.enqueued;
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return _Admission.cancelled;
      _fail(key, song, quality, error.toString());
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
    String? lyricsSha256;
    DownloadOwnership? ownership;
    try {
      final path = await _service.download(
        song: song,
        quality: quality,
        url: url,
        onProgress: (received, total) {
          final progress = total > 0 ? received / total : 0.0;
          final entry = _index.downloads[key];
          if (_downloadAttempts[key] == attempt &&
              entry?.status == DownloadStatus.downloading) {
            _index.downloads[key] = entry!.copyWith(progress: progress);
            onChanged();
          }
        },
      );
      created = path;
      pendingFiles.add(path);
      if (_downloadAttempts[key] != attempt) return;
      // Batch URL resolution queues rapidly. Limit enrichment + cover/tag work
      // independently so it cannot fan out to an entire playlist at once.
      await _acquireMetadataSlot();
      late ({Song song, String lyrics}) metadata;
      try {
        if (_downloadAttempts[key] != attempt) return;
        metadata = await _prepareDownloadMetadata(song);
        if (_downloadAttempts[key] != attempt) return;
        final prefs = await SharedPreferences.getInstance();
        if (_downloadAttempts[key] != attempt) return;
        final result = await _service.writeDownloadMetadata(
          filePath: path,
          song: metadata.song,
          lyricsText: metadata.lyrics,
          saveLyricsFile: prefs.getBool(saveLyricsFileKey) ?? false,
        );
        lyricsSha256 = result.lyricsSha256;
        ownership = await DownloadOwnership.capture(path, lyricsSha256);
      } finally {
        _releaseMetadataSlot();
      }
      final stamp = await _service.downloadStamp(path);
      if (_downloadAttempts[key] != attempt) return;
      if (stamp == null) throw StateError('下载文件已不可用');
      _index.complete(
        key,
        stamp,
        DownloadEntry(
          song: metadata.song,
          quality: quality,
          status: DownloadStatus.downloaded,
          progress: 1,
          filePath: path,
          downloadedAt: DateTime.now(),
          ownership: ownership,
        ),
      );
      onChanged();
      await _index.persistDownloads();
    } catch (error) {
      if (_downloadAttempts[key] != attempt) return;
      _fail(key, song, quality, error.toString());
    } finally {
      if (created != null) {
        try {
          // 服务层只返回本次新建的路径；取消后回收本次文件，保留之前的下载。
          if (_downloadAttempts[key] != attempt) {
            if (ownership != null) {
              await ownership.remove(created);
            } else {
              await _service.deleteFile(created);
              await DownloadOwnership.removeLyrics(created, lyricsSha256);
            }
          }
        } on Exception catch (error) {
          debugPrint('[Download] 无法清理已取消文件: $error');
        } finally {
          pendingFiles.remove(created);
        }
      }
      if (_downloadAttempts[key] == attempt) _downloadAttempts.remove(key);
    }
  }

  Future<void> _acquireMetadataSlot() async {
    if (_metadataRunning < 3) {
      _metadataRunning++;
      return;
    }
    final ready = Completer<void>();
    _metadataWaiters.add(ready);
    await ready.future;
  }

  void _releaseMetadataSlot() {
    if (_metadataWaiters.isNotEmpty) {
      _metadataWaiters.removeAt(0).complete();
    } else {
      _metadataRunning--;
    }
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
    final transferKey = _service.cacheKeyFor(song, entry!.quality);
    _downloadAttempts.remove(downloadKey);
    _index.downloads.remove(downloadKey);
    onChanged();
    await _service.cancel(transferKey);
  }
}
