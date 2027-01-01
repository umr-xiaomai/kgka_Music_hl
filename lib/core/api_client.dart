import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'http_client_factory.dart';
import 'json_codec_offload.dart';

class ApiException implements Exception {
  ApiException(this.message, {this.statusCode, this.isTimeout = false});

  final String message;
  final int? statusCode;
  final bool isTimeout;

  @override
  String toString() => 'ApiException($statusCode): $message';
}

class ApiClient {
  static const Duration defaultNonIdempotentWriteTimeout = Duration(
    seconds: 75,
  );

  ApiClient({
    http.Client? client,
    this.requestTimeout = const Duration(seconds: 15),
    this.nonIdempotentWriteTimeout = defaultNonIdempotentWriteTimeout,
  }) : _client = client ?? createDefaultHttpClient();

  static final Random _retryJitter = Random();

  final Duration requestTimeout;
  final Duration nonIdempotentWriteTimeout;

  final http.Client _client;
  String? token;
  String? t1;
  String? sessionId;

  /// Optional cookie value for endpoints that explicitly require it.
  ///
  /// It is never included in logs or exception text.
  String? cookie;
  String? _sessionOrigin;
  int _sessionGeneration = 0;
  int get sessionGeneration => _sessionGeneration;

  void replaceSession({
    String? token,
    String? t1,
    String? sessionId,
    String? cookie,
  }) {
    _sessionGeneration++;
    this.token = token;
    this.t1 = t1;
    this.sessionId = (sessionId != null && sessionId.isNotEmpty)
        ? sessionId
        : null;
    this.cookie = (cookie != null && cookie.isNotEmpty) ? cookie : null;
    _sessionOrigin = _hasSessionCredentials ? _currentApiOrigin : null;
  }

  void clearSession() => replaceSession();

  // 覆盖连接和读取响应体。到期后中止底层传输，晚到的响应也不能更新会话。
  Future<http.Response> _request(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    Map<String, Object?>? body,
    Duration? timeout,
  }) {
    final abort = Completer<void>();
    final request =
        http.AbortableRequest(method, uri, abortTrigger: abort.future)
          ..followRedirects = false
          ..headers.addAll(headers);
    if (body != null) request.body = jsonEncode(body);
    final response = _client.send(request).then(http.Response.fromStream);
    return response.timeout(
      timeout ?? requestTimeout,
      onTimeout: () {
        if (!abort.isCompleted) abort.complete();
        throw ApiException('请求超时，请检查网络后重试', isTimeout: true);
      },
    );
  }

  Future<http.Response> _get(Uri uri, {required Map<String, String> headers}) =>
      _request('GET', uri, headers: headers);

  Future<dynamic> get(String path, [Map<String, Object?> query = const {}]) {
    final uri = AppConfig.apiUri(path, query);
    return _sendWithRetry(
      () => _get(
        uri,
        headers: _headersFor(
          token: token,
          t1: t1,
          sessionId: sessionId,
          targetUri: uri,
        ),
      ),
    );
  }

  /// 使用独立候选凭据发送 GET，不读取也不改写全局活跃会话，返回解包数据与响应会话头。
  Future<({dynamic data, String? sessionId})> getCandidate(
    String path, {
    Map<String, Object?> query = const {},
    String? token,
    String? t1,
    String? sessionId,
  }) {
    final uri = AppConfig.apiUri(path, query);
    final headers = _headersFor(
      token: token,
      t1: t1,
      sessionId: sessionId,
      targetUri: uri,
    );
    return _sendCandidate(() => _get(uri, headers: headers));
  }

  /// 直接请求外部 URI（不经过 AppConfig.apiUri），返回原始 JSON。
  /// 用于跨平台 API 调用（如网易云 API、酷狗搜索提示）。
  Future<dynamic> getRaw(Uri uri, {Map<String, String>? headers}) {
    return _sendWithRetry(
      () => _get(uri, headers: {'Accept': 'application/json', ...?headers}),
      updateSession: false,
    );
  }

  /// 直接请求外部 URI 并保留外层结构（不剥离 `data`）。
  ///
  /// 用于需要读取响应状态码/元数据的跨平台接口（如网易云 `/song/url`
  /// 的 `code` 与 `data`）。不附带酷狗 session 头，不会影响本应用登录态。
  Future<dynamic> getRawEnvelope(Uri uri, {Map<String, String>? headers}) {
    return _sendWithRetry(
      () => _get(uri, headers: {'Accept': 'application/json', ...?headers}),
      unwrap: false,
      updateSession: false,
    );
  }

  /// GET 并保留响应外层结构（不剥离 `data`）。
  ///
  /// 分页接口（如 `/artist/albums`）的总数/总页数与列表同级，被
  /// [unwrapData] 剥离后就读取不到分页元数据。
  Future<dynamic> getEnvelope(
    String path, [
    Map<String, Object?> query = const {},
  ]) {
    final uri = AppConfig.apiUri(path, query);
    return _sendWithRetry(
      () => _get(
        uri,
        headers: _headersFor(
          token: token,
          t1: t1,
          sessionId: sessionId,
          targetUri: uri,
        ),
      ),
      unwrap: false,
    );
  }

  Future<dynamic> post(
    String path, {
    Map<String, Object?> query = const {},
    Map<String, Object?>? body,
    Duration? timeout,
  }) {
    final uri = AppConfig.apiUri(path, query);
    return _sendWithRetry(
      () => _request(
        'POST',
        uri,
        headers: _headersFor(
          token: token,
          t1: t1,
          sessionId: sessionId,
          targetUri: uri,
        ),
        body: body,
        timeout: timeout,
      ),
    );
  }

  /// 使用独立候选凭据发送 POST，不读取也不改写全局活跃会话，返回解包数据与响应会话头。
  Future<({dynamic data, String? sessionId})> postCandidate(
    String path, {
    Map<String, Object?> query = const {},
    Map<String, Object?>? body,
    String? token,
    String? t1,
    String? sessionId,
    Duration? timeout,
  }) {
    final uri = AppConfig.apiUri(path, query);
    final headers = _headersFor(
      token: token,
      t1: t1,
      sessionId: sessionId,
      targetUri: uri,
    );
    return _sendCandidate(
      () =>
          _request('POST', uri, headers: headers, body: body, timeout: timeout),
    );
  }

  /// POST 并保留响应外层结构（不剥离 `data`）。
  ///
  /// 需要读取顶层 `status` / `error_code` 判断结果是否被服务端接受的接口用这个。
  Future<dynamic> postEnvelope(
    String path, {
    Map<String, Object?> query = const {},
    Map<String, Object?>? body,
    bool retry = true,
    Duration? timeout,
  }) {
    final uri = AppConfig.apiUri(path, query);
    return _sendWithRetry(
      // 非重试写请求（如歌单写入）禁用自动重试，同时强制施加硬超时上限（默认 75s），
      // 防止半开 TCP 或丢包导致请求永久挂起；显式传 timeout（如听歌时长上报）按调用方上限执行。
      () => _request(
        'POST',
        uri,
        headers: _headersFor(
          token: token,
          t1: t1,
          sessionId: sessionId,
          targetUri: uri,
        ),
        body: body,
        timeout:
            timeout ?? (retry ? requestTimeout : nonIdempotentWriteTimeout),
      ),
      unwrap: false,
      maxRetries: retry ? 2 : 0,
    );
  }

  /// Upload bytes as a single multipart file without touching the JSON
  /// request path. The default keeps the response envelope so callers can
  /// validate endpoint-specific status and error fields.
  ///
  /// [cancelToken] is a future that aborts the underlying HTTP request when
  /// it completes. The multipart stream uses [bytes] directly without making
  /// a second complete copy of the encoded body.
  Future<dynamic> postMultipartBytes(
    String path, {
    required String fieldName,
    required List<int> bytes,
    String filename = 'upload.bin',
    http.MediaType? contentType,
    Future<void>? cancelToken,
    Duration? timeout,
    bool attachCookie = false,
    bool unwrap = false,
    bool retry = false,
    bool requireStatus200 = false,
    Map<String, Object?> query = const {},
  }) {
    return _sendWithRetry(
      () => _multipartRequest(
        path,
        query: query,
        fieldName: fieldName,
        bytes: bytes,
        filename: filename,
        contentType: contentType,
        cancelToken: cancelToken,
        timeout: timeout,
        attachCookie: attachCookie,
      ),
      maxRetries: retry ? 2 : 0,
      unwrap: unwrap,
      updateSession: false,
      requireStatus200: requireStatus200,
    );
  }

  Future<http.Response> _multipartRequest(
    String path, {
    required Map<String, Object?> query,
    required String fieldName,
    required List<int> bytes,
    required String filename,
    required http.MediaType? contentType,
    required Future<void>? cancelToken,
    required Duration? timeout,
    required bool attachCookie,
  }) async {
    final uri = AppConfig.apiUri(path, query);
    final abort = Completer<void>();
    var cancelObserved = false;
    void abortRequest() {
      if (!abort.isCompleted) {
        cancelObserved = true;
        abort.complete();
      }
    }

    final cancel = cancelToken?.whenComplete(abortRequest);
    // Yield once so an already-completed cancellation future is observed
    // before any bytes are sent.
    if (cancelToken != null) {
      await Future<void>.value();
      if (cancelObserved) throw ApiException('请求已取消');
    }

    final request =
        http.AbortableMultipartRequest('POST', uri, abortTrigger: abort.future)
          ..followRedirects = false
          ..headers.addAll(
            _headersFor(
              token: token,
              t1: t1,
              sessionId: sessionId,
              targetUri: uri,
              attachCookie: attachCookie,
              includeContentType: false,
            ),
          )
          ..files.add(
            http.MultipartFile.fromBytes(
              fieldName,
              bytes,
              filename: filename,
              contentType:
                  contentType ?? http.MediaType('application', 'octet-stream'),
            ),
          );
    try {
      final send = _client.send(request).then(http.Response.fromStream);
      final cancelled = cancelToken?.then<http.Response>(
        (_) {
          abortRequest();
          throw ApiException('请求已取消');
        },
        onError: (Object error, StackTrace stackTrace) {
          abortRequest();
          throw ApiException('请求已取消');
        },
      );
      var responseFuture = cancelled == null
          ? send
          : Future.any<http.Response>([send, cancelled]);
      responseFuture = responseFuture.timeout(
        timeout ?? requestTimeout,
        onTimeout: () {
          abortRequest();
          throw ApiException('请求超时，请检查网络后重试', isTimeout: true);
        },
      );
      final response = await responseFuture;
      if (cancelObserved) {
        throw ApiException('请求已取消');
      }
      return response;
    } on http.RequestAbortedException {
      throw ApiException('请求已取消');
    } finally {
      // Keeping the future alive is harmless, but cancelling the listener is
      // not available on a plain Future. The request owns no retained bytes
      // after this method returns.
      unawaited(cancel?.catchError((_) {}));
    }
  }

  Map<String, String> _headersFor({
    String? token,
    String? t1,
    String? sessionId,
    bool attachCookie = false,
    Uri? targetUri,
    bool includeContentType = true,
  }) {
    final headers = <String, String>{'Accept': 'application/json'};
    if (includeContentType) headers['Content-Type'] = 'application/json';

    if (targetUri != null && !_sessionMatchesOrigin(targetUri)) {
      token = null;
      t1 = null;
      sessionId = null;
      attachCookie = false;
    }

    if (token case final value? when value.isNotEmpty) {
      headers['X-Kg-Session-Id'] = value;
    }
    if (t1 case final value? when value.isNotEmpty) {
      headers['t1'] = value;
    }
    if (sessionId case final value? when value.isNotEmpty) {
      headers['X-Kg-Session-Id'] = value;
    }
    if (attachCookie) {
      final value = cookie;
      if (value != null && value.isNotEmpty) {
        headers['Cookie'] = value;
      }
    }

    return headers;
  }

  bool get _hasSessionCredentials =>
      (token?.isNotEmpty ?? false) ||
      (t1?.isNotEmpty ?? false) ||
      (sessionId?.isNotEmpty ?? false) ||
      (cookie?.isNotEmpty ?? false);

  String get _currentApiOrigin =>
      _originOf(Uri.parse(AppConfig.effectiveBaseUrl));

  String _originOf(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final port = uri.hasPort
        ? uri.port
        : switch (scheme) {
            'http' => 80,
            'https' => 443,
            _ => 0,
          };
    return '$scheme|$host|$port';
  }

  bool _sessionMatchesOrigin(Uri targetUri) {
    if (!_hasSessionCredentials) return true;
    final targetOrigin = _originOf(targetUri);
    final boundOrigin = _sessionOrigin;
    if (boundOrigin == null) {
      _sessionOrigin = targetOrigin;
      return true;
    }
    if (boundOrigin == targetOrigin) return true;
    clearSession();
    return false;
  }

  Future<({dynamic data, String? sessionId})> _sendCandidate(
    Future<http.Response> Function() request, {
    int maxRetries = 2,
    bool unwrap = true,
  }) async {
    String? capturedSessionId;
    final data = await _sendWithRetry(
      () async {
        final response = await request();
        final sid = response.headers['x-kg-session-id'];
        capturedSessionId = (sid != null && sid.isNotEmpty) ? sid : null;
        return response;
      },
      maxRetries: maxRetries,
      unwrap: unwrap,
      updateSession: false,
    );
    return (data: data, sessionId: capturedSessionId);
  }

  /// 带自动重试的请求发送。
  ///
  /// 对连接异常、5xx 服务器错误自动重试，指数退避（500ms、1s）。
  /// 其他错误（如 4xx、格式异常）不重试，直接抛出。
  Future<dynamic> _sendWithRetry(
    Future<http.Response> Function() request, {
    int maxRetries = 2,
    bool unwrap = true,
    bool updateSession = true,
    bool requireStatus200 = false,
  }) async {
    final generation = _sessionGeneration;
    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      if (updateSession && generation != _sessionGeneration) {
        throw ApiException('会话已切换');
      }
      try {
        final response = await request();
        // 5xx 服务器错误可重试
        if (response.statusCode >= 500 && attempt < maxRetries) {
          await Future.delayed(
            Duration(
              milliseconds: 500 * (1 << attempt) + _retryJitter.nextInt(150),
            ),
          );
          continue;
        }
        return await _processResponse(
          response,
          unwrap: unwrap,
          updateSession: updateSession && generation == _sessionGeneration,
          requireStatus200: requireStatus200,
        );
      } on http.RequestAbortedException {
        throw ApiException('请求已取消');
      } on http.ClientException {
        // 网络连接异常（连接超时、断网等），重试
        if (attempt < maxRetries) {
          await Future.delayed(
            Duration(
              milliseconds: 500 * (1 << attempt) + _retryJitter.nextInt(150),
            ),
          );
          continue;
        }
        rethrow;
      } on FormatException {
        // 非 5xx 的格式异常不重试
        rethrow;
      }
    }
    // 理论上不会到达这里，但为了保证编译器认为有返回值
    throw ApiException('请求失败，已重试 $maxRetries 次');
  }

  /// 处理响应：更新 sessionId、校验状态码、解码 JSON。
  Future<dynamic> _processResponse(
    http.Response response, {
    bool unwrap = true,
    bool updateSession = true,
    bool requireStatus200 = false,
  }) async {
    final responseSessionId = updateSession
        ? response.headers['x-kg-session-id']
        : null;
    if (responseSessionId != null && responseSessionId.isNotEmpty) {
      sessionId = responseSessionId;
    }
    if ((requireStatus200 && response.statusCode != 200) ||
        response.statusCode < 200 ||
        response.statusCode >= 300) {
      throw ApiException(response.body, statusCode: response.statusCode);
    }
    if (response.body.trim().isEmpty) {
      return null;
    }
    try {
      final decoded = await JsonCodecOffload.decodeJson(response.body);
      return unwrap ? unwrapData(decoded) : decoded;
    } on FormatException {
      return response.body;
    }
  }

  void close() => _client.close();
}

dynamic unwrapData(dynamic json) {
  if (json is Map<String, dynamic>) {
    final data = json['data'];
    if (data != null) {
      return data;
    }
  }
  return json;
}
