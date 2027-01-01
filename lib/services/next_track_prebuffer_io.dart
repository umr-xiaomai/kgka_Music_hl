import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/music_models.dart';
import 'next_track_prebuffer_types.dart';
import 'playback_capture.dart';
import 'quality_policy.dart';

/// 轻量级下一首音频首段预缓冲 + 本地回环 Range 续传代理。
///
/// 核心原则：
/// 1. 同一时间最多保留 1 个待消费预缓冲任务（[_prepared]）与 1 个在播会话（[_active]），
///    单曲前缀 128 KiB ~ 1 MiB，顺播副本另有受背压限制的少量在途块。
/// 2. 预缓冲仅通过 HTTP `Range: bytes=0-(N-1)` 拉取首段字节；若服务器忽略 Range 返回
///    大文件 200，立即在响应头阶段强关底层 socket（0 字节正文浪费）并回退原播放链路。
/// 3. 正式切歌认领后，通过仅监听 `127.0.0.1` 且带随机令牌的本地代理提供服务：
///    已缓冲前缀直接从内存零拷贝送出，后续字节从精确偏移 `bytes=bufferedLen-` 向上游
///    无缝续传，确保真实复用且不从第 0 字节重复下载。
/// 4. 任何失效事件（切歌、改队列、换音质、超时、销毁等）均通过 `StreamSubscription.cancel()`
///    与 `HttpClient.close(force: true)` 真正中止底层 TCP 连接并释放内存。
class NextTrackPrebuffer {
  NextTrackPrebuffer({
    bool? enabledOverride,
    this.connectTimeout = const Duration(seconds: 6),
    this.stallTimeout = const Duration(seconds: 5),
    this.totalTimeout = const Duration(seconds: 12),
    DateTime Function()? clock,
    HttpClient Function()? httpClientFactory,
  }) : _enabledOverride = enabledOverride,
       _clock = clock ?? DateTime.now,
       _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _sessionToken = _generateSessionToken();

  static const int _minStandaloneUsableBytes = 16 * 1024;
  static const int _flushIntervalBytes = 64 * 1024;
  static const Set<String> _allowedExtensions = {
    'mp3',
    'flac',
    'm4a',
    'aac',
    'ogg',
    'wav',
    'opus',
    'mp4',
  };
  static final _strongTag = RegExp(r'^"[!#-~]*"$');
  static final RegExp _contentRangePattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+)$',
    caseSensitive: false,
  );
  static final RegExp _clientRangePattern = RegExp(
    r'^bytes=(\d*)-(\d*)$',
    caseSensitive: false,
  );

  final bool? _enabledOverride;
  final Duration connectTimeout;
  final Duration stallTimeout;
  final Duration totalTimeout;
  final DateTime Function() _clock;
  final HttpClient Function() _httpClientFactory;
  final String _sessionToken;

  HttpServer? _server;
  Future<HttpServer>? _serverStarting;
  int _nextSessionId = 0;
  bool _disposed = false;

  _PrebufferEntry? _prepared;
  _PrebufferEntry? _active;

  int _attempts = 0;
  int _readyCount = 0;
  int _hits = 0;
  int _inFlightHits = 0;
  int _cancellations = 0;
  int _timeouts = 0;
  int _nonRangeSkips = 0;
  int _failures = 0;
  int _totalBytesPrebuffered = 0;
  int _totalBytesServedFromBuffer = 0;
  int _totalBytesProxiedUpstream = 0;
  int _openUpstreamRequests = 0;

  bool get isSupported =>
      !_disposed && (_enabledOverride ?? _defaultPlatformSupported);

  /// 首期默认仅在 Android（ExoPlayer）启用。
  ///
  /// 实测 macOS（AVPlayer + `preferPreciseDurationAndTiming: true`）在访问
  /// 本地回环 HTTP URL 时会触发并发重叠多 Range 帧扫描，反而导致 ready 耗时
  /// 劣化并产生额外重复流量，因此保持 macOS 及其他平台走原有直连播放链路。
  static bool get _defaultPlatformSupported => Platform.isAndroid;

  bool get hasPrepared {
    final entry = _prepared;
    return entry != null &&
        !entry.cancelled &&
        !entry.failed &&
        !entry.isExpired(_clock());
  }

  bool get isPreparing {
    final entry = _prepared;
    return entry != null &&
        !entry.cancelled &&
        !entry.failed &&
        !entry.prefixDone;
  }

  NextTrackPrebufferStats get stats => NextTrackPrebufferStats(
    attempts: _attempts,
    readyCount: _readyCount,
    hits: _hits,
    inFlightHits: _inFlightHits,
    cancellations: _cancellations,
    timeouts: _timeouts,
    nonRangeSkips: _nonRangeSkips,
    failures: _failures,
    totalBytesPrebuffered: _totalBytesPrebuffered,
    totalBytesServedFromBuffer: _totalBytesServedFromBuffer,
    totalBytesProxiedUpstream: _totalBytesProxiedUpstream,
    activeBufferedBytes: _active?.bufferedLength ?? 0,
    preparedBufferedBytes: _prepared?.bufferedLength ?? 0,
    openUpstreamRequests: _openUpstreamRequests,
    isServerRunning: _server != null,
  );

  bool matchesPreparedTrack(String trackKey) {
    final entry = _prepared;
    return entry != null &&
        !entry.cancelled &&
        !entry.failed &&
        !entry.isExpired(_clock()) &&
        entry.target.trackKey == trackKey;
  }

  bool hasPreparedForIdentity(String identityKey) {
    final entry = _prepared;
    return entry != null &&
        !entry.cancelled &&
        !entry.failed &&
        !entry.isExpired(_clock()) &&
        entry.target.identityKey == identityKey;
  }

  /// 启动或保持针对 [target] 的首段预缓冲任务。
  ///
  /// 同一签名已有未过期且正常进行/已就绪的任务时直接复用；
  /// 目标变更时立即强关旧任务连接并释放其内存。
  void start(
    NextTrackPrebufferTarget target, {
    required QualityNetworkKind network,
    void Function(NextTrackPrebufferTarget target)? onUrlInvalidated,
  }) {
    if (!isSupported) return;
    final now = _clock();
    if (!target.expiresAt.isAfter(now)) return;

    final uri = Uri.tryParse(target.playUrl.url);
    if (uri == null || !_isSupportedUri(uri)) return;

    final targetBytes = computePrebufferTargetBytes(
      quality: target.effectiveQuality,
      network: network,
      actualBitrate: target.playUrl.actualBr,
    );
    if (targetBytes <= 0) return;

    final existing = _prepared;
    if (existing != null &&
        !existing.cancelled &&
        !existing.failed &&
        !existing.isExpired(now) &&
        existing.target.identityKey == target.identityKey) {
      return;
    }

    if (existing != null) {
      _cancelPreparedEntry(existing, countCancellation: true);
    }

    final extension = _resolveExtension(
      uri,
      target.playUrl,
      target.effectiveQuality,
    );
    final entry = _PrebufferEntry(
      sessionId: ++_nextSessionId,
      target: target,
      originalUri: uri,
      extension: extension,
      targetBytes: targetBytes,
    );
    _prepared = entry;
    _attempts++;

    unawaited(_runPrefixFetch(entry, onUrlInvalidated: onUrlInvalidated));
  }

  /// 正式切歌时尝试认领与当前选曲、音质完全一致的预缓冲结果。
  ///
  /// - 若首段已就绪，或首段响应头已返回（正在流式到达），立即提升为在播代理会话；
  /// - 若响应头尚未返回或任意条件不匹配，立即取消旧任务并返回 null，不阻塞原播放链路。
  Future<NextTrackPrebufferClaim?> claim({
    required String trackKey,
    required AudioQuality requestedQuality,
    required AudioQuality plannedQuality,
    required AudioQuality effectiveQuality,
    required bool smartQualityEnabled,
  }) async {
    if (!isSupported) return null;
    final entry = _prepared;
    if (entry == null) return null;

    final now = _clock();
    final matched =
        !entry.cancelled &&
        !entry.failed &&
        !entry.isExpired(now) &&
        entry.target.matchesCriteria(
          trackKey: trackKey,
          requestedQuality: requestedQuality,
          plannedQuality: plannedQuality,
          effectiveQuality: effectiveQuality,
          smartQualityEnabled: smartQualityEnabled,
        );

    if (!matched || !entry.headersReady || entry.totalLength == null) {
      _cancelPreparedEntry(entry, countCancellation: !entry.prefixDone);
      return null;
    }

    // 认领前先确保本地回环代理已就绪；若极端情况下无法绑定端口则回退直连。
    final HttpServer server;
    try {
      server = await _ensureServer();
    } catch (error) {
      debugPrint('[KA Music][prebuffer] loopback bind failed: $error');
      _cancelPreparedEntry(entry, countCancellation: !entry.prefixDone);
      return null;
    }

    if (_disposed ||
        !identical(_prepared, entry) ||
        entry.cancelled ||
        entry.failed ||
        entry.isExpired(_clock())) {
      if (identical(_prepared, entry)) {
        _cancelPreparedEntry(entry, countCancellation: !entry.prefixDone);
      }
      return null;
    }

    _prepared = null;
    entry.claimed = true;

    // 释放上一首的在播代理资源，保证同一时刻最多 1 个在播会话。
    final oldActive = _active;
    _active = entry;
    if (oldActive != null && !identical(oldActive, entry)) {
      _releaseEntry(oldActive);
    }

    _hits++;
    final wasInFlight = !entry.prefixDone;
    if (wasInFlight) {
      _inFlightHits++;
    }

    final proxyUrl =
        'http://127.0.0.1:${server.port}/pb/$_sessionToken/${entry.sessionId}.${entry.extension}';
    debugPrint(
      '[KA Music][prebuffer] claim track=${entry.target.trackKey} '
      'buffered=${entry.bufferedLength}/${entry.totalLength} '
      'inFlight=$wasInFlight',
    );
    return NextTrackPrebufferClaim(
      sessionId: entry.sessionId,
      proxyUrl: proxyUrl,
      playUrl: entry.target.playUrl,
      quality: entry.target.effectiveQuality,
      prebufferedBytes: entry.bufferedLength,
      wasInFlight: wasInFlight,
    );
  }

  /// 分段合并必须能用强 ETag 确认前缀与续传属于同一版本。
  PlaybackCapture? capturePlayback(
    int sessionId,
    PlaybackCapture? Function(int length) create,
  ) {
    final entry = _active;
    if (entry == null ||
        entry.sessionId != sessionId ||
        entry.released ||
        entry.capture != null ||
        !entry.cacheablePrefix ||
        (!entry.completeInMemory && !_strongTag.hasMatch(entry.etag ?? ''))) {
      return null;
    }
    return entry.capture = create(entry.totalLength!);
  }

  /// 立即取消待消费的预缓冲任务并关闭底层连接、释放内存。
  void cancelPrepared() {
    final entry = _prepared;
    if (entry == null) return;
    _cancelPreparedEntry(entry, countCancellation: !entry.prefixDone);
  }

  /// 释放当前在播代理会话（例如切换到直链/本地文件、播放器停止或代理加载失败回退时）。
  void releaseActive({int? onlySessionId}) {
    final entry = _active;
    if (entry == null) return;
    if (onlySessionId != null && entry.sessionId != onlySessionId) return;
    _active = null;
    _releaseEntry(entry);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final prepared = _prepared;
    _prepared = null;
    if (prepared != null) {
      _releaseEntry(prepared);
    }
    final active = _active;
    _active = null;
    if (active != null) {
      _releaseEntry(active);
    }
    final server = _server;
    _server = null;
    _serverStarting = null;
    if (server != null) {
      await server.close(force: true);
    }
  }

  Future<void> _runPrefixFetch(
    _PrebufferEntry entry, {
    void Function(NextTrackPrebufferTarget target)? onUrlInvalidated,
  }) async {
    final client = _httpClientFactory()
      ..connectionTimeout = connectTimeout
      ..autoUncompress = false;
    entry.prefixClient = client;

    void onTimeout() {
      if (entry.cancelled || entry.prefixDone || _disposed) return;
      _timeouts++;
      debugPrint(
        '[KA Music][prebuffer] timeout track=${entry.target.trackKey} '
        'buffered=${entry.bufferedLength}',
      );
      if (entry.claimed && entry.headersReady) {
        // 已被正式播放提升时，截断前缀在已收字节处，由代理无缝发起 Range 续传。
        _finishPrefixTruncated(entry);
      } else {
        _failAndDiscardPrepared(entry);
      }
    }

    entry.connectTimer = Timer(connectTimeout, onTimeout);
    entry.totalTimer = Timer(totalTimeout, onTimeout);

    try {
      final request = await client.getUrl(entry.originalUri);
      if (entry.cancelled || _disposed) {
        _closePrefixResources(entry, forceClient: true);
        return;
      }
      request.followRedirects = true;
      request.maxRedirects = 5;
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=0-${entry.targetBytes - 1}',
      );
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

      final response = await request.close();
      entry.connectTimer?.cancel();
      entry.connectTimer = null;

      if (entry.cancelled || _disposed) {
        _closePrefixResources(entry, forceClient: true);
        return;
      }

      var resolvedUri = entry.originalUri;
      for (final redirect in response.redirects) {
        resolvedUri = resolvedUri.resolveUri(redirect.location);
      }
      entry.finalUri = resolvedUri;

      final status = response.statusCode;
      if (status == HttpStatus.unauthorized ||
          status == HttpStatus.forbidden ||
          status == HttpStatus.notFound ||
          status == HttpStatus.gone) {
        _failures++;
        _failAndDiscardPrepared(entry);
        onUrlInvalidated?.call(entry.target);
        return;
      }

      final contentEncoding = response.headers
          .value(HttpHeaders.contentEncodingHeader)
          ?.trim()
          .toLowerCase();
      if (contentEncoding != null &&
          contentEncoding.isNotEmpty &&
          contentEncoding != 'identity') {
        _failures++;
        _failAndDiscardPrepared(entry);
        return;
      }

      final mimeType =
          response.headers.contentType?.mimeType ??
          _defaultMimeType(entry.extension);
      final etag = response.headers.value(HttpHeaders.etagHeader);
      final lastModified = response.headers.value(
        HttpHeaders.lastModifiedHeader,
      );

      if (status == HttpStatus.partialContent) {
        final contentRangeRaw = response.headers.value(
          HttpHeaders.contentRangeHeader,
        );
        final parsed = contentRangeRaw == null
            ? null
            : _parseContentRange(contentRangeRaw);
        if (parsed == null || parsed.start != 0 || parsed.total <= 0) {
          _failures++;
          _failAndDiscardPrepared(entry);
          return;
        }
        entry.cacheablePrefix =
            response.contentLength == parsed.end + 1 &&
            parsed.end < parsed.total &&
            !mimeType.startsWith('text/') &&
            mimeType != 'application/json';
        entry.totalLength = parsed.total;
        entry.expectedPrefixEnd = math.min(parsed.end + 1, entry.targetBytes);
        entry.completeInMemory =
            parsed.end + 1 >= parsed.total && parsed.total <= entry.targetBytes;
        entry.contentType = mimeType;
        entry.etag = etag;
        entry.lastModified = lastModified;
        entry.headersReady = true;
      } else if (status == HttpStatus.ok) {
        final contentLength = response.contentLength;
        if (contentLength > 0 && contentLength <= entry.targetBytes) {
          // 整首小于预算：允许直接完整装入内存，无需二次请求。
          entry.cacheablePrefix =
              !mimeType.startsWith('text/') && mimeType != 'application/json';
          entry.totalLength = contentLength;
          entry.expectedPrefixEnd = contentLength;
          entry.completeInMemory = true;
          entry.contentType = mimeType;
          entry.etag = etag;
          entry.lastModified = lastModified;
          entry.headersReady = true;
        } else {
          // 服务器忽略 Range 返回全量/未知长度 200：响应头阶段立即断开，0 正文浪费。
          _nonRangeSkips++;
          debugPrint(
            '[KA Music][prebuffer] skip non-range 200 (len=$contentLength) '
            'track=${entry.target.trackKey}',
          );
          _failAndDiscardPrepared(entry);
          return;
        }
      } else {
        _failures++;
        _failAndDiscardPrepared(entry);
        return;
      }

      final streamDone = Completer<void>();
      void resetStallTimer() {
        entry.stallTimer?.cancel();
        entry.stallTimer = Timer(stallTimeout, onTimeout);
      }

      resetStallTimer();
      entry.prefixSub = response.listen(
        (rawChunk) {
          if (entry.cancelled || entry.prefixDone || _disposed) {
            if (!streamDone.isCompleted) streamDone.complete();
            return;
          }
          if (rawChunk.isEmpty) return;
          resetStallTimer();

          final remaining = entry.expectedPrefixEnd - entry.bufferedLength;
          if (remaining <= 0) {
            _completePrefixNormally(entry, forceClose: true);
            if (!streamDone.isCompleted) streamDone.complete();
            return;
          }

          final Uint8List data;
          if (rawChunk.length <= remaining) {
            data = rawChunk is Uint8List
                ? rawChunk
                : Uint8List.fromList(rawChunk);
          } else {
            data = rawChunk is Uint8List
                ? Uint8List.fromList(
                    Uint8List.sublistView(rawChunk, 0, remaining),
                  )
                : Uint8List.fromList(rawChunk.sublist(0, remaining));
          }
          entry.appendChunk(data);
          entry.notifyWaiters();

          if (entry.bufferedLength >= entry.expectedPrefixEnd) {
            final truncated = rawChunk.length > remaining;
            _completePrefixNormally(entry, forceClose: truncated);
            if (!streamDone.isCompleted) streamDone.complete();
          }
        },
        onError: (Object error, StackTrace _) {
          if (!streamDone.isCompleted) streamDone.complete();
          if (entry.cancelled || entry.prefixDone || _disposed) return;
          if (entry.claimed && entry.headersReady) {
            _finishPrefixTruncated(entry);
          } else {
            _failures++;
            _failAndDiscardPrepared(entry);
          }
        },
        onDone: () {
          if (!streamDone.isCompleted) streamDone.complete();
          if (entry.cancelled || entry.prefixDone || _disposed) return;
          final total = entry.totalLength;
          if (entry.bufferedLength > 0 &&
              (entry.claimed ||
                  (total != null && entry.bufferedLength >= total) ||
                  entry.bufferedLength >= _minStandaloneUsableBytes)) {
            _completePrefixNormally(entry, forceClose: false);
          } else if (entry.claimed && entry.headersReady) {
            _finishPrefixTruncated(entry);
          } else {
            _failures++;
            _failAndDiscardPrepared(entry);
          }
        },
        cancelOnError: true,
      );

      await streamDone.future;
    } catch (error) {
      if (entry.cancelled || entry.prefixDone || _disposed) return;
      if (entry.claimed && entry.headersReady) {
        _finishPrefixTruncated(entry);
      } else {
        _failures++;
        debugPrint(
          '[KA Music][prebuffer] fetch failed track=${entry.target.trackKey}: '
          '$error',
        );
        _failAndDiscardPrepared(entry);
      }
    }
  }

  void _completePrefixNormally(
    _PrebufferEntry entry, {
    required bool forceClose,
  }) {
    if (entry.prefixDone) return;
    entry.prefixDone = true;
    entry.ready = true;
    if (entry.totalLength != null &&
        entry.bufferedLength >= entry.totalLength!) {
      entry.completeInMemory = true;
    }
    _readyCount++;
    _totalBytesPrebuffered += entry.bufferedLength;
    _closePrefixResources(entry, forceClient: forceClose);
    entry.notifyWaiters();
    debugPrint(
      '[KA Music][prebuffer] ready track=${entry.target.trackKey} '
      'bytes=${entry.bufferedLength}/${entry.totalLength}',
    );
  }

  void _finishPrefixTruncated(_PrebufferEntry entry) {
    if (entry.prefixDone) return;
    entry.prefixDone = true;
    if (entry.bufferedLength > 0) {
      _totalBytesPrebuffered += entry.bufferedLength;
    }
    _closePrefixResources(entry, forceClient: true);
    entry.notifyWaiters();
  }

  void _failAndDiscardPrepared(_PrebufferEntry entry) {
    entry.failed = true;
    entry.prefixDone = true;
    if (identical(_prepared, entry)) {
      _prepared = null;
    }
    _closePrefixResources(entry, forceClient: true);
    if (!entry.claimed) {
      entry.clearBuffer();
    }
    entry.notifyWaiters();
  }

  void _cancelPreparedEntry(
    _PrebufferEntry entry, {
    required bool countCancellation,
  }) {
    if (identical(_prepared, entry)) {
      _prepared = null;
    }
    if (countCancellation && !entry.cancelled && !entry.failed) {
      _cancellations++;
    }
    _releaseEntry(entry);
  }

  void _releaseEntry(_PrebufferEntry entry) {
    entry.cancelled = true;
    entry.released = true;
    entry.prefixDone = true;
    entry.markReleased();
    unawaited(entry.capture?.discard());
    _closePrefixResources(entry, forceClient: true);
    final upstreams = List<HttpClient>.of(entry.activeUpstreamClients);
    entry.activeUpstreamClients.clear();
    for (final client in upstreams) {
      try {
        client.close(force: true);
      } catch (_) {}
    }
    entry.clearBuffer();
    entry.notifyWaiters();
  }

  void _closePrefixResources(
    _PrebufferEntry entry, {
    required bool forceClient,
  }) {
    entry.connectTimer?.cancel();
    entry.connectTimer = null;
    entry.stallTimer?.cancel();
    entry.stallTimer = null;
    entry.totalTimer?.cancel();
    entry.totalTimer = null;

    final sub = entry.prefixSub;
    entry.prefixSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }

    final client = entry.prefixClient;
    entry.prefixClient = null;
    if (client != null) {
      try {
        client.close(force: forceClient);
      } catch (_) {}
    }
  }

  Future<HttpServer> _ensureServer() async {
    final existing = _server;
    if (existing != null) return existing;
    final starting = _serverStarting;
    if (starting != null) return starting;

    final future = HttpServer.bind(InternetAddress.loopbackIPv4, 0).then((
      server,
    ) {
      if (_disposed) {
        unawaited(server.close(force: true));
        throw StateError('NextTrackPrebuffer disposed');
      }
      server.autoCompress = false;
      _server = server;
      _serverStarting = null;
      server.listen(
        (request) => unawaited(_handleRequest(request)),
        onError: (_) {},
      );
      return server;
    });
    _serverStarting = future;
    try {
      return await future;
    } catch (_) {
      if (identical(_serverStarting, future)) {
        _serverStarting = null;
      }
      rethrow;
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    PlaybackCapture? capture;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final segments = request.uri.pathSegments;
      if (segments.length != 3 ||
          segments[0] != 'pb' ||
          segments[1] != _sessionToken) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final filePart = segments[2];
      final dot = filePart.indexOf('.');
      final sessionId = int.tryParse(
        dot > 0 ? filePart.substring(0, dot) : filePart,
      );
      final entry = _active;
      if (sessionId == null ||
          entry == null ||
          entry.sessionId != sessionId ||
          entry.released ||
          entry.totalLength == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final total = entry.totalLength!;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      int start = 0;
      int end = total - 1;
      var isPartial = false;

      if (rangeHeader != null && rangeHeader.trim().isNotEmpty) {
        final parsed = _parseClientRange(rangeHeader.trim(), total);
        if (parsed == _ClientRangeResult.unsatisfiable) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */$total',
          );
          await response.close();
          return;
        }
        if (parsed != null) {
          start = parsed.start;
          end = parsed.end;
          isPartial = true;
        }
      }

      final contentLength = end - start + 1;
      response.bufferOutput = false;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, entry.contentType);
      if (entry.etag != null && entry.etag!.isNotEmpty) {
        response.headers.set(HttpHeaders.etagHeader, entry.etag!);
      }
      response.headers.contentLength = contentLength;
      if (isPartial) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$total',
        );
      } else {
        response.statusCode = HttpStatus.ok;
      }

      if (request.method == 'HEAD') {
        await response.close();
        return;
      }

      var clientClosed = false;
      HttpClient? currentUpstream;
      unawaited(
        response.done.then(
          (_) {
            clientClosed = true;
            entry.notifyWaiters();
            try {
              currentUpstream?.close(force: true);
            } catch (_) {}
          },
          onError: (_) {
            clientClosed = true;
            entry.notifyWaiters();
            try {
              currentUpstream?.close(force: true);
            } catch (_) {}
          },
        ),
      );

      final candidate = entry.capture;
      if (start == 0 &&
          end == total - 1 &&
          candidate != null &&
          candidate.start()) {
        capture = candidate;
      }
      var cursor = start;
      var servedAnyPrefix = false;

      // 阶段 A：优先从已预缓冲（或正在流式写入）的内存前缀零拷贝送出。
      while (!clientClosed && !entry.released && cursor <= end) {
        final available = entry.bufferedLength;
        if (cursor < available) {
          final sliceEnd = math.min(available, end + 1);
          final written = entry.writeSliceTo(
            response,
            cursor,
            sliceEnd,
            capture,
          );
          cursor += written;
          servedAnyPrefix = servedAnyPrefix || written > 0;
          _totalBytesServedFromBuffer += written;
          if (cursor > end) break;
          continue;
        }
        if (entry.prefixDone || cursor >= entry.expectedPrefixEnd) {
          break;
        }
        await entry.waitForMoreData();
      }

      // 阶段 B：超出前缀部分向上游发起精确 Range 续传（不从 0 重复拉取）。
      if (!clientClosed && !entry.released && cursor <= end) {
        if (servedAnyPrefix) {
          final flushFuture = response.flush().then<void>(
            (_) {},
            onError: (_) {},
          );
          await Future.any<void>([flushFuture, entry.releasedFuture]);
        }
        if (!clientClosed && !entry.released) {
          await _streamUpstreamRange(
            capture: capture,
            entry: entry,
            response: response,
            start: cursor,
            end: end,
            isClosed: () => clientClosed || entry.released,
            onUpstreamClientChanged: (client) => currentUpstream = client,
          );
        }
      }

      if (!clientClosed) {
        if (entry.released) {
          unawaited(response.close().catchError((_) {}));
        } else {
          await response.close();
        }
      }
    } catch (_) {
      unawaited(capture?.discard());
      try {
        await response.close();
      } catch (_) {}
    } finally {
      capture?.finish();
    }
  }

  Future<void> _streamUpstreamRange({
    required PlaybackCapture? capture,
    required _PrebufferEntry entry,
    required HttpResponse response,
    required int start,
    required int end,
    required bool Function() isClosed,
    required void Function(HttpClient?) onUpstreamClientChanged,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (isClosed()) return;
      final client = _httpClientFactory()
        ..connectionTimeout = connectTimeout
        ..autoUncompress = false;
      entry.activeUpstreamClients.add(client);
      onUpstreamClientChanged(client);
      _openUpstreamRequests++;
      var wroteAny = false;
      var forceClose = false;

      try {
        final request = await client.getUrl(entry.finalUri);
        if (isClosed()) {
          forceClose = true;
          return;
        }
        request.followRedirects = true;
        request.maxRedirects = 5;
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final validator = entry.ifRangeValidator;
        if (validator != null) {
          request.headers.set(HttpHeaders.ifRangeHeader, validator);
        }

        final upstream = await request.close();
        if (isClosed()) {
          forceClose = true;
          return;
        }

        final total = entry.totalLength!;
        final upstreamEncoding = upstream.headers
            .value(HttpHeaders.contentEncodingHeader)
            ?.trim()
            .toLowerCase();
        if (upstreamEncoding != null &&
            upstreamEncoding.isNotEmpty &&
            upstreamEncoding != 'identity') {
          forceClose = true;
          return;
        }
        final status = upstream.statusCode;
        if (status == HttpStatus.partialContent) {
          final crRaw = upstream.headers.value(HttpHeaders.contentRangeHeader);
          final cr = crRaw == null ? null : _parseContentRange(crRaw);
          final responseTag = upstream.headers.value(HttpHeaders.etagHeader);
          // 源站忽略 If-Range 时，同长度的另一版本也可能返回 206。
          // 已发出的前缀无法撤回，结束本次响应，避免把两版内容拼给播放器。
          if (_strongTag.hasMatch(entry.etag ?? '') &&
              responseTag != null &&
              responseTag != entry.etag) {
            unawaited(capture?.discard());
            forceClose = true;
            return;
          }
          if (capture != null &&
              (cr?.end != end ||
                  upstream.contentLength != end - start + 1 ||
                  !_strongTag.hasMatch(entry.etag ?? '') ||
                  responseTag != entry.etag ||
                  upstream.headers.contentType?.primaryType == 'text' ||
                  upstream.headers.contentType?.mimeType ==
                      'application/json')) {
            unawaited(capture.discard());
          }
          if (cr == null || cr.start != start || cr.total != total) {
            forceClose = true;
            return;
          }
        } else if (status == HttpStatus.ok) {
          unawaited(capture?.discard());
          final fullOk =
              start == 0 &&
              end == total - 1 &&
              (upstream.contentLength < 0 || upstream.contentLength == total);
          if (!fullOk) {
            forceClose = true;
            return;
          }
        } else {
          forceClose = true;
          return;
        }

        var remaining = end - start + 1;
        var pendingFlush = 0;
        await for (final chunk in upstream) {
          if (isClosed() || remaining <= 0) {
            forceClose = true;
            break;
          }
          if (chunk.isEmpty) continue;
          final toWrite = chunk.length <= remaining
              ? chunk
              : chunk.sublist(0, remaining);
          response.add(toWrite);
          capture?.add(toWrite);
          wroteAny = true;
          remaining -= toWrite.length;
          pendingFlush += toWrite.length;
          _totalBytesProxiedUpstream += toWrite.length;
          if (pendingFlush >= _flushIntervalBytes) {
            pendingFlush = 0;
            final flushFuture = response.flush().then<void>(
              (_) {},
              onError: (_) {},
            );
            await Future.any<void>([flushFuture, entry.releasedFuture]);
            if (capture?.backpressure case final drain?) await drain;
            if (isClosed()) {
              forceClose = true;
              break;
            }
          }
          if (remaining <= 0) break;
        }
        return;
      } on HttpException {
        forceClose = true;
        if (!wroteAny && attempt == 0 && !isClosed()) {
          continue;
        }
        return;
      } catch (_) {
        forceClose = true;
        return;
      } finally {
        _openUpstreamRequests = math.max(0, _openUpstreamRequests - 1);
        entry.activeUpstreamClients.remove(client);
        onUpstreamClientChanged(null);
        try {
          client.close(force: forceClose || isClosed());
        } catch (_) {}
      }
    }
  }

  static bool _isSupportedUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    final lowerPath = uri.path.toLowerCase();
    if (lowerPath.endsWith('.m3u8') || lowerPath.endsWith('.mpd')) {
      return false;
    }
    return true;
  }

  static String _resolveExtension(
    Uri uri,
    PlayUrl playUrl,
    AudioQuality quality,
  ) {
    final path = uri.path;
    final dot = path.lastIndexOf('.');
    if (dot > 0 && dot + 1 < path.length) {
      final candidate = path.substring(dot + 1).toLowerCase();
      if (_allowedExtensions.contains(candidate)) return candidate;
    }
    final format = playUrl.actualFormat?.trim().toLowerCase();
    if (format != null && _allowedExtensions.contains(format)) {
      return format;
    }
    return quality == AudioQuality.lossless ? 'flac' : 'mp3';
  }

  static String _defaultMimeType(String extension) => switch (extension) {
    'flac' => 'audio/flac',
    'm4a' || 'mp4' => 'audio/mp4',
    'aac' => 'audio/aac',
    'ogg' => 'audio/ogg',
    'wav' => 'audio/wav',
    'opus' => 'audio/opus',
    _ => 'audio/mpeg',
  };

  static ({int start, int end, int total})? _parseContentRange(String value) {
    final match = _contentRangePattern.firstMatch(value.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final total = int.tryParse(match.group(3)!);
    if (start == null || end == null || total == null) return null;
    if (start < 0 || end < start || total <= end) return null;
    return (start: start, end: end, total: total);
  }

  static _ClientRangeResult? _parseClientRange(String header, int total) {
    if (header.contains(',')) return null;
    final match = _clientRangePattern.firstMatch(header);
    if (match == null) return null;
    final startRaw = match.group(1)!;
    final endRaw = match.group(2)!;
    if (startRaw.isEmpty && endRaw.isEmpty) return null;

    if (startRaw.isEmpty) {
      final suffix = int.tryParse(endRaw);
      if (suffix == null || suffix <= 0) {
        return _ClientRangeResult.unsatisfiable;
      }
      final start = math.max(0, total - suffix);
      return _ClientRangeResult(start, total - 1);
    }

    final start = int.tryParse(startRaw);
    if (start == null || start < 0 || start >= total) {
      return _ClientRangeResult.unsatisfiable;
    }
    if (endRaw.isEmpty) {
      return _ClientRangeResult(start, total - 1);
    }
    final parsedEnd = int.tryParse(endRaw);
    if (parsedEnd == null || parsedEnd < start) {
      return _ClientRangeResult.unsatisfiable;
    }
    return _ClientRangeResult(start, math.min(parsedEnd, total - 1));
  }

  static String _generateSessionToken() {
    final rng = math.Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }
}

class _ClientRangeResult {
  const _ClientRangeResult(this.start, this.end);

  static const _ClientRangeResult unsatisfiable = _ClientRangeResult(-1, -1);

  final int start;
  final int end;
}

class _PrebufferEntry {
  _PrebufferEntry({
    required this.sessionId,
    required this.target,
    required this.originalUri,
    required this.extension,
    required this.targetBytes,
  }) : finalUri = originalUri;

  final int sessionId;
  final NextTrackPrebufferTarget target;
  final Uri originalUri;
  final String extension;
  final int targetBytes;

  Uri finalUri;
  int? totalLength;
  int expectedPrefixEnd = 0;
  String contentType = 'audio/mpeg';
  String? etag;
  String? lastModified;
  bool headersReady = false;
  bool prefixDone = false;
  bool ready = false;
  bool completeInMemory = false;
  bool cacheablePrefix = false;
  PlaybackCapture? capture;
  bool claimed = false;
  bool cancelled = false;
  bool failed = false;
  bool released = false;

  HttpClient? prefixClient;
  StreamSubscription<List<int>>? prefixSub;
  Timer? connectTimer;
  Timer? stallTimer;
  Timer? totalTimer;

  final Set<HttpClient> activeUpstreamClients = {};
  final Completer<void> _releasedCompleter = Completer<void>();
  final List<Uint8List> _chunks = [];
  int bufferedLength = 0;
  final List<Completer<void>> _waiters = [];

  Future<void> get releasedFuture => _releasedCompleter.future;

  void markReleased() {
    if (!_releasedCompleter.isCompleted) {
      _releasedCompleter.complete();
    }
  }

  bool isExpired(DateTime now) => !target.expiresAt.isAfter(now);

  String? get ifRangeValidator {
    final tag = etag?.trim();
    if (tag != null && tag.isNotEmpty && !tag.startsWith('W/')) {
      return tag;
    }
    final lm = lastModified?.trim();
    if (lm != null && lm.isNotEmpty) return lm;
    return null;
  }

  void appendChunk(Uint8List chunk) {
    _chunks.add(chunk);
    bufferedLength += chunk.length;
  }

  /// 将内存前缀中的 `[start, exclusiveEnd)` 零拷贝写入 [response]。
  int writeSliceTo(
    HttpResponse response,
    int start,
    int exclusiveEnd,
    PlaybackCapture? capture,
  ) {
    if (start >= exclusiveEnd || _chunks.isEmpty) return 0;
    var offset = 0;
    var written = 0;
    for (final chunk in _chunks) {
      final chunkEnd = offset + chunk.length;
      if (chunkEnd <= start) {
        offset = chunkEnd;
        continue;
      }
      if (offset >= exclusiveEnd) break;
      final localStart = math.max(0, start - offset);
      final localEnd = math.min(chunk.length, exclusiveEnd - offset);
      if (localEnd > localStart) {
        final view = (localStart == 0 && localEnd == chunk.length)
            ? chunk
            : Uint8List.sublistView(chunk, localStart, localEnd);
        response.add(view);
        capture?.add(view);
        written += localEnd - localStart;
      }
      offset = chunkEnd;
    }
    return written;
  }

  Future<void> waitForMoreData() {
    if (prefixDone || released || cancelled) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  void notifyWaiters() {
    if (_waiters.isEmpty) return;
    final pending = List<Completer<void>>.of(_waiters);
    _waiters.clear();
    for (final waiter in pending) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  void clearBuffer() {
    _chunks.clear();
    bufferedLength = 0;
  }
}
