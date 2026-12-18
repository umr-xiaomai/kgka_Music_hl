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
  ];

  /// 只清理队列相关字段，进度有自己的写入和回退时机。
  ///
  /// 只在新文件**已成功写入或读取**之后调用：删除失败或删除过早都会丢状态。
  /// 已确认迁移完成的标记放在首选项里，避免每次保存都重复尝试。
  static const String _legacyCleanupDoneKey = 'playback.legacy_cleanup_done';

  Future<void> finishQueueMigration() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_legacyCleanupDoneKey) == true) return;
    var allRemoved = true;
    for (final key in _legacyPlaybackPrefKeys) {
      if (!prefs.containsKey(key)) continue;
      try {
        if (!await prefs.remove(key)) allRemoved = false;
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

  // 损坏的文件不能作为清理旧快照的依据。显式保存的空队列仍然有效。
  static Map<String, dynamic>? _snapshot(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    try {
      final value = jsonDecode(raw);
      if (value is! Map<String, dynamic>) return null;
      final queue = value['queue'];
      final song = value['currentSong'];
      if (queue is List && queue.isEmpty && song == null) return value;
      if (song is Map && asString(song['hash']) != null) return value;
      if (queue is List &&
          queue.any((e) => e is Map && asString(e['hash']) != null)) {
        return value;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  static Object? _legacyJson(SharedPreferences prefs, String key) {
    final raw = prefs.get(key);
    if (raw is! String || raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  Future<PlaybackSnapshot> readQueue() async {
    final prefs = await SharedPreferences.getInstance();
    final file = _snapshot(await _files.readString(_stateKey));
    final snapshot = file ?? _snapshot(prefs.get(_stateKey));
    final mode =
        asString(snapshot?['mode']) ?? prefs.getString(_playbackModeKey);
    final queue = snapshot?['queue'] ?? _legacyJson(prefs, _queueKey);
    final song = snapshot != null && snapshot.containsKey('currentSong')
        ? snapshot['currentSong']
        : _legacyJson(prefs, _currentSongKey);
    return (
      mode: PlaybackMode.values.where((e) => e.name == mode).firstOrNull,
      queue: asList(queue)
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .where((s) => s.hash.isNotEmpty)
          .toList(),
      song: song is Map<String, dynamic> ? Song.fromCache(song) : null,
      origin: QueueOrigin.fromJson(snapshot?['origin']),
      fromFile: file != null,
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
    final wrote = await _files.writeString(_currentPositionKey, record);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!wrote) {
        await prefs.setString(_currentPositionKey, record);
      } else if (prefs.containsKey(_currentPositionKey)) {
        await prefs.remove(_currentPositionKey);
      }
    } catch (error) {
      debugPrint('[KA Music][playback] position fallback failed: $error');
    }
  }

  Future<void> clearPosition() async {
    await _files.remove(_currentPositionKey);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(_currentPositionKey)) {
      await prefs.remove(_currentPositionKey);
    }
  }
}
