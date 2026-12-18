import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/music_models.dart';
import '../models/playback_state.dart';
import 'file_cache_store.dart';

typedef PlaybackSnapshot = ({
  PlaybackMode? mode,
  List<Song> queue,
  Song? song,
  QueueOrigin? origin,
  bool fromFile,
});

/// 队列与当前歌曲同存一个快照，进度单独高频更新。独立命名空间避免
/// 清空数据缓存时丢失播放状态，也避免频繁重写 Windows 的整份偏好文件。
class PlaybackStateStore {
  final _files = FileCacheStore(namespace: 'playback_state');
  static const _queueKey = 'playback.queue';
  static const _currentSongKey = 'playback.current_song';
  static const _currentPositionKey = 'playback.current_position';
  static const _playbackModeKey = 'playback.mode';

  /// 播放状态快照（队列 + 当前歌曲 + 播放模式一次写入）。
  ///
  /// 旧实现把这几个字段拆成多次 `setString` 写入，进程在两次写入之间被杀
  /// 就会出现「当前歌曲已保存、队列没保存」的残缺状态：重启后只剩一首歌，
  /// 点「下一首」永远原地不动，必须重新进歌单点播才能恢复。
  static const _stateKey = 'playback.state_snapshot';
  static const List<String> _legacyPlaybackPrefKeys = <String>[
    _stateKey,
    _queueKey,
    _currentSongKey,
    _currentPositionKey,
  ];

  /// 迁移完成后删除 SharedPreferences 里的旧播放状态。
  ///
  /// 只在新文件**已成功写入或读取**之后调用：删除失败或删除过早都会丢状态。
  /// 已确认迁移完成的标记放在首选项里，避免每次保存都重复尝试。
  static const String _legacyCleanupDoneKey = 'playback.legacy_cleanup_done';

  Future<void> finishMigration() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_legacyCleanupDoneKey) == true) return;
    var allRemoved = true;
    for (final key in _legacyPlaybackPrefKeys) {
      if (!prefs.containsKey(key)) continue;
      try {
        await prefs.remove(key);
      } catch (_) {
        allRemoved = false;
      }
    }
    // 有任意一条没删掉就不写完成标记：下次启动还会再试，避免几百 KB 的
    // 旧快照永久留在首选项里。
    if (!allRemoved) return;
    try {
      await prefs.setBool(_legacyCleanupDoneKey, true);
    } catch (_) {}
  }

  Future<PlaybackSnapshot> readQueue() async {
    final prefs = await SharedPreferences.getInstance();

    String? modeName;
    List<Song> restoredQueue = const [];
    Song? restoredSong;
    QueueOrigin? restoredOrigin;

    // 优先读快照：队列/当前歌曲/模式是同一次写入，不会出现残缺组合。
    // 新版快照存在独立文件里；旧版在首选项中，读不到时回退，保证升级不丢队列。
    final fromFile = await _files.readString(_stateKey);
    String? snapshotJson = fromFile;
    snapshotJson ??= prefs.getString(_stateKey);
    if (snapshotJson != null && snapshotJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(snapshotJson);
        if (decoded is Map<String, dynamic>) {
          modeName = asString(decoded['mode']);
          restoredQueue = asList(decoded['queue'])
              .whereType<Map<String, dynamic>>()
              .map(Song.fromCache)
              .where((s) => s.hash.isNotEmpty)
              .toList();
          restoredOrigin = QueueOrigin.fromJson(decoded['origin']);
          final songJson = decoded['currentSong'];
          if (songJson is Map<String, dynamic>) {
            restoredSong = Song.fromCache(songJson);
          }
        }
      } catch (_) {}
    }

    // 兼容旧版本的分散字段（升级后首次启动）。
    modeName ??= prefs.getString(_playbackModeKey);
    if (restoredQueue.isEmpty) {
      final queueJson = prefs.getString(_queueKey);
      if (queueJson != null && queueJson.isNotEmpty) {
        try {
          final decoded = jsonDecode(queueJson);
          if (decoded is List) {
            restoredQueue = decoded
                .whereType<Map<String, dynamic>>()
                .map(Song.fromCache)
                .where((s) => s.hash.isNotEmpty)
                .toList();
          }
        } catch (_) {}
      }
    }
    if (restoredSong == null) {
      final songJson = prefs.getString(_currentSongKey);
      if (songJson != null && songJson.isNotEmpty) {
        try {
          final decoded = jsonDecode(songJson);
          if (decoded is Map<String, dynamic>) {
            restoredSong = Song.fromCache(decoded);
          }
        } catch (_) {}
      }
    }

    return (
      mode: PlaybackMode.values
          .where((mode) => mode.name == modeName)
          .firstOrNull,
      queue: restoredQueue,
      song: restoredSong,
      origin: restoredOrigin,
      fromFile: fromFile != null,
    );
  }

  /// 返回是否成功写到独立文件。偏好回退时不得清理旧记录。
  Future<bool> writeQueue({
    required PlaybackMode mode,
    required Song? song,
    required List<Song> queue,
    required QueueOrigin? origin,
  }) async {
    final snapshot = jsonEncode({
      'mode': mode.name,
      'currentSong': song?.toCache(),
      'queue': queue.map((s) => s.toCache()).toList(),
      if (origin != null) 'origin': origin.toJson(),
    });
    if (await _files.writeString(_stateKey, snapshot)) return true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_stateKey, snapshot);
    } catch (error) {
      debugPrint('[KA Music][playback] queue snapshot save failed: $error');
    }
    return false;
  }

  Future<Duration?> readPosition(String? songHash) async {
    final stored = await _files.readString(_currentPositionKey);
    final raw =
        stored ??
        (await SharedPreferences.getInstance()).get(_currentPositionKey);
    return parseSavedPosition(raw, songHash);
  }

  Future<void> writePosition(String record) async {
    if (await _files.writeString(_currentPositionKey, record)) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_currentPositionKey, record);
    } catch (_) {}
  }

  Future<void> clearPosition() => _files.remove(_currentPositionKey);
}
