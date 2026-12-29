import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播完自动切歌不得多切一首。
///
/// 缺陷
/// ====
///
/// just_audio 的 `processingState == completed` 是**状态**而不是一次性事件。
/// 切歌时 `PlayerController._finishSourceChange` 会在新音源刚加载完就轮询这个
/// 状态；此时底层（Windows 的 WinRT MediaPlayer）往往还没把它从上一首的
/// `completed` 翻成 `ready`。于是「新歌刚起播成功」被误判成「又播完了」，
/// 触发第二次切歌，表现为播完一首却连跳两首。
///
/// `_handleCompleted` 的 finally 也有同样的轮询，同样会撞上。
///
/// 修复
/// ====
///
/// 给每轮 `completed` 加一个「已消费」标记，同一轮只切一首；引擎状态离开
/// completed 时复位。
///
/// 不能用 `!audioPlayer.playing` 作为判据：真实播完的那一刻 playing 仍是
/// true（just_audio 在播完后保持 playing），加那个条件会让自动切歌彻底失效。
/// 本文件同时锁住两个方向：不多切、也不失效。

class _Session extends Fake implements AudioSession {
  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      const Stream.empty();
  @override
  Stream<void> get becomingNoisyEventStream => const Stream.empty();
  @override
  Stream<Set<AudioDevice>> get devicesStream => const Stream.empty();
  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream =>
      const Stream.empty();
  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}
  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async => {};
}

class _Player extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast(sync: true);
  final processing = StreamController<ProcessingState>.broadcast(sync: true);
  final positions = StreamController<Duration>.broadcast(sync: true);
  final durations = StreamController<Duration?>.broadcast(sync: true);
  bool _playing = false;
  ProcessingState _state = ProcessingState.ready;
  Duration _position = Duration.zero;

  void setPlaying(bool value) {
    _playing = value;
    states.add(PlayerState(value, _state));
  }

  void setProcessingState(ProcessingState value) {
    _state = value;
    processing.add(value);
  }

  void setPosition(Duration value) => _position = value;

  void emitPosition(Duration value) {
    _position = value;
    positions.add(value);
  }

  void emitDuration(Duration? value) {
    durations.add(value);
  }

  @override
  bool get playing => _playing;
  @override
  ProcessingState get processingState => _state;
  @override
  Stream<PlayerState> get playerStateStream => states.stream;
  @override
  Stream<ProcessingState> get processingStateStream => processing.stream;
  @override
  Stream<Duration> get positionStream => positions.stream;
  @override
  Stream<Duration?> get durationStream => durations.stream;
  @override
  Stream<int?> get androidAudioSessionIdStream => const Stream.empty();
  @override
  Duration get position => _position;
  @override
  int? get androidAudioSessionId => null;
  @override
  double get volume => 1.0;
  @override
  Future<void> setVolume(double value) async {}
  @override
  Future<void> setSpeed(double speed) async {}
}

class _Handler extends Fake implements MusicAudioHandler {
  @override
  final _Player audioPlayer = _Player();
  @override
  Song? loadedSong;
  @override
  Song? publishedSong;

  int loadCalls = 0;

  /// 下一次 loadSong 之后，引擎是否仍停留在上一首的 completed。
  ///
  /// 复现缺陷现场：新音源已就位，但 processingState 还没翻成 ready。
  bool leaveStaleCompletedOnce = false;

  @override
  Future<void> loadSong({
    required Song song,
    required String url,
    List<Song> queueSongs = const [],
    int queueIndex = 0,
    MediaQueueResolver? queueOnLoaded,
  }) async {
    loadCalls++;
    loadedSong = song;
    if (queueOnLoaded == null || queueOnLoaded() != null) publishedSong = song;
    audioPlayer.setPosition(Duration.zero);
    if (leaveStaleCompletedOnce) {
      leaveStaleCompletedOnce = false;
      // 故意不发 ready：模拟底层尚未翻状态。
    } else {
      audioPlayer.setProcessingState(ProcessingState.ready);
    }
  }

  @override
  Future<bool> resetAudioPlatform({bool Function()? isStale}) async => true;
  @override
  Future<void> seek(Duration position) async {
    audioPlayer.setPosition(position);
  }

  @override
  void attachTransportControls({
    required Future<void> Function() onNext,
    required Future<void> Function() onPrevious,
    void Function()? onPause,
    void Function()? onPlay,
    void Function()? onSystemPlayStarted,
    Future<void>? Function()? prepareSystemPlay,
    Future<void>? Function(Duration position)? onSeek,
    Future<void> Function(int index)? onSkipToQueueItem,
  }) {}
  @override
  void detachTransportControls() {}
  @override
  void attachPlaybackGate(PlayDecision Function(PlayOrigin origin) decide) {}
  @override
  void attachGateReady(Future<void> Function() ready) {}
  @override
  void setBluetoothLyricsTitleSync(bool enabled) {}
  @override
  Future<void> setSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {}
  @override
  void updateLyricMetadata({
    String? lyricText,
    String? translationText,
    String? romanizationText,
    String? fullLyricLrc,
  }) {}
  @override
  void cancelPendingPlay() {}

  @override
  Future<void> pause({bool userInitiated = true}) async {
    audioPlayer.setPlaying(false);
  }

  @override
  Future<void> play({PlayOrigin origin = PlayOrigin.systemMedia}) async {
    audioPlayer.setPlaying(true);
  }

  @override
  Future<bool> playInternal(PlayOrigin origin) async {
    audioPlayer.setPlaying(true);
    return audioPlayer.playing;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> close() async {}
}

class _Api extends Fake implements MusicApi {
  @override
  final userId = ValueNotifier<String?>(null);
  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async =>
      PlayUrl(url: 'https://example.test/${song.hash}.mp3', hash: song.hash);
  @override
  Future<SongClimax?> songClimax(String hash) async => null;
  @override
  Future<List<LyricLine>> lyrics(Song song) async => [];
}

Song _song(String hash) => Song(
  id: hash,
  title: hash,
  artist: 'Artist',
  hash: hash,
  source: SongSource.kugou,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Session session;
  late _Handler handler;
  late PlayerController player;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    session = _Session();
    handler = _Handler();
    player = PlayerController(
      _Api(),
      handler,
      audioSessionProvider: () async => session,
      sourceChangeCeilingOverride: const Duration(seconds: 5),
    );
  });

  tearDown(() async {
    await Future<void>.delayed(Duration.zero);
    player.dispose();
    await handler.audioPlayer.states.close();
    await handler.audioPlayer.processing.close();
    await handler.audioPlayer.positions.close();
    await handler.audioPlayer.durations.close();
    debugDefaultTargetPlatformOverride = null;
  });

  group('播完自动切歌只切一首', () {
    test('切歌收尾读到上一首残留的 completed，不会再多切一首', () async {
      final a = _song('A');
      final b = _song('B');
      final c = _song('C');

      await player.playSong(a, queue: [a, b, c]);
      expect(handler.loadCalls, 1);

      // A 播完；让 B 加载后引擎仍停在 completed（缺陷现场）。
      handler.leaveStaleCompletedOnce = true;
      handler.audioPlayer.setPosition(const Duration(minutes: 3));
      handler.audioPlayer.setProcessingState(ProcessingState.completed);

      // Windows 分支切歌前有 100ms 延迟，等过它。
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(player.currentSong, same(b), reason: 'A 播完应切到 B');

      // 再等足够长，让所有轮询点都跑过。
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(
        player.currentSong,
        same(b),
        reason: '陈旧的 completed 不得把 B 又切走（否则就是多切一首）',
      );
      expect(handler.loadCalls, 2, reason: '只应加载 A 和 B 两次');
    });

    test('真实播完仍然正常切到下一首', () async {
      final a = _song('A');
      final b = _song('B');

      await player.playSong(a, queue: [a, b]);
      handler.audioPlayer.setPosition(const Duration(minutes: 3));
      handler.audioPlayer.setProcessingState(ProcessingState.completed);

      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(player.currentSong, same(b), reason: '真实播完必须照常自动切歌，不能因为守卫而失效');
      expect(handler.loadCalls, 2);
    });

    test('连续两首播完，各自只切一首', () async {
      final a = _song('A');
      final b = _song('B');
      final c = _song('C');

      await player.playSong(a, queue: [a, b, c]);

      // A 播完 → B
      handler.audioPlayer.setPosition(const Duration(minutes: 3));
      handler.audioPlayer.setProcessingState(ProcessingState.completed);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(player.currentSong, same(b));

      // B 播完 → C
      handler.audioPlayer.setProcessingState(ProcessingState.ready);
      handler.audioPlayer.setPosition(const Duration(minutes: 3));
      handler.audioPlayer.setProcessingState(ProcessingState.completed);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(player.currentSong, same(c), reason: '连续播完应逐首前进，不能跳歌');
      expect(handler.loadCalls, 3);
    });
  });

  group('positionStream 与曲尾完成兜底', () {
    List<String> captureTrackTransitionGateLogs() {
      final logs = <String>[];
      final previous = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null &&
            message.startsWith('[KA Music][gate] decide(trackTransition,')) {
          logs.add(message);
        }
      };
      addTearDown(() => debugPrint = previous);
      return logs;
    }

    test('曲中高频 positionStream 推送不触发 trackTransition gate 日志', () async {
      final a = _song('A');
      final b = _song('B');

      await player.playSong(a, queue: [a, b]);
      handler.audioPlayer.emitDuration(const Duration(seconds: 180));

      final logs = captureTrackTransitionGateLogs();
      for (var sec = 1; sec <= 179; sec += 9) {
        handler.audioPlayer.emitPosition(Duration(seconds: sec));
      }

      expect(
        logs,
        isEmpty,
        reason: '曲中剩余时间大于 750ms 时不应调用 _guard.decide(trackTransition)',
      );
      expect(player.currentSong, same(a));
    });

    test('进入最后 750ms 曲尾窗口后触发完成兜底并正常切到下一首', () async {
      final a = _song('A');
      final b = _song('B');

      await player.playSong(a, queue: [a, b]);
      handler.audioPlayer.emitDuration(const Duration(seconds: 180));

      final logs = captureTrackTransitionGateLogs();

      // 曲中不触发。
      handler.audioPlayer.emitPosition(const Duration(seconds: 90));
      expect(logs, isEmpty);

      // 进入 <= 750ms 窗口（剩余 300ms）：触发一次 gate 判定并启动兜底定时器。
      handler.audioPlayer.emitPosition(
        const Duration(seconds: 179, milliseconds: 700),
      );
      expect(logs, hasLength(1));

      // 定时器已激活期间的后续位置更新不应再次触发 gate 判定。
      handler.audioPlayer.emitPosition(
        const Duration(seconds: 179, milliseconds: 900),
      );
      expect(logs, hasLength(1));

      // 等待兜底定时器（300ms + 180ms）与 Windows 切歌延迟（100ms）。
      await Future<void>.delayed(const Duration(milliseconds: 750));

      expect(player.currentSong, same(b), reason: '进入曲尾窗口后兜底定时器应正常切到下一首');
      expect(handler.loadCalls, 2);
    });
  });
}
