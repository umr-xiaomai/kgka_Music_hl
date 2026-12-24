import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../models/music_models.dart';
import 'audio_file_format.dart';
import 'cover_service.dart';

/// 为下载的音频文件（MP3）注入标准 ID3v2.3 标签（歌曲名、歌手、专辑、封面图片及内嵌歌词）。
class Id3TagWriter {
  /// 向目标 MP3 文件写入 ID3v2.3 元数据。
  static Future<bool> injectMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    Uint8List? coverBytes,
    String? lyricsText,
    bool fetchCover = true,
    int? audioStartOffset,
  }) async {
    final inputPath = sourcePath ?? filePath;
    final file = File(inputPath);
    final tmpFile = File('$filePath.tag.tmp');

    try {
      // Never prepend ID3 to FLAC/AAC bytes, even when named .mp3 by a quality
      // fallback. The container-specific writer must handle those instead.
      final int startOffset;
      if (audioStartOffset != null) {
        startOffset = audioStartOffset;
      } else {
        final format = await inspectAudioFile(inputPath);
        if (format.format != AudioFileFormat.mp3) return false;
        startOffset = format.offset;
      }
      Uint8List? imageBytes = coverBytes;
      if (fetchCover &&
          imageBytes == null &&
          song.coverUrl != null &&
          song.coverUrl!.isNotEmpty) {
        imageBytes = await CoverService.instance.downloadCover(song.coverUrl!);
      }

      final title = song.title;
      final artist = song.artist;
      final albumName = song.albumName;
      final hasAnyFrame =
          title.isNotEmpty ||
          artist.isNotEmpty ||
          (albumName != null && albumName.isNotEmpty) ||
          (imageBytes != null && imageBytes.isNotEmpty) ||
          (lyricsText != null && lyricsText.isNotEmpty);
      if (!hasAnyFrame) {
        return false;
      }

      await Isolate.run(
        () => _buildAndWriteTaggedAudio(
          source: file,
          destination: tmpFile,
          start: startOffset,
          title: title,
          artist: artist,
          albumName: albumName,
          imageBytes: imageBytes,
          lyricsText: lyricsText,
        ),
      );
      await tmpFile.rename(filePath);
      return true;
    } catch (e) {
      debugPrint('[Id3TagWriter] Failed to write ID3 tag: $e');
      return false;
    } finally {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
    }
  }

  // 在后台 Isolate 用 BytesBuilder 零装箱拼装标签并分块复制音频帧，
  // 避免在主 Isolate 为大封面分配 64~80MB 的装箱 List<int> 副本。
  static void _buildAndWriteTaggedAudio({
    required File source,
    required File destination,
    required int start,
    required String title,
    required String artist,
    required String? albumName,
    required Uint8List? imageBytes,
    required String? lyricsText,
  }) {
    final frames = BytesBuilder(copy: false);
    if (title.isNotEmpty) {
      _appendTextFrame(frames, 'TIT2', title);
    }
    if (artist.isNotEmpty) {
      _appendTextFrame(frames, 'TPE1', artist);
    }
    if (albumName != null && albumName.isNotEmpty) {
      _appendTextFrame(frames, 'TALB', albumName);
    }
    if (imageBytes != null && imageBytes.isNotEmpty) {
      _appendApicFrame(frames, imageBytes);
    }
    if (lyricsText != null && lyricsText.isNotEmpty) {
      _appendUsltFrame(frames, lyricsText);
    }
    final header = _buildId3Header(frames.length);
    final tagBytes = frames.takeBytes();

    final reader = source.openSync();
    try {
      var end = reader.lengthSync();
      // ID3v1 没有编码标识，旧的非 Unicode 标签可能覆盖新的中文元数据。
      if (end - start >= 128) {
        reader.setPositionSync(end - 128);
        if (ascii.decode(reader.readSync(3), allowInvalid: true) == 'TAG') {
          end -= 128;
        }
      }
      reader.setPositionSync(start);
      var remaining = end - start;
      if (remaining <= 0) throw const FormatException('Missing audio frames');
      final buffer = Uint8List(remaining.clamp(1, 256 * 1024));
      final writer = destination.openSync(mode: FileMode.writeOnly);
      try {
        writer.writeFromSync(header);
        writer.writeFromSync(tagBytes);
        while (remaining > 0) {
          final read = reader.readIntoSync(
            buffer,
            0,
            remaining.clamp(0, buffer.length),
          );
          if (read == 0) throw const FormatException('Truncated MP3');
          writer.writeFromSync(buffer, 0, read);
          remaining -= read;
        }
      } finally {
        writer.closeSync();
      }
    } finally {
      reader.closeSync();
    }
  }

  /// 构建 ID3v2.3 头部（10 字节）。
  static Uint8List _buildId3Header(int framesLength) {
    return Uint8List.fromList([
      0x49, 0x44, 0x33, // 'ID3'
      0x03, 0x00, // Version 2.3
      0x00, // Flags
      (framesLength >> 21) & 0x7F,
      (framesLength >> 14) & 0x7F,
      (framesLength >> 7) & 0x7F,
      framesLength & 0x7F,
    ]);
  }

  /// 构建通用文本帧（UTF-16LE with BOM 编码，ID3v2.3 标准支持）。
  static void _appendTextFrame(
    BytesBuilder out,
    String frameId,
    String text,
  ) {
    final utf16Bytes = _encodeUtf16LeWithBom(text);
    _appendFrameHeader(out, frameId, 1 + utf16Bytes.length);
    out.addByte(0x01); // UTF-16 with BOM
    out.add(utf16Bytes);
  }

  /// 构建 APIC 封面图片帧（零拷贝追加 imageBytes）。
  static void _appendApicFrame(BytesBuilder out, Uint8List imageBytes) {
    final isPng =
        imageBytes.length >= 8 &&
        imageBytes[0] == 0x89 &&
        imageBytes[1] == 0x50 &&
        imageBytes[2] == 0x4E &&
        imageBytes[3] == 0x47;
    final mimeBytes = ascii.encode(isPng ? 'image/png' : 'image/jpeg');
    final prefix = Uint8List(1 + mimeBytes.length + 3);
    prefix[0] = 0x00; // ISO-8859-1
    prefix.setRange(1, 1 + mimeBytes.length, mimeBytes);
    prefix[1 + mimeBytes.length] = 0x00; // MIME null terminator
    prefix[2 + mimeBytes.length] = 0x03; // Picture type: Cover (front)
    prefix[3 + mimeBytes.length] = 0x00; // Empty description null terminator
    _appendFrameHeader(out, 'APIC', prefix.length + imageBytes.length);
    out.add(prefix);
    out.add(imageBytes);
  }

  /// 构建 USLT 内嵌非同步歌词帧。
  static void _appendUsltFrame(BytesBuilder out, String lyrics) {
    final utf16Lyrics = _encodeUtf16LeWithBom(lyrics);
    final prefix = Uint8List.fromList([
      0x01, // UTF-16 with BOM
      0x7A, 0x68, 0x6F, // Language: 'zho'
      0xFF, 0xFE, 0x00, 0x00, // Empty descriptor (BOM + UTF-16 null)
    ]);
    _appendFrameHeader(out, 'USLT', prefix.length + utf16Lyrics.length);
    out.add(prefix);
    out.add(utf16Lyrics);
  }

  /// 写入 ID3v2 帧头（10 字节）：[4 字节 ID] + [4 字节大小] + [2 字节标志]。
  static void _appendFrameHeader(BytesBuilder out, String frameId, int size) {
    final idBytes = ascii.encode(frameId);
    out.add(
      Uint8List.fromList([
        idBytes[0],
        idBytes[1],
        idBytes[2],
        idBytes[3],
        (size >> 24) & 0xFF,
        (size >> 16) & 0xFF,
        (size >> 8) & 0xFF,
        size & 0xFF,
        0x00,
        0x00,
      ]),
    );
  }

  /// 将字符串编码为 UTF-16LE 字节流（开头含 0xFF 0xFE BOM）。
  static Uint8List _encodeUtf16LeWithBom(String text) {
    final units = text.codeUnits;
    final bytes = Uint8List(2 + units.length * 2);
    bytes[0] = 0xFF;
    bytes[1] = 0xFE;
    var offset = 2;
    for (final unit in units) {
      bytes[offset++] = unit & 0xFF;
      bytes[offset++] = (unit >> 8) & 0xFF;
    }
    return bytes;
  }
}
