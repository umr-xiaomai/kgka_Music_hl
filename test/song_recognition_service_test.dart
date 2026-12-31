import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/song_recognition_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/song_recognition_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('KugouAudioMatchProvider', () {
    test('解析多候选并精确映射识别字段', () async {
      late String requestMethod;
      late String requestPath;
      late Map<String, String> requestHeaders;
      late String requestBody;
      final client = ApiClient(
        client: MockClient((incoming) async {
          requestMethod = incoming.method;
          requestPath = incoming.url.path;
          requestHeaders = incoming.headers;
          requestBody = String.fromCharCodes(incoming.bodyBytes);
          return http.Response(
            jsonEncode({
              'server_time': 1700000000,
              'pcm_second': 5,
              'process': 12,
              'status': 1,
              'error_code': 0,
              'data': [
                {
                  'mixsongid': 'mix-1',
                  'songid': 'song-1',
                  'album_id': 'album-1',
                  'scid': 'scid-1',
                  'songname': '第一首',
                  'songNameSuffix': '(Live)',
                  'singername': '歌手一',
                  'union_cover': 'https://img.test/{size}/one.jpg',
                  'hash_128': 'hash-128-1',
                  'hash_320': 'hash-320-1',
                  'hash_flac': 'hash-flac-1',
                  'timeoffset': 469,
                  'timelength_128': 212871,
                  'lyric_id': 'lyric-1',
                  'authors': '歌手一',
                  'album': [
                    {
                      'albumid': '1645030',
                      'albumname': '周杰伦的床边故事',
                      'publish_date': '2016-06-24',
                    },
                  ],
                  'publish_date': '2020-01-02',
                },
                {
                  'mixsongid': 2,
                  'songname': '第二首',
                  'songNameSuffix': '',
                  'singername': '歌手二',
                  'union_cover': 'https://img.test/two.jpg',
                  'hash_128': 'hash-128-2',
                  'timeoffset': '1016',
                  'timelength_flac': '300000',
                  'album': <Object>[],
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.close);

      final result = await KugouAudioMatchProvider(
        client,
      ).recognize(Uint8List(80000));

      expect(requestMethod, 'POST');
      expect(requestPath, '/audio/match');
      expect(requestHeaders['content-type'], startsWith('multipart/form-data'));
      expect(requestBody, contains('name="file"'));
      expect(requestBody, contains('filename="sample.pcm"'));
      expect(requestBody, contains('application/octet-stream'));
      expect(result.pcmSeconds, 5);
      expect(result.candidates, hasLength(2));

      final first = result.candidates.first;
      expect(first.rank, 1);
      expect(first.timeOffsetMs, 30016);
      expect(first.versionSuffix, '(Live)');
      expect(first.rawAlbumName, '周杰伦的床边故事');
      expect(first.song.id, 'mix-1');
      expect(first.song.albumAudioId, 'mix-1');
      expect(first.song.hash, 'hash-128-1');
      expect(first.song.highHash, 'hash-320-1');
      expect(first.song.losslessHash, 'hash-flac-1');
      expect(first.song.albumId, 'album-1');
      expect(first.song.title, '第一首 (Live)');
      expect(first.song.artist, '歌手一');
      expect(first.song.coverUrl, 'https://img.test/480/one.jpg');
      expect(first.song.duration, const Duration(milliseconds: 212871));
      expect(first.song.releaseDate, DateTime(2020, 1, 2));

      final second = result.candidates[1];
      expect(second.song.id, '2');
      expect(second.song.title, '第二首');
      expect(second.song.duration, const Duration(milliseconds: 300000));
      expect(second.timeOffsetMs, 65024);
      expect(second.rawAlbumName, isNull);
    });

    test('无效专辑字段和越界匹配位置不进入结果展示数据', () async {
      final client = ApiClient(
        client: MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'status': 1,
                'error_code': 0,
                'data': [
                  {
                    'mixsongid': 'valid',
                    'songname': '有效歌曲',
                    'singername': '歌手',
                    'hash_128': 'hash-valid',
                    'album': [
                      {'albumid': '12345'},
                      {'albumname': '{bad-map-string}'},
                    ],
                    'timeoffset': 4000,
                    'timelength_128': 300000,
                  },
                  {
                    'mixsongid': 'zero',
                    'songname': '零偏移',
                    'singername': '歌手',
                    'hash_128': 'hash-zero',
                    'album': [
                      {'albumname': '()'},
                    ],
                    'timeoffset': 0,
                    'timelength_128': 300000,
                  },
                  {
                    'mixsongid': 'outside',
                    'songname': '越界偏移',
                    'singername': '歌手',
                    'hash_128': 'hash-outside',
                    'album': [
                      {'albumname': '专辑'},
                    ],
                    'timeoffset': 5000,
                    'timelength_128': 100000,
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      addTearDown(client.close);

      final result = await KugouAudioMatchProvider(
        client,
      ).recognize(Uint8List(80000));

      expect(result.candidates[0].rawAlbumName, isNull);
      expect(result.candidates[0].timeOffsetMs, 256000);
      expect(result.candidates[1].rawAlbumName, isNull);
      expect(result.candidates[1].timeOffsetMs, 0);
      expect(result.candidates[2].rawAlbumName, '专辑');
      expect(result.candidates[2].timeOffsetMs, 0);
    });

    test('静音响应保留 pcm 秒数并返回空列表', () async {
      final client = ApiClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'server_time': 1,
              'pcm_second': 5,
              'process': 0,
              'status': 1,
              'error_code': 0,
              'data': <Object>[],
            }),
            200,
          ),
        ),
      );
      addTearDown(client.close);

      final result = await KugouAudioMatchProvider(
        client,
      ).recognize(Uint8List(80000));
      expect(result.candidates, isEmpty);
      expect(result.pcmSeconds, 5);
    });

    test('非 8 kHz 单声道输入不上传并返回空列表', () async {
      var calls = 0;
      final client = ApiClient(
        client: MockClient((_) async {
          calls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(client.close);

      final result = await KugouAudioMatchProvider(
        client,
      ).recognize(Uint8List(160000), sampleRate: 16000, channels: 2);
      expect(result.candidates, isEmpty);
      expect(calls, 0);
    });

    test('非 200、非成功状态和超时都抛出异常', () async {
      final statuses = <int>[500, 403];
      for (final status in statuses) {
        final client = ApiClient(
          client: MockClient((_) async => http.Response('bad', status)),
        );
        addTearDown(client.close);
        await expectLater(
          KugouAudioMatchProvider(client).recognize(Uint8List(80000)),
          throwsA(isA<ApiException>()),
        );
      }

      final failed = ApiClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({'status': 0, 'error_code': 42, 'data': []}),
            200,
          ),
        ),
      );
      addTearDown(failed.close);
      await expectLater(
        KugouAudioMatchProvider(failed).recognize(Uint8List(80000)),
        throwsA(isA<ApiException>()),
      );

      final pending = Completer<http.Response>();
      final timedOut = ApiClient(
        requestTimeout: const Duration(milliseconds: 10),
        client: MockClient((_) => pending.future),
      );
      addTearDown(timedOut.close);
      await expectLater(
        KugouAudioMatchProvider(timedOut).recognize(Uint8List(80000)),
        throwsA(
          isA<ApiException>().having(
            (error) => error.message,
            'message',
            contains('超时'),
          ),
        ),
      );
    });

    test('远端明文地址拒绝上传，回环 HTTP 仍可用于测试', () async {
      var calls = 0;
      final client = ApiClient(
        client: MockClient((_) async {
          calls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(client.close);

      await expectLater(
        KugouAudioMatchProvider(
          client,
          uploadEndpoint: Uri.parse('http://music.example.test'),
        ).recognize(Uint8List(80000)),
        throwsA(
          isA<ApiException>().having(
            (error) => error.message,
            'message',
            contains('HTTPS'),
          ),
        ),
      );
      expect(calls, 0);

      final loopback = ApiClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({'status': 1, 'error_code': 0, 'data': []}),
            200,
          ),
        ),
      );
      addTearDown(loopback.close);
      await expectLater(
        KugouAudioMatchProvider(
          loopback,
          uploadEndpoint: Uri.parse('http://127.0.0.1:18080'),
        ).recognize(Uint8List(80000)),
        completes,
      );
    });

    test('只接受 HTTP 200，并回退 hash、解析浮点时长和保护超大偏移', () async {
      final response = http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'status': 1,
            'error_code': 0,
            'data': [
              {
                'mixsongid': 'fallback',
                'songname': '回退 hash',
                'singername': '歌手',
                'hash': '',
                'hash_320': 'high-hash',
                'timelength_128': 1234.6,
                'timeoffset': 1.5,
              },
              {
                'mixsongid': 'unplayable',
                'songname': '没有 hash',
                'singername': '歌手',
                'hash': 123,
                'hash_128': <Object>[],
                'timelength_128': 'Infinity',
                'timeoffset': double.maxFinite,
              },
            ],
          }),
        ),
        200,
      );
      final client = _ResponseApiClient(response);
      addTearDown(client.close);
      final result = await KugouAudioMatchProvider(
        client,
      ).recognize(Uint8List(80000));

      expect(result.candidates, hasLength(2));
      expect(result.candidates.first.song.hash, 'high-hash');
      expect(
        result.candidates.first.song.duration,
        const Duration(milliseconds: 1235),
      );
      expect(result.candidates.first.timeOffsetMs, 96);
      expect(result.candidates.last.song.hash, isEmpty);
      expect(result.candidates.last.hasPlayableHash, isFalse);
      expect(result.candidates.last.timeOffsetMs, 0);

      final created = _ResponseApiClient(
        http.Response.bytes(response.bodyBytes, 201),
      );
      addTearDown(created.close);
      await expectLater(
        KugouAudioMatchProvider(created).recognize(Uint8List(80000)),
        throwsA(
          isA<ApiException>().having(
            (error) => error.statusCode,
            'statusCode',
            201,
          ),
        ),
      );
    });
  });

  group('SongRecognitionController', () {
    test('权限拒绝、永久拒绝和不支持平台进入明确状态', () async {
      final denied = _FakeCaptureSource(
        permission: RecognitionPermissionStatus.denied,
      );
      final deniedController = _controller(denied);
      await deniedController.startRecognition();
      expect(deniedController.phase, SongRecognitionPhase.permissionDenied);
      expect(deniedController.isPermissionPermanentlyDenied, isFalse);
      deniedController.dispose();

      final permanent = _FakeCaptureSource(
        permission: RecognitionPermissionStatus.permanentlyDenied,
      );
      final permanentController = _controller(permanent);
      await permanentController.startRecognition();
      expect(permanentController.phase, SongRecognitionPhase.permissionDenied);
      expect(permanentController.isPermissionPermanentlyDenied, isTrue);
      permanentController.dispose();

      final unsupported = _FakeCaptureSource(supported: false);
      final unsupportedController = _controller(unsupported);
      await unsupportedController.startRecognition();
      expect(unsupportedController.phase, SongRecognitionPhase.unsupported);
      unsupportedController.dispose();
    });

    test('5 秒首轮命中后提前停录并进入 matched', () async {
      final source = _FakeCaptureSource();
      final player = _FakePlayback(suspended: true);
      final provider = _FakeProvider([
        _result([_candidate('hit')]),
      ]);
      final controller = _controller(
        source,
        player: player,
        provider: provider,
      );
      await controller.startRecognition();
      expect(controller.phase, SongRecognitionPhase.listening);

      source.emit(_chunk(80000, rms: 0.4));
      await _settle();

      expect(controller.phase, SongRecognitionPhase.matched);
      expect(controller.topCandidate?.song.id, 'hit');
      expect(provider.calls, 1);
      expect(source.stopCalls, 1);
      expect(player.resumeArguments, [false]);
      controller.dispose();
    });

    test('PCM16 -1 与近静音 RMS 不会被解码成大音量', () {
      final minusOne = Uint8List.fromList([0xff, 0xff]);
      final nearSilent = Uint8List.fromList([0x01, 0x00]);
      expect(
        SongRecognitionController.calculatePcmRms(minusOne),
        closeTo(1 / 32768, 1e-10),
      );
      expect(
        SongRecognitionController.calculatePcmRms(nearSilent),
        closeTo(1 / 32768, 1e-10),
      );
      expect(SongRecognitionController.calculatePcmRms(Uint8List(0)), 0);
    });

    test('停止会完成当前 cancelToken，迟到命中不能覆盖 error', () async {
      final source = _FakeCaptureSource();
      final pending = Completer<SongRecognitionResult>();
      final provider = _FakeProvider([pending.future]);
      final controller = _controller(source, provider: provider);
      await controller.startRecognition();
      source.emit(_chunk(80000, rms: 0.4));
      await _settle();
      expect(provider.cancelledFlags.single, isFalse);

      source.emitError('读麦失败');
      await _settle();
      expect(controller.phase, SongRecognitionPhase.error);
      expect(provider.cancelledFlags.single, isTrue);
      pending.complete(_result([_candidate('late')]));
      await _settle();
      expect(controller.phase, SongRecognitionPhase.error);
      expect(controller.topCandidate, isNull);
      controller.dispose();
    });

    test('暂停尚未完成即取消，等待暂停结果后仍恢复原播放', () async {
      final source = _FakeCaptureSource();
      final suspend = Completer<bool>();
      final player = _FakePlayback(
        suspended: true,
        suspendFuture: suspend.future,
      );
      final controller = _controller(source, player: player);
      final starting = controller.startRecognition();
      await _settle();
      final cancelling = controller.cancelRecognition();
      await _settle();
      expect(player.resumeArguments, isEmpty);
      suspend.complete(true);
      await Future.wait([starting, cancelling]);
      expect(player.resumeArguments, [true]);
      expect(controller.phase, SongRecognitionPhase.idle);
      controller.dispose();
    });

    test('旧控制器延迟 dispose 不会停止新采集会话', () async {
      final source = _SessionCaptureSource();
      final first = _controller(source);
      await first.startRecognition();
      final firstSession = source.activeSessionId;
      final second = _controller(source);
      await second.startRecognition();
      final secondSession = source.activeSessionId;
      expect(firstSession, isNot(secondSession));
      first.dispose();
      await _settle();
      expect(source.activeSessionId, secondSession);
      await second.cancelRecognition();
      second.dispose();
    });

    test('首轮空列表继续到 10 秒，二轮命中', () async {
      final source = _FakeCaptureSource();
      final player = _FakePlayback(suspended: true);
      final provider = _FakeProvider([
        _result(const []),
        _result([_candidate('second')]),
      ]);
      final controller = _controller(
        source,
        player: player,
        provider: provider,
      );
      await controller.startRecognition();

      source.emit(_chunk(80000, rms: 0.4));
      await _settle();
      expect(controller.phase, SongRecognitionPhase.listening);
      source.emit(_chunk(80000, rms: 0.4));
      await _settle();

      expect(controller.phase, SongRecognitionPhase.matched);
      expect(controller.topCandidate?.song.id, 'second');
      expect(provider.calls, 2);
      expect(player.resumeArguments, [false]);
      controller.dispose();
    });

    test('两轮均未命中恢复旧播放，死静音不上传', () async {
      final source = _FakeCaptureSource();
      final player = _FakePlayback(suspended: true);
      final provider = _FakeProvider([_result(const []), _result(const [])]);
      final controller = _controller(
        source,
        player: player,
        provider: provider,
      );
      await controller.startRecognition();
      source.emit(_chunk(80000, rms: 0.4));
      await _settle();
      source.emit(_chunk(80000, rms: 0.4));
      await _settle();
      expect(controller.phase, SongRecognitionPhase.noMatch);
      expect(provider.calls, 2);
      expect(player.resumeArguments, [true]);
      controller.dispose();

      final silentSource = _FakeCaptureSource();
      final silentProvider = _FakeProvider([
        _result([_candidate('never')]),
      ]);
      final silentController = _controller(
        silentSource,
        provider: silentProvider,
      );
      await silentController.startRecognition();
      silentSource.emit(_chunk(80000, rms: 0.0));
      await _settle();
      expect(silentController.phase, SongRecognitionPhase.noMatch);
      expect(silentController.errorMessage, contains('未检测到声音'));
      expect(silentProvider.calls, 0);
      silentController.dispose();
    });

    test('低音量提示、取消和过期响应不会污染新一轮', () async {
      var now = DateTime(2026, 12, 27);
      final source = _FakeCaptureSource();
      final player = _FakePlayback(suspended: true);
      final oldResult = Completer<SongRecognitionResult>();
      final provider = _FakeProvider([
        oldResult.future,
        _result([_candidate('new')]),
      ]);
      final controller = _controller(
        source,
        player: player,
        provider: provider,
        now: () => now,
      );
      await controller.startRecognition();
      source.emit(_chunk(1000, rms: 0.01));
      await _settle();
      now = now.add(const Duration(seconds: 3));
      source.emit(_chunk(1000, rms: 0.01));
      await _settle();
      expect(controller.isLowVolumeHint, isTrue);

      source.emit(_chunk(80000, rms: 0.4));
      await _settle();
      await controller.cancelRecognition();
      expect(controller.phase, SongRecognitionPhase.idle);
      expect(player.resumeArguments, [true]);

      await controller.startRecognition();
      source.emit(_chunk(80000, rms: 0.4));
      await _settle();
      expect(controller.phase, SongRecognitionPhase.matched);
      oldResult.complete(_result([_candidate('old')]));
      await _settle();
      expect(controller.topCandidate?.song.id, 'new');
      controller.dispose();
    });

    test('播放候选与加入队列都使用候选歌曲', () async {
      final source = _FakeCaptureSource();
      final player = _FakePlayback(suspended: false);
      final candidate = _candidate('play-me');
      final controller = _controller(source, player: player);
      await controller.playCandidate(candidate);
      expect(player.played.single.id, 'play-me');
      expect(player.resumeArguments, [false]);
      expect(await controller.queueCandidateNext(candidate), isTrue);
      expect(player.queued.single.id, 'play-me');
      controller.dispose();
    });
  });
}

SongRecognitionController _controller(
  _FakeCaptureSource source, {
  _FakePlayback? player,
  _FakeProvider? provider,
  DateTime Function()? now,
}) {
  return SongRecognitionController(
    player: player ?? _FakePlayback(suspended: false),
    captureSource: source,
    provider: provider ?? _FakeProvider([_result(const [])]),
    now: now,
  );
}

AudioCaptureChunk _chunk(int length, {required double rms}) {
  final pcm = Uint8List(length);
  if (rms > 0) pcm.fillRange(0, pcm.length, 0x40);
  return AudioCaptureChunk(pcm: pcm, rms: rms);
}

SongRecognitionCandidate _candidate(String id) {
  return SongRecognitionCandidate(
    song: Song(id: id, title: id, artist: 'artist', hash: 'hash-$id'),
    timeOffsetMs: 10,
    rank: 1,
  );
}

SongRecognitionResult _result(List<SongRecognitionCandidate> candidates) {
  return SongRecognitionResult(
    candidates: candidates,
    pcmSeconds: 5,
    elapsedMs: 1,
  );
}

Future<void> _settle() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

class _ResponseApiClient extends ApiClient {
  _ResponseApiClient(this.response)
    : super(client: MockClient((_) async => http.Response('{}', 200)));

  final http.Response response;

  @override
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
  }) async => response;
}

class _FakeCaptureSource implements AudioCaptureSource {
  _FakeCaptureSource({
    this.supported = true,
    this.permission = RecognitionPermissionStatus.granted,
  });

  final bool supported;
  final RecognitionPermissionStatus permission;
  final StreamController<AudioCaptureChunk> _controller =
      StreamController<AudioCaptureChunk>.broadcast();
  int startCalls = 0;
  int stopCalls = 0;

  @override
  Stream<AudioCaptureChunk> get chunks => _controller.stream;

  @override
  Future<bool> isSupported() async => supported;

  @override
  Future<RecognitionPermissionStatus> checkPermission() async => permission;

  @override
  Future<RecognitionPermissionStatus> requestPermission() async => permission;

  @override
  Future<bool> start({
    int sampleRate = 8000,
    int channels = 1,
    String? sessionId,
  }) async {
    expect(sampleRate, 8000);
    expect(channels, 1);
    startCalls++;
    return true;
  }

  @override
  Future<bool> stop({String? sessionId}) async {
    stopCalls++;
    return true;
  }

  void emit(AudioCaptureChunk chunk) => _controller.add(chunk);

  void emitError(Object error) => _controller.addError(error);
}

class _SessionCaptureSource extends _FakeCaptureSource {
  String? activeSessionId;
  final List<String?> stopSessionIds = <String?>[];

  @override
  Future<bool> start({
    int sampleRate = 8000,
    int channels = 1,
    String? sessionId,
  }) async {
    activeSessionId = sessionId;
    return super.start(
      sampleRate: sampleRate,
      channels: channels,
      sessionId: sessionId,
    );
  }

  @override
  Future<bool> stop({String? sessionId}) async {
    stopSessionIds.add(sessionId);
    if (sessionId == null || sessionId == activeSessionId) {
      activeSessionId = null;
    }
    return super.stop(sessionId: sessionId);
  }
}

class _FakeProvider implements SongRecognitionProvider {
  _FakeProvider(List<Object> values)
    : responses = [
        for (final value in values)
          value is Future<SongRecognitionResult>
              ? value
              : Future.value(value as SongRecognitionResult),
      ];

  final List<Future<SongRecognitionResult>> responses;
  int calls = 0;
  final List<bool> cancelledFlags = <bool>[];

  @override
  Future<SongRecognitionResult> recognize(
    Uint8List pcmBytes, {
    int sampleRate = 8000,
    int channels = 1,
    Future<void>? cancelToken,
  }) {
    expect(sampleRate, 8000);
    expect(channels, 1);
    expect(pcmBytes.length, anyOf(80000, 160000));
    final index = calls++;
    cancelledFlags.add(false);
    cancelToken?.then((_) => cancelledFlags[index] = true);
    return index < responses.length
        ? responses[index]
        : Future.value(_result(const []));
  }
}

class _FakePlayback implements SongRecognitionPlayback {
  _FakePlayback({required this.suspended, this.suspendFuture});

  final bool suspended;
  final Future<bool>? suspendFuture;
  final List<bool> resumeArguments = <bool>[];
  final List<Song> played = <Song>[];
  final List<Song> queued = <Song>[];

  @override
  Future<bool> suspendForRecognition({String sessionId = ''}) =>
      suspendFuture ?? Future.value(suspended);

  @override
  Future<void> resumeAfterRecognition({
    required bool shouldResume,
    String sessionId = '',
  }) async {
    resumeArguments.add(shouldResume);
  }

  @override
  Future<void> playSong(Song song) async {
    played.add(song);
  }

  @override
  Future<bool> addToQueue(Song song) async {
    queued.add(song);
    return true;
  }
}
