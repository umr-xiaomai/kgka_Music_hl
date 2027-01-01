import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/network_probe.dart';
import 'package:kgka_music_hl/services/next_track_prebuffer.dart';
import 'package:kgka_music_hl/services/playback_capture.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';
import 'package:kgka_music_hl/services/quality_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OriginTrackConfig {
  _OriginTrackConfig({
    required this.bytes,
    this.supportRange = true,
    this.statusCodeOverride,
    this.hangBeforeHeaders = false,
    this.stallAfterBytes,
    this.chunkDelay = Duration.zero,
    this.chunkSize = 32768,
    this.etag,
    this.contentEncoding,
  });

  final Uint8List bytes;
  final bool supportRange;
  final int? statusCodeOverride;
  final bool hangBeforeHeaders;
  final int? stallAfterBytes;
  final Duration chunkDelay;
  final int chunkSize;
  final String? etag;
  final String? contentEncoding;
}

class _RecordedOriginRequest {
  const _RecordedOriginRequest({
    required this.path,
    required this.method,
    required this.rangeHeader,
    required this.statusCode,
    required this.start,
    required this.end,
    required this.bytesWritten,
    required this.clientDisconnectedEarly,
  });

  final String path;
  final String method;
  final String? rangeHeader;
  final int statusCode;
  final int start;
  final int end;
  final int bytesWritten;
  final bool clientDisconnectedEarly;
}

/// 真实本地 HTTP/1.1 音频源站：记录每次请求的 Range 头、发送字节数与连接提前断开事件。
class _LocalAudioOriginServer {
  HttpServer? _server;
  final Map<String, _OriginTrackConfig> tracks = {};
  final List<_RecordedOriginRequest> requests = [];
  int disconnectedEarlyCount = 0;
  final List<Completer<void>> _disconnectWaiters = [];
  final List<Completer<void>> _headerSentWaiters = [];
  final List<Completer<void>> _requestEnteredWaiters = [];
  final Set<HttpResponse> _openResponses = {};

  int get port => _server!.port;
  String urlFor(String trackPath) => 'http://127.0.0.1:$port/$trackPath';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((req) => unawaited(_handle(req)));
  }

  Future<void> close() async {
    for (final resp in List<HttpResponse>.of(_openResponses)) {
      try {
        await resp.close();
      } catch (_) {}
    }
    _openResponses.clear();
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> waitForRequestEntered() {
    final c = Completer<void>();
    _requestEnteredWaiters.add(c);
    return c.future;
  }

  Future<void> waitForHeaderSent() {
    final c = Completer<void>();
    _headerSentWaiters.add(c);
    return c.future;
  }

  Future<void> waitForEarlyDisconnect() {
    if (disconnectedEarlyCount > 0) return Future<void>.value();
    final c = Completer<void>();
    _disconnectWaiters.add(c);
    return c.future;
  }

  void _notifyAll(List<Completer<void>> waiters) {
    final copy = List<Completer<void>>.of(waiters);
    waiters.clear();
    for (final c in copy) {
      if (!c.isCompleted) c.complete();
    }
  }

  List<_RecordedOriginRequest> requestsFor(String trackPath) =>
      requests.where((r) => r.path == '/$trackPath').toList();

  int totalBytesSentFor(String trackPath) =>
      requestsFor(trackPath).fold<int>(0, (sum, r) => sum + r.bytesWritten);

  Future<void> _handle(HttpRequest req) async {
    final resp = req.response;
    _openResponses.add(resp);
    final path = req.uri.path;
    final key = path.startsWith('/') ? path.substring(1) : path;
    final cfg = tracks[key];
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    _notifyAll(_requestEnteredWaiters);

    var clientDisconnected = false;
    final disconnectDone = Completer<void>();
    unawaited(
      resp.done.then(
        (_) {
          if (!disconnectDone.isCompleted) disconnectDone.complete();
        },
        onError: (_) {
          clientDisconnected = true;
          if (!disconnectDone.isCompleted) disconnectDone.complete();
        },
      ),
    );

    if (cfg == null) {
      resp.statusCode = HttpStatus.notFound;
      await resp.close();
      _openResponses.remove(resp);
      return;
    }

    if (cfg.hangBeforeHeaders) {
      // 模拟 TCP 已建立但响应头一直卡死，等待对端真正断连。
      await disconnectDone.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
      if (clientDisconnected || disconnectDone.isCompleted) {
        disconnectedEarlyCount++;
        _notifyAll(_disconnectWaiters);
      }
      requests.add(
        _RecordedOriginRequest(
          path: path,
          method: req.method,
          rangeHeader: rangeHeader,
          statusCode: 0,
          start: 0,
          end: -1,
          bytesWritten: 0,
          clientDisconnectedEarly: true,
        ),
      );
      _openResponses.remove(resp);
      try {
        await resp.close();
      } catch (_) {}
      return;
    }

    if (cfg.statusCodeOverride != null) {
      resp.statusCode = cfg.statusCodeOverride!;
      await resp.close();
      _openResponses.remove(resp);
      requests.add(
        _RecordedOriginRequest(
          path: path,
          method: req.method,
          rangeHeader: rangeHeader,
          statusCode: cfg.statusCodeOverride!,
          start: 0,
          end: -1,
          bytesWritten: 0,
          clientDisconnectedEarly: false,
        ),
      );
      return;
    }

    final total = cfg.bytes.length;
    var start = 0;
    var end = total - 1;
    var status = HttpStatus.ok;

    if (cfg.supportRange &&
        rangeHeader != null &&
        rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring('bytes='.length).split('-');
      start = int.parse(spec[0]);
      end = spec.length > 1 && spec[1].isNotEmpty
          ? math.min(int.parse(spec[1]), total - 1)
          : total - 1;
      status = HttpStatus.partialContent;
      resp.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
    }

    resp.statusCode = status;
    resp.bufferOutput = false;
    resp.headers.set(HttpHeaders.contentTypeHeader, 'audio/mpeg');
    if (cfg.supportRange) {
      resp.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }
    if (cfg.etag != null) {
      resp.headers.set(HttpHeaders.etagHeader, cfg.etag!);
    }
    if (cfg.contentEncoding != null) {
      resp.headers.set(HttpHeaders.contentEncodingHeader, cfg.contentEncoding!);
    }
    final expectedLen = end - start + 1;
    resp.headers.contentLength = expectedLen;

    if (req.method == 'HEAD') {
      await resp.close();
      _openResponses.remove(resp);
      requests.add(
        _RecordedOriginRequest(
          path: path,
          method: req.method,
          rangeHeader: rangeHeader,
          statusCode: status,
          start: start,
          end: end,
          bytesWritten: 0,
          clientDisconnectedEarly: false,
        ),
      );
      return;
    }

    var written = 0;
    try {
      if (cfg.stallAfterBytes != null) {
        // 写响应头前先 detach 原始 TCP Socket，手动写出 206 响应头与首批字节后停发，
        // 监听内核 TCP FIN/RST，真正验证客户端超时强关 socket 而不是假装取消回调。
        final rawSocket = await resp.detachSocket(writeHeaders: false);
        final firstLen = math.min<int>(expectedLen, cfg.stallAfterBytes!);
        final headerText =
            'HTTP/1.1 206 Partial Content\r\n'
            'Content-Type: audio/mpeg\r\n'
            'Accept-Ranges: bytes\r\n'
            'Content-Range: bytes $start-$end/$total\r\n'
            'Content-Length: $expectedLen\r\n'
            'Connection: close\r\n'
            '\r\n';
        rawSocket.add(headerText.codeUnits);
        if (firstLen > 0) {
          rawSocket.add(
            Uint8List.sublistView(cfg.bytes, start, start + firstLen),
          );
          written = firstLen;
        }
        await rawSocket.flush();
        _notifyAll(_headerSentWaiters);

        final socketClosed = Completer<void>();
        rawSocket.listen(
          (_) {},
          onError: (_) {
            if (!socketClosed.isCompleted) socketClosed.complete();
          },
          onDone: () {
            if (!socketClosed.isCompleted) socketClosed.complete();
          },
          cancelOnError: true,
        );
        await socketClosed.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        final closedByPeer = socketClosed.isCompleted;
        rawSocket.destroy();
        if (closedByPeer) {
          clientDisconnected = true;
          disconnectedEarlyCount++;
          _notifyAll(_disconnectWaiters);
        }
        _openResponses.remove(resp);
        requests.add(
          _RecordedOriginRequest(
            path: path,
            method: req.method,
            rangeHeader: rangeHeader,
            statusCode: status,
            start: start,
            end: end,
            bytesWritten: written,
            clientDisconnectedEarly: closedByPeer,
          ),
        );
        return;
      }

      var pos = start;
      // 先 flush header，便于慢流测试精确同步。
      if (cfg.chunkDelay > Duration.zero) {
        final int firstEnd = math.min<int>(end + 1, pos + cfg.chunkSize);
        if (firstEnd > pos) {
          resp.add(Uint8List.sublistView(cfg.bytes, pos, firstEnd));
          await resp.flush();
          written += firstEnd - pos;
          pos = firstEnd;
        }
        _notifyAll(_headerSentWaiters);
      }

      while (pos <= end && !clientDisconnected) {
        if (cfg.chunkDelay > Duration.zero) {
          await Future<void>.delayed(cfg.chunkDelay);
        }
        final chunkEnd = math.min(end + 1, pos + cfg.chunkSize);
        resp.add(Uint8List.sublistView(cfg.bytes, pos, chunkEnd));
        await resp.flush();
        written += chunkEnd - pos;
        pos = chunkEnd;
      }
    } catch (_) {
      clientDisconnected = true;
      disconnectedEarlyCount++;
      _notifyAll(_disconnectWaiters);
    } finally {
      try {
        await resp.close();
      } catch (_) {}
      _openResponses.remove(resp);
      requests.add(
        _RecordedOriginRequest(
          path: path,
          method: req.method,
          rangeHeader: rangeHeader,
          statusCode: status,
          start: start,
          end: end,
          bytesWritten: written,
          clientDisconnectedEarly: clientDisconnected && written < expectedLen,
        ),
      );
    }
  }
}

/// 真实拉取 URL 字节的测试播放器：用于验证播放器通过回环代理读取到的字节
/// 与源站逐字节一致，且支持可控进度、缓冲与失败注入。
class _HttpReadingFakePlayer extends Fake implements AudioPlayer {
  _HttpReadingFakePlayer({
    this.durationValue = const Duration(seconds: 60),
    this.readFullStreamOnLoad = true,
    this.simulateHeadAndInitialProbe = false,
  });

  final Duration durationValue;
  final bool readFullStreamOnLoad;
  final bool simulateHeadAndInitialProbe;

  final _playerState = StreamController<PlayerState>.broadcast();
  final _processingState = StreamController<ProcessingState>.broadcast();
  final _playbackEvent = StreamController<PlaybackEvent>.broadcast();
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration?>.broadcast();
  final _sessionId = StreamController<int?>.broadcast();

  bool _playing = false;
  ProcessingState _proc = ProcessingState.idle;
  Duration _pos = Duration.zero;
  Duration _buf = const Duration(seconds: 60);
  double _volume = 1.0;
  final List<String> loadedUrls = [];
  final Map<String, Uint8List> downloadedPayloads = {};
  bool failNextProxyLoad = false;

  @override
  Stream<PlayerState> get playerStateStream => _playerState.stream;
  @override
  Stream<ProcessingState> get processingStateStream => _processingState.stream;
  @override
  Stream<PlaybackEvent> get playbackEventStream => _playbackEvent.stream;
  @override
  Stream<Duration> get positionStream => _position.stream;
  @override
  Stream<Duration?> get durationStream => _duration.stream;
  @override
  Stream<int?> get androidAudioSessionIdStream => _sessionId.stream;
  @override
  int? get androidAudioSessionId => null;
  @override
  bool get playing => _playing;
  @override
  ProcessingState get processingState => _proc;
  @override
  Duration get position => _pos;
  @override
  Duration get bufferedPosition => _buf;
  @override
  Duration? get duration => durationValue;
  @override
  double get speed => 1.0;
  @override
  double get volume => _volume;
  @override
  PlaybackEvent get playbackEvent => PlaybackEvent(
    processingState: _proc,
    updatePosition: _pos,
    bufferedPosition: _buf,
    duration: durationValue,
  );

  void setBuffered(Duration value) {
    _buf = value;
  }

  void emitPosition(Duration value) {
    _pos = value;
    _position.add(value);
  }

  void emitProcessingState(ProcessingState state, {bool? playing}) {
    _proc = state;
    if (playing != null) _playing = playing;
    _processingState.add(_proc);
    _playerState.add(PlayerState(_playing, _proc));
    _playbackEvent.add(playbackEvent);
  }

  void completeCurrentTrack() {
    _pos = durationValue;
    emitProcessingState(ProcessingState.completed, playing: true);
  }

  Future<Duration?> _loadUri(Uri uri) async {
    final url = uri.toString();
    loadedUrls.add(url);
    if (failNextProxyLoad && url.contains('/pb/')) {
      failNextProxyLoad = false;
      throw const HttpException('Simulated proxy failure');
    }
    if (readFullStreamOnLoad &&
        (uri.scheme == 'http' || uri.scheme == 'https')) {
      final client = HttpClient();
      try {
        if (simulateHeadAndInitialProbe) {
          final headReq = await client.headUrl(uri);
          final headResp = await headReq.close();
          await headResp.drain<void>();
          expect(headResp.statusCode, HttpStatus.ok);

          final probeReq = await client.getUrl(uri);
          probeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
          final probeResp = await probeReq.close();
          final probeBytes = await probeResp.fold<List<int>>(
            <int>[],
            (acc, chunk) => acc..addAll(chunk),
          );
          expect(probeResp.statusCode, HttpStatus.partialContent);
          expect(probeBytes.length, 2);
        }

        final req = await client.getUrl(uri);
        final resp = await req.close();
        if (resp.statusCode != HttpStatus.ok &&
            resp.statusCode != HttpStatus.partialContent) {
          throw HttpException('HTTP ${resp.statusCode}');
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in resp) {
          builder.add(chunk);
        }
        downloadedPayloads[url] = builder.takeBytes();
      } finally {
        client.close(force: true);
      }
    }
    _pos = Duration.zero;
    _buf = durationValue;
    _proc = ProcessingState.ready;
    _duration.add(durationValue);
    _processingState.add(_proc);
    _playerState.add(PlayerState(_playing, _proc));
    _playbackEvent.add(playbackEvent);
    return durationValue;
  }

  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) => _loadUri(Uri.parse(url));

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) {
    if (source is UriAudioSource) {
      return _loadUri(source.uri);
    }
    return Future.value(durationValue);
  }

  @override
  Future<void> play() async {
    _playing = true;
    _proc = ProcessingState.ready;
    _playerState.add(PlayerState(true, _proc));
    _playbackEvent.add(playbackEvent);
  }

  @override
  Future<void> pause() async {
    _playing = false;
    _playerState.add(PlayerState(false, _proc));
    _playbackEvent.add(playbackEvent);
  }

  @override
  Future<void> stop() async {
    _playing = false;
    _proc = ProcessingState.idle;
    _processingState.add(_proc);
    _playerState.add(PlayerState(false, _proc));
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    if (position != null) {
      _pos = position;
      _position.add(position);
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
  }

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> dispose() async {
    await _playerState.close();
    await _processingState.close();
    await _playbackEvent.close();
    await _position.close();
    await _duration.close();
    await _sessionId.close();
  }
}

class _IsolatedStorage extends DownloadService {
  _IsolatedStorage(this.root);
  final Directory root;

  @override
  Future<Directory> playCacheDir() async => root;

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: <Song>[], partial: false);
}

class _StubDownloadController extends Fake implements DownloadController {
  final Map<String, String> localPaths = {};

  @override
  Future<String?> localPathFor(
    Song song,
    AudioQuality quality, {
    bool restoring = false,
  }) async => localPaths['${song.hash}_${quality.apiValue}'];

  @override
  DownloadEntry? entryFor(Song song) => null;

  @override
  Future<void> cancelActivePlayCache() async {}

  @override
  Future<void> cacheForPlayback(
    Song song,
    AudioQuality quality,
    String url,
  ) async {}
}

class _FixedNetworkProbe extends NetworkProbe {
  _FixedNetworkProbe(this.kind);

  final QualityNetworkKind kind;

  @override
  Future<QualityNetworkKind> current({bool forceRefresh = false}) async => kind;
}

class _FakeOriginMusicApi extends MusicApi {
  _FakeOriginMusicApi(this.origin) : super(ApiClient());

  final _LocalAudioOriginServer origin;
  final Map<String, String> trackPathByKey = {};
  final Map<String, int> resolveCalls = {};
  final Map<String, AudioQuality> lastResolvedQuality = {};
  final Map<String, String Function(AudioQuality quality, int callNo)>
  customPathBuilder = {};
  int? actualBitrateOverride;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.high,
    bool hashOnly = false,
  }) async {
    final key = song.hash.isNotEmpty ? song.hash : song.id;
    final n = (resolveCalls[key] ?? 0) + 1;
    resolveCalls[key] = n;
    lastResolvedQuality[key] = quality;
    final path =
        customPathBuilder[key]?.call(quality, n) ??
        trackPathByKey['${key}_${quality.apiValue}'] ??
        trackPathByKey[key] ??
        '$key.mp3';
    return PlayUrl(
      url: origin.urlFor(path),
      hash: song.hash,
      actualBr:
          actualBitrateOverride ??
          (quality == AudioQuality.standard ? 128 : 320),
      actualFormat: quality == AudioQuality.lossless ? 'flac' : 'mp3',
    );
  }

  @override
  Future<NeteaseSongUrlResult> neteaseSongUrlDetailed(
    Song song, {
    AudioQuality quality = AudioQuality.high,
  }) async {
    final playUrl = await songUrl(song, quality: quality);
    return NeteaseSongUrlResult.success(playUrl);
  }

  @override
  Future<PlayUrl> cloudSongUrl(Song song) async {
    final key = song.hash.isNotEmpty ? song.hash : song.id;
    resolveCalls[key] = (resolveCalls[key] ?? 0) + 1;
    return PlayUrl(url: origin.urlFor('$key.mp3'), hash: song.hash);
  }

  @override
  Future<SongClimax?> songClimax(String hash) async => null;

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];

  @override
  Future<List<Song>> personalFm({
    String? hash,
    String? songId,
    int? playtime,
    bool isOverplay = false,
  }) async => const [];
}

Uint8List _deterministicBytes(int length, {int seed = 17}) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i * 31 + seed) & 0xFF;
  }
  return out;
}

Song _song(
  String id, {
  SongSource source = SongSource.kugou,
  Duration duration = const Duration(seconds: 60),
  bool isCloudDrive = false,
}) => Song(
  id: id,
  hash: source == SongSource.netease ? 'ne_$id' : 'H_$id',
  title: 'Song $id',
  artist: 'Artist $id',
  source: source,
  duration: duration,
  isCloudDrive: isCloudDrive,
);

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('computePrebufferTargetBytes', () {
    test('按音质、码率和网络类型控制首段缓冲量，无网络跳过', () {
      expect(
        computePrebufferTargetBytes(
          quality: AudioQuality.standard,
          network: QualityNetworkKind.none,
        ),
        0,
      );

      final wifi128 = computePrebufferTargetBytes(
        quality: AudioQuality.standard,
        network: QualityNetworkKind.wifi,
        actualBitrate: 128,
      );
      final wifi128Bps = computePrebufferTargetBytes(
        quality: AudioQuality.standard,
        network: QualityNetworkKind.wifi,
        actualBitrate: 128000,
      );
      expect(wifi128, wifi128Bps);
      expect(wifi128, inInclusiveRange(192 * 1024, 320 * 1024));

      final wifi320 = computePrebufferTargetBytes(
        quality: AudioQuality.high,
        network: QualityNetworkKind.wifi,
        actualBitrate: 320,
      );
      expect(wifi320, inInclusiveRange(256 * 1024, 512 * 1024));

      final wifiFlac = computePrebufferTargetBytes(
        quality: AudioQuality.lossless,
        network: QualityNetworkKind.wifi,
        actualBitrate: 960,
      );
      expect(wifiFlac, inInclusiveRange(512 * 1024, 1024 * 1024));

      final mobileFlac = computePrebufferTargetBytes(
        quality: AudioQuality.lossless,
        network: QualityNetworkKind.mobile,
        actualBitrate: 960,
      );
      expect(mobileFlac, lessThan(wifiFlac));
      expect(mobileFlac, inInclusiveRange(384 * 1024, 640 * 1024));
    });
  });

  group('下一首音频预缓冲端到端回归（真实本地 HTTP Server）', () {
    late _LocalAudioOriginServer origin;
    HttpOverrides? savedHttpOverrides;

    setUp(() async {
      savedHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues({});
      await PlaybackHistoryService().clear();
      await PlaybackStatsService().clear();
      origin = _LocalAudioOriginServer();
      await origin.start();
    });

    tearDown(() async {
      await origin.close();
      await PlaybackHistoryService().clear();
      await PlaybackStatsService().clear();
      HttpOverrides.global = savedHttpOverrides;
    });

    Future<
      ({
        PlayerController player,
        _HttpReadingFakePlayer fakeAudio,
        MusicAudioHandler handler,
        _FakeOriginMusicApi api,
        NextTrackPrebuffer prebuffer,
      })
    >
    createRig({
      QualityNetworkKind network = QualityNetworkKind.wifi,
      Duration connectTimeout = const Duration(seconds: 3),
      Duration stallTimeout = const Duration(seconds: 3),
      Duration totalTimeout = const Duration(seconds: 8),
      bool readFullStreamOnLoad = true,
      bool simulateHeadAndInitialProbe = false,
      Duration trackDuration = const Duration(seconds: 60),
    }) async {
      final api = _FakeOriginMusicApi(origin);
      final fakeAudio = _HttpReadingFakePlayer(
        durationValue: trackDuration,
        readFullStreamOnLoad: readFullStreamOnLoad,
        simulateHeadAndInitialProbe: simulateHeadAndInitialProbe,
      );
      final handler = MusicAudioHandler(player: fakeAudio);
      final prebuffer = NextTrackPrebuffer(
        enabledOverride: true,
        connectTimeout: connectTimeout,
        stallTimeout: stallTimeout,
        totalTimeout: totalTimeout,
      );
      final player = PlayerController(
        api,
        handler,
        nextTrackPrebuffer: prebuffer,
        networkProbe: _FixedNetworkProbe(network),
      );
      await player.settingsRestored;
      await player.setAudioQuality(AudioQuality.standard);
      await player.setAdaptiveQualityEnabled(false);
      return (
        player: player,
        fakeAudio: fakeAudio,
        handler: handler,
        api: api,
        prebuffer: prebuffer,
      );
    }

    for (final complete in [false, true]) {
      test('顺播写盘停滞时${complete ? '收齐的末块异步落盘' : '未收齐的副本停止积压'}', () async {
        final root = await Directory.systemTemp.createTemp('ka-slow-cache-');
        final directory = Completer<Directory>();
        final bytes = _deterministicBytes(1024 * 1024);
        final capture = PlaybackCapture(
          _song('B'),
          AudioQuality.standard,
          bytes.length + (complete ? 0 : 1),
          () => directory.future,
        );
        addTearDown(() async {
          if (!directory.isCompleted) directory.complete(root);
          await capture.discard();
          await root.delete(recursive: true);
        });
        expect(capture.start(), isTrue);
        capture.add(bytes);
        // 目录尚未就绪。只有后面还会收到数据时才需要限制积压。
        await capture.backpressure;
        if (!complete) capture.add([1]);
        capture.finish();
        directory.complete(root);
        final file = await capture.completed;
        if (complete) {
          expect(file, isNotNull);
          expect(listEquals(await file!.readAsBytes(), bytes), isTrue);
        } else {
          expect(file, isNull);
        }
        await capture.discard();
        expect(root.listSync(), isEmpty);
      });
    }

    test('顺播预缓冲命中，稳定播放后缓存成品复用同一份上游字节', () async {
      final bytes = _deterministicBytes(4 * 1024 * 1024)
        ..setAll(0, [0xff, 0xfb, 0x90, 0x64]);
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(65536),
      );
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: bytes,
        etag: '"version1"',
      );
      final rig = await createRig(simulateHeadAndInitialProbe: true);
      final root = await Directory.systemTemp.createTemp('ka-capture-');
      final service = _IsolatedStorage(root);
      final downloads = DownloadController(service, rig.api);
      rig.player.downloadController = downloads;
      addTearDown(() async {
        rig.player.dispose();
        await downloads.cancelActivePlayCache();
        downloads.dispose();
        service.dispose();
        await root.delete(recursive: true);
      });
      await downloads.initialize();
      final a = _song('A');
      final b = _song('B');
      await rig.player.playSong(a, queue: [a, b]);
      await _waitFor(() => rig.api.resolveCalls['H_B'] == 1);
      rig.fakeAudio.emitPosition(const Duration(seconds: 48));
      await _waitFor(() => rig.prebuffer.stats.readyCount == 1);
      await rig.player.next();
      expect(rig.prebuffer.stats.hits, 1);
      expect(downloads.playCacheEntries, isEmpty);
      await _waitFor(
        () => downloads.playCacheEntries.isNotEmpty,
        timeout: const Duration(seconds: 20),
      );
      final path = await downloads.localPathFor(b, AudioQuality.standard);
      expect(path, isNotNull);
      final published = downloads.playCacheEntries.single;
      expect(published.filePath, path);
      expect(published.size, bytes.length);
      expect(listEquals(await File(path!).readAsBytes(), bytes), isTrue);
      expect(
        listEquals(
          rig.fakeAudio.downloadedPayloads[rig.fakeAudio.loadedUrls.last],
          bytes,
        ),
        isTrue,
      );
      expect(origin.totalBytesSentFor('H_B.mp3'), bytes.length);
      expect(origin.requestsFor('H_B.mp3'), hasLength(2));
      await _waitFor(() => root.listSync().length == 1);
    });

    for (final scenario in [
      'seek',
      'version',
      'clear',
      'disabled',
      'switch',
      'lossless',
      'disconnect',
    ]) {
      test('顺播副本 $scenario 不发布缺失、错版、错音质或已撤销的内容', () async {
        final bytes = _deterministicBytes(1400 * 1024)
          ..setAll(0, [0xff, 0xfb, 0x90, 0x64]);
        final song = _song('B');
        final quality = scenario == 'lossless'
            ? AudioQuality.lossless
            : AudioQuality.standard;
        const name = 'H_B.mp3';
        origin.tracks[name] = _OriginTrackConfig(bytes: bytes, etag: '"v1"');
        final buffer = NextTrackPrebuffer(enabledOverride: true);
        final root = await Directory.systemTemp.createTemp('ka-stream-check-');
        final service = _IsolatedStorage(root);
        final downloads = DownloadController(
          service,
          _FakeOriginMusicApi(origin),
        );
        final client = HttpClient();
        addTearDown(() async {
          client.close(force: true);
          await buffer.dispose();
          await downloads.cancelActivePlayCache();
          downloads.dispose();
          service.dispose();
          await root.delete(recursive: true);
        });
        await downloads.initialize();
        await downloads.setPlayLosslessCacheLimit(8 * 1024 * 1024);
        buffer.start(
          NextTrackPrebufferTarget(
            trackKey: song.hash,
            requestedQuality: quality,
            plannedQuality: quality,
            effectiveQuality: quality,
            smartQualityEnabled: false,
            playUrl: PlayUrl(url: origin.urlFor(name), hash: song.hash),
            expiresAt: DateTime.now().add(const Duration(minutes: 1)),
          ),
          network: QualityNetworkKind.wifi,
        );
        await _waitFor(() => buffer.stats.readyCount == 1);
        final claim = (await buffer.claim(
          trackKey: song.hash,
          requestedQuality: quality,
          plannedQuality: quality,
          effectiveQuality: quality,
          smartQualityEnabled: false,
        ))!;
        final capture = buffer.capturePlayback(
          claim.sessionId,
          (size) => downloads.beginPlaybackCapture(song, quality, size),
        )!;
        if (scenario == 'version') {
          origin.tracks[name] = _OriginTrackConfig(
            bytes: _deterministicBytes(bytes.length, seed: 97),
            etag: '"v2"',
          );
        }
        if (scenario == 'disconnect') {
          origin.tracks[name] = _OriginTrackConfig(
            bytes: bytes,
            etag: '"v1"',
            chunkDelay: const Duration(milliseconds: 15),
          );
        }
        final request = await client.getUrl(Uri.parse(claim.proxyUrl));
        if (scenario == 'seek') {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=950000-');
        }
        final response = await request.close();
        if (scenario == 'disconnect') {
          final subscription = response.listen(null);
          client.close(force: true);
          await subscription.cancel();
        } else if (scenario == 'version') {
          // 模拟源站忽略 If-Range，仍返回长度相同、版本不同的后段。
          var received = 0;
          await expectLater(
            response.forEach((chunk) => received += chunk.length),
            throwsA(isA<HttpException>()),
          );
          expect(received, lessThanOrEqualTo(claim.prebufferedBytes));
        } else {
          final received = await response.fold<int>(
            0,
            (n, chunk) => n + chunk.length,
          );
          expect(received, bytes.length - (scenario == 'seek' ? 950000 : 0));
        }
        if (scenario == 'clear') await downloads.clearPlayCache();
        if (scenario == 'disabled') {
          await downloads.setPlayCacheLimit(0);
          expect(
            downloads.beginPlaybackCapture(song, quality, bytes.length),
            isNull,
          );
        }
        if (scenario == 'switch') buffer.releaseActive();
        await downloads
            .publishPlaybackCapture(capture)
            .timeout(const Duration(seconds: 4));
        expect(downloads.playCacheEntries, isEmpty);
        if (scenario == 'disconnect') {
          expect(origin.totalBytesSentFor(name), lessThan(bytes.length));
        }
        expect(root.listSync(), isEmpty);
      });
    }

    test('1-3. 正确触发、同曲去重、且正式播放逐字节复用（零重复下载）', () async {
      final bytesA = _deterministicBytes(400 * 1024, seed: 1);
      final bytesB = _deterministicBytes(600 * 1024, seed: 2);
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: bytesA,
        etag: '"etag-b-a"',
      );
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: bytesB,
        etag: '"etag-b-1"',
      );

      final rig = await createRig(simulateHeadAndInitialProbe: true);
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songB = _song('B');
      await rig.player.playSong(songA, queue: [songA, songB]);

      // 等原有地址预取写入 UrlWarmCache
      await _waitFor(() => (rig.api.resolveCalls['H_B'] ?? 0) == 1);

      // 剩余 30s：不在 10~15s 触发窗口内
      rig.fakeAudio.emitPosition(const Duration(seconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);
      expect(origin.requestsFor('H_B.mp3'), isEmpty);

      // 进入剩余 12s 窗口，多次 position tick 只触发一次预缓冲
      rig.fakeAudio.emitPosition(const Duration(seconds: 48));
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);

      expect(rig.player.nextTrackPrebufferStats.attempts, 1);
      // 复用了 UrlWarmCache，未重复解析 B 的地址
      expect(rig.api.resolveCalls['H_B'], 1);
      expect(origin.requestsFor('H_B.mp3').length, 1);
      final prebufReq = origin.requestsFor('H_B.mp3').single;
      expect(prebufReq.statusCode, HttpStatus.partialContent);
      expect(prebufReq.start, 0);
      final expectedPrefix = computePrebufferTargetBytes(
        quality: AudioQuality.standard,
        network: QualityNetworkKind.wifi,
        actualBitrate: 128,
      );
      expect(prebufReq.bytesWritten, expectedPrefix);

      // Song A 自然结束 -> 自动切到 Song B（等待切源完成并稳定播放）
      rig.fakeAudio.completeCurrentTrack();
      await _waitFor(
        () =>
            rig.handler.loadedSong?.hash == songB.hash &&
            rig.player.isPlaying &&
            !rig.player.isPreparing,
      );

      // 验证正式播放走本地回环代理且逐字节完整一致
      final bUrl = rig.fakeAudio.loadedUrls.last;
      expect(bUrl, startsWith('http://127.0.0.1:'));
      expect(bUrl, endsWith('.mp3'));
      expect(rig.fakeAudio.downloadedPayloads[bUrl], equals(bytesB));

      // 核心取证：源站仅收到 prefix [0..N-1] 和 continuation [N..end]，总流量严格等于文件大小（0 重复字节）
      final bReqs = origin.requestsFor('H_B.mp3');
      expect(bReqs.length, 2);
      expect(bReqs[0].rangeHeader, 'bytes=0-${expectedPrefix - 1}');
      expect(
        bReqs[1].rangeHeader,
        'bytes=$expectedPrefix-${bytesB.length - 1}',
      );
      expect(origin.totalBytesSentFor('H_B.mp3'), bytesB.length);
      expect(rig.player.nextTrackPrebufferStats.hits, 1);
      expect(
        rig.player.nextTrackPrebufferStats.totalBytesServedFromBuffer,
        greaterThanOrEqualTo(expectedPrefix),
      );
      expect(
        rig.player.nextTrackPrebufferStats.totalBytesProxiedUpstream,
        bytesB.length - expectedPrefix,
      );
      // 未重复请求 B 的地址
      expect(rig.api.resolveCalls['H_B'], 1);
    });

    test('排除场景：随机/单曲循环/云盘/本地缓存/睡眠播完即停/当前曲缓冲不足/无网均不预缓冲', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(256 * 1024),
      );
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(400 * 1024),
      );
      origin.tracks['H_CLOUD.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(400 * 1024),
      );

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songB = _song('B');

      // 1) 随机模式不触发
      rig.player.playbackMode = PlaybackMode.shuffle;
      await rig.player.playSong(songA, queue: [songA, songB]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);

      // 2) 单曲循环不触发
      rig.player.playbackMode = PlaybackMode.singleLoop;
      rig.fakeAudio.emitPosition(const Duration(seconds: 51));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);

      // 3) 切回列表循环，但当前曲剩余缓冲不足（仅超前 2s < 6s）时不抢带宽
      rig.player.playbackMode = PlaybackMode.playlistLoop;
      rig.fakeAudio.setBuffered(const Duration(seconds: 52));
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);

      // 4) 睡眠定时「播完当前曲即停」不触发
      rig.fakeAudio.setBuffered(const Duration(seconds: 60));
      rig.player.setSleepTimer(
        const Duration(seconds: 5),
        finishCurrentSong: true,
      );
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);
      rig.player.cancelSleepTimer();

      // 5) 下一首为云盘歌曲不触发
      final cloudSong = _song('CLOUD', isCloudDrive: true);
      await rig.player.playSong(songA, queue: [songA, cloudSong]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);

      // 6) 下一首已有本地下载/缓存文件时跳过网络预缓冲
      final downloads = _StubDownloadController();
      downloads.localPaths['H_B_${AudioQuality.standard.apiValue}'] =
          '/tmp/already_cached_b.mp3';
      rig.player.downloadController = downloads;
      await rig.player.playSong(songA, queue: [songA, songB]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rig.player.nextTrackPrebufferStats.attempts, 0);
      expect(origin.requestsFor('H_B.mp3'), isEmpty);

      // 7) 断网时不触发
      final offlineRig = await createRig(network: QualityNetworkKind.none);
      addTearDown(() async => offlineRig.player.dispose());
      await offlineRig.player.playSong(songA, queue: [songA, songB]);
      offlineRig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(offlineRig.player.nextTrackPrebufferStats.attempts, 0);
    });

    test('4. 队列变化（插入下一首/删除下一首）后旧任务立即失效并释放缓冲', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(500 * 1024),
      );
      origin.tracks['H_C.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(500 * 1024),
      );

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songB = _song('B');
      final songC = _song('C');
      await rig.player.playSong(songA, queue: [songA, songB]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);
      expect(
        rig.player.nextTrackPrebufferStats.preparedBufferedBytes,
        greaterThan(0),
      );

      // 插入待播下一首 C -> 旧 B 的预缓冲必须失效释放
      await rig.player.addToQueue(songC);
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);
      expect(rig.prebuffer.matchesPreparedTrack('H_B'), isFalse);

      // 移除待播后恢复 B，再删除队列中的 B -> 同样失效
      await rig.player.removePendingAt(0);
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 2);
      await rig.player.removeQueueAt(1);
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);
    });

    test('5. 连续快速切歌不会串音、不播放错误歌曲且旧代理资源正确清理', () async {
      for (final id in ['A', 'B', 'C', 'D', 'E']) {
        origin.tracks['H_$id.mp3'] = _OriginTrackConfig(
          bytes: _deterministicBytes(350 * 1024, seed: id.codeUnitAt(0)),
        );
      }

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      final songs = ['A', 'B', 'C', 'D', 'E'].map(_song).toList();
      await rig.player.playSong(songs[0], queue: songs);
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);

      // 连续快速切 3 次：A -> B -> C -> D
      final f1 = rig.player.next();
      final f2 = rig.player.next();
      final f3 = rig.player.next();
      await Future.wait([f1, f2, f3]);

      expect(rig.player.currentSong?.hash, songs[3].hash);
      expect(rig.handler.loadedSong?.hash, songs[3].hash);
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);
      expect(rig.player.nextTrackPrebufferStats.openUpstreamRequests, 0);
    });

    test(
      '6. 预缓冲失败（500 / 不支持 Range 的 200 / 403 过期直链 / 代理加载失败）均无感回退正常起播',
      () async {
        // 6A: 服务器不支持 Range，返回 2MB 的 200 OK -> 响应头阶段立即中止，正式播放回退直链
        final nonRangeBytes = _deterministicBytes(1500 * 1024, seed: 11);
        origin.tracks['H_A.mp3'] = _OriginTrackConfig(
          bytes: _deterministicBytes(200 * 1024),
        );
        origin.tracks['H_NR.mp3'] = _OriginTrackConfig(
          bytes: nonRangeBytes,
          supportRange: false,
        );

        final rig = await createRig();
        addTearDown(() async => rig.player.dispose());

        final songA = _song('A');
        final songNR = _song('NR');
        await rig.player.playSong(songA, queue: [songA, songNR]);
        rig.fakeAudio.emitPosition(const Duration(seconds: 49));
        await _waitFor(
          () => rig.player.nextTrackPrebufferStats.nonRangeSkips == 1,
        );
        expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);

        rig.fakeAudio.completeCurrentTrack();
        await _waitFor(
          () =>
              rig.handler.loadedSong?.hash == songNR.hash &&
              rig.player.isPlaying &&
              !rig.player.isPreparing,
        );
        expect(rig.fakeAudio.loadedUrls.last, origin.urlFor('H_NR.mp3'));

        // 6B: 预缓冲 403（签名过期）-> 自动淘汰 UrlWarmCache，正式切歌重新解析新直链并正常起播
        final validBytes = _deterministicBytes(300 * 1024, seed: 22);
        origin.tracks['H_EXP_dead.mp3'] = _OriginTrackConfig(
          bytes: validBytes,
          statusCodeOverride: HttpStatus.forbidden,
        );
        origin.tracks['H_EXP_fresh.mp3'] = _OriginTrackConfig(
          bytes: validBytes,
        );
        rig.api.customPathBuilder['H_EXP'] = (_, callNo) =>
            callNo == 1 ? 'H_EXP_dead.mp3' : 'H_EXP_fresh.mp3';

        final songExp = _song('EXP');
        await rig.player.playSong(songA, queue: [songA, songExp]);
        await _waitFor(() => (rig.api.resolveCalls['H_EXP'] ?? 0) == 1);
        rig.fakeAudio.emitPosition(const Duration(seconds: 49));
        await _waitFor(() => rig.player.nextTrackPrebufferStats.failures >= 1);

        rig.fakeAudio.completeCurrentTrack();
        await _waitFor(
          () =>
              rig.handler.loadedSong?.hash == songExp.hash &&
              rig.player.isPlaying &&
              !rig.player.isPreparing,
        );
        expect(rig.api.resolveCalls['H_EXP'], 2);
        expect(rig.fakeAudio.loadedUrls.last, origin.urlFor('H_EXP_fresh.mp3'));

        // 6C: 代理加载异常时自动释放代理并无感回退直链一次
        final fallbackBytes = _deterministicBytes(400 * 1024, seed: 33);
        origin.tracks['H_FB.mp3'] = _OriginTrackConfig(bytes: fallbackBytes);
        final songFb = _song('FB');
        await rig.player.playSong(songA, queue: [songA, songFb]);
        rig.fakeAudio.emitPosition(const Duration(seconds: 49));
        await _waitFor(
          () => rig.player.nextTrackPrebufferStats.readyCount == 1,
        );

        rig.fakeAudio.failNextProxyLoad = true;
        rig.fakeAudio.completeCurrentTrack();
        await _waitFor(
          () =>
              rig.handler.loadedSong?.hash == songFb.hash &&
              rig.player.isPlaying &&
              !rig.player.isPreparing,
        );
        expect(rig.fakeAudio.loadedUrls.last, origin.urlFor('H_FB.mp3'));
        expect(rig.player.nextTrackPrebufferStats.activeBufferedBytes, 0);
      },
    );

    test('7. 预缓冲未完成时当前曲自然结束：已收响应头无缝提升、未收响应头立即取消不阻塞', () async {
      // 7A: 慢流已收到 206 响应头但在途 -> 无缝提升，逐字节完整且零重复下载
      final slowBytes = _deterministicBytes(500 * 1024, seed: 44);
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_SLOW.mp3'] = _OriginTrackConfig(
        bytes: slowBytes,
        chunkSize: 32 * 1024,
        chunkDelay: const Duration(milliseconds: 45),
      );

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songSlow = _song('SLOW');
      await rig.player.playSong(songA, queue: [songA, songSlow]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      // 等客户端确认已收到 206 响应头及首批字节，且整段前缀仍在流式到达中
      await _waitFor(
        () =>
            rig.player.nextTrackPrebufferStats.preparedBufferedBytes > 0 &&
            rig.prebuffer.isPreparing,
      );
      expect(rig.prebuffer.isPreparing, isTrue);

      rig.fakeAudio.completeCurrentTrack();
      await _waitFor(
        () =>
            rig.handler.loadedSong?.hash == songSlow.hash &&
            rig.player.isPlaying &&
            !rig.player.isPreparing,
      );

      expect(rig.player.nextTrackPrebufferStats.inFlightHits, 1);
      final slowLoadedUrl = rig.fakeAudio.loadedUrls.last;
      expect(slowLoadedUrl, contains('/pb/'));
      expect(
        rig.fakeAudio.downloadedPayloads[slowLoadedUrl],
        equals(slowBytes),
      );
      expect(origin.totalBytesSentFor('H_SLOW.mp3'), slowBytes.length);

      // 7B: 响应头尚未返回即卡死 -> 切歌立即取消旧任务并直接回退直链（不阻塞）
      final hangBytes = _deterministicBytes(250 * 1024, seed: 55);
      origin.tracks['H_HANG.mp3'] = _OriginTrackConfig(
        bytes: hangBytes,
        hangBeforeHeaders: true,
      );
      final songHang = _song('HANG');
      await rig.player.playSong(songA, queue: [songA, songHang]);
      final entered = origin.waitForRequestEntered();
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await entered;

      // 解除源站挂起用于正式直连播放
      origin.tracks['H_HANG.mp3'] = _OriginTrackConfig(bytes: hangBytes);
      rig.fakeAudio.completeCurrentTrack();
      await _waitFor(
        () =>
            rig.handler.loadedSong?.hash == songHang.hash &&
            rig.player.isPlaying &&
            !rig.player.isPreparing,
      );
      expect(rig.fakeAudio.loadedUrls.last, origin.urlFor('H_HANG.mp3'));
      expect(
        rig.player.nextTrackPrebufferStats.cancellations,
        greaterThanOrEqualTo(1),
      );
    });

    test('8. 音质或智能音质策略变化后旧预缓冲不被错误复用', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_B_std.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(450 * 1024, seed: 1),
      );
      origin.tracks['H_B_high.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(450 * 1024, seed: 2),
      );

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());
      rig.api.trackPathByKey['H_B_${AudioQuality.standard.apiValue}'] =
          'H_B_std.mp3';
      rig.api.trackPathByKey['H_B_${AudioQuality.high.apiValue}'] =
          'H_B_high.mp3';

      final songA = _song('A');
      final songB = _song('B');
      await rig.player.playSong(songA, queue: [songA, songB]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);

      // 切换音质到 high -> 旧 standard 预缓冲必须失效
      await rig.player.setAudioQuality(AudioQuality.high);
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);

      rig.fakeAudio.completeCurrentTrack();
      await _waitFor(
        () =>
            rig.handler.loadedSong?.hash == songB.hash &&
            rig.player.isPlaying &&
            !rig.player.isPreparing,
      );
      expect(rig.api.lastResolvedQuality['H_B'], AudioQuality.high);
      expect(rig.fakeAudio.loadedUrls.last, origin.urlFor('H_B_high.mp3'));
      expect(rig.player.nextTrackPrebufferStats.hits, 0);
    });

    test('9. 网络超时后底层 TCP 连接真正断开并释放资源', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_STALL.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(500 * 1024),
        stallAfterBytes: 16 * 1024,
      );

      final rig = await createRig(
        connectTimeout: const Duration(milliseconds: 500),
        stallTimeout: const Duration(milliseconds: 250),
        totalTimeout: const Duration(seconds: 2),
      );
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songStall = _song('STALL');
      await rig.player.playSong(songA, queue: [songA, songStall]);
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));

      await origin.waitForEarlyDisconnect().timeout(const Duration(seconds: 3));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.timeouts >= 1);
      expect(origin.disconnectedEarlyCount, greaterThanOrEqualTo(1));
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);
      expect(rig.player.nextTrackPrebufferStats.openUpstreamRequests, 0);
    });

    test('10-11. 不提前写入播放历史、统计、系统媒体信息，也不提前消费待播队列', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_NEXT.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(450 * 1024),
      );
      origin.tracks['H_C.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(450 * 1024),
      );

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songNext = _song('NEXT');
      final songC = _song('C');
      await rig.player.playSong(songA, queue: [songA, songC]);
      await rig.player.addToQueue(songNext);
      expect(rig.player.pendingSongs.map((s) => s.hash), [songNext.hash]);

      // 触发预缓冲并等待就绪
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // 此时仍在播放 Song A：不得提前修改媒体信息、历史、统计或消费 pendingSongs
      expect(rig.handler.mediaItem.value?.id, songA.hash);
      expect(rig.player.pendingSongs.map((s) => s.hash), [songNext.hash]);
      final historyService = PlaybackHistoryService();
      final statsService = PlaybackStatsService();
      final historyBefore = await historyService.getHistory();
      expect(historyBefore.any((e) => e.hash == songNext.hash), isFalse);
      final statsBefore = await statsService.getStats();
      expect(
        statsBefore.songPlayCount[PlaybackStatsService.songKeyFor(songNext)],
        isNull,
      );

      // 真正自然切歌到 songNext 后，才消费 pendingSongs 并更新媒体信息/历史/统计
      final revision = PlaybackHistoryService.revision.value;
      rig.fakeAudio.completeCurrentTrack();
      await _waitFor(
        () =>
            rig.handler.loadedSong?.hash == songNext.hash &&
            rig.player.isPlaying &&
            !rig.player.isPreparing,
      );
      // 换源时引擎可以沿用上一首的 playing，装入完成后才开始稳定窗口。
      await _waitFor(() => PlaybackHistoryService.revision.value > revision);

      expect(rig.handler.mediaItem.value?.id, songNext.hash);
      expect(rig.player.pendingSongs, isEmpty);
      final historyAfter = await historyService.getHistory();
      expect(historyAfter.any((e) => e.hash == songNext.hash), isTrue);
      final statsAfter = await statsService.getStats();
      expect(
        statsAfter.songPlayCount[PlaybackStatsService.songKeyFor(songNext)],
        1,
      );
    });

    test('12. 播放器销毁后关闭本地代理、取消在途任务且无遗留资源', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(450 * 1024),
      );
      origin.tracks['H_C.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(450 * 1024),
        hangBeforeHeaders: true,
      );

      final rig = await createRig();
      final songA = _song('A');
      final songB = _song('B');
      final songC = _song('C');
      await rig.player.playSong(songA, queue: [songA, songB, songC]);

      // 让 B 走代理并激活本地 HttpServer
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);
      rig.fakeAudio.completeCurrentTrack();
      await _waitFor(
        () =>
            rig.handler.loadedSong?.hash == songB.hash &&
            rig.player.isPlaying &&
            !rig.player.isPreparing,
      );
      final activeProxyUrl = rig.fakeAudio.loadedUrls.last;
      expect(rig.player.nextTrackPrebufferStats.isServerRunning, isTrue);

      // 再让 C 进入在途预缓冲，然后直接 dispose()
      final entered = origin.waitForRequestEntered();
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await entered;

      rig.player.dispose();
      await _waitFor(() => !rig.prebuffer.stats.isServerRunning);
      expect(rig.prebuffer.stats.preparedBufferedBytes, 0);
      expect(rig.prebuffer.stats.activeBufferedBytes, 0);
      expect(rig.prebuffer.stats.openUpstreamRequests, 0);

      // 销毁后旧代理端口已关闭
      final client = HttpClient();
      try {
        await expectLater(
          client.getUrl(Uri.parse(activeProxyUrl)),
          throwsA(isA<SocketException>()),
        );
      } finally {
        client.close(force: true);
      }
    });

    test('13. 长时间连续播放（20 首连切）无资源累积且每首零重复下载', () async {
      const totalSongs = 21;
      const trackSize = 420 * 1024;
      final songs = List<Song>.generate(totalSongs, (i) => _song('L$i'));
      for (var i = 0; i < totalSongs; i++) {
        origin.tracks['H_L$i.mp3'] = _OriginTrackConfig(
          bytes: _deterministicBytes(trackSize, seed: i + 3),
        );
      }

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      await rig.player.playSong(songs.first, queue: songs);
      for (var i = 1; i < totalSongs; i++) {
        rig.fakeAudio.emitPosition(const Duration(seconds: 49));
        await _waitFor(
          () => rig.player.nextTrackPrebufferStats.readyCount == i,
        );

        rig.fakeAudio.completeCurrentTrack();
        await _waitFor(
          () =>
              rig.handler.loadedSong?.hash == songs[i].hash &&
              rig.player.isPlaying &&
              !rig.player.isPreparing,
        );

        final stats = rig.player.nextTrackPrebufferStats;
        // 严格 O(1) 内存上限：单首在播前缀 <= 320 KiB，待播已清空
        expect(stats.activeBufferedBytes, lessThanOrEqualTo(320 * 1024));
        expect(stats.preparedBufferedBytes, 0);
        expect(stats.openUpstreamRequests, 0);
        // 每一首源站发送字节数严格等于文件大小（零重复下载）
        expect(origin.totalBytesSentFor('H_L$i.mp3'), trackSize);
      }

      expect(rig.player.nextTrackPrebufferStats.hits, totalSongs - 1);
    });

    test('额外生命周期：拖动出窗口 / 暂停 / 缓冲卡顿均会及时释放预缓冲', () async {
      origin.tracks['H_A.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(200 * 1024),
      );
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(500 * 1024),
      );

      final rig = await createRig();
      addTearDown(() async => rig.player.dispose());

      final songA = _song('A');
      final songB = _song('B');
      await rig.player.playSong(songA, queue: [songA, songB]);

      // 进入窗口触发预缓冲
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 1);
      expect(
        rig.player.nextTrackPrebufferStats.preparedBufferedBytes,
        greaterThan(0),
      );

      // 拖回到 10s（剩余 50s > 25s 阈值）-> 释放旧预缓冲
      await rig.player.seek(const Duration(seconds: 10));
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);

      // 再次拖入窗口并收到稳定进度 tick -> 重新触发
      await rig.player.seek(const Duration(seconds: 49));
      rig.fakeAudio.emitPosition(const Duration(seconds: 49));
      await _waitFor(() => rig.player.nextTrackPrebufferStats.readyCount == 2);
      expect(
        rig.player.nextTrackPrebufferStats.preparedBufferedBytes,
        greaterThan(0),
      );

      // 暂停 -> 释放预缓冲
      await rig.player.pause();
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);

      // 恢复后再次触发在途预缓冲，若当前曲发生卡顿（buffering）-> 立即中止预缓冲
      origin.tracks['H_B.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(500 * 1024),
        hangBeforeHeaders: true,
      );
      await rig.player.play();
      final entered = origin.waitForRequestEntered();
      rig.fakeAudio.emitPosition(const Duration(seconds: 50));
      await entered;
      expect(rig.prebuffer.isPreparing, isTrue);

      rig.fakeAudio.emitProcessingState(
        ProcessingState.buffering,
        playing: true,
      );
      await _waitFor(() => !rig.prebuffer.isPreparing);
      expect(rig.prebuffer.isPreparing, isFalse);
      expect(rig.player.nextTrackPrebufferStats.preparedBufferedBytes, 0);
    });

    test('在播代理下游暂停读取产生背压时，releaseActive 立即回收上游请求与计数归零', () async {
      final largePayload = _deterministicBytes(16 * 1024 * 1024, seed: 77);
      origin.tracks['H_BP.mp3'] = _OriginTrackConfig(
        bytes: largePayload,
        chunkSize: 65536,
        etag: '"etag-bp"',
      );

      final prebuffer = NextTrackPrebuffer(enabledOverride: true);
      addTearDown(() async => prebuffer.dispose());

      prebuffer.start(
        NextTrackPrebufferTarget(
          trackKey: 'H_BP',
          requestedQuality: AudioQuality.standard,
          plannedQuality: AudioQuality.standard,
          effectiveQuality: AudioQuality.standard,
          smartQualityEnabled: false,
          playUrl: PlayUrl(
            url: origin.urlFor('H_BP.mp3'),
            hash: 'H_BP',
            actualBr: 128,
            actualFormat: 'mp3',
          ),
          expiresAt: DateTime.now().add(const Duration(minutes: 5)),
        ),
        network: QualityNetworkKind.wifi,
      );
      await _waitFor(() => prebuffer.stats.readyCount == 1);

      final claim = await prebuffer.claim(
        trackKey: 'H_BP',
        requestedQuality: AudioQuality.standard,
        plannedQuality: AudioQuality.standard,
        effectiveQuality: AudioQuality.standard,
        smartQualityEnabled: false,
      );
      expect(claim, isNotNull);

      final proxyUri = Uri.parse(claim!.proxyUrl);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(proxyUri);
      final resp = await req.close();
      expect(resp.statusCode, HttpStatus.ok);

      // 立即暂停下游读取，填满回环 TCP 发送缓冲制造真实背压，使上游续传挂在 flush。
      final sub = resp.listen((_) {});
      sub.pause();
      await _waitFor(() => prebuffer.stats.openUpstreamRequests == 1);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(prebuffer.stats.openUpstreamRequests, 1);

      // 释放当前在播代理会话：无需等下游关闭连接，必须立即退出续传循环并把在途上游请求归零。
      prebuffer.releaseActive(onlySessionId: claim.sessionId);
      await _waitFor(() => prebuffer.stats.openUpstreamRequests == 0);
      expect(prebuffer.stats.openUpstreamRequests, 0);
      expect(prebuffer.stats.activeBufferedBytes, 0);

      await sub.cancel();
    });

    test('上游返回非 identity Content-Encoding 时放弃预缓冲并回退直连', () async {
      origin.tracks['H_GZIP.mp3'] = _OriginTrackConfig(
        bytes: _deterministicBytes(256 * 1024, seed: 83),
        contentEncoding: 'gzip',
      );

      final prebuffer = NextTrackPrebuffer(enabledOverride: true);
      addTearDown(() async => prebuffer.dispose());

      prebuffer.start(
        NextTrackPrebufferTarget(
          trackKey: 'H_GZIP',
          requestedQuality: AudioQuality.standard,
          plannedQuality: AudioQuality.standard,
          effectiveQuality: AudioQuality.standard,
          smartQualityEnabled: false,
          playUrl: PlayUrl(
            url: origin.urlFor('H_GZIP.mp3'),
            hash: 'H_GZIP',
            actualBr: 128,
            actualFormat: 'mp3',
          ),
          expiresAt: DateTime.now().add(const Duration(minutes: 5)),
        ),
        network: QualityNetworkKind.wifi,
      );

      await _waitFor(
        () => prebuffer.stats.failures >= 1 && !prebuffer.isPreparing,
      );
      expect(prebuffer.stats.readyCount, 0);
      expect(prebuffer.stats.preparedBufferedBytes, 0);
      final claim = await prebuffer.claim(
        trackKey: 'H_GZIP',
        requestedQuality: AudioQuality.standard,
        plannedQuality: AudioQuality.standard,
        effectiveQuality: AudioQuality.standard,
        smartQualityEnabled: false,
      );
      expect(claim, isNull);
    });

    test('默认平台策略仅在 Android 启用（非 Android 保持原播放链路）', () async {
      final defaultInstance = NextTrackPrebuffer();
      addTearDown(() async => defaultInstance.dispose());
      expect(defaultInstance.isSupported, Platform.isAndroid);
    });
  });
}
