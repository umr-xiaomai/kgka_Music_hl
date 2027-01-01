import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';

/// 仅替代声卡和系统焦点。系统命令、曲目加载、播放确认都走应用的实际实现。
class PlaybackRig {
  static const _sessionChannel = MethodChannel('com.ryanheise.audio_session');

  PlaybackRig(MusicApi api) {
    // MusicAudioHandler 激活系统会话时，插件还会独立读取和设置原生配置。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_sessionChannel, (_) async => null);
    handler = MusicAudioHandler(player: audio);
    player = PlayerController(
      api,
      handler,
      audioSessionProvider: () async => session,
    );
  }

  final audio = ControllableAudioPlayer();
  final session = StubSession();
  late final MusicAudioHandler handler;
  late final PlayerController player;

  Future<void> dispose() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_sessionChannel, null);
    player.dispose();
    await session.close();
  }
}

class ControllableAudioPlayer extends Fake implements AudioPlayer {
  final _playerState = StreamController<PlayerState>.broadcast(sync: true);
  // 与 just_audio 的派生状态流一样异步投递。曲终回调可以立即请求暂停。
  final _processingState = StreamController<ProcessingState>.broadcast();
  final _playbackEvent = StreamController<PlaybackEvent>.broadcast(sync: true);
  final _position = StreamController<Duration>.broadcast(sync: true);
  final _buffered = StreamController<Duration>.broadcast(sync: true);
  final _duration = StreamController<Duration?>.broadcast(sync: true);
  final _sessionId = StreamController<int?>.broadcast(sync: true);

  bool _playing = false;
  ProcessingState _state = ProcessingState.idle;
  Duration _pos = Duration.zero;
  final Duration _dur = const Duration(seconds: 100);
  double _volume = 1.0;
  double _speed = 1.0;
  int seekCount = 0;
  int playCallCount = 0;
  final loadAttempts = <String>[];
  Duration? lastSeekTarget;
  String? loadedUrl;
  Completer<void>? nextLoad;
  Completer<void>? nextSeek;
  int stopCallCount = 0;
  bool failNextSetUrl = false;
  bool failFirstPlayAttempt = false;

  @override
  Stream<PlayerState> get playerStateStream => _playerState.stream;
  @override
  Stream<ProcessingState> get processingStateStream => _processingState.stream;
  @override
  Stream<PlaybackEvent> get playbackEventStream => _playbackEvent.stream;
  @override
  Stream<Duration> get positionStream => _position.stream;
  @override
  Stream<Duration> get bufferedPositionStream => _buffered.stream;
  @override
  Stream<Duration?> get durationStream => _duration.stream;
  @override
  Stream<int?> get androidAudioSessionIdStream => _sessionId.stream;
  @override
  int? get androidAudioSessionId => null;
  @override
  bool get playing => _playing;
  @override
  ProcessingState get processingState => _state;
  @override
  Duration get position => _pos;
  @override
  Duration get bufferedPosition => _pos;
  @override
  Duration? get duration => _dur;
  @override
  double get volume => _volume;
  @override
  double get speed => _speed;
  @override
  PlaybackEvent get playbackEvent => PlaybackEvent(
    processingState: _state,
    updatePosition: _pos,
    bufferedPosition: _pos,
    duration: _dur,
  );

  void _emit() {
    _playerState.add(PlayerState(_playing, _state));
    _processingState.add(_state);
    _playbackEvent.add(playbackEvent);
  }

  void emitPosition(Duration pos) {
    _pos = pos;
    _position.add(pos);
  }

  void emitCompleted() {
    _state = ProcessingState.completed;
    _emit();
  }

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) {
    final uri = (source as UriAudioSource).uri;
    return setUrl(
      uri.isScheme('file') ? uri.toFilePath() : uri.toString(),
      initialPosition: initialPosition,
      preload: preload,
    );
  }

  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    loadAttempts.add(url);
    final gate = nextLoad;
    nextLoad = null;
    if (gate != null) await gate.future;
    if (failNextSetUrl) {
      failNextSetUrl = false;
      throw StateError('load failed');
    }
    loadedUrl = url;
    _state = ProcessingState.ready;
    _pos = initialPosition ?? Duration.zero;
    _duration.add(_dur);
    _emit();
    return _dur;
  }

  @override
  Future<void> play() async {
    playCallCount++;
    if (failFirstPlayAttempt) {
      failFirstPlayAttempt = false;
      // 模拟首次起播瞬间回落
      _playing = false;
      _emit();
      return;
    }
    _playing = true;
    _emit();
  }

  @override
  Future<void> pause() async {
    _playing = false;
    _emit();
  }

  @override
  Future<void> stop() async {
    stopCallCount++;
    _playing = false;
    _state = ProcessingState.idle;
    _emit();
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    seekCount++;
    lastSeekTarget = position;
    final gate = nextSeek;
    nextSeek = null;
    if (gate != null) await gate.future;
    _pos = position ?? Duration.zero;
    if (_state == ProcessingState.completed) {
      _state = ProcessingState.ready;
      _emit();
    }
    _position.add(_pos);
  }

  @override
  Future<void> setVolume(double volume) async => _volume = volume;
  @override
  Future<void> setSpeed(double speed) async => _speed = speed;

  @override
  Future<void> dispose() async {
    await _playerState.close();
    await _processingState.close();
    await _playbackEvent.close();
    await _position.close();
    await _buffered.close();
    await _duration.close();
    await _sessionId.close();
  }
}

class StubSession extends Fake implements AudioSession {
  final interruptions = StreamController<AudioInterruptionEvent>.broadcast(
    sync: true,
  );
  final noisy = StreamController<void>.broadcast();
  final devicesChanged = StreamController<AudioDevicesChangedEvent>.broadcast();
  Set<AudioDevice> devices = const {};

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      interruptions.stream;
  @override
  Stream<void> get becomingNoisyEventStream => noisy.stream;
  @override
  Stream<Set<AudioDevice>> get devicesStream => const Stream.empty();
  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream =>
      devicesChanged.stream;
  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}
  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async => devices;

  Future<void> close() async {
    await interruptions.close();
    await noisy.close();
    await devicesChanged.close();
  }
}

/// 等待微任务发起播放，再推进起播确认时间。超出窗口直接失败，避免挂起测试。
Future<T> advancePlayback<T>(WidgetTester tester, Future<T> operation) async {
  var done = false;
  final result = operation.whenComplete(() => done = true);
  await tester.pump();
  for (var i = 0; i < 10 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(done, isTrue, reason: '播放操作未在模拟时钟一秒内完成');
  return result;
}
