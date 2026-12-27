import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'file_cache_store.dart';

/// 缓存读取结果。
class CacheResult<T> {
  const CacheResult({required this.data, required this.isStale, this.savedAt});

  final DateTime? savedAt;

  final T data;

  /// 是否已超过 TTL（过期）。
  final bool isStale;
}

/// 统一数据缓存服务。
///
/// 每条缓存存储为：
/// `{ "savedAt": <毫秒时间戳>, "payload": <任意 JSON> }`
///
/// ## 存储载体
///
/// 优先使用 [FileCacheStore]（一条缓存一个文件）。历史上缓存存在
/// SharedPreferences 里，而 Windows 版 `shared_preferences` 每次写入都会
/// 全量重编码并同步写盘——首选项文件曾增长到 2.9 MB，导致任意一次缓存写入
/// 都要重写整个文件，切歌时保存队列快照会卡顿约 140 ms。
///
/// 迁移策略：首次访问某 key 且文件不存在时，回退读取 SharedPreferences 中的
/// 旧值并顺手迁移到文件，之后该 key 便不再出现在首选项里。
class CacheService {
  CacheService({FileCacheStore? store}) : _store = store ?? FileCacheStore();

  final FileCacheStore _store;

  /// 文件存储是否可用（共享同一个探测 Future，只执行一次）。
  ///
  /// 必须走 [FileCacheStore.ensureReady]：读写方法会把「目录不可用」与
  /// 「条目不存在」一起吞掉并返回 null，用它们探测会永远得到「可用」，
  /// 那样在缺少 path_provider 实现的环境里就会每次都抛
  /// MissingPluginException 并刷日志。
  Future<bool>? _fileStoreProbe;

  /// 探测完成后的同步快照。
  ///
  /// `remove()` 这类被串行 await 多次的路径不能每次都多付一轮异步往返：
  /// 收藏/歌单编辑把两次 remove 与持久化放在同一个 `Future.wait` 里，
  /// 额外的微任务会让调用方在 widget 测试的 `pumpAndSettle` 之后仍看不到
  /// 状态更新。探测只做一次，结果缓存在这里，之后同步读取。
  bool? _fileStoreAvailable;

  Future<bool> _canUseFileStore() {
    final known = _fileStoreAvailable;
    if (known != null) return Future<bool>.value(known);
    return _fileStoreProbe ??= _store.ensureReady().then((value) {
      _fileStoreAvailable = value;
      return value;
    });
  }

  static const _savedAtKey = 'savedAt';
  static const _payloadKey = 'payload';

  // ===== key 命名规范 =====
  // 首页（匿名可访问，登出不清理）：cache_home
  // 歌单详情：cache_playlist_{userId}_{playlistId}，无有效 UID 时仅公开歌单省略账号段
  // 专辑详情：cache_album_{albumId}
  // 歌手详情：cache_artist_{artistId}
  // 用户信息：cache_user_{userId}
  // 用户歌单列表：cache_user_playlists_{userId}
  // VIP 信息：cache_vip_{userId}

  /// 用户相关缓存 key 前缀，登出时按前缀清理。
  static const _userCachePrefixes = <String>[
    'cache_user_',
    'cache_vip_',
    'cache_playlist_',
    'cache_album_',
    'cache_artist_',
  ];

  /// 读取缓存。无缓存返回 null。
  Future<CacheResult<T>?> read<T>(
    String key, {
    required T Function(Map<String, dynamic> json) decode,
    Duration ttl = const Duration(hours: 24),
  }) async {
    final raw = await _readRaw(key);
    if (raw == null) return null;
    try {
      // 只把大块 JSON 交给后台，业务解码闭包可能捕获页面或平台对象。
      final decoded = raw.length >= 128 * 1024
          ? await compute(jsonDecode, raw)
          : jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final payload = decoded[_payloadKey];
      if (payload is! Map<String, dynamic>) return null;
      final savedAt = decoded[_savedAtKey];
      final timestamp = savedAt is num
          ? DateTime.fromMillisecondsSinceEpoch(savedAt.toInt())
          : null;
      final age = timestamp == null
          ? null
          : DateTime.now().difference(timestamp);
      return CacheResult<T>(
        data: decode(payload),
        savedAt: timestamp,
        isStale: age == null || age.isNegative || age > ttl,
      );
    } catch (_) {
      return null;
    }
  }

  /// 读原始字符串：文件优先，其次旧 SharedPreferences（读取时惰性迁移）。
  ///
  /// 文件存储不可用（例如缺少 path_provider 实现的环境）时，退化为纯
  /// SharedPreferences 读写，保证缓存功能不整体失效。
  Future<String?> _readRaw(String key) async {
    if (await _canUseFileStore()) {
      final fromFile = await _store.readString(key);
      if (fromFile != null) return fromFile;
    }

    String? legacy;
    try {
      final prefs = await SharedPreferences.getInstance();
      legacy = prefs.getString(key);
      if (legacy == null || legacy.isEmpty) return null;
    } catch (error) {
      debugPrint('[KA Music][cache] prefs read failed for $key: $error');
      return null;
    }

    // 迁移旧数据：搬到文件，并从首选项删除，避免它继续撑大文件。
    // 文件不可写时保留在首选项里（下次仍可读到），不要丢数据。
    if (await _canUseFileStore() && await _store.writeString(key, legacy)) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(key);
      } catch (_) {}
    }
    return legacy;
  }

  /// 写入缓存（记录 savedAt = 当前时间）。
  ///
  /// 优先写文件；文件不可用时退回 SharedPreferences，避免缓存彻底不可用。
  Future<void> write(String key, Map<String, dynamic> payload) async {
    final wrapper = jsonEncode({
      _savedAtKey: DateTime.now().millisecondsSinceEpoch,
      _payloadKey: payload,
    });
    if (await _canUseFileStore() && await _store.writeString(key, wrapper)) {
      // 写入成功后顺手清掉同 key 的首选项残留：未读先写的 key（如在线刷新
      // 歌单）升级后旧的大块缓存会一直留在首选项里，继续被全量重写，
      // 也会让 getCacheSize/getCacheCount 重复统计。
      try {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.containsKey(key)) {
          await prefs.remove(key);
        }
      } catch (_) {}
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, wrapper);
    } catch (error) {
      debugPrint('[KA Music][cache] write failed for $key: $error');
    }
  }

  /// 移除单条缓存。
  ///
  /// 返回时首选项侧与文件侧都已删除完毕，调用方可以立刻重新读取而不会命中旧值 ——
  /// 收藏、歌单编辑等流程依赖「删后即读」这个顺序保证。
  /// 即使冷启动后尚未执行过读写，也会先探测文件存储可用性再删除对应文件，
  /// 避免跳过删盘导致后续读取命中过期磁盘缓存。
  Future<void> remove(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(key)) {
        await prefs.remove(key);
      }
    } catch (_) {}

    final canUseFileStore = _fileStoreAvailable ?? await _canUseFileStore();
    if (canUseFileStore) {
      try {
        await _store.remove(key);
      } catch (error) {
        debugPrint('[KA Music][cache] file remove failed for $key: $error');
      }
    }
  }

  /// 登出清理：清除用户相关缓存，保留匿名可访问内容（首页 cache_home）。
  ///
  /// [userId] 可能为 null（`AuthController._clearSession()` 就是这么调的），
  /// 因此不能依赖它构造删除项，必须按前缀枚举。
  Future<void> clearUserCache(String? userId) async {
    if (await _canUseFileStore()) {
      // 文件名里带编码后的 key，可以按前缀删除；userId 为空时也生效。
      await _store.removeWhere((key) {
        for (final prefix in _userCachePrefixes) {
          if (key.startsWith(prefix)) return true;
        }
        return false;
      });
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys().toList();
      for (final key in keys) {
        for (final prefix in _userCachePrefixes) {
          if (key.startsWith(prefix)) {
            await prefs.remove(key);
            break;
          }
        }
      }
    } catch (error) {
      debugPrint('[KA Music][cache] clearUserCache failed: $error');
    }
  }

  static bool _isDataCache(String key) =>
      key.startsWith('cache_') ||
      key == 'ka_music_cached_playlists' ||
      key.startsWith('ka_music_cached_playlists_');

  /// 获取所有数据缓存的总大小（字节）。
  ///
  /// 统计文件缓存的实际占用，并叠加首选项中尚未迁移的旧缓存体积。
  Future<int> getCacheSize() async {
    var total = await _canUseFileStore() ? await _store.totalBytes() : 0;
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys()) {
        if (_isDataCache(key)) {
          final value = prefs.getString(key);
          if (value != null) {
            total += value.length * 2; // UTF-16 每字符约 2 字节
          }
        }
      }
    } catch (_) {}
    return total;
  }

  /// 获取缓存条目数量。
  Future<int> getCacheCount() async {
    var n = await _canUseFileStore() ? await _store.count() : 0;
    try {
      final prefs = await SharedPreferences.getInstance();
      n += prefs.getKeys().where(_isDataCache).length;
    } catch (_) {}
    return n;
  }

  /// 清除数据缓存和旧版歌单镜像，保留凭据、队列和音频。
  Future<void> clearAllCache() async {
    if (await _canUseFileStore()) await _store.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys().toList();
      for (final key in keys) {
        if (_isDataCache(key)) {
          await prefs.remove(key);
        }
      }
    } catch (error) {
      debugPrint('[KA Music][cache] clearAllCache failed: $error');
    }
  }

  /// stale-while-revalidate 封装。
  ///
  /// 流程：
  /// 1. 读取缓存 → 若命中，立即 [onData](cached)（首屏优先显示，无感）。
  /// 2. 后台执行 [fetch]：
  ///    - 成功 → [write] 缓存 → [onData](fresh)（静默刷新界面）。
  ///    - 失败 → 若缓存存在（哪怕过期）则保持不报错（降级）；
  ///      若完全无缓存则调用 [onError]。
  /// 3. [forceRefresh] = true（下拉刷新）时跳过第 1 步的立即返回，
  ///    优先走 fetch，失败再回退缓存。
  Future<void> swr<T>({
    required String key,
    required Duration ttl,
    required Future<T> Function() fetch,
    required T Function(Map<String, dynamic> json) decode,
    required Map<String, dynamic> Function(T data) encode,
    required void Function(T data) onData,
    void Function(Object error)? onError,
    bool forceRefresh = false,
  }) async {
    // 1. 先读缓存（非强制刷新时立即返回显示）
    CacheResult<T>? cached;
    if (!forceRefresh) {
      cached = await read<T>(key, decode: decode, ttl: ttl);
      if (cached != null) {
        onData(cached.data);
      }
    } else {
      // 强制刷新也先读缓存作为降级兜底，但不立即显示
      cached = await read<T>(key, decode: decode, ttl: ttl);
    }

    // 2. 后台静默刷新
    try {
      final fresh = await fetch();
      await write(key, encode(fresh));
      onData(fresh);
    } catch (error) {
      if (cached != null) {
        // 有缓存（哪怕过期）则降级，不报错
        if (forceRefresh) {
          // 强制刷新模式下前面没有立即显示，这里补显示缓存
          onData(cached.data);
        }
      } else {
        // 完全无缓存，回调错误
        onError?.call(error);
      }
    }
  }
}
