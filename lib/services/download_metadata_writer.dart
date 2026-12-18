import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/music_models.dart';
import 'audio_file_format.dart';
import 'flac_tag_writer.dart';
import 'id3_tag_writer.dart';

class DownloadMetadataResult {
  const DownloadMetadataResult({
    required this.tagsWritten,
    required this.lyricsEmbedded,
    required this.sidecarWritten,
    this.lyricsSha256,
  });

  final bool tagsWritten;
  final bool lyricsEmbedded;
  final bool sidecarWritten;
  final String? lyricsSha256;
}

/// Finalize user downloads before publishing them in the download index.
class DownloadMetadataWriter {
  /// [sourcePath] 指定只读输入，省略时保留原地更新行为。
  /// 独立输出位于任务专属目录，只有成功写入标签才生成音频成品。
  static Future<DownloadMetadataResult> write({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
    Uint8List? coverBytes,
  }) async {
    final input = sourcePath ?? filePath;
    var tagsWritten = false;
    var effectiveSong = song;
    var effectiveLyrics = lyricsText;
    Uint8List? cover = coverBytes;
    try {
      final format = await inspectAudioFile(input);
      if (format.format != AudioFileFormat.unsupported &&
          cover == null &&
          song.coverUrl?.isNotEmpty == true) {
        try {
          final response = await http
              .get(Uri.parse(song.coverUrl!))
              .timeout(const Duration(seconds: 4));
          if (response.statusCode == 200) cover = response.bodyBytes;
        } catch (_) {
          // Cover availability must not suppress tags or lyrics.
        }
      }
      if (cover != null && !_isCoverImage(cover)) cover = null;
      // Keep useful tags supplied in the audio file when enrichment is offline.
      // Reading pictures/lyrics in an isolate avoids blocking the UI on file IO.
      if (effectiveLyrics?.trim().isNotEmpty != true ||
          cover == null ||
          effectiveSong.albumName?.isNotEmpty != true) {
        try {
          final original = await Isolate.run(() {
            final tags = readMetadata(File(input), getImage: true);
            return (
              album: tags.album,
              lyrics: tags.lyrics,
              cover: tags.pictures.isEmpty ? null : tags.pictures.first.bytes,
            );
          });
          if (effectiveLyrics?.trim().isNotEmpty != true) {
            effectiveLyrics = original.lyrics;
          }
          cover ??= original.cover;
          if (cover != null && !_isCoverImage(cover)) cover = null;
          if (effectiveSong.albumName?.isNotEmpty != true &&
              original.album?.isNotEmpty == true) {
            effectiveSong = Song(
              id: song.id,
              title: song.title,
              artist: song.artist,
              hash: song.hash,
              albumName: original.album,
              albumId: song.albumId,
              albumAudioId: song.albumAudioId,
              coverUrl: song.coverUrl,
              duration: song.duration,
              releaseDate: song.releaseDate,
              artists: song.artists,
              source: song.source,
              isCloudDrive: song.isCloudDrive,
              needsVip: song.needsVip,
            );
          }
        } catch (_) {
          // A missing or malformed existing tag does not block writing new ones.
        }
      }
      switch (format.format) {
        case AudioFileFormat.mp3:
          tagsWritten = await Id3TagWriter.injectMetadata(
            filePath: filePath,
            sourcePath: input,
            song: effectiveSong,
            coverBytes: cover,
            lyricsText: effectiveLyrics,
            fetchCover: false,
          );
        case AudioFileFormat.flac:
          tagsWritten = await FlacTagWriter.injectMetadata(
            filePath: filePath,
            sourcePath: input,
            song: effectiveSong,
            coverBytes: cover,
            lyricsText: effectiveLyrics,
          );
        case AudioFileFormat.unsupported:
          // Keep AAC, APE, WAV, etc. intact; LRC remains usable beside them.
          break;
      }
    } catch (error) {
      debugPrint('[Download] Could not embed metadata: $error');
    }

    final hasLyrics = effectiveLyrics?.trim().isNotEmpty == true;
    String? lyricsSha256;
    if (hasLyrics && (saveLyricsFile || !tagsWritten)) {
      final sidecar = File(lyricsFilePath(filePath));
      final temporary = File('${sidecar.path}.tmp');
      var reserved = false;
      var created = false;
      try {
        // 标签写入期间用户可能已经保存了自己的歌词。只替换本次占用的空文件。
        await temporary.create(exclusive: true);
        created = true;
        final bytes = utf8.encode(effectiveLyrics!);
        await temporary.writeAsBytes(bytes, flush: true);
        await sidecar.create(exclusive: true);
        reserved = true;
        await temporary.rename(sidecar.path);
        reserved = false;
        created = false;
        lyricsSha256 = sha256.convert(bytes).toString();
      } catch (error) {
        debugPrint('[Download] Could not save LRC: $error');
      } finally {
        try {
          if (created) await temporary.delete();
          if (reserved) await sidecar.delete();
        } on FileSystemException catch (error) {
          debugPrint('[Download] Could not remove LRC temporary file: $error');
        }
      }
    }
    return DownloadMetadataResult(
      tagsWritten: tagsWritten,
      lyricsEmbedded: hasLyrics && tagsWritten,
      sidecarWritten: lyricsSha256 != null,
      lyricsSha256: lyricsSha256,
    );
  }

  static String lyricsFilePath(String filePath) {
    final slash = filePath.lastIndexOf(RegExp(r'[/\\]'));
    final dot = filePath.lastIndexOf('.');
    final stem = dot > slash ? filePath.substring(0, dot) : filePath;
    return '$stem.lrc';
  }

  static bool _isCoverImage(Uint8List bytes) =>
      (bytes.length >= 24 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4e &&
          bytes[3] == 0x47 &&
          bytes[4] == 0x0d &&
          bytes[5] == 0x0a &&
          bytes[6] == 0x1a &&
          bytes[7] == 0x0a) ||
      (bytes.length >= 4 &&
          bytes[0] == 0xff &&
          bytes[1] == 0xd8 &&
          bytes[2] == 0xff);
}

/// Keep timestamps (including hour-long tracks) and translations in exported LRC.
String downloadLyricsText(List<LyricLine> lyrics) {
  final lines = <String>[];
  for (final line in lyrics) {
    final ms = line.time.inMilliseconds < 0 ? 0 : line.time.inMilliseconds;
    final minutes = (ms ~/ 60000).toString().padLeft(2, '0');
    final seconds = ((ms ~/ 1000) % 60).toString().padLeft(2, '0');
    final centiseconds = ((ms % 1000) ~/ 10).toString().padLeft(2, '0');
    final stamp = '[$minutes:$seconds.$centiseconds]';
    for (final text in [line.text, line.translation]) {
      if (text == null || text.trim().isEmpty) continue;
      lines.add('$stamp${text.replaceAll(RegExp(r'[\r\n]+'), ' ')}');
    }
  }
  return lines.isEmpty ? '' : '${lines.join('\n')}\n';
}
