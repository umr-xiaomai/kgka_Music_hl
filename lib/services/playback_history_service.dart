import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/json_codec_offload.dart';
import '../models/music_models.dart';

/// 播放历史记录服务。
///
/// 将最近播放过的歌曲按时间倒序持久化到 SharedPreferences（JSON 格式），
/// 同一首歌重复播放时会移动到列表头部，最多保留 [_maxRecords] 条。
class PlaybackHistoryService {
  static const _key = 'playback_history';
  static const _maxRecords = 500;

  /// 历史记录真正写入或清空后递增，供「最近」卡片等观察者同步封面，
  /// 避免在点播刚发起（尚未起播/尚未落盘）时提前读取旧历史或误读失败曲目。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 串行化写入队列，避免并发切歌/清空造成读改写覆盖丢记录；
  /// 空闲时置空，避免跨测试 Zone 复用已结束的 FakeAsync Future。
  static Future<void>? _writeChain;

  /// 按持久化原始字符串缓存已解码的历史列表，避免「最近」封面查询反复解析全量 JSON。
  static String? _cachedRaw;
  static List<Song>? _cachedSongs;

  @visibleForTesting
  static int debugDecodeCountForTesting = 0;

  Future<void> _enqueueWrite(Future<void> Function() action) {
    final prev = _writeChain;
    final next = prev == null
        ? Future<void>.sync(action)
        : prev.then((_) => action(), onError: (_) => action());
    final tail = next.catchError((Object _) {});
    _writeChain = tail;
    tail.whenComplete(() {
      if (identical(_writeChain, tail)) {
        _writeChain = null;
      }
    });
    return next;
  }

  /// 记录一次播放：按 hash 忽略大小写去重后插入到头部，超出上限时截断。
  Future<void> record(Song song) {
    final normalizedHash = song.hash.trim().toLowerCase();
    if (normalizedHash.isEmpty) return Future<void>.value();
    return _enqueueWrite(() async {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      final List<dynamic> list;
      final List<Song> updatedSongs;
      if (raw != null && raw == _cachedRaw && _cachedSongs != null) {
        final normalizedSong = Song.fromCache(song.toCache());
        final nextSongs = <Song>[
          if (normalizedSong.hash.isNotEmpty) normalizedSong,
          for (final existing in _cachedSongs!)
            if (existing.hash.trim().toLowerCase() != normalizedHash) existing,
        ];
        final truncated = nextSongs.length > _maxRecords
            ? nextSongs.sublist(0, _maxRecords)
            : nextSongs;
        updatedSongs = List<Song>.unmodifiable(truncated);
        list = truncated.map((s) => s.toCache()).toList(growable: false);
      } else {
        var decodedList = <dynamic>[];
        if (raw != null) {
          try {
            assert(() {
              debugDecodeCountForTesting++;
              return true;
            }());
            decodedList = List<dynamic>.of(
              await JsonCodecOffload.decodeJson(raw) as List,
            );
          } catch (_) {}
        }
        // 去重：忽略大小写移除同 hash 的旧记录
        decodedList.removeWhere((item) {
          if (item is! Map) return false;
          final existing = item['hash'];
          return existing is String &&
              existing.trim().toLowerCase() == normalizedHash;
        });
        // 插入到头部
        decodedList.insert(0, song.toCache());
        // 限制数量
        if (decodedList.length > _maxRecords) {
          decodedList = decodedList.sublist(0, _maxRecords);
        }
        list = decodedList;
        updatedSongs = list
            .whereType<Map<String, dynamic>>()
            .map(Song.fromCache)
            .where((s) => s.hash.isNotEmpty)
            .toList(growable: false);
      }
      final encoded = await JsonCodecOffload.encodeJson(list);
      await _writePref(prefs, _key, encoded);
      _cachedRaw = encoded;
      _cachedSongs = updatedSongs;
      revision.value++;
    });
  }

  /// 读取播放历史，最多返回 [limit] 条。
  Future<List<Song>> getHistory({int limit = 100}) async {
    final pending = _writeChain;
    if (pending != null) {
      await pending;
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) {
      _cachedRaw = null;
      _cachedSongs = null;
      return const [];
    }
    if (raw == _cachedRaw && _cachedSongs != null) {
      return _cachedSongs!.take(limit).toList();
    }
    try {
      assert(() {
        debugDecodeCountForTesting++;
        return true;
      }());
      final list = await JsonCodecOffload.decodeJson(raw) as List;
      final parsed = list
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .where((s) => s.hash.isNotEmpty)
          .toList(growable: false);
      _cachedRaw = raw;
      _cachedSongs = parsed;
      return parsed.take(limit).toList();
    } catch (_) {
      return const [];
    }
  }

  /// 读取历史记录总数（仅解析 JSON 长度，不反序列化 Song 对象）。
  ///
  /// 用于 UI 上的计数展示，避免为了取 length 而反序列化全部 Song。
  /// 返回值受 [_maxRecords] 上限约束。
  Future<int> count() async {
    final pending = _writeChain;
    if (pending != null) {
      await pending;
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) {
      _cachedRaw = null;
      _cachedSongs = null;
      return 0;
    }
    if (raw == _cachedRaw && _cachedSongs != null) {
      return _cachedSongs!.length;
    }
    try {
      assert(() {
        debugDecodeCountForTesting++;
        return true;
      }());
      return (await JsonCodecOffload.decodeJson(raw) as List).length;
    } catch (_) {
      return 0;
    }
  }

  /// 清空播放历史。
  Future<void> clear() {
    return _enqueueWrite(() async {
      final prefs = await SharedPreferences.getInstance();
      await _removePref(prefs, _key);
      _cachedRaw = null;
      _cachedSongs = null;
      revision.value++;
    });
  }

  // SharedPreferences 先改进程内缓存，再返回平台提交结果；写入或删除被拒绝时
  // 只还原当前键，避免内存缓存或 revision 与真实持久化状态脱节。
  Future<void> _writePref(
    SharedPreferences prefs,
    String key,
    String data,
  ) async {
    final previous = prefs.getString(key);
    try {
      if (!await prefs.setString(key, data)) {
        throw StateError('无法保存播放历史 $key');
      }
    } catch (_) {
      try {
        if (previous == null) {
          await prefs.remove(key);
        } else {
          await prefs.setString(key, previous);
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _removePref(SharedPreferences prefs, String key) async {
    final previous = prefs.getString(key);
    try {
      if (!await prefs.remove(key)) {
        throw StateError('无法清除播放历史 $key');
      }
    } catch (_) {
      if (previous != null) {
        try {
          await prefs.setString(key, previous);
        } catch (_) {}
      }
      rethrow;
    }
  }
}
