import 'dart:convert';

import 'music_models.dart';

enum PlaybackMode { playlistLoop, shuffle, singleLoop }

/// 播放队列的来源（歌单 / 专辑）。
///
/// 只持久化队列本身不够：进程被系统回收时快照可能缺失或残缺，重启后队列
/// 退化成单曲，点「下一首」看起来毫无反应。记住来源后，恢复时发现队列
/// 不完整就能按来源重新拉一遍，保证切歌始终在原来的歌单里进行。
class QueueOrigin {
  const QueueOrigin({required this.kind, required this.id, this.title});

  const QueueOrigin.playlist({required String id, String? title})
    : this(kind: 'playlist', id: id, title: title);

  const QueueOrigin.album({required String id, String? title})
    : this(kind: 'album', id: id, title: title);

  /// 排行榜来源：重启后可重新拉取整榜，保证「下一首」仍在榜内。
  const QueueOrigin.rank({required String id, String? title})
    : this(kind: 'rank', id: id, title: title);

  final String kind;
  final String id;
  final String? title;

  bool get isAlbum => kind == 'album';

  bool get isRank => kind == 'rank';

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'id': id,
    if (title != null) 'title': title,
  };

  static QueueOrigin? fromJson(Object? value) {
    if (value is! Map) return null;
    final map = asMap(value);
    final kind = asString(map['kind']);
    final id = asString(map['id']);
    if (kind == null || id == null || id.isEmpty) return null;
    return QueueOrigin(kind: kind, id: id, title: asString(map['title']));
  }
}

/// 解析磁盘上保存的播放进度。
///
/// 新格式是 `{"hash": "...", "ms": 12345}`，只有 hash 与 [songHash] 一致
/// 才采用，避免把上一首的位置套到新歌上；旧格式是纯 int 毫秒值，直接兼容。
/// 返回 null 表示没有可用进度。
Duration? parseSavedPosition(Object? raw, String? songHash) {
  if (raw is int) {
    return raw > 0 ? Duration(milliseconds: raw) : null;
  }
  if (raw is! String || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return null;
    final hash = asString(decoded['hash']);
    final ms = asInt(decoded['ms']);
    if (ms == null || ms <= 0) return null;
    if (songHash != null && songHash.isNotEmpty && hash != songHash) {
      return null;
    }
    return Duration(milliseconds: ms);
  } catch (_) {
    return null;
  }
}

/// 生成要落盘的播放进度记录（JSON 字符串）。
///
/// 返回 `null` 表示「保持磁盘上已有记录不变，不要改写」。
///
/// 恢复播放后音源还没加载完成时，[loadedSongHash] 为空，此时
/// [playerPosition] 通常是 0（恢复进度还没 seek 到引擎上）。若照写，退到后台
/// 的立即落盘就会把磁盘里恢复出来的进度（例如 120 秒）抹成 0。
/// 因此：音源已加载时按实际加载的歌曲写实时位置；音源未加载但有待应用的
/// [pendingResume] 时写回该恢复进度；否则不改写磁盘。
String? resolvePositionRecord({
  required String? currentSongHash,
  required String? loadedSongHash,
  required Duration playerPosition,
  Duration? pendingResume,
}) {
  final hasSource = loadedSongHash != null && loadedSongHash.isNotEmpty;
  if (hasSource) {
    return jsonEncode({
      'hash': loadedSongHash,
      'ms': playerPosition.inMilliseconds,
    });
  }
  if (currentSongHash == null || currentSongHash.isEmpty) return null;
  if (pendingResume != null && pendingResume > Duration.zero) {
    return jsonEncode({
      'hash': currentSongHash,
      'ms': pendingResume.inMilliseconds,
    });
  }
  // 没有可用进度可写：保留磁盘原值，避免用 0 覆盖，也不要误删。
  return null;
}

/// 合并「按来源重建的队列」与重建期间用户手动插入的歌曲。
///
/// 后台按来源拉完整歌单时，用户可能已用「下一首播放」插入了歌曲。直接用
/// [rebuilt] 覆盖 [currentQueue] 会把这些歌弄丢。这里以 [rebuilt] 为骨架，
/// 把 [currentQueue] 相对 [originalQueue] 新增、且 [rebuilt] 不含的歌曲，
/// 按原顺序插回当前歌曲之后。
List<Song> mergeRebuiltQueue({
  required List<Song> originalQueue,
  required List<Song> currentQueue,
  required List<Song> rebuilt,
  required Song currentSong,
}) {
  String id(Song song) => song.hash.isNotEmpty ? song.hash : song.id;
  final currentId = id(currentSong);
  final originalIds = originalQueue.map(id).toSet();
  final rebuiltIds = rebuilt.map(id).toSet();
  final insertions = currentQueue
      .where(
        (song) =>
            !originalIds.contains(id(song)) && !rebuiltIds.contains(id(song)),
      )
      .toList();
  if (insertions.isEmpty) return rebuilt;

  final result = List<Song>.of(rebuilt);
  final currentIndex = result.indexWhere((song) => id(song) == currentId);
  final base = currentIndex < 0 ? 0 : currentIndex + 1;
  final insertAt = base > result.length ? result.length : base;
  result.insertAll(insertAt, insertions);
  return result;
}
