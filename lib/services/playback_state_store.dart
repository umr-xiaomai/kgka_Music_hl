import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/music_models.dart';
import '../models/playback_state.dart';
import 'file_cache_store.dart';

typedef _RawQueue = ({
  String? file,
  Object? backup,
  Object? queue,
  Object? song,
  Object? mode,
});

typedef PlaybackSnapshot = ({
  PlaybackMode? mode,
  List<Song> queue,
  Song? song,
  QueueOrigin? origin,
  Map<String, dynamic> navigation,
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

  // 备用记录与其标识一次写入。文件接替它时带上同一标识，即使清偏好前
  // 进程退出也能认出已接替的记录。标识只做相等判断，不比较设备时钟。
  static const _fallbackId = 'fallbackId';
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
      // 旧读取触发的迁移清理不能删掉期间新产生的备用队列。
      if (key == _stateKey && _snapshot(prefs.get(key))?[_fallbackId] != null) {
        return;
      }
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

  static Object? _legacyJson(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  Future<PlaybackSnapshot> readQueue() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = (
      file: await _files.readString(_stateKey),
      backup: prefs.get(_stateKey),
      queue: prefs.get(_queueKey),
      song: prefs.get(_currentSongKey),
      mode: prefs.get(_playbackModeKey),
    );
    // 一次传入原始字符串，连同旧格式回退和歌曲构造一起在后台完成。
    for (final value in [raw.file, raw.backup, raw.queue]) {
      if (value is String && value.length >= 128 * 1024) {
        return compute(_decodeQueue, raw);
      }
    }
    return _decodeQueue(raw);
  }

  static PlaybackSnapshot _decodeQueue(_RawQueue raw) {
    final file = _snapshot(raw.file);
    final backup = _snapshot(raw.backup);
    final pending = backup?[_fallbackId];
    final useFile =
        file != null && (pending == null || pending == file[_fallbackId]);
    final snapshot = useFile ? file : backup;
    final mode = asString(snapshot?['mode']) ?? raw.mode;
    final queue = snapshot?['queue'] ?? _legacyJson(raw.queue);
    final song = snapshot != null && snapshot.containsKey('currentSong')
        ? snapshot['currentSong']
        : _legacyJson(raw.song);
    return (
      mode: PlaybackMode.values.where((e) => e.name == mode).firstOrNull,
      queue: asList(queue)
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .where((s) => s.hash.isNotEmpty)
          .toList(),
      song: song is Map<String, dynamic> ? Song.fromCache(song) : null,
      origin: QueueOrigin.fromJson(snapshot?['origin']),
      navigation: asMap(snapshot?['navigation']),
      fromFile: useFile,
    );
  }

  // 仅保留上次来源。浅拷贝可检测调用者原地增删、换序及同 hash 的元数据替换。
  List<Song> _encodedSongs = const [];
  String _encodedSource = '[]';

  Future<void> _queueWrites = Future.value();

  static String _encodeSource(List<Song> songs) =>
      jsonEncode(songs.map((s) => s.toCache()).toList());

  /// 返回是否成功写到独立文件。偏好回退时不得清理旧记录。
  Future<bool> writeQueue({
    required PlaybackMode mode,
    required Song? song,
    required List<Song> queue,
    required QueueOrigin? origin,
    Map<String, dynamic>? navigation,
  }) async {
    final header = jsonEncode({
      'mode': mode.name,
      'navigation': ?navigation,
      'currentSong': song?.toCache(),
    });
    final source = listEquals(_encodedSongs, queue)
        ? _encodedSongs
        : List<Song>.of(queue, growable: false);
    // 快照按调用顺序交接文件与备用记录，防止慢速首次编码覆盖下一次切歌。
    final pending = _queueWrites.then(
      (_) => _writeSnapshot(header, source, origin),
    );
    _queueWrites = pending.then<void>((_) {}, onError: (Object _) {});
    return pending;
  }

  Future<bool> _writeSnapshot(
    String header,
    List<Song> source,
    QueueOrigin? origin,
  ) async {
    if (!listEquals(_encodedSongs, source)) {
      _encodedSource = source.length >= 500
          ? await compute(_encodeSource, source)
          : _encodeSource(source);
      _encodedSongs = source;
    }
    // 只拼接由 jsonEncode 生成的完整值，保留单文件原子写入和既有字段顺序。
    final snapshot = [
      header.substring(0, header.length - 1),
      ',"queue":',
      _encodedSource,
      if (origin != null) ...[',"origin":', jsonEncode(origin.toJson())],
      '}',
    ].join();
    return _writeRecord(_stateKey, snapshot, flush: true);
  }

  Future<Duration?> readPosition(String? songHash) async {
    final stored = await _files.readString(_currentPositionKey);
    final prefs = await SharedPreferences.getInstance();
    final backup = prefs.get(_currentPositionKey);
    final pending = _recordId(backup);
    if (pending != null && _recordId(stored) != pending) {
      return parseSavedPosition(backup, songHash);
    }
    return parseSavedPosition(stored ?? backup, songHash);
  }

  Future<bool> writePosition(String record) {
    return _writeRecord(_currentPositionKey, record, flush: false);
  }

  static Object? _recordId(Object? raw) {
    if (raw is! String) return null;
    try {
      final value = jsonDecode(raw);
      return value is Map ? value[_fallbackId] : null;
    } on FormatException {
      return null;
    }
  }

  Future<bool> _writeRecord(
    String key,
    String record, {
    bool flush = false,
  }) async {
    String tagged(Object id) {
      final value = jsonDecode(record) as Map<String, dynamic>;
      value[_fallbackId] = id;
      return jsonEncode(value);
    }

    final prefs = await SharedPreferences.getInstance();
    final previous = prefs.get(key);
    final pending = _recordId(previous);
    final wrote = await _files.writeString(
      key,
      pending == null ? record : tagged(pending),
      flush: flush,
    );
    try {
      if (!wrote) {
        await prefs.setString(
          key,
          tagged(DateTime.now().microsecondsSinceEpoch),
        );
      } else if (previous != null && prefs.get(key) == previous) {
        // 即使旧字段迁移已经完成，后续仍可能产生新的备用记录。
        await prefs.remove(key);
      }
    } catch (error) {
      debugPrint('[KA Music][playback] $key fallback failed: $error');
    }
    return wrote;
  }

  Future<void> clearPosition() async {
    await _files.remove(_currentPositionKey);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(_currentPositionKey)) {
      await prefs.remove(_currentPositionKey);
    }
  }
}
