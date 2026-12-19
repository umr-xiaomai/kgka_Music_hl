import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'cover_service.dart';

/// 带自定义请求头的网络图片加载器。
///
/// 为什么不能用 `Image.network(headers: ...)`：
/// Flutter 内部是 `request.headers.add('user-agent', ...)` 的**追加**语义，
/// 请求里会同时出现 `Dart/3.x (dart:io)` 和浏览器 UA 两个 `User-Agent`，
/// 网易云图片 CDN 对这种情况直接返回 403（实测：单浏览器 UA 200，
/// 双 UA 403，仅 Dart UA 403）。必须用 `set` 覆盖。
///
/// 另外网易云图片还有两个坑：
/// - 行内 URL 是 `http://`，iOS ATS 会拦，这里统一升级为 https
/// - 支持 `?param=WxH` 按尺寸取图，原图动辄 1.5~2MB
class NeteaseImageProvider extends ImageProvider<NeteaseImageProvider> {
  const NeteaseImageProvider(this.url, {this.scale = 1.0});

  final String url;
  final double scale;

  /// 网易云图片 CDN 只接受浏览器 UA。
  static const userAgent = CoverService.imageUserAgent;

  static final HttpClient _httpClient = HttpClient()
    ..autoUncompress = true
    ..maxConnectionsPerHost = 6
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 30);

  static const _requestTimeout = Duration(seconds: 15);

  @visibleForTesting
  static Duration? requestTimeoutOverride;

  @visibleForTesting
  static HttpClient? httpClientOverride;

  static HttpClient get _activeClient => httpClientOverride ?? _httpClient;
  static Duration get _effectiveTimeout =>
      requestTimeoutOverride ?? _requestTimeout;

  @override
  Future<NeteaseImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<NeteaseImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    NeteaseImageProvider key,
    ImageDecoderCallback decode,
  ) {
    if (kIsWeb) {
      // 浏览器自行管理 User-Agent 和 Referer。
      final image = NetworkImage(key.url, scale: key.scale);
      return image.loadImage(image, decode);
    }
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: key.scale,
      debugLabel: key.url,
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<ImageProvider>('Image provider', this),
      ],
    );
  }

  @visibleForTesting
  Future<Uint8List> fetchBytes(Uri resolved) async {
    final client = _activeClient;
    final timeout = _effectiveTimeout;
    final Future<HttpClientRequest> requestFuture = client.getUrl(resolved);
    final HttpClientRequest request;
    try {
      request = await requestFuture.timeout(timeout);
    } on TimeoutException {
      // getUrl 可能正排队等待 maxConnectionsPerHost 槽位；超时后必须把延迟
      // 返回的请求中止掉，否则该连接槽会永久悬空并最终导致同域名死锁。
      unawaited(
        requestFuture.then(
          (req) => req.abort(),
          onError: (_) {},
        ),
      );
      rethrow;
    }
    // 关键：用 set 覆盖，不能用 add，否则会出现两个 User-Agent
    CoverService.imageHeaders.forEach(request.headers.set);

    final Future<HttpClientResponse> responseFuture = request.close();
    final HttpClientResponse response;
    try {
      response = await responseFuture.timeout(timeout);
    } on TimeoutException {
      request.abort();
      // 若响应头恰好在 abort 竞态窗口到达，取消响应流以释放底层 socket 与连接槽。
      unawaited(
        responseFuture.then(
          (res) => res.listen((_) {}).cancel(),
          onError: (_) {},
        ),
      );
      rethrow;
    }
    if (response.statusCode != HttpStatus.ok) {
      await _drainResponse(response, timeout);
      throw NetworkImageLoadException(
        statusCode: response.statusCode,
        uri: resolved,
      );
    }

    final Uint8List bytes = await _readResponseBytes(response, timeout);
    if (bytes.isEmpty) {
      throw Exception('图片内容为空: $resolved');
    }
    return bytes;
  }

  static Future<Uint8List> _readResponseBytes(
    HttpClientResponse response,
    Duration timeout,
  ) {
    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    late StreamSubscription<List<int>> sub;
    var timedOut = false;
    final timer = Timer(timeout, () {
      if (completer.isCompleted || timedOut) return;
      timedOut = true;
      // 响应头已到达后 request.abort() 不会销毁连接；必须主动取消响应流订阅，
      // 触发 Dart HttpClient 关闭底层 socket 并释放 maxConnectionsPerHost 槽位。
      unawaited(
        sub
            .cancel()
            .catchError((_) {})
            .timeout(const Duration(seconds: 1), onTimeout: () {})
            .whenComplete(() {
              if (!completer.isCompleted) {
                completer.completeError(
                  TimeoutException('Image response body timed out', timeout),
                );
              }
            }),
      );
    });
    sub = response.listen(
      (chunk) {
        if (!timedOut) builder.add(chunk);
      },
      onDone: () {
        timer.cancel();
        if (!completer.isCompleted && !timedOut) {
          completer.complete(builder.takeBytes());
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        timer.cancel();
        if (!completer.isCompleted && !timedOut) {
          completer.completeError(error, stackTrace);
        }
      },
      cancelOnError: true,
    );
    return completer.future;
  }

  static Future<void> _drainResponse(
    HttpClientResponse response,
    Duration timeout,
  ) {
    final completer = Completer<void>();
    late StreamSubscription<List<int>> sub;
    var timedOut = false;
    final timer = Timer(timeout, () {
      if (completer.isCompleted || timedOut) return;
      timedOut = true;
      unawaited(
        sub
            .cancel()
            .catchError((_) {})
            .timeout(const Duration(seconds: 1), onTimeout: () {})
            .whenComplete(() {
              if (!completer.isCompleted) completer.complete();
            }),
      );
    });
    sub = response.listen(
      (_) {},
      onDone: () {
        timer.cancel();
        if (!completer.isCompleted && !timedOut) completer.complete();
      },
      onError: (_, _) {
        timer.cancel();
        if (!completer.isCompleted && !timedOut) completer.complete();
      },
      cancelOnError: true,
    );
    return completer.future;
  }

  Future<ui.Codec> _loadAsync(
    NeteaseImageProvider key,
    ImageDecoderCallback decode,
  ) async {
    try {
      final Uri resolved = Uri.base.resolve(key.url);
      final Uint8List bytes = await fetchBytes(resolved);
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (_) {
      // 避免把瞬态网络/超时错误永久留在 ImageCache 中。
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(key);
      });
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is NeteaseImageProvider && other.url == url && other.scale == scale;

  @override
  int get hashCode => Object.hash(url, scale);
}
