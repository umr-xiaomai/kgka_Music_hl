import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';

import '../models/music_models.dart';
import 'audio_file_format.dart';

typedef DownloadScan = ({List<Song> songs, bool partial});

/// 文件名可能只有 hash 末十位，也可能是用户手动放入的歌曲。
/// 路径只用于本地播放，不由此推断线上身份或文件删除权。
Future<DownloadScan> scanDownloadFiles(Set<String> roots, Set<String> known) =>
    Isolate.run(() => _readDirectories(roots, known));

Future<DownloadScan> _readDirectories(
  Set<String> roots,
  Set<String> known,
) async {
  final songs = <Song>[];
  var partial = false;
  final extensions = RegExp(
    r'\.(mp3|flac|ogg|opus|m4a|wav|ape|aac)$',
    caseSensitive: false,
  );
  for (final path in roots) {
    try {
      await for (final file in Directory(path).list(followLinks: false)) {
        if (file is! File ||
            !extensions.hasMatch(file.path) ||
            !known.add(file.path)) {
          continue;
        }
        final name = file.uri.pathSegments.last;
        if (name.startsWith('.')) continue;
        try {
          if (await audioExtension(file) == null) continue;
          final stem = name.substring(0, name.lastIndexOf('.'));
          String? artist, title, album;
          Duration? duration;
          try {
            final tags = readMetadata(file, getImage: false);
            artist = tags.artist?.trim();
            title = tags.title?.trim();
            album = tags.album;
            duration = tags.duration;
          } catch (_) {
            // 旧文件没有标签时，保留原文件名，不猜测歌名和歌手的排列顺序。
          }
          songs.add(
            Song(
              id: file.path,
              hash: file.path,
              source: SongSource.local,
              title: title == null || title.isEmpty ? stem : title,
              artist: artist == null || artist.isEmpty ? '本地音乐' : artist,
              albumName: album,
              duration: duration,
            ),
          );
        } catch (_) {
          partial = true;
        }
      }
    } on PathNotFoundException {
      // 首次安装时公共目录或沙盒下载目录可能尚未创建。
    } on FileSystemException {
      partial = true;
    }
  }
  return (songs: songs, partial: partial);
}
