import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/music_models.dart';

/// 补取失败的原因。
///
/// 区分这两者是重试策略的前提：网络问题值得重试，歌曲没封面重试多少次都一样。
enum CoverFetchFailure {
  /// 接口正常响应，但这首歌确实没有封面。确定性结论，不再重试。
  noCover,

  /// 超时、连接失败、非 200 或响应体解析失败。暂时性问题，可重试。
  network,
}

/// 一次补取的结果：地址与失败原因（成功时 [failure] 为 null）。
class CoverFetchResult {
  const CoverFetchResult._(this.url, this.failure);

  /// 拿到的封面地址；失败时为 null。
  final String? url;

  /// 失败原因；成功时为 null。
  final CoverFetchFailure? failure;
}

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
/// ## 失败分类与重试
///
/// 补取的结果分三类，语义完全不同，调用方需要区别对待：
/// - **有封面**：返回地址。
/// - **歌曲本身没有封面**（[CoverFetchFailure.noCover]）：接口正常响应，但该歌曲
///   确实没有封面。这是确定性结论，**写负缓存、绝不重试**。
/// - **网络问题**（[CoverFetchFailure.network]）：超时、连接失败、非 200、
///   响应体解析不了。这是暂时性问题，**不写负缓存**，按指数退避重试。
///
/// 早期实现把两者混为一谈（都返回 `null` 并写负缓存），导致网络抖动一次后
/// 该歌曲的封面**永久**显示不出来。播放页的切歌过渡需要区分这两者：
/// 网络问题要跟着重试节奏等，歌曲没封面则直接放弃。
///
/// 注意：`resolve()` 返回的是**原始地址**，尺寸拼接只发生在渲染层
/// （[sized]），避免同一张图被拼两次 `?param=` 变成非法 URL。
class CoverService {
  CoverService({http.Client? client, Duration? retryBaseDelay})
    : _client = client ?? http.Client(),
      _retryBaseDelay = retryBaseDelay ?? defaultRetryBaseDelay;

  /// 全局单例：封面地址在内存里复用，列表滚动不会反复请求。
  static final CoverService instance = CoverService();

  final http.Client _client;

  /// songId → 补取到的封面地址。
  ///
  /// 只缓存**确定性结论**：有封面，或「歌曲本身没有封面」。
  /// 网络失败不写进来，否则一次抖动会让该歌曲永久没有封面。
  final _cache = <String, String?>{};
  final _inflight = <String, Future<CoverFetchResult>>{};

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

  /// 解析某首歌应显示的封面地址（缺封面时会发起补取）。
  ///
  /// 返回的是**原始地址**（未拼尺寸），尺寸交给渲染层。
  ///
  /// 网络失败会按指数退避重试最多 [maxAttempts] 次；全部失败后返回 `null`
  /// 但**不写负缓存**，因此下次调用仍会重新尝试。
  Future<String?> resolve(Song song) async {
    final own = song.coverUrl;
    if (own != null && own.isNotEmpty) return own;
    if (song.source != SongSource.netease) return own;

    final songId = (song.albumAudioId ?? song.id).trim();
    if (songId.isEmpty) return null;

    // 命中缓存就直接返回，包含"歌曲没封面"的负缓存（value 为 null）：
    // 用 containsKey 而不是 null 判断，否则失败过的歌曲每次都会重新请求。
    if (_cache.containsKey(songId)) return _cache[songId];

    // 同一 songId 的并发调用共用一个请求；首个调用方负责在结束后清理。
    final existing = _inflight[songId];
    if (existing != null) {
      final shared = await existing;
      return shared.url;
    }
    final future = _fetchNeteaseCover(songId);
    _inflight[songId] = future;
    final result = await future;
    _inflight.remove(songId);
    // 只有确定性结论才写缓存：网络失败下次还要再试。
    if (result.failure != CoverFetchFailure.network) {
      _cache[songId] = result.url;
    }
    return result.url;
  }

  /// 这首歌是否「确定没有封面」。
  ///
  /// 切歌过渡用它决定要不要继续等：歌曲没封面是确定性结论，等下去没有意义；
  /// 网络问题则值得继续重试。
  bool isKnownMissingCover(Song song) {
    if (song.coverUrl != null && song.coverUrl!.isNotEmpty) return false;
    if (song.source != SongSource.netease) return true;
    final songId = (song.albumAudioId ?? song.id).trim();
    if (songId.isEmpty) return true;
    return _cache.containsKey(songId) && _cache[songId] == null;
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

  /// 补取一次网易云封面，按失败原因决定是否重试。
  ///
  /// 接口地址走 [AppConfig.neteaseApi]（与上游一致，支持自定义 API 地址）。
  Future<CoverFetchResult> _fetchNeteaseCover(String songId) async {
    CoverFetchResult? last;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      last = await _requestNeteaseCover(songId);
      // 有封面，或确认这首歌就是没有封面：都是终态，不用再试。
      if (last.failure != CoverFetchFailure.network) return last;
      if (attempt == maxAttempts) break;
      // 指数退避：1s、2s、4s、8s。
      await Future<void>.delayed(
        _retryBaseDelay * (1 << (attempt - 1)),
      );
    }
    return last ?? const CoverFetchResult._(null, CoverFetchFailure.network);
  }

  /// 发一次请求并解析，不含重试。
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
      // 非 200 属于服务端状态问题，不是「歌曲没封面」，可以重试。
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
      final songs = decoded['songs'];
      // 接口正常响应但 songs 为空：这首歌确实没有封面详情，确定性结论。
      if (songs is! List || songs.isEmpty) {
        return const CoverFetchResult._(null, CoverFetchFailure.noCover);
      }
      final first = songs.first;
      if (first is! Map) {
        return const CoverFetchResult._(null, CoverFetchFailure.network);
      }
      final album = first['al'];
      if (album is! Map) {
        return const CoverFetchResult._(null, CoverFetchFailure.noCover);
      }
      final picUrl = album['picUrl'];
      // 有 picUrl 就是有封面；没有则确认是歌曲本身缺封面。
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
