import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/music_models.dart';

/// 封面获取服务：补取缺失的封面，并给网易云图片补上必要的请求头 / 尺寸。
///
/// 三件事：
/// 1. **缺封面时补取**：歌曲自身没有 `coverUrl` 时，按来源拉一次封面并缓存。
///    目前实现网易云：`/song/detail` → `songs[0].al.picUrl`。
/// 2. **请求头**：网易云图片 CDN 会把 `Dart/<版本> (dart:io)` 直接 403 掉
///    （实测：无 UA / 浏览器 UA 返回 200，`Dart/3.5 (dart:io)` 返回 403），
///    而 Flutter 的 `Image.network` 用的正是 dart:io 默认 UA，
///    所以网易云图片必须带上浏览器 UA。
/// 3. **尺寸**：网易云图片支持 `?param=宽y高`，原图动辄 1.5~2MB，
///    按显示尺寸取图能省一大截。酷狗靠 URL 里的 `{size}` 占位符，
///    由模型层的 [normalizeImageUrl] 处理。
///
/// 注意：`resolve()` 返回的是**原始地址**，尺寸拼接只发生在渲染层
/// （[sized]），避免同一张图被拼两次 `?param=` 变成非法 URL。
class CoverService {
  CoverService({http.Client? client}) : _client = client ?? http.Client();

  /// 全局单例：封面地址在内存里复用，列表滚动不会反复请求。
  static final CoverService instance = CoverService();

  final http.Client _client;

  static const _maxCacheEntries = 2000;

  /// songId → 补取到的封面地址（null 表示服务端明确返回无封面，LRU 上限防无限增长）。
  final LinkedHashMap<String, String?> _cache = LinkedHashMap();
  final _inflight = <String, Future<({String? url, bool cacheable})>>{};

  void _writeCache(String key, String? value) {
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  static const _timeout = Duration(seconds: 10);

  /// 网易云接口请求用的浏览器 UA。
  ///
  /// 原生端展示和下载共用请求头。两处必须覆盖默认 UA，避免重复 UA 导致 403。
  static const imageUserAgent =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

  /// 是否为网易云图片 CDN 的地址。
  static bool isNeteaseImage(String? url) {
    if (url == null || !url.contains('music.126.net')) return false;
    final host = Uri.tryParse(url)?.host;
    return host == 'music.126.net' || host?.endsWith('.music.126.net') == true;
  }

  static const imageHeaders = {
    'User-Agent': imageUserAgent,
    'Referer': 'https://music.163.com/',
    'Accept': 'image/*,*/*;q=0.8',
  };

  /// http.IOClient 使用 headers.set，覆盖 Dart 默认 UA。保留原图参数。
  Future<Uint8List?> downloadCover(String url) async {
    try {
      final uri = Uri.parse(url);
      final netease = isNeteaseImage(url);
      final response = await _client
          .get(
            netease && uri.scheme == 'http'
                ? uri.replace(scheme: 'https')
                : uri,
            headers: netease ? imageHeaders : null,
          )
          .timeout(const Duration(seconds: 4));
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        return response.bodyBytes;
      }
    } catch (_) {
      // 封面获取失败不阻止写入音频和歌词。
    }
    return null;
  }

  /// 把图片地址改写成适合当前显示尺寸的版本。
  ///
  /// [size] 是控件边长（逻辑像素，`double.infinity` 表示铺满容器），
  /// 内部按 2 倍取图并限制在 120~1024 像素之间。
  /// 网易云顺带把 `http://` 升级成 `https://`（iOS ATS 会拦 http）；
  /// 非网易云（酷狗 / 本地）原样返回。已带 `?param=` 的会先剥掉再拼，
  /// 保证重复调用是幂等的。
  static String? sized(String? url, double size) {
    if (url == null || url.isEmpty) return null;
    if (!isNeteaseImage(url)) return url;

    final normalized = url.startsWith('http://')
        ? 'https://${url.substring(7)}'
        : url;
    final pixels = ((size.isFinite && size > 0 ? size * 2 : 1024).round())
        .clamp(120, 1024);
    final base = normalized.split('?').first;
    return '$base?param=${pixels.toInt()}y${pixels.toInt()}';
  }

  /// 解析某首歌应显示的封面地址（缺封面时会发起补取）。
  ///
  /// 返回的是**原始地址**（未拼尺寸），尺寸交给渲染层。
  Future<String?> resolve(Song song) async {
    final own = song.coverUrl;
    if (own != null && own.isNotEmpty) return own;
    if (song.source != SongSource.netease) return own;

    final songId = (song.albumAudioId ?? song.id).trim();
    if (songId.isEmpty) return null;

    // 命中缓存就直接返回，包含服务端明确返回无封面的负缓存。
    if (_cache.containsKey(songId)) {
      final hit = _cache.remove(songId);
      _cache[songId] = hit;
      return hit;
    }

    final future = _inflight[songId] ??= _fetchNeteaseCover(songId)
        .whenComplete(() {
          // remove 返回本次 Future。不能将它返回给 whenComplete，否则会等待自身。
          _inflight.remove(songId);
        });
    final fetched = await future;
    if (fetched.cacheable) {
      _writeCache(songId, fetched.url);
    }
    return fetched.url;
  }

  /// 同步解析：只有"自带封面"或"已经补取过"时才有值。
  ///
  /// 列表里先用它渲染，避免出现一帧占位再跳成封面。
  String? resolveSync(Song song) {
    final own = song.coverUrl;
    if (own != null && own.isNotEmpty) return own;
    if (song.source != SongSource.netease) return null;
    final songId = (song.albumAudioId ?? song.id).trim();
    return _cache[songId];
  }

  Future<({String? url, bool cacheable})> _fetchNeteaseCover(
    String songId,
  ) async {
    try {
      final uri = AppConfig.neteaseApi.replace(
        path: '/song/detail',
        queryParameters: {'ids': songId},
      );
      final response = await _client
          .get(
            uri,
            headers: {
              'User-Agent': imageUserAgent,
              'Accept': 'application/json',
            },
          )
          .timeout(_timeout);
      if (response.statusCode != 200) return (url: null, cacheable: false);
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      if (decoded is! Map) return (url: null, cacheable: false);
      final code = decoded['code'];
      if (code is num && code != 200) return (url: null, cacheable: false);
      final songs = decoded['songs'];
      if (songs is! List || songs.isEmpty) return (url: null, cacheable: true);
      final first = songs.first;
      if (first is! Map) return (url: null, cacheable: true);
      final album = first['al'];
      if (album is! Map) return (url: null, cacheable: true);
      final picUrl = album['picUrl'];
      if (picUrl is String && picUrl.isNotEmpty) {
        return (url: picUrl, cacheable: true);
      }
      return (url: null, cacheable: true);
    } catch (_) {
      // 网络波动或超时不写入永久负缓存，避免整次会话缺失封面。
      return (url: null, cacheable: false);
    }
  }
}
