import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

import 'download_metadata_writer.dart';

/// 只在本次下载完成、标签落盘之后生成。扫描和加载旧索引都不能补发删除权。
class DownloadOwnership {
  const DownloadOwnership._(this.audio, this.lyrics);

  final String audio;
  final String? lyrics;

  static Future<DownloadOwnership> capture(String path, String? lyrics) async =>
      DownloadOwnership._(await _digest(path), lyrics);

  static DownloadOwnership? fromCache(Object? value) {
    if (value is! Map) return null;
    final audio = value['audioSha256'];
    final lyrics = value['lyricsSha256'];
    if (audio is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(audio)) {
      return null;
    }
    return DownloadOwnership._(audio, lyrics is String ? lyrics : null);
  }

  Map<String, String> toCache() => {
    'audioSha256': audio,
    'lyricsSha256': ?lyrics,
  };

  // 分块计算，避免把整首无损音频读入内存或阻塞播放界面。
  static Future<String> _digest(String path, {Duration? idleTimeout}) =>
      Isolate.run(() async {
        final bytes = File(path).openRead();
        final stream = idleTimeout == null ? bytes : bytes.timeout(idleTimeout);
        return (await sha256.bind(stream).first).toString();
      });

  Future<bool> matchesAudio(String path, Duration idleTimeout) async =>
      await _digest(path, idleTimeout: idleTimeout) == audio;

  static Future<bool> _deleteMatching(String path, String digest) async {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    final file = File(path);
    final before = await file.stat();
    if (await _digest(path) != digest) return false;
    final after = await file.stat();
    if (before.modified != after.modified ||
        before.changed != after.changed ||
        before.size != after.size ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      return false;
    }
    await file.delete();
    return true;
  }

  static Future<void> removeLyrics(String audioPath, String? digest) async {
    if (digest == null) return;
    await _deleteMatching(
      DownloadMetadataWriter.lyricsFilePath(audioPath),
      digest,
    );
  }

  /// 音频被替换时也保留伴随歌词。
  Future<bool> remove(String path) async {
    if (!await _deleteMatching(path, audio)) return false;
    await removeLyrics(path, lyrics);
    return true;
  }
}
