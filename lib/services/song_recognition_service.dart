import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';

import '../config/app_config.dart';
import '../core/api_client.dart';
import '../models/music_models.dart';
import 'music_api.dart';

enum RecognitionPermissionStatus {
  granted,
  denied,
  permanentlyDenied,
  restricted,
}

class AudioCaptureChunk {
  const AudioCaptureChunk({required this.pcm, required this.rms});

  final Uint8List pcm;
  final double rms;
}

abstract interface class AudioCaptureSource {
  Future<bool> isSupported();

  Future<RecognitionPermissionStatus> checkPermission();

  Future<RecognitionPermissionStatus> requestPermission();

  Future<bool> start({
    int sampleRate = 8000,
    int channels = 1,
    String? sessionId,
  });

  Future<bool> stop({String? sessionId});

  Stream<AudioCaptureChunk> get chunks;
}

class PlatformAudioCaptureSource implements AudioCaptureSource {
  PlatformAudioCaptureSource({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ??
           const MethodChannel('com.hoilai.mm.music/song_recognition'),
       _events = eventChannel?.receiveBroadcastStream() ?? _platformEvents;

  // 同名 EventChannel 只有一个消息处理器。共用广播流，最后一个订阅者
  // 离开才取消原生监听，每个采集源仍按自己的 sessionId 过滤事件。
  static final _platformEvents = const EventChannel(
    'com.hoilai.mm.music/song_recognition_stream',
  ).receiveBroadcastStream();

  final MethodChannel _methodChannel;
  final Stream<dynamic> _events;
  Stream<AudioCaptureChunk>? _chunks;

  @override
  Future<bool> isSupported() async {
    try {
      return await _methodChannel.invokeMethod<bool>('isSupported') ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<RecognitionPermissionStatus> checkPermission() async {
    return _permissionStatus(await _invokePermission('checkPermission'));
  }

  @override
  Future<RecognitionPermissionStatus> requestPermission() async {
    return _permissionStatus(await _invokePermission('requestPermission'));
  }

  Future<String?> _invokePermission(String method) async {
    try {
      return await _methodChannel.invokeMethod<String>(method);
    } on MissingPluginException {
      return 'denied';
    } catch (_) {
      return 'denied';
    }
  }

  RecognitionPermissionStatus _permissionStatus(String? value) {
    return switch (value) {
      'granted' => RecognitionPermissionStatus.granted,
      'permanentlyDenied' => RecognitionPermissionStatus.permanentlyDenied,
      'restricted' => RecognitionPermissionStatus.restricted,
      _ => RecognitionPermissionStatus.denied,
    };
  }

  @override
  Stream<AudioCaptureChunk> get chunks {
    return _chunks ??= _events
        .map<dynamic>((event) {
          final row = asMap(event);
          final eventSessionId = asString(row['sessionId']);
          if (eventSessionId != null &&
              _sessionId != null &&
              eventSessionId != _sessionId) {
            return null;
          }
          if (row['type'] == 'error') {
            throw PlatformException(
              code: asString(row['code']) ?? 'CAPTURE_ERROR',
              message: asString(row['message']) ?? '麦克风采集失败',
            );
          }
          if (row['type'] == 'cancelled') {
            throw PlatformException(
              code: 'CAPTURE_CANCELLED',
              details: row['code'],
              message: asString(row['message']) ?? '识曲采集已取消',
            );
          }
          if (row['type'] != 'chunk') {
            throw const FormatException('识曲采集事件类型无效');
          }
          final rawPcm = row['pcm'];
          final pcm = rawPcm is Uint8List
              ? rawPcm
              : rawPcm is List
              ? Uint8List.fromList(rawPcm.whereType<int>().toList())
              : Uint8List(0);
          final rawRms = row['rms'];
          final rms = rawRms is num
              ? rawRms.toDouble()
              : double.tryParse(asString(rawRms) ?? '') ?? 0.0;
          return AudioCaptureChunk(
            pcm: pcm,
            rms: rms.clamp(0.0, 1.0).toDouble(),
          );
        })
        .where((event) => event is AudioCaptureChunk)
        .cast<AudioCaptureChunk>();
  }

  String? _sessionId;

  @override
  Future<bool> start({
    int sampleRate = 8000,
    int channels = 1,
    String? sessionId,
  }) async {
    _sessionId = sessionId;
    return await _methodChannel.invokeMethod<bool>('start', {
          'sampleRate': sampleRate,
          'channels': channels,
          'sessionId': ?sessionId,
        }) ??
        false;
  }

  @override
  Future<bool> stop({String? sessionId}) async {
    try {
      final stopped =
          await _methodChannel.invokeMethod<bool>('stop', {
            'sessionId': ?sessionId,
          }) ??
          false;
      if (sessionId == null || sessionId == _sessionId) _sessionId = null;
      return stopped;
    } on MissingPluginException {
      if (sessionId == null || sessionId == _sessionId) _sessionId = null;
      return false;
    }
  }

  Future<bool> openSettings() => openAppSettings();
}

class SongRecognitionCandidate {
  const SongRecognitionCandidate({
    required this.song,
    required this.timeOffsetMs,
    required this.rank,
    this.versionSuffix,
    this.rawAlbumName,
  });

  final Song song;
  final int timeOffsetMs;
  final int rank;
  final String? versionSuffix;
  final String? rawAlbumName;

  bool get hasPlayableHash => song.hash.trim().isNotEmpty;

  SongRecognitionCandidate copyWith({Song? song}) {
    return SongRecognitionCandidate(
      song: song ?? this.song,
      timeOffsetMs: timeOffsetMs,
      rank: rank,
      versionSuffix: versionSuffix,
      rawAlbumName: rawAlbumName,
    );
  }
}

class SongRecognitionResult {
  const SongRecognitionResult({
    required this.candidates,
    required this.pcmSeconds,
    required this.elapsedMs,
  });

  final List<SongRecognitionCandidate> candidates;
  final int pcmSeconds;
  final int elapsedMs;
}

abstract interface class SongRecognitionProvider {
  Future<SongRecognitionResult> recognize(
    Uint8List pcmBytes, {
    int sampleRate = 8000,
    int channels = 1,
    Future<void>? cancelToken,
  });
}

class KugouAudioMatchProvider implements SongRecognitionProvider {
  KugouAudioMatchProvider(this._client, {this.timeout, Uri? uploadEndpoint})
    : _uploadEndpoint = uploadEndpoint;

  final ApiClient _client;
  final Duration? timeout;
  final Uri? _uploadEndpoint;

  @override
  Future<SongRecognitionResult> recognize(
    Uint8List pcmBytes, {
    int sampleRate = 8000,
    int channels = 1,
    Future<void>? cancelToken,
  }) async {
    if (sampleRate != 8000 || channels != 1) {
      final bytesPerSecond = sampleRate > 0 && channels > 0
          ? sampleRate * 2 * channels
          : 1;
      return SongRecognitionResult(
        candidates: const [],
        pcmSeconds: pcmBytes.length ~/ bytesPerSecond,
        elapsedMs: 0,
      );
    }
    _ensureSecureUploadEndpoint();
    final stopwatch = Stopwatch()..start();
    final response = await _client.postMultipartBytes(
      '/audio/match',
      fieldName: 'file',
      bytes: pcmBytes,
      filename: 'sample.pcm',
      contentType: http.MediaType('application', 'octet-stream'),
      cancelToken: cancelToken,
      timeout: timeout,
      attachCookie: true,
      unwrap: false,
      requireStatus200: true,
    );
    stopwatch.stop();
    final json = _decodeResponse(response);
    final status = asInt(json['status']);
    final errorCode = asInt(json['error_code']);
    if (status != 1 || errorCode != 0) {
      throw ApiException(
        '识曲服务返回失败（status=${status ?? 'unknown'}, '
        'error_code=${errorCode ?? 'unknown'}）',
      );
    }
    final rawData = json['data'];
    if (rawData is! List) {
      throw const FormatException('识曲服务响应缺少候选数组');
    }
    final candidates = <SongRecognitionCandidate>[];
    for (var index = 0; index < rawData.length; index++) {
      final row = asMap(rawData[index]);
      final mixSongId = asString(row['mixsongid']);
      if (mixSongId == null) continue;
      final suffix = asString(row['songNameSuffix']);
      final songName = asString(row['songname']) ?? '未知歌曲';
      final title = suffix == null ? songName : '$songName $suffix';
      final singer = asString(row['singername']) ?? '未知艺人';
      final hash = _firstHash(row);
      final albumName = _albumName(row['album']);
      final duration = _duration(row);
      final songJson = <String, dynamic>{...row};
      final song = Song(
        id: mixSongId,
        albumAudioId: mixSongId,
        hash: hash,
        highHash: _hashString(row['hash_320']),
        losslessHash: _hashString(row['hash_flac']),
        albumId: asString(row['album_id']),
        title: title,
        artist: singer,
        coverUrl: normalizeImageUrl(asString(row['union_cover'])),
        duration: duration,
        releaseDate: releaseDateFromSongJson(songJson),
        albumName: albumName,
        artists: parseArtists(row, fallbackName: singer),
      );
      candidates.add(
        SongRecognitionCandidate(
          song: song,
          timeOffsetMs: _timeOffsetMs(row['timeoffset'], duration),
          rank: index + 1,
          versionSuffix: suffix,
          rawAlbumName: albumName,
        ),
      );
    }
    final pcmSeconds =
        asInt(json['pcm_second']) ?? (pcmBytes.length ~/ (sampleRate * 2));
    return SongRecognitionResult(
      candidates: List.unmodifiable(candidates),
      pcmSeconds: pcmSeconds,
      elapsedMs: stopwatch.elapsedMilliseconds,
    );
  }

  void _ensureSecureUploadEndpoint() {
    final uri = _uploadEndpoint ?? Uri.tryParse(AppConfig.effectiveBaseUrl);
    if (uri == null || uri.host.isEmpty) {
      throw ApiException('识曲服务地址无效，无法安全上传环境声');
    }
    final loopback =
        uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback)) {
      throw ApiException('识曲上传必须使用 HTTPS，已拒绝向远端明文发送环境声');
    }
  }

  Map<String, dynamic> _decodeResponse(Object? response) {
    if (response is http.Response) {
      if (response.statusCode != 200) {
        throw ApiException(
          '识曲服务 HTTP 状态码无效（${response.statusCode}）',
          statusCode: response.statusCode,
        );
      }
      try {
        return asMap(jsonDecode(response.body));
      } on FormatException {
        throw const FormatException('识曲服务响应不是有效 JSON');
      }
    }
    return asMap(response);
  }

  String? _hashString(Object? value) {
    if (value is! String) return null;
    final hash = value.trim();
    return hash.isEmpty ? null : hash;
  }

  String _firstHash(Map<String, dynamic> row) {
    for (final key in const [
      'hash',
      'hash_128',
      'hash_320',
      'hash_flac',
      'hash_sq',
      'hash_hq',
      'hash_lossless',
    ]) {
      final hash = _hashString(row[key]);
      if (hash != null) return hash;
    }
    return '';
  }

  Duration? _duration(Map<String, dynamic> row) {
    for (final key in const [
      'timelength',
      'timelength_128',
      'timelength_320',
      'timelength_flac',
      'timelength_sq',
      'timelength_hq',
    ]) {
      final value = row[key];
      final milliseconds = value is num
          ? value.toDouble()
          : double.tryParse(asString(value) ?? '');
      final duration =
          milliseconds != null &&
              milliseconds.isFinite &&
              milliseconds > 0 &&
              milliseconds <= 9223372036854775807
          ? Duration(milliseconds: milliseconds.round())
          : null;
      if (duration != null) return duration;
    }
    return null;
  }

  String? _albumName(Object? value) {
    final values = value is List ? value : [value];
    for (final item in values) {
      if (item is Map) {
        for (final key in const ['albumname', 'album_name', 'name']) {
          final name = _cleanAlbumText(item[key]);
          if (name != null) return name;
        }
      } else {
        final name = _cleanAlbumText(item);
        if (name != null) return name;
      }
    }
    return null;
  }

  String? _cleanAlbumText(Object? value) {
    if (value is! String) return null;
    final text = value.trim();
    if (text.isEmpty ||
        text == '()' ||
        text == '{}' ||
        text == '[]' ||
        RegExp(r'^\d+$').hasMatch(text) ||
        text.startsWith('{') ||
        text.startsWith('[') ||
        text.contains('\uFFFD') ||
        RegExp(r'(?:%[0-9A-Fa-f]{2}){2,}').hasMatch(text)) {
      return null;
    }
    return text;
  }

  int _timeOffsetMs(Object? value, Duration? duration) {
    final ticks = _numberAsDouble(value);
    if (ticks == null || !ticks.isFinite || ticks <= 0) return 0;
    // /audio/match returns timeoffset as 64 ms fingerprint frames.
    final scaled = ticks * 64;
    if (!scaled.isFinite || scaled > 9223372036854775807) return 0;
    final offsetMs = scaled.round();
    if (offsetMs <= 0 ||
        (duration != null && offsetMs >= duration.inMilliseconds)) {
      return 0;
    }
    return offsetMs;
  }

  double? _numberAsDouble(Object? value) {
    if (value is num) return value.toDouble();
    return double.tryParse(asString(value) ?? '');
  }
}

class SongMatchResolver {
  SongMatchResolver({MusicApi? musicApi}) : _musicApi = musicApi;

  final MusicApi? _musicApi;

  Future<SongRecognitionResult> resolve(
    SongRecognitionResult result, {
    Future<void>? cancelToken,
  }) async {
    final resolved = await resolveCandidates(
      result.candidates,
      cancelToken: cancelToken,
    );
    return SongRecognitionResult(
      candidates: resolved,
      pcmSeconds: result.pcmSeconds,
      elapsedMs: result.elapsedMs,
    );
  }

  Future<List<SongRecognitionCandidate>> resolveCandidates(
    List<SongRecognitionCandidate> candidates, {
    Future<void>? cancelToken,
  }) async {
    final api = _musicApi;
    if (api == null || candidates.isEmpty) return candidates;
    final resolved = <SongRecognitionCandidate>[];
    for (final candidate in candidates) {
      final song = candidate.song;
      final needsDetails =
          song.coverUrl == null ||
          song.albumName == null ||
          song.duration == null;
      if (!needsDetails) {
        resolved.add(candidate);
        continue;
      }
      try {
        final detailed = await _cancelable(api.songDetail(song), cancelToken);
        resolved.add(
          detailed == null ? candidate : candidate.copyWith(song: detailed),
        );
      } on SongRecognitionCancelled {
        rethrow;
      } catch (_) {
        resolved.add(candidate);
      }
    }
    return List.unmodifiable(resolved);
  }

  Future<T> _cancelable<T>(Future<T> operation, Future<void>? cancelToken) {
    if (cancelToken == null) return operation;
    return Future.any<T>([
      operation,
      cancelToken.then<T>((_) => throw const SongRecognitionCancelled()),
    ]);
  }
}

class SongRecognitionCancelled implements Exception {
  const SongRecognitionCancelled();
}

abstract interface class SongRecognitionPlayback {
  Future<bool> suspendForRecognition({String sessionId = ''});

  Future<void> resumeAfterRecognition({
    required bool shouldResume,
    String sessionId = '',
  });

  Future<void> playSong(Song song);

  Future<bool> addToQueue(Song song);
}
