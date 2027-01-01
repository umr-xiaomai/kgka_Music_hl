import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';

import '../models/music_models.dart';
import 'audio_file_format.dart';

typedef DownloadScan = ({List<Song> songs, bool partial});

/// 文件名可能只有 hash 末十位，也可能是用户手动放入的歌曲。
/// 路径只用于本地播放，不由此推断线上身份或文件删除权。
Future<DownloadScan> scanDownloadFiles(
  Set<String> roots,
  Set<String> known, {
  bool recursive = false,
}) => Isolate.run(() => _readDirectories(roots, known, recursive));

Future<DownloadScan> _readDirectories(
  Set<String> roots,
  Set<String> known,
  bool recursive,
) async {
  final songs = <Song>[];
  var partial = false;
  final extensions = RegExp(
    r'\.(mp3|flac|ogg|opus|m4a|wav|ape|aac)$',
    caseSensitive: false,
  );
  // 逐层列出，避免跟随链接或进入隐藏的下载暂存目录。一个子目录
  // 读取失败时仍保留其余目录的扫描结果。
  final pending = roots.toList();
  final visited = <String>{};
  // 默认目录和自选目录可能经不同的父目录别名指向同一处。
  // 只用物理目录做比较，继续用原路径展示、播放和记录文件。
  final caseInsensitive =
      Platform.isWindows || Platform.isMacOS || Platform.isAndroid;
  String foldCase(String value) =>
      caseInsensitive ? value.toLowerCase() : value;
  final knownKeys = known.map(foldCase).toSet();
  final resolved = <String, String?>{};
  Future<String> directoryKey(Directory dir) async {
    final cacheKey = foldCase(dir.path);
    if (resolved.containsKey(cacheKey)) {
      final cached = resolved[cacheKey];
      if (cached != null) return cached;
      throw FileSystemException('Unresolvable directory', dir.path);
    }
    try {
      final canonical = foldCase(await dir.resolveSymbolicLinks());
      resolved[cacheKey] = canonical;
      return canonical;
    } on FileSystemException {
      resolved[cacheKey] = null;
      rethrow;
    }
  }

  Future<String?> tryDirectoryKey(Directory dir) async {
    try {
      return await directoryKey(dir);
    } on FileSystemException {
      return null;
    }
  }

  final occupied = <String, Set<String>>{};
  if (recursive) {
    for (final path in known) {
      final file = File(path);
      final name = foldCase(file.uri.pathSegments.last);
      (occupied[name] ??= {}).add(file.parent.path);
    }
  }
  for (var i = 0; i < pending.length; i++) {
    final path = pending[i];

    try {
      if (recursive && await FileSystemEntity.isLink(path)) {
        partial = true;
        continue;
      }
      final dir = Directory(path);
      final key = recursive ? await directoryKey(dir) : foldCase(path);
      if (!visited.add(key)) continue;
      await for (final file in dir.list(followLinks: false)) {
        if (recursive && file is Directory) {
          final name = file.path.split(Platform.pathSeparator).last;
          if (!name.startsWith('.')) {
            pending.add(file.path);
          }
          continue;
        }
        if (file is! File ||
            !extensions.hasMatch(file.path) ||
            !knownKeys.add(foldCase(file.path))) {
          continue;
        }
        final name = file.uri.pathSegments.last;
        if (name.startsWith('.')) continue;
        try {
          final parents = occupied[foldCase(name)];
          if (parents != null) {
            var indexed = false;
            for (final parent in parents) {
              // known 中已失效/已卸载的父目录不可能等于当前存在的物理目录，跳过即可，
              // 不能令有效音频被误判跳过或把本次扫描标为不完整。
              if (await tryDirectoryKey(Directory(parent)) == key) {
                indexed = true;
                break;
              }
            }
            if (indexed) continue;
          }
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
      // 首次安装时默认根目录可能尚未创建；扫描中消失的子目录则需要重试。
      if (!roots.contains(path)) partial = true;
    } on FileSystemException {
      partial = true;
    }
  }
  return (songs: songs, partial: partial);
}
