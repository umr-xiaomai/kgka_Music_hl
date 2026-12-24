import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/music_models.dart';

/// 网络故障允许有限重试，服务端拒绝请求时留给下次主动加载。
enum CoverFetchFailure { noCover, network, rejected }

class CoverFetchResult {
  const CoverFetchResult._(this.url, this.failure);

  final String? url;
  final CoverFetchFailure? failure;
}

/// 补取网易云详情中的原始封面地址。图片尺寸与请求头由渲染层按需选择。
class CoverService {
  CoverService({http.Client? client, Duration? retryBaseDelay})
    : _client = client ?? http.Client(),
      _retryBaseDelay = retryBaseDelay ?? defaultRetryBaseDelay;

  /// 全局单例：封面地址在内存里复用，列表滚动不会反复请求。
  static final CoverService instance = CoverService();

  final http.Client _client;

  static const _maxCacheEntries = 2000;
  final _cache = <String, String?>{};
  final _inflight = <String, Future<CoverFetchResult>>{};
  final _playbackRequests = <String, Future<String?>>{};

  void _writeCache(String key, String? value) {
    _cache.remove(key);
    _cache[key] = value;
    if (_cache.length > _maxCacheEntries) _cache.remove(_cache.keys.first);
  }

  static const _timeout = Duration(seconds: 10);

  /// 单次补取的最大尝试次数（含首次）。
  static const int maxAttempts = 5;

  /// 指数退避的默认基数：第 n 次失败后等待 `base * 2^(n-1)`。
  static const Duration defaultRetryBaseDelay = Duration(seconds: 1);

  /// 本实例实际使用的退避基数。测试可注入 0 以免真的等 15 秒。
  final Duration _retryBaseDelay;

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

  static String _songId(Song song) => (song.albumAudioId ?? song.id).trim();

  /// 普通列表保持单次请求。与播放器并发时复用同一个详情请求。
  Future<String?> resolve(Song song) => _resolve(song, retry: false);

  /// 前景、背景和迷你播放器取色共享整轮退避，最多请求五次。
  Future<String?> resolveForPlayback(Song song) => _resolve(song, retry: true);

  Future<String?> _resolve(Song song, {required bool retry}) async {
    final own = song.coverUrl;
    if (own != null && own.isNotEmpty) return own;
    if (song.source != SongSource.netease) return null;
    final id = _songId(song);
    if (id.isEmpty) return null;
    if (_cache.containsKey(id)) {
      final hit = _cache.remove(id);
      _cache[id] = hit;
      return hit;
    }
    final pending = _playbackRequests[id];
    if (pending != null) return pending;
    if (!retry) return (await _requestOnce(id)).url;
    return _playbackRequests[id] = _resolveWithRetry(id).whenComplete(() {
      _playbackRequests.remove(id);
    });
  }

  Future<CoverFetchResult> _requestOnce(String id) {
    return _inflight[id] ??= _requestNeteaseCover(id)
        .then((result) {
          if (result.url != null ||
              result.failure == CoverFetchFailure.noCover) {
            _writeCache(id, result.url);
          }
          return result;
        })
        .whenComplete(() {
          _inflight.remove(id);
        });
  }

  Future<String?> _resolveWithRetry(String id) async {
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(_retryBaseDelay * (1 << (attempt - 1)));
      }
      final result = await _requestOnce(id);
      if (result.failure != CoverFetchFailure.network) return result.url;
    }
    return null;
  }

  bool isKnownMissingCover(Song song) {
    if (song.coverUrl?.isNotEmpty == true) return false;
    if (song.source != SongSource.netease) return true;
    final id = _songId(song);
    return id.isEmpty || (_cache.containsKey(id) && _cache[id] == null);
  }

  String? resolveSync(Song song) {
    final own = song.coverUrl;
    if (own != null && own.isNotEmpty) return own;
    if (song.source != SongSource.netease) return null;
    return _cache[_songId(song)];
  }

  Future<CoverFetchResult> _requestNeteaseCover(String songId) async {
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
      // 限流、权限和请求参数错误等待下次主动加载。
      if (response.statusCode >= 400 &&
          response.statusCode < 500 &&
          response.statusCode != 408) {
        return const CoverFetchResult._(null, CoverFetchFailure.rejected);
      }
      if (response.statusCode != 200) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      // 响应体不是预期结构：服务端返回了别的东西，按网络问题处理。
      if (decoded is! Map) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      final code = decoded['code'];
      if (code != null && code.toString() != '200') {
        return const CoverFetchResult._(null, CoverFetchFailure.rejected);
      }
      final songs = decoded['songs'];
      // 缺少 songs 和明确返回空列表的处理不同。
      if (songs is! List) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      if (songs.isEmpty) {
        return const CoverFetchResult._(null, CoverFetchFailure.noCover);
      }
      final first = songs.first;
      if (first is! Map) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      final album = first['al'];
      if (album != null && album is! Map) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      if (album is! Map) {
        return const CoverFetchResult._(null, CoverFetchFailure.noCover);
      }
      final picUrl = album['picUrl'];
      if (picUrl != null && picUrl is! String) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      if (picUrl is String && picUrl.isNotEmpty) {
        return CoverFetchResult._(picUrl, null);
      }
      return const CoverFetchResult._(null, CoverFetchFailure.noCover);
    } catch (_) {
      // 超时、连接失败、JSON 解析异常：都是暂时性问题。
      return const CoverFetchResult._(null, CoverFetchFailure.network);
    }
  }
}
