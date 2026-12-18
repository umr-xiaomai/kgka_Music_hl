import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'download_metadata_writer.dart';

/// 只在本次下载传输完成及标签校验落盘后生成或推进。扫描和加载旧索引都不能补发删除权。
class DownloadOwnership {
  const DownloadOwnership._(this.audio, this.lyrics);

  static final _sha256Pattern = RegExp(r'^[a-f0-9]{64}$');

  final String audio;
  final String? lyrics;

  factory DownloadOwnership.fromDigests(String audio, [String? lyrics]) {
    if (!_sha256Pattern.hasMatch(audio)) {
      throw ArgumentError.value(audio, 'audio', 'Invalid SHA-256 digest');
    }
    if (lyrics != null && !_sha256Pattern.hasMatch(lyrics)) {
      throw ArgumentError.value(lyrics, 'lyrics', 'Invalid SHA-256 digest');
    }
    return DownloadOwnership._(audio, lyrics);
  }

  DownloadOwnership withLyrics(String? nextLyrics) =>
      DownloadOwnership._(audio, nextLyrics);

  static Future<DownloadOwnership> capture(String path, String? lyrics) async =>
      DownloadOwnership._(await digestRegularFile(path), lyrics);

  static DownloadOwnership? fromCache(Object? value) {
    if (value is! Map) return null;
    final audio = value['audioSha256'];
    final lyrics = value['lyricsSha256'];
    if (audio is! String || !_sha256Pattern.hasMatch(audio)) {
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
      idleTimeout == null
      ? Isolate.run(() => _digestSync(path))
      : Isolate.run(() async {
          final stream = File(path).openRead().timeout(idleTimeout);
          return (await sha256.bind(stream).first).toString();
        });

  static String _digestSync(String path) {
    final file = File(path).openSync();
    final results = <Digest>[];
    final sink = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback(results.addAll),
    );
    final buffer = Uint8List(256 * 1024);
    try {
      while (true) {
        final read = file.readIntoSync(buffer);
        if (read == 0) break;
        sink.addSlice(buffer, 0, read, false);
      }
      sink.close();
    } finally {
      file.closeSync();
    }
    return results.single.toString();
  }

  static bool sameFileStat(FileStat a, FileStat b) =>
      a.type == FileSystemEntityType.file &&
      b.type == FileSystemEntityType.file &&
      a.size == b.size &&
      a.modified == b.modified &&
      a.changed == b.changed;

  static Future<FileStat?> regularFileStat(String path) async {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final stat = await File(path).stat();
    return stat.type == FileSystemEntityType.file ? stat : null;
  }

  static Future<String> digestRegularFile(
    String path, {
    Duration? idleTimeout,
  }) async {
    final before = await regularFileStat(path);
    if (before == null) {
      throw FileSystemException('Not a regular file', path);
    }
    final digest = await _digest(path, idleTimeout: idleTimeout);
    final after = await regularFileStat(path);
    if (after == null || !sameFileStat(before, after)) {
      throw FileSystemException('File changed while hashing', path);
    }
    return digest;
  }

  /// 核对 [path] 是匹配 [expectedDigest] 且读取期间未变化的普通文件，返回其状态。
  static Future<FileStat?> verifyRegularFile(
    String path,
    String expectedDigest, {
    Duration? idleTimeout,
  }) async {
    final before = await regularFileStat(path);
    if (before == null) return null;
    if (await _digest(path, idleTimeout: idleTimeout) != expectedDigest) {
      return null;
    }
    final after = await regularFileStat(path);
    if (after == null || !sameFileStat(before, after)) return null;
    return after;
  }

  /// 校验 [sourcePath] 为普通文件后，利用原生复制建立隔离基线副本 [baseline]，
  /// 用零摘要开销的不可变副本证明传输归属，避免普通下载重复整文件 SHA-256。
  static Future<FileStat> stageBaseline(
    String sourcePath,
    File baseline,
  ) async {
    final before = await regularFileStat(sourcePath);
    if (before == null) {
      throw FileSystemException('Not a regular file', sourcePath);
    }
    await File(sourcePath).copy(baseline.path);
    final after = await regularFileStat(sourcePath);
    if (after == null || !sameFileStat(before, after)) {
      throw FileSystemException('File changed while staging', sourcePath);
    }
    return after;
  }

  static ({bool equal, String? digest}) _compareFilesSync(
    String pathA,
    String pathB, {
    bool computeDigest = false,
  }) {
    final fileA = File(pathA).openSync();
    try {
      final fileB = File(pathB).openSync();
      try {
        if (fileA.lengthSync() != fileB.lengthSync()) {
          return (equal: false, digest: null);
        }
        final results = computeDigest ? <Digest>[] : null;
        final sink = computeDigest
            ? sha256.startChunkedConversion(
                ChunkedConversionSink<Digest>.withCallback(results!.addAll),
              )
            : null;
        final bufA = Uint8List(256 * 1024);
        final bufB = Uint8List(256 * 1024);
        final wordsA = Uint32List.view(bufA.buffer);
        final wordsB = Uint32List.view(bufB.buffer);
        while (true) {
          final readA = fileA.readIntoSync(bufA);
          if (readA == 0) {
            if (fileB.readIntoSync(bufB, 0, 1) != 0) {
              return (equal: false, digest: null);
            }
            if (sink != null) {
              sink.close();
              return (equal: true, digest: results!.single.toString());
            }
            return (equal: true, digest: null);
          }
          var filled = 0;
          while (filled < readA) {
            final n = fileB.readIntoSync(bufB, filled, readA);
            if (n == 0) return (equal: false, digest: null);
            filled += n;
          }
          final wordCount = readA >> 2;
          for (var i = 0; i < wordCount; i++) {
            if (wordsA[i] != wordsB[i]) return (equal: false, digest: null);
          }
          for (var i = wordCount << 2; i < readA; i++) {
            if (bufA[i] != bufB[i]) return (equal: false, digest: null);
          }
          sink?.addSlice(bufA, 0, readA, false);
        }
      } finally {
        fileB.closeSync();
      }
    } finally {
      fileA.closeSync();
    }
  }

  /// 未写入标签时，单次流式比对 [targetPath] 与隔离基线 [baseline] 逐字节一致并计算 SHA-256。
  static Future<({String audio, FileStat stat})?> verifyAndCaptureBaseline(
    String targetPath,
    File baseline,
  ) async {
    final before = await regularFileStat(targetPath);
    if (before == null) return null;
    if (await regularFileStat(baseline.path) == null) return null;
    final baselinePath = baseline.path;
    final result = await Isolate.run(
      () => _compareFilesSync(targetPath, baselinePath, computeDigest: true),
    );
    final digest = result.digest;
    if (!result.equal || digest == null) return null;
    final after = await regularFileStat(targetPath);
    if (after == null || !sameFileStat(before, after)) return null;
    return (audio: digest, stat: after);
  }

  /// 并行计算隔离产物 [staged] 的 SHA-256 并逐字节复核 [targetPath] 仍与 [baseline] 完全一致；
  /// 未被外部替换且未取消时原子替换，并立即返回落盘后的新摘要。
  static Future<String?> commitReplacement(
    String targetPath,
    File staged,
    File baseline, {
    bool Function()? isAborted,
  }) async {
    if (isAborted?.call() == true) return null;
    final before = await regularFileStat(targetPath);
    if (before == null) return null;
    final stagedBefore = await regularFileStat(staged.path);
    if (stagedBefore == null) return null;
    if (await regularFileStat(baseline.path) == null) return null;
    final baselinePath = baseline.path;
    final results = await Future.wait<Object?>([
      Isolate.run(() => _compareFilesSync(targetPath, baselinePath).equal),
      _digest(staged.path),
    ]);
    if (results[0] != true) return null;
    if (isAborted?.call() == true) return null;
    final after = await regularFileStat(targetPath);
    final stagedAfter = await regularFileStat(staged.path);
    if (after == null ||
        !sameFileStat(before, after) ||
        stagedAfter == null ||
        !sameFileStat(stagedBefore, stagedAfter)) {
      return null;
    }
    if (isAborted?.call() == true) return null;
    await staged.rename(targetPath);
    return results[1]! as String;
  }

  /// 仅当 [targetPath] 仍是与隔离基线 [baseline] 逐字节一致且状态未变的普通文件时删除。
  static Future<bool> removeMatchingFile(
    String targetPath,
    File baseline,
  ) async {
    final before = await regularFileStat(targetPath);
    if (before == null) return false;
    if (await regularFileStat(baseline.path) == null) return false;
    final baselinePath = baseline.path;
    final equal = await Isolate.run(
      () => _compareFilesSync(targetPath, baselinePath).equal,
    );
    if (!equal) return false;
    final after = await regularFileStat(targetPath);
    if (after == null || !sameFileStat(before, after)) return false;
    try {
      await File(targetPath).delete();
      return true;
    } on PathNotFoundException {
      return false;
    }
  }

  Future<bool> matchesAudio(String path, Duration idleTimeout) async =>
      await verifyRegularFile(path, audio, idleTimeout: idleTimeout) != null;

  static Future<bool> _deleteMatching(String path, String digest) async {
    if (await verifyRegularFile(path, digest) == null) return false;
    try {
      await File(path).delete();
      return true;
    } on PathNotFoundException {
      return false;
    }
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
