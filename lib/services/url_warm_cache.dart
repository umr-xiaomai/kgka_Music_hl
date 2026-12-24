import '../models/music_models.dart';

/// 播放地址预热缓存（下一首预取用）。
///
/// 播放直链带签名且有时效，因此预热项只保留很短时间，并且是「一次性」的：
/// 命中后立即失效，避免两个请求复用同一条可能已被消费的签名地址。
class UrlWarmCache {
  UrlWarmCache({
    this.ttl = const Duration(minutes: 5),
    this.maxEntries = 4,
  });

  /// 预热地址的有效期。超过即视为过期，交给正常解析流程。
  final Duration ttl;

  /// 最多保留几条（一般只预热下一首，留几条余量应对快速切歌）。
  final int maxEntries;

  final Map<String, _WarmEntry> _entries = {};

  int get length => _entries.length;

  String _key(String hash, AudioQuality quality) =>
      '${hash}_${quality.apiValue}';

  /// 存一条预热地址。空地址或空 hash 直接忽略。
  void store(
    String hash,
    AudioQuality quality,
    PlayUrl url, {
    DateTime? now,
  }) {
    if (hash.isEmpty || url.url.isEmpty) return;
    final at = now ?? DateTime.now();
    _entries[_key(hash, quality)] = _WarmEntry(url: url, at: at);
    while (_entries.length > maxEntries) {
      final oldest = _entries.entries.reduce(
        (a, b) => a.value.at.isBefore(b.value.at) ? a : b,
      );
      _entries.remove(oldest.key);
    }
  }

  /// 非破坏性查看一条未过期的预热地址（供下一首预缓冲复用，不消费缓存）。
  ///
  /// 若已过期则返回 null 并顺带移除过期项。
  ({PlayUrl url, DateTime at})? peekEntry(
    String hash,
    AudioQuality quality, {
    DateTime? now,
  }) {
    final key = _key(hash, quality);
    final entry = _entries[key];
    if (entry == null) return null;
    final at = now ?? DateTime.now();
    if (at.difference(entry.at) > ttl) {
      _entries.remove(key);
      return null;
    }
    return (url: entry.url, at: entry.at);
  }

  /// 移除指定曲目与音质的预热项（如预缓冲阶段确认直链已 403/404 失效时）。
  void remove(String hash, AudioQuality quality) {
    _entries.remove(_key(hash, quality));
  }

  /// 取用并移除一条预热地址；过期返回 null（同时丢弃该条）。
  PlayUrl? take(String hash, AudioQuality quality, {DateTime? now}) {
    final entry = _entries.remove(_key(hash, quality));
    if (entry == null) return null;
    final at = now ?? DateTime.now();
    if (at.difference(entry.at) > ttl) return null;
    return entry.url;
  }

  void clear() => _entries.clear();
}

class _WarmEntry {
  const _WarmEntry({required this.url, required this.at});

  final PlayUrl url;
  final DateTime at;
}
