import 'dart:async';
import 'dart:convert';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/playback.dart';

class _Session extends Fake implements AudioSession {
  final interruptions = StreamController<AudioInterruptionEvent>.broadcast();
  final noisy = StreamController<void>.broadcast();
  final devices = StreamController<Set<AudioDevice>>.broadcast();
  final devicesChanged = StreamController<AudioDevicesChangedEvent>.broadcast();

  /// 可变的设备集合：模拟耳机/蓝牙连接状态。
  Set<AudioDevice> currentDevices = {};

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      interruptions.stream;
  @override
  Stream<void> get becomingNoisyEventStream => noisy.stream;
  @override
  Stream<Set<AudioDevice>> get devicesStream => devices.stream;
  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream =>
      devicesChanged.stream;
  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}

  /// 模拟权威路由查询耗时，用于验证「查询期间开始新播放」的竞态。
  Duration getDevicesDelay = Duration.zero;
  bool failEnumeration = false;
  Completer<Set<AudioDevice>>? pendingQuery;
  final queried = Completer<void>();

  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async {
    if (pendingQuery != null) {
      if (!queried.isCompleted) queried.complete();
      return pendingQuery!.future;
    }
    if (failEnumeration) throw StateError('无法枚举设备');
    if (getDevicesDelay > Duration.zero) {
      await Future<void>.delayed(getDevicesDelay);
    }
    return currentDevices;
  }

  void interrupt(
    bool begin, [
    AudioInterruptionType type = AudioInterruptionType.pause,
  ]) {
    interruptions.add(AudioInterruptionEvent(begin, type));
  }

  void removeExternalDevices() {
    final removed = currentDevices.where(_isMediaOutputDevice).toSet();
    currentDevices = currentDevices.difference(removed);
    devicesChanged.add(
      AudioDevicesChangedEvent(devicesAdded: const {}, devicesRemoved: removed),
    );
  }

  void addBluetoothMediaDevice() {
    final device = AudioDevice(
      id: 'bt-media',
      name: 'BT Media',
      isInput: false,
      isOutput: true,
      // ignore: experimental_member_use
      type: AudioDeviceType.bluetoothA2dp,
    );
    currentDevices = {...currentDevices, device};
    devicesChanged.add(
      AudioDevicesChangedEvent(
        devicesAdded: {device},
        devicesRemoved: const {},
      ),
    );
  }

  void addCarBusDevice() {
    final device = AudioDevice(
      id: 'car-bus',
      name: 'Automotive Bus',
      isInput: false,
      isOutput: true,
      // ignore: experimental_member_use
      type: AudioDeviceType.bus,
    );
    currentDevices = {...currentDevices, device};
    devicesChanged.add(
      AudioDevicesChangedEvent(
        devicesAdded: {device},
        devicesRemoved: const {},
      ),
    );
  }

  void addScoOnlyDevice() {
    final device = AudioDevice(
      id: 'bt-sco',
      name: 'BT SCO',
      isInput: true,
      isOutput: true,
      // ignore: experimental_member_use
      type: AudioDeviceType.bluetoothSco,
    );
    currentDevices = {...currentDevices, device};
    devicesChanged.add(
      AudioDevicesChangedEvent(
        devicesAdded: {device},
        devicesRemoved: const {},
      ),
    );
  }

  void removeScoOnlyDevice() {
    final removed = currentDevices.where((d) => d.id == 'bt-sco').toSet();
    currentDevices = currentDevices.difference(removed);
    devicesChanged.add(
      AudioDevicesChangedEvent(devicesAdded: const {}, devicesRemoved: removed),
    );
  }

  static bool _isMediaOutputDevice(AudioDevice d) {
    // ignore: experimental_member_use
    return d.type == AudioDeviceType.bluetoothA2dp ||
        // ignore: experimental_member_use
        d.type == AudioDeviceType.wiredHeadset ||
        // ignore: experimental_member_use
        d.type == AudioDeviceType.wiredHeadphones;
  }

  Future<void> close() async {
    await interruptions.close();
    await noisy.close();
    await devices.close();
    await devicesChanged.close();
  }
}

class _Player extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast(sync: true);
  final processing = StreamController<ProcessingState>.broadcast(sync: true);
  final positions = StreamController<Duration>.broadcast(sync: true);
  final durations = StreamController<Duration?>.broadcast(sync: true);
  bool _playing = false;
  double _volume = 1;
  ProcessingState _processingState = ProcessingState.ready;
  Duration _currentPosition = Duration.zero;

  void emitDuration(Duration? value) => durations.add(value);
  void emitPosition(Duration value) {
    _currentPosition = value;
    positions.add(value);
  }

  void complete() {
    setProcessingState(ProcessingState.completed);
  }

  void setProcessingState(ProcessingState state) {
    _processingState = state;
    processing.add(state);
  }

  @override
  double get volume => _volume;
  @override
  Future<void> setVolume(double value) async {
    _volume = value;
  }

  @override
  bool get playing => _playing;
  void setPlaying(bool value) {
    _playing = value;
    states.add(PlayerState(value, ProcessingState.ready));
  }

  /// 模拟真机上的自然播完：processingState 与 playing 在同一次
  /// PlayerState 事件里一起落到 completed/false（真实实现如此）。
  /// 不额外发 processingState 事件，避免触发自动切歌逻辑干扰断言。
  void finishNaturally() {
    _processingState = ProcessingState.completed;
    _playing = false;
    states.add(PlayerState(false, ProcessingState.completed));
  }

  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Future<void> play() async => setPlaying(true);
  @override
  Future<void> pause() async => setPlaying(false);
  @override
  Future<void> dispose() async {
    await states.close();
    await processing.close();
    await positions.close();
    await durations.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => states.stream;
  @override
  Stream<Duration> get positionStream => positions.stream;
  @override
  Stream<Duration?> get durationStream => durations.stream;
  @override
  Stream<ProcessingState> get processingStateStream => processing.stream;
  @override
  Stream<int?> get androidAudioSessionIdStream => const Stream.empty();
  @override
  Duration get position => _currentPosition;
  @override
  int? get androidAudioSessionId => null;
  @override
  ProcessingState get processingState => _processingState;
  @override
  Future<void> setSpeed(double speed) async {}
}

/// 供真实 [MusicAudioHandler] 端到端测试使用的假 API：
/// 返回合法 `https://` 地址，确保走 `MusicAudioHandler._setSource` 的 `setUrl` 分支，
/// 避免 Windows 上 `AudioSource.file('test://...')` 因冒号抛非法路径异常。
class _RealTransportApi extends _Api {
  Completer<void>? pendingUrl;

  @override
  Future<NeteaseSongUrlResult> neteaseSongUrlDetailed(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
  }) async {
    neteaseQualities.add(quality);
    await pendingUrl?.future;
    return NeteaseSongUrlResult.success(
      PlayUrl(url: 'https://example.test/${song.hash}.mp3', hash: song.hash),
    );
  }
}

/// 供真实 [MusicAudioHandler] 端到端测试使用的假引擎：
/// - `setPlaying` 保留当前 `processingState`（不把 `completed` 强改回 `ready`），
///   可精准复现在 `completed` 状态直接调 `audioPlayer.play()` 哑巴卡死的现场；
/// - `setUrl` / `setAudioSource` / `seek` 模拟真实引擎将状态切回 `ready`。
class _RealTransportPlayer extends _Player {
  Duration _position = Duration.zero;
  int seekCalls = 0;
  int loadCalls = 0;

  @override
  Duration get position => _position;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  Duration? get duration => const Duration(minutes: 3);

  @override
  double get speed => 1.0;

  @override
  PlaybackEvent get playbackEvent => PlaybackEvent(
    processingState: processingState,
    updateTime: DateTime.now(),
    updatePosition: _position,
    bufferedPosition: Duration.zero,
    duration: duration,
  );

  @override
  void setPlaying(bool value) {
    _playing = value;
    states.add(PlayerState(value, _processingState));
  }

  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    loadCalls++;
    _position = initialPosition ?? Duration.zero;
    setProcessingState(ProcessingState.ready);
    return duration;
  }

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async {
    loadCalls++;
    _position = initialPosition ?? Duration.zero;
    setProcessingState(ProcessingState.ready);
    return duration;
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    seekCalls++;
    _position = position ?? Duration.zero;
    if (_processingState == ProcessingState.completed) {
      setProcessingState(ProcessingState.ready);
    }
  }
}

class _Handler extends Fake implements MusicAudioHandler {
  @override
  final _Player audioPlayer = _Player();
  void Function()? _onPause;
  void Function()? _onPlay;
  void Function()? _onSystemPlayStarted;
  int automaticPlays = 0;
  int pauseCalls = 0;
  Completer<void>? sourceLoad;
  Completer<void>? pendingSeek;
  Completer<void>? pendingPlay;
  PlayDecision Function(PlayOrigin origin)? gate;
  Future<void> Function()? gateReady;

  @override
  void attachPlaybackGate(PlayDecision Function(PlayOrigin origin) decide) {
    gate = decide;
  }

  @override
  void attachGateReady(Future<void> Function() ready) {
    gateReady = ready;
  }

  @override
  Song? loadedSong;
  @override
  Song? publishedSong;

  @override
  Future<void> loadSong({
    required Song song,
    required String url,
    List<Song> queueSongs = const [],
    int queueIndex = 0,
    MediaQueueResolver? queueOnLoaded,
  }) async {
    await sourceLoad?.future;
    loadedSong = song;
    if (queueOnLoaded == null || queueOnLoaded() != null) publishedSong = song;
    audioPlayer.setProcessingState(ProcessingState.ready);
  }

  @override
  Future<void> seek(Duration position) async {
    await pendingSeek?.future;
    audioPlayer.setProcessingState(ProcessingState.ready);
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
  }) {
    skip = onNext;
    skipBack = onPrevious;
    _onPause = onPause;
    _onPlay = onPlay;
    _onSystemPlayStarted = onSystemPlayStarted;
  }

  late Future<void> Function() skip;
  late Future<void> Function() skipBack;
  @override
  Future<void> setSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {
    if (currentSong != null) publishedSong = currentSong;
  }

  @override
  void detachTransportControls() {}
  @override
  void setBluetoothLyricsTitleSync(bool enabled) {}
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
    pauseCalls++;
    if (userInitiated) _onPause?.call();
    audioPlayer.setPlaying(false);
  }

  @override
  Future<void> play({PlayOrigin origin = PlayOrigin.systemMedia}) async {
    // 与真实 MusicAudioHandler 一致：系统直达的请求也要等设置恢复并过闸门。
    await gateReady?.call();
    final decision = gate?.call(origin);
    if (decision != null && decision != PlayDecision.allow) {
      return;
    }
    if (origin == PlayOrigin.userTap) {
      _onPlay?.call();
    } else {
      automaticPlays++;
    }
    audioPlayer.setPlaying(true);
    await pendingPlay?.future;
    if (origin == PlayOrigin.systemMedia && audioPlayer.playing) {
      _onSystemPlayStarted?.call();
    }
  }

  /// controller 内部起播：过闸门、计数，但不触发 transport 回调。
  @override
  Future<bool> playInternal(PlayOrigin origin) async {
    final decision = gate?.call(origin);
    if (decision != null && decision != PlayDecision.allow) {
      return false;
    }
    automaticPlays++;
    audioPlayer.setPlaying(true);
    await pendingPlay?.future;
    return audioPlayer.playing;
  }

  @override
  Future<void> close() async {
    await audioPlayer.states.close();
    await audioPlayer.processing.close();
  }
}

class _Downloads extends Fake implements DownloadController {}

class _LocalMusic extends Fake implements LocalMusicController {}

class _HomePlayer extends ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  Song? requestedSong;
  List<Song>? requestedQueue;
  bool? requestedByUser;

  @override
  Future<void> get settingsRestored async {}
  @override
  bool get autoPlayOnStartupEnabled => true;
  @override
  bool get canStartAutomatically => true;
  @override
  bool get isRecognitionActive => false;
  @override
  bool get isPlaying => false;
  @override
  bool get isPersonalFmActive => false;
  @override
  bool get isLoadingPersonalFm => false;
  @override
  Song? get currentSong => null;
  @override
  DownloadController? get downloadController => null;
  @override
  Future<int> getPlaybackHistoryCount() async => 0;

  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
    bool Function()? isStillValid,
  }) async {
    requestedSong = song;
    requestedQueue = queue;
    requestedByUser = userInitiated;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Api extends Fake implements MusicApi {
  @override
  final userId = ValueNotifier<String?>(null);
  Completer<List<Song>>? recommendations;
  Completer<PlayUrl>? url;
  Completer<DailyRecommend>? daily;

  int dailyRequests = 0;
  int lyricRequests = 0;

  @override
  Future<DailyRecommend> dailyRecommend() {
    dailyRequests++;
    return daily!.future;
  }

  @override
  Future<List<PlaylistSummary>> recommendedPlaylists({
    int categoryId = 0,
    int page = 1,
  }) async => [];
  @override
  Future<List<AlbumShopItem>> albumShop({
    int page = 1,
    int pageSize = 30,
  }) async => [];
  @override
  Future<List<Song>> topSongs({int type = 21608, int page = 1}) async => [];
  @override
  Future<List<TopAlbumItem>> topAlbums({
    int page = 1,
    int pageSize = 30,
  }) async => [];
  @override
  Future<List<RecommendedSongCard>> recommendedSongCards() async => [];
  @override
  Future<List<Song>> fmSongs(
    FmStation station, {
    int offset = -1,
    int size = 20,
  }) async => [];
  @override
  Future<List<FmStation>> fmRecommendedStations() async => [];
  @override
  Future<List<FmClassGroup>> fmClassGroups() async => [];
  @override
  Future<Map<String, FmImage>> fmImages(List<String> fmids) async => {};

  @override
  Future<List<Song>> personalFm({
    String? hash,
    String? songId,
    int? playtime,
    bool isOverplay = false,
  }) => recommendations!.future;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) => url!.future;

  /// 网易云地址解析：测试歌曲均走此路径（source=netease），
  /// 直接返回成功结果，避免依赖外部 CDN 域名校验。
  final neteaseQualities = <AudioQuality>[];

  @override
  Future<NeteaseSongUrlResult> neteaseSongUrlDetailed(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
  }) async {
    neteaseQualities.add(quality);
    return NeteaseSongUrlResult.success(
      PlayUrl(url: 'test://${song.hash}', hash: song.hash),
    );
  }

  @override
  Future<SongClimax?> songClimax(String hash) async => null;
  @override
  Future<List<LyricLine>> lyrics(Song song) async {
    lyricRequests++;
    return [];
  }
}

const localA = Song(
  id: 'a',
  title: 'A',
  artist: 'Artist',
  hash: 'LOCAL_A',
  source: SongSource.netease,
);
const localB = Song(
  id: 'b',
  title: 'B',
  artist: 'Artist',
  hash: 'LOCAL_B',
  source: SongSource.netease,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final command in ['播放', '下一首']) {
    testWidgets('仅通话蓝牙冷启动取链时系统$command不能开启外放', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final api = _RealTransportApi();
      final rig = PlaybackRig(api);
      rig.session.devices = {
        AudioDevice(
          id: 'sco',
          name: 'HFP',
          isInput: true,
          isOutput: true,
          // ignore: experimental_member_use
          type: AudioDeviceType.bluetoothSco,
        ),
      };
      try {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        rig.player.restoreFromServerQueue([localA, localB]);
        final url = api.pendingUrl = Completer<void>();
        final preparing = rig.player.prepareRestoredSong(autoPlay: true);
        await tester.pump();
        expect(api.neteaseQualities, hasLength(1));
        expect(rig.audio.playing, isFalse);
        final request = command == '播放'
            ? rig.handler.play()
            : rig.handler.skipToNext();
        await tester.pump();
        url.complete();
        await advancePlayback(tester, Future.wait([request, preparing]));
        expect(rig.audio.playCallCount, 0);
        expect(rig.audio.playing, isFalse);
        expect(rig.handler.loadedSong, same(localA));
        expect(rig.player.currentSong, same(localA));
      } finally {
        await rig.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
  group('音频中断', _otherCases);
  group('焦点恢复', () => _timedCases(TargetPlatform.windows));
  group('路由恢复', () => _timedCases(TargetPlatform.android));
}

// 控制器与流订阅必须在测试时钟内创建，否则恢复定时器仍在真实时间执行。
void _timedCases(TargetPlatform platform) {
  late _Session session;
  late _Handler handler;
  late PlayerController player;
  late _Api api;
  void timedTest(String name, Future<void> Function(WidgetTester) run) {
    testWidgets(name, (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      SharedPreferences.setMockInitialValues({});
      session = _Session();
      handler = _Handler();
      api = _Api();
      player =
          PlayerController(
              api,
              handler,
              audioSessionProvider: () async => session,
            )
            ..currentSong = const Song(
              id: '1',
              title: 'Test',
              artist: 'Artist',
              hash: 'HASH',
            );
      try {
        await run(tester);
      } finally {
        player.dispose();
        await session.close();
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  if (platform == TargetPlatform.windows) {
    timedTest('a call does not start a song that was already paused', (
      tester,
    ) async {
      await tester.pump();
      session.interrupt(true);
      await tester.pump();
      session.interrupt(false);
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest('a playing song pauses for a call and resumes once', (
      tester,
    ) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      session.interrupt(false);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
      session.interrupt(false);
      await tester.pump(const Duration(seconds: 1));
      expect(handler.automaticPlays, 1);
    });

    timedTest('来电结束后在等待期关闭自动恢复，不能再自动起播', (tester) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true);
      await tester.pump();
      session.interrupt(false);
      await tester.pump();
      await player.setAutoResumeAfterInterruption(false);
      await tester.pump(const Duration(milliseconds: 650));
      expect(handler.automaticPlays, 0);
      expect(handler.audioPlayer.playing, isFalse);
    });

    timedTest('auto-resume disabled keeps interrupted playback paused', (
      tester,
    ) async {
      await tester.pump();
      player.autoResumeAfterInterruption = false;
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true);
      await tester.pump();
      session.interrupt(false);
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest(
      'disconnect during a call prevents resuming through the speaker',
      (tester) async {
        await tester.pump();
        handler.audioPlayer.setPlaying(true);
        session.interrupt(true);
        await tester.pump();
        session.noisy.add(null);
        await tester.pump();
        session.interrupt(false);
        await tester.pump(const Duration(seconds: 1));
        expect(handler.audioPlayer.playing, isFalse);
        expect(handler.automaticPlays, 0);
      },
    );

    timedTest('disconnect during ducking stays paused after focus returns', (
      tester,
    ) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true, AudioInterruptionType.duck);
      await tester.pump();
      expect(handler.audioPlayer.playing, isTrue);
      session.noisy.add(null);
      await tester.pump();
      session.interrupt(false, AudioInterruptionType.duck);
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest('notification pause cancels an already scheduled resume', (
      tester,
    ) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true);
      await tester.pump();
      session.interrupt(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await handler.pause();
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest('notification pause during a call clears resume intent', (
      tester,
    ) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true);
      await tester.pump();
      await handler.pause();
      session.interrupt(false);
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest(
      'explicit playback after disconnect permits later call recovery',
      (tester) async {
        await tester.pump();
        handler.audioPlayer.setPlaying(true);
        session.noisy.add(null);
        await tester.pump();
        await handler.play(origin: PlayOrigin.userTap);
        session.interrupt(true);
        await tester.pump();
        session.interrupt(false);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(handler.audioPlayer.playing, isTrue);
        expect(handler.automaticPlays, 1);
      },
    );

    timedTest('legacy disconnect behavior also preserves an existing pause', (
      tester,
    ) async {
      await tester.pump();
      player.autoPauseOnDeviceDisconnect = false;
      session.noisy.add(null);
      await tester.pump(const Duration(seconds: 1));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest('legacy disconnect pauses and resumes an actively playing song', (
      tester,
    ) async {
      await tester.pump();
      player.autoPauseOnDeviceDisconnect = false;
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      await tester.pump(const Duration(milliseconds: 600));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
    });

    timedTest(
      'block interruption keeps audio playing but disconnect still stops it',
      (tester) async {
        await tester.pump();
        player.audioInterruptionEnabled = false;
        handler.audioPlayer.setPlaying(true);
        session.interrupt(true);
        await tester.pump();
        expect(handler.audioPlayer.playing, isTrue);
        session.noisy.add(null);
        await tester.pump(const Duration(milliseconds: 600));
        session.interrupt(false);
        await tester.pump(const Duration(milliseconds: 600));
        expect(handler.audioPlayer.playing, isFalse);
        expect(handler.automaticPlays, 0);
      },
    );

    timedTest(
      'controller pause while a call has already paused cancels recovery',
      (tester) async {
        await tester.pump();
        handler.audioPlayer.setPlaying(true);
        session.interrupt(true);
        await tester.pump();
        await player.pause();
        session.interrupt(false);
        await tester.pump(const Duration(milliseconds: 600));
        expect(handler.audioPlayer.playing, isFalse);
        expect(handler.automaticPlays, 0);
      },
    );
  } else {
    timedTest('断连后紧接着加入通话蓝牙仍然暂停', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 350));
      handler.audioPlayer.setPlaying(true);
      session.removeExternalDevices();
      await tester.pump(const Duration(milliseconds: 15));
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 450));
      expect(handler.audioPlayer.playing, isFalse);
    });

    timedTest('一条系统断连信号只暂停一次', (tester) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.pauseCalls, 1);
    });

    timedTest('设备枚举不可用时，仍处理系统断连信号', (tester) async {
      session.failEnumeration = true;
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.pauseCalls, 1);
    });

    timedTest('设备移除且无 becomingNoisy 时兜底暂停（B2）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      handler.audioPlayer.setPlaying(true);
      await tester.pump(const Duration(milliseconds: 100));

      // 只有设备移除事件，不发 noisy 广播。
      session.removeExternalDevices();
      await tester.pump(const Duration(milliseconds: 200));
      expect(handler.audioPlayer.playing, isFalse);

      // 兜底暂停后不得自动恢复（扬声器上绝不续播）。
      await tester.pump(const Duration(milliseconds: 700));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest('断连暂停后重连耳机自动恢复（I1）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);

      // 蓝牙耳机重新连接并确认路由生效。
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 900));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
    });

    timedTest('通话结束后路由未回耳机不恢复，回连后唤醒（B4）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));
      handler.audioPlayer.setPlaying(true);

      // 通话开始（此时路由还在蓝牙耳机上）。
      session.interrupt(true);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);

      // 通话中耳机断开（A2DP 让位给通话/被关闭）。
      session.removeExternalDevices();
      await tester.pump(const Duration(milliseconds: 150));

      // 通话结束：路由还在扬声器 → 恢复被 defer，不得外放。
      session.interrupt(false);
      await tester.pump(const Duration(milliseconds: 800));
      expect(handler.audioPlayer.playing, isFalse);

      // 耳机回连：被推迟的恢复唤醒。
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 900));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
    });

    timedTest('无来电时移除通话蓝牙不触发起播，手动播放后能自动切歌', (tester) async {
      await tester.pump();
      player.autoPlayOnDeviceConnected = true;
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 350));
      session.removeScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 650));
      expect(handler.automaticPlays, 0);

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.audioPlayer.playing, isTrue);
      handler.audioPlayer.complete();
      await tester.pump(const Duration(milliseconds: 300));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('扬声器播放被来电打断，通话蓝牙移除后仍等焦点归还才恢复一次', (tester) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 350));
      session.removeScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 650));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);

      session.interrupt(false);
      await tester.pump(const Duration(milliseconds: 700));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
    });

    timedTest('只连通话通道的蓝牙不触发自动播放（B5）', (tester) async {
      await tester.pump();
      player.autoPlayOnDeviceConnected = true;

      // SCO 设备出现：不算媒体输出，不产生 ready 信号。
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 900));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    });

    timedTest('连接确认后的蓝牙设备可自动播放（B5 正向）', (tester) async {
      await tester.pump();
      player.autoPlayOnDeviceConnected = true;

      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 900));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
    });

    for (final (first, resume, connect, unplug) in const [
      (PauseCause.user, false, false, false),
      (PauseCause.user, true, false, false),
      (PauseCause.disconnect, false, true, false),
      (PauseCause.disconnect, true, true, true),
    ]) {
      final order = first == PauseCause.user ? 'pause→noisy' : 'noisy→pause';
      timedTest('$order 重连第 299ms 恢复=$resume、自播=$connect、再拔出=$unplug', (
        tester,
      ) async {
        session.currentDevices = {
          AudioDevice(
            id: 'wired',
            name: '有线耳机',
            isInput: false,
            isOutput: true,
            // ignore: experimental_member_use
            type: AudioDeviceType.wiredHeadphones,
          ),
        };
        await tester.pump();
        handler.audioPlayer.setPlaying(true);
        await player.setAutoPlayOnDeviceConnected(true);

        // 系统补发的 pause 可能在 noisy 前或后，媒体键均不得在扬声器上起播。
        if (first == PauseCause.user) await handler.pause();
        session.currentDevices = {};
        session.noisy.add(null);
        await tester.pump();
        if (first == PauseCause.disconnect) await handler.pause();
        await handler.play();
        expect(handler.audioPlayer.playing, isFalse);
        expect(handler.automaticPlays, 0);
        expect(await PlayerController.isPausedByDisconnect(), isTrue);

        session.addBluetoothMediaDevice();
        await tester.pump(const Duration(milliseconds: 250)); // 路由确认
        await tester.pump(const Duration(milliseconds: 299));
        expect(handler.automaticPlays, 0);
        expect(await PlayerController.isPausedByDisconnect(), isTrue);
        await player.setAutoResumeAfterInterruption(resume);
        await player.setAutoPlayOnDeviceConnected(connect);
        if (unplug) {
          session.currentDevices = {};
          session.noisy.add(null);
        }
        await tester.pump(const Duration(milliseconds: 1));
        final shouldPlay = !unplug && (resume || connect);
        expect(handler.audioPlayer.playing, shouldPlay);
        expect(handler.automaticPlays, shouldPlay ? 1 : 0);
        expect(await PlayerController.isPausedByDisconnect(), !shouldPlay);
      });
    }

    // 重建会话前停掉旧监听，保留上一次的偏好和断连标记。
    Future<void> restartWithSavedSettings({bool bluetooth = false}) async {
      player.dispose();
      await session.close();
      session = _Session();
      if (bluetooth) session.addBluetoothMediaDevice();
      handler = _Handler();
      player = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => session,
      );
    }

    timedTest('断连后迟到的设备查询不能触发自动恢复', (tester) async {
      await tester.pump();
      handler.audioPlayer.setPlaying(true);
      session.pendingQuery = Completer<Set<AudioDevice>>();
      session.addBluetoothMediaDevice();
      final old = session.currentDevices;
      await tester.pump(const Duration(milliseconds: 350));
      expect(session.queried.isCompleted, isTrue);
      session.currentDevices = {};
      session.noisy.add(null);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      session.pendingQuery!.complete(old);
      await tester.pump(const Duration(milliseconds: 550));
      expect(handler.automaticPlays, 0);
    });

    timedTest('断连挂起时深链播放被闸门拒绝，用户显式播放放行（B3）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 深链 toggle：externalLink 来源 + 断连挂起 + 路由落回扬声器 → defer。
      await player.togglePlay(origin: PlayOrigin.externalLink);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 用户在 App 内显式播放：userTap 解锁放行。
      await player.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('引擎被动停止且无任何系统事件时兜底记录断连（真机 B2 场景）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      // 等路由监视器完成防抖确认，确保暂停前快照是「外部输出」。
      await tester.pump(const Duration(milliseconds: 700));
      handler.audioPlayer.setPlaying(true);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isTrue);

      // 真机实测场景：MIUI 拔蓝牙不发 becomingNoisy、设备事件缺席，
      // AudioTrack 被系统直接停掉——引擎被动暂停，无任何归因来源。
      session.currentDevices = {};
      handler.audioPlayer.setPlaying(false);
      // 等待被动暂停探测完成权威路由查询与归因。
      await tester.pump(const Duration(milliseconds: 500));
      expect(handler.audioPlayer.playing, isFalse);

      // 断连挂起生效：系统媒体入口 PLAY（车机/媒体键）不得起播外放。
      await handler.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 用户显式播放解除挂起并正常起播。
      await player.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('断连暂停跨重启：恢复自启动不自动播放（B6）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 断连标记已持久化。
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isTrue,
        reason: '断连暂停必须落盘，重启后才能禁止自启动外放',
      );

      // 模拟重启：新建 player（同一 prefs），上次歌曲恢复自启动流程。
      await restartWithSavedSettings();
      player.currentSong = const Song(
        id: '1',
        title: 'Route',
        artist: 'Artist',
        hash: 'ROUTE',
        source: SongSource.netease,
      );
      await tester.pump();

      // 恢复上次播放列表（autoPlay）：读到断连标记 → 降级为仅预加载。
      await player.prepareRestoredSong(autoPlay: true);
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);

      // 用户显式播放清除断连标记并正常起播。
      await player.play();
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('冷启动断连挂起覆盖开机自启与系统媒体入口', (tester) async {
      // 上次运行因断连暂停：标记落盘。
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('playback.paused_by_disconnect', true);

      await restartWithSavedSettings();
      const song = Song(
        id: '1',
        title: 'Route',
        artist: 'Artist',
        hash: 'ROUTE',
        source: SongSource.kugou,
      );
      player.currentSong = song;
      api.url = Completer<PlayUrl>()
        ..complete(
          const PlayUrl(url: 'https://example.test/a.mp3', hash: 'ROUTE'),
        );
      // 等设置恢复（含断连挂起）完成。
      await player.settingsRestored;

      // 开机自启播放（automatic 来源）不得在扬声器上放行。
      await player.playSong(song, queue: [song], userInitiated: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 预加载后系统媒体入口 PLAY（systemMedia）同样被挂起。
      await handler.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 用户显式播放才解除挂起。
      await player.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isTrue);
      await tester.pump(const Duration(milliseconds: 50));
      expect(prefs.getBool('playback.paused_by_disconnect'), isFalse);
    });

    timedTest('冷启动时耳机已连接：挂起不阻止外部路由上的自动恢复', (tester) async {
      // 上次因断连暂停落盘，但本次开机前耳机已经连上。
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('playback.paused_by_disconnect', true);

      await restartWithSavedSettings(bluetooth: true);
      const song = Song(
        id: '1',
        title: 'Route',
        artist: 'Artist',
        hash: 'ROUTE',
        source: SongSource.kugou,
      );
      player.currentSong = song;
      api.url = Completer<PlayUrl>()
        ..complete(
          const PlayUrl(url: 'https://example.test/a.mp3', hash: 'ROUTE'),
        );
      // 等设置恢复与路由确认（防抖 250ms）都完成。
      await player.settingsRestored;
      await tester.pump(const Duration(milliseconds: 400));

      // 外部路由上 automatic 不被挂起拦截：安全上下文已重建。
      await player.playSong(song, queue: [song], userInitiated: false);
      await tester.pump(const Duration(milliseconds: 150));
      expect(handler.audioPlayer.playing, isTrue);

      // 起播成功后标记清除，下次重启不再误判。
      await tester.pump(const Duration(milliseconds: 50));
      expect(prefs.getBool('playback.paused_by_disconnect'), isFalse);
    });

    timedTest('扬声器上的被动停止不归因为断连（复审问题 2）', (tester) async {
      await tester.pump();
      session.currentDevices = {}; // 按钮在扬声器上听歌
      handler.audioPlayer.setPlaying(true);
      await tester.pump(const Duration(milliseconds: 100));

      // 无本应用暂停请求的引擎停止（被动暂停）。
      handler.audioPlayer.setPlaying(false);
      await tester.pump(const Duration(milliseconds: 600));

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isNot(true),
        reason: '暂停前后都没有外部输出，不是断连',
      );

      // 未建立断连挂起：系统媒体在扬声器上仍可起播。
      await handler.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('路由查询期间开始新播放，不得回写断连归因', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));
      handler.audioPlayer.setPlaying(true);
      await tester.pump(const Duration(milliseconds: 50));

      // 设备移除但事件缺席；权威查询故意变慢，留出新播放窗口。
      session.getDevicesDelay = const Duration(milliseconds: 300);
      session.currentDevices = {};
      handler.audioPlayer.setPlaying(false);
      await tester.pump(const Duration(milliseconds: 50));

      // 查询尚未返回时用户点了新歌。
      api.url = Completer<PlayUrl>()
        ..complete(
          const PlayUrl(url: 'https://example.test/b.mp3', hash: 'HASH'),
        );
      await player.playSong(localA);
      await tester.pump(const Duration(milliseconds: 500));

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isNot(true),
        reason: '旧查询返回时必须确认仍是同一次播放意图',
      );
      expect(handler.audioPlayer.playing, isTrue);
      session.getDevicesDelay = Duration.zero;
    });

    timedTest('扬声器上自然播完不被误判为断连暂停（B10）', (tester) async {
      await tester.pump();
      // 扬声器播放：路由「已知但没有外部输出」——正是误判的高危快照。
      session.currentDevices = {};
      handler.audioPlayer.setPlaying(true);
      await tester.pump(const Duration(milliseconds: 50));

      // 自然播完：processingState=completed 与 playing=false 同一事件。
      handler.audioPlayer.finishNaturally();
      await tester.pump(const Duration(milliseconds: 500));

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isNot(true),
        reason: '自然播完不是断连，不得落断连标记',
      );

      // 未建立断连挂起：系统媒体入口（车机/媒体键）可正常起播下一首。
      await handler.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('重连自动恢复成功后清除断连持久化标记（B10）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));
      handler.audioPlayer.setPlaying(true);
      session.noisy.add(null);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isTrue,
        reason: '断连暂停先落盘',
      );

      // 耳机回连 → 自动恢复。
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 900));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);

      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isFalse,
        reason: '恢复成功后必须清除标记，否则重启会再次禁止自动播放',
      );
    });

    timedTest('自然播完之后通话结束仍自动恢复（复审问题 4）', (tester) async {
      await tester.pump();
      // 先真正起播，再让这首歌自然播完（会话内非常常见的事件）。
      await player.play();
      await tester.pump(const Duration(milliseconds: 50));
      handler.audioPlayer.finishNaturally();
      await tester.pump(const Duration(milliseconds: 200));

      // 自动切下一首：走统一闸门出口重新起播。
      await player.togglePlay();
      await tester.pump(const Duration(milliseconds: 50));
      expect(handler.audioPlayer.playing, isTrue);

      // 来电：焦点丢失 → 暂停。
      session.interrupt(true);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);

      // 通话结束：默认开启「打断结束自动恢复」。
      session.interrupt(false);
      await tester.pump(const Duration(milliseconds: 900));
      expect(
        handler.audioPlayer.playing,
        isTrue,
        reason: '自然播完的陈旧归因不得吞掉打断恢复资格',
      );
    });

    timedTest('自然播完之后无事件的被动停止仍归因断连（复审问题 4）', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 100));

      // 蓝牙耳机上播放 → 一首歌自然播完 → 下一首继续播。
      await player.play();
      await tester.pump(const Duration(milliseconds: 50));
      handler.audioPlayer.finishNaturally();
      await tester.pump(const Duration(milliseconds: 200));
      await player.togglePlay();
      await tester.pump(const Duration(milliseconds: 50));
      expect(handler.audioPlayer.playing, isTrue);

      // 模拟 MIUI：拔蓝牙既无 becomingNoisy 也无设备事件，AudioTrack 被系统停掉。
      session.currentDevices = {};
      handler.audioPlayer.setPlaying(false);
      await tester.pump(const Duration(milliseconds: 600));

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('playback.paused_by_disconnect'),
        isTrue,
        reason: '被动暂停兜底不能因上一首已播完而失效',
      );
    });

    timedTest('Android LE Audio(TYPE_BLE_HEADSET=26) 与 SCO 共存时，曲终正常自动切下一首', (
      tester,
    ) async {
      const deviceChannel = MethodChannel('kgka_music_hl/device');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(deviceChannel, (call) async {
        if (call.method == 'getAudioOutputDeviceTypes') {
          return <String, int>{'ble-buds': 26};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(deviceChannel, null),
      );

      final bleBuds = AudioDevice(
        id: 'ble-buds',
        name: 'Galaxy Buds3 Pro',
        isInput: false,
        isOutput: true,
        // ignore: experimental_member_use
        type: AudioDeviceType.unknown,
      );
      session.currentDevices = {bleBuds};
      session.addScoOnlyDevice();
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: {bleBuds},
          devicesRemoved: const {},
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.audioPlayer.playing, isTrue);

      handler.audioPlayer.complete();
      await tester.pump(const Duration(milliseconds: 300));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('仅通话蓝牙（手表/车机 HFP）常驻连接时，手动起播后曲终应正常切下一首，但连接本身不自播', (tester) async {
      await tester.pump();
      player.autoPlayOnDeviceConnected = true;
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 500));
      expect(handler.automaticPlays, 0);

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.audioPlayer.playing, isTrue);

      handler.audioPlayer.complete();
      await tester.pump(const Duration(milliseconds: 300));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('降音期间曲终应继续切到下一首，降音结束后恢复原音量', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 350));
      await handler.audioPlayer.setVolume(0.8);

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.audioPlayer.playing, isTrue);

      // 提示音/导航触发 duck，音乐保持低音量继续播放，期间正好播完。
      session.interrupt(true, AudioInterruptionType.duck);
      await tester.pump();
      expect(handler.audioPlayer.volume, 0.4);

      handler.audioPlayer.complete();
      await tester.pump(const Duration(milliseconds: 300));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.audioPlayer.volume, 0.4);

      session.interrupt(false, AudioInterruptionType.duck);
      await tester.pump();
      expect(handler.audioPlayer.volume, 0.8);
    });

    timedTest('瞬时打断期间到达曲终，打断结束恢复后应补切下一首而非卡死', (tester) async {
      await tester.pump();
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 350));

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.audioPlayer.playing, isTrue);

      // 来电打断期间底层落到 completed。
      session.interrupt(true, AudioInterruptionType.pause);
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      handler.audioPlayer.complete();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localA));

      // 来电结束恢复播放后，发现仍停在 completed 应自动补切到 B。
      session.interrupt(false, AudioInterruptionType.pause);
      await tester.pump(const Duration(milliseconds: 900));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('Android 车机总线（TYPE_BUS）与通话蓝牙共存时，方控切歌在播放和暂停态均正常生效', (
      tester,
    ) async {
      session.addCarBusDevice();
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 350));

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.loadedSong, same(localA));
      expect(handler.audioPlayer.playing, isTrue);

      // 播放中按方向盘下一曲 / 上一曲。
      await handler.skip();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);

      await handler.skipBack();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localA));
      expect(handler.audioPlayer.playing, isTrue);

      // 暂停态下车机总线仍属于有效媒体输出，方控切歌继续生效。
      await player.pause();
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);

      await handler.skip();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('无 BUS 的定制车机（仅通话蓝牙共存）播放中方控连按切歌生效，暂停后空闲态仍防外放', (tester) async {
      session.addScoOnlyDevice();
      await tester.pump(const Duration(milliseconds: 350));

      const localC = Song(
        id: 'c',
        title: 'C',
        artist: 'Artist',
        hash: 'LOCAL_C',
        source: SongSource.netease,
      );
      await player.playSong(localA, queue: [localA, localB, localC]);
      expect(handler.loadedSong, same(localA));
      expect(handler.audioPlayer.playing, isTrue);

      // 模拟加载期间底层短暂停播并连按两次方向盘下一曲：活跃会话切歌必须全部放行。
      final firstLoad = Completer<void>();
      handler.sourceLoad = firstLoad;
      final firstSkip = handler.skip();
      await tester.pump();
      handler.audioPlayer.setPlaying(false);
      final secondSkip = handler.skip();
      await tester.pump();
      handler.sourceLoad = null;
      firstLoad.complete();
      await firstSkip;
      await secondSkip;
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localC));
      expect(handler.audioPlayer.playing, isTrue);

      // 暂停后退回空闲态：仅通话蓝牙上的未授权系统切歌与起播仍被拦截。
      await player.pause();
      await tester.pump();
      expect(handler.audioPlayer.playing, isFalse);
      await handler.skip();
      await handler.play();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localC));
      expect(handler.audioPlayer.playing, isFalse);
    });

    timedTest('车机导航降音（duck）期间方控上下曲切歌正常生效', (tester) async {
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 350));

      await player.playSong(localA, queue: [localA, localB]);
      expect(handler.loadedSong, same(localA));
      expect(handler.audioPlayer.playing, isTrue);

      session.interrupt(true, AudioInterruptionType.duck);
      await tester.pump();

      await handler.skip();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localB));
      expect(handler.audioPlayer.playing, isTrue);

      await handler.skipBack();
      await tester.pump(const Duration(milliseconds: 100));
      expect(handler.loadedSong, same(localA));
      expect(handler.audioPlayer.playing, isTrue);
    });

    timedTest('播放中途高频 positionStream 回调不触发 trackTransition 门控日志刷屏', (
      tester,
    ) async {
      session.addBluetoothMediaDevice();
      await tester.pump(const Duration(milliseconds: 350));
      await player.playSong(localA, queue: [localA, localB]);
      handler.audioPlayer.emitDuration(const Duration(seconds: 180));
      await tester.pump();

      final gateLogs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null && message.contains('[KA Music][gate] decide(')) {
          gateLogs.add(message);
        }
      };
      try {
        // 模拟播放中途 60 次 200ms 位置推送（1s ~ 120s），距离曲尾远大于 750ms。
        for (var sec = 1; sec <= 60; sec++) {
          handler.audioPlayer.emitPosition(Duration(seconds: sec * 2));
        }
        await tester.pump();
        expect(
          gateLogs,
          isEmpty,
          reason:
              '未进入曲尾 750ms 窗口前不应评估 _canHandleCompletion / decide(trackTransition)',
        );

        // 进入曲尾 750ms 兜底窗口后，连续多次位置推送也只登记一次定时器、最多记录一次日志。
        handler.audioPlayer.emitPosition(const Duration(milliseconds: 179400));
        handler.audioPlayer.emitPosition(const Duration(milliseconds: 179600));
        handler.audioPlayer.emitPosition(const Duration(milliseconds: 179800));
        await tester.pump();
        expect(gateLogs.where((l) => l.contains('trackTransition')).length, 1);
      } finally {
        debugPrint = originalDebugPrint;
      }
    });
  }
}

void _otherCases() {
  late _Session session;
  late _Handler handler;
  late PlayerController player;
  late _Api api;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    session = _Session();
    handler = _Handler();
    api = _Api();
    player = PlayerController(
      api,
      handler,
      audioSessionProvider: () async => session,
    );
    player.currentSong = const Song(
      id: '1',
      title: 'Test',
      artist: 'Artist',
      hash: 'HASH',
    );
  });

  tearDown(() async {
    await Future<void>.delayed(Duration.zero);
    player.dispose();
    await session.close();
    debugDefaultTargetPlatformOverride = null;
  });

  test('被拒绝或起播期间又暂停的系统请求不应确认恢复', () async {
    final engine = _Player();
    final transport = MusicAudioHandler(player: engine);
    addTearDown(transport.close);
    var confirmations = 0;
    transport.attachTransportControls(
      onNext: () async {},
      onPrevious: () async {},
      onSystemPlayStarted: () => confirmations++,
    );
    transport.attachPlaybackGate((_) => PlayDecision.deny);
    await transport.play();
    expect(engine.playing, isFalse);
    expect(confirmations, 0);

    transport.attachPlaybackGate((_) => PlayDecision.allow);
    final starting = engine.playerStateStream.firstWhere((s) => s.playing);
    final pending = transport.play();
    await starting;
    // 先让同步测试流分发完起播事件，再模拟下一次用户操作。
    await Future<void>.delayed(Duration.zero);
    await transport.pause();
    await pending;
    expect(engine.playing, isFalse);
    expect(confirmations, 0);
  });

  test('系统媒体键恢复成功后，下一次来电结束可以继续播放', () async {
    final engine = _Player();
    final transport = MusicAudioHandler(player: engine);
    final calls = _Session();
    final controller = PlayerController(
      api,
      transport,
      audioSessionProvider: () async => calls,
    )..currentSong = player.currentSong;
    addTearDown(calls.close);
    addTearDown(transport.close);
    addTearDown(controller.dispose);
    await controller.settingsRestored;
    engine.setPlaying(true);
    await transport.pause();
    expect(engine.playing, isFalse);
    await transport.play();
    expect(engine.playing, isTrue);
    calls.interrupt(true);
    await Future<void>.delayed(Duration.zero);
    expect(engine.playing, isFalse);
    calls.interrupt(false);
    await Future<void>.delayed(const Duration(milliseconds: 1150));
    expect(engine.playing, isTrue);
  });

  test('手动暂停后通过系统媒体键恢复播放，曲终正常自动切下一首（#227）', () async {
    final engine = _RealTransportPlayer();
    final transport = MusicAudioHandler(player: engine);
    final calls = _Session();
    final controller = PlayerController(
      _RealTransportApi(),
      transport,
      audioSessionProvider: () async => calls,
    );
    addTearDown(calls.close);
    addTearDown(transport.close);
    addTearDown(controller.dispose);
    await controller.settingsRestored;

    await controller.playSong(localA, queue: [localA, localB]);
    expect(engine.playing, isTrue);
    expect(transport.loadedSong, same(localA));

    // 用户手动暂停（记录 PauseCause.user），随后经通知栏/锁屏/耳机键恢复。
    await controller.pause();
    expect(engine.playing, isFalse);
    await transport.play();
    expect(engine.playing, isTrue);

    // 曲终自然到达 completed：必须清除旧 user 暂停并自动切到 localB。
    engine.complete();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(transport.loadedSong, same(localB));
    expect(controller.currentSong, same(localB));
    expect(engine.playing, isTrue);
  });

  test('系统媒体键恢复起播 50ms 稳定窗口内到达曲终，确认起播后应补切下一首', () async {
    final engine = _RealTransportPlayer();
    final transport = MusicAudioHandler(player: engine);
    final calls = _Session();
    final controller = PlayerController(
      _RealTransportApi(),
      transport,
      audioSessionProvider: () async => calls,
    );
    addTearDown(calls.close);
    addTearDown(transport.close);
    addTearDown(controller.dispose);
    await controller.settingsRestored;

    await controller.playSong(localA, queue: [localA, localB]);
    await controller.pause();
    expect(engine.playing, isFalse);

    // 系统媒体键发起恢复，但曲目在 50ms 稳定窗口结束前即到达 completed：
    // 彼时 PauseCause.user 尚未解除，完结事件会被第一次拦截；稳定确认后须补切。
    final starting = engine.playerStateStream.firstWhere((s) => s.playing);
    final resuming = transport.play();
    await starting;
    engine.complete();
    await resuming;

    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(transport.loadedSong, same(localB));
    expect(controller.currentSong, same(localB));
    expect(engine.playing, isTrue);
  });

  test('曲目停在未消费的 completed 时，系统媒体键播放应直接推进到下一首而非卡死', () async {
    final engine = _RealTransportPlayer();
    final transport = MusicAudioHandler(player: engine);
    final calls = _Session();
    final controller = PlayerController(
      _RealTransportApi(),
      transport,
      audioSessionProvider: () async => calls,
    )..autoResumeAfterInterruption = false;
    addTearDown(calls.close);
    addTearDown(transport.close);
    addTearDown(controller.dispose);
    await controller.settingsRestored;

    await controller.playSong(localA, queue: [localA, localB]);
    // 瞬时打断期间落到 completed 且关闭了自动恢复，打断结束后停在曲尾未切歌。
    calls.interrupt(true);
    await Future<void>.delayed(Duration.zero);
    expect(engine.playing, isFalse);
    engine.complete();
    await Future<void>.delayed(Duration.zero);
    calls.interrupt(false);
    await Future<void>.delayed(Duration.zero);
    expect(transport.loadedSong, same(localA));
    expect(engine.processingState, ProcessingState.completed);
    expect(engine.playing, isFalse);

    // 按系统媒体播放键：应切到 localB 并离开 completed 正常播放。
    await transport.play();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(transport.loadedSong, same(localB));
    expect(controller.currentSong, same(localB));
    expect(engine.processingState, ProcessingState.ready);
    expect(engine.playing, isTrue);
  });

  testWidgets('睡眠定时播完当曲暂停停在 completed 后，系统媒体键播放应从曲首重播且之后可正常切歌', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    final engine = _RealTransportPlayer();
    final transport = MusicAudioHandler(player: engine);
    final calls = _Session();
    final controller = PlayerController(
      _RealTransportApi(),
      transport,
      audioSessionProvider: () async => calls,
    );
    try {
      await tester.pump();
      await controller.settingsRestored;
      final startPlay = controller.playSong(localA, queue: [localA, localB]);
      await tester.pump(const Duration(milliseconds: 100));
      await startPlay;
      expect(engine.playing, isTrue);

      // 触发「播完当前曲停止」：消费本次 completed 并在曲尾暂停。
      controller.setSleepTimerFinishSong(Duration.zero);
      await tester.pump(const Duration(seconds: 1));
      engine.complete();
      await tester.pump(const Duration(milliseconds: 200));
      expect(transport.loadedSong, same(localA));
      expect(engine.processingState, ProcessingState.completed);
      expect(engine.playing, isFalse);

      // 之后在锁屏/通知栏/耳机按播放：应 seek(0) 重播 localA（不是空停在 completed）。
      final beforeSeeks = engine.seekCalls;
      final playFuture = transport.play();
      await tester.pump(const Duration(milliseconds: 150));
      await playFuture;
      expect(engine.seekCalls, greaterThan(beforeSeeks));
      expect(transport.loadedSong, same(localA));
      expect(engine.processingState, ProcessingState.ready);
      expect(engine.playing, isTrue);

      // 重播后的这一轮自然播完，应正常切到 localB。
      engine.complete();
      await tester.pump(const Duration(milliseconds: 300));
      expect(transport.loadedSong, same(localB));
      expect(controller.currentSong, same(localB));
      expect(engine.playing, isTrue);
    } finally {
      controller.dispose();
      await transport.close();
      await calls.close();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('duck lowers volume and restores the exact previous level', () async {
    await Future<void>.delayed(Duration.zero);
    await handler.audioPlayer.setVolume(.8);
    handler.audioPlayer.setPlaying(true);
    session.interrupt(true, AudioInterruptionType.duck);
    await Future<void>.delayed(Duration.zero);
    expect(handler.audioPlayer.volume, .4);
    session.interrupt(false, AudioInterruptionType.duck);
    await Future<void>.delayed(Duration.zero);
    expect(handler.audioPlayer.volume, .8);
    expect(handler.automaticPlays, 0);
  });

  test('duck end does not overwrite a volume changed by the user', () async {
    await Future<void>.delayed(Duration.zero);
    session.interrupt(true, AudioInterruptionType.duck);
    await Future<void>.delayed(Duration.zero);
    await handler.audioPlayer.setVolume(.3);
    session.interrupt(false, AudioInterruptionType.duck);
    await Future<void>.delayed(Duration.zero);
    expect(handler.audioPlayer.volume, .3);
  });

  test(
    'unknown interruption end does not grant permission to resume',
    () async {
      await Future<void>.delayed(Duration.zero);
      handler.audioPlayer.setPlaying(true);
      session.interrupt(true, AudioInterruptionType.unknown);
      await Future<void>.delayed(Duration.zero);
      session.interrupt(false, AudioInterruptionType.unknown);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    },
  );

  const localC = Song(
    id: 'c',
    title: 'C',
    artist: 'Artist',
    hash: 'LOCAL_C',
    source: SongSource.netease,
  );

  test('断连时系统跳曲和外部控制都不能清除挂起或消耗点播', () async {
    await player.playSong(localA, queue: [localA, localB]);
    await player.addToQueue(localC);
    session.noisy.add(null);
    await Future<void>.delayed(Duration.zero);
    await handler.skip();
    await player.externalSkip();
    await player.externalSkip(back: true);
    await player.playSong(
      localB,
      queue: [localB],
      playOrigin: PlayOrigin.externalLink,
    );
    expect(player.currentSong, localA);
    expect(handler.audioPlayer.playing, isFalse);
    expect(player.pendingSongs, [localC]);
    await player.next();
    expect(handler.loadedSong, localC);
  });

  test('单曲循环先兑现点播，打断加载后只在恢复成功时消费', () async {
    await player.playSong(localA, queue: [localA, localB]);
    player.playbackMode = PlaybackMode.singleLoop;
    await player.addToQueue(localB);
    handler.sourceLoad = Completer<void>();
    handler.audioPlayer.complete();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(player.currentSong, localB);
    session.noisy.add(null);
    await Future<void>.delayed(Duration.zero);
    handler.sourceLoad!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(player.pendingSongs, [localB]);
    expect(handler.audioPlayer.playing, isFalse);
    await player.play();
    expect(player.pendingSongs, isEmpty);
    expect(handler.loadedSong, localB);
    await player.next();
    expect(handler.loadedSong, localA);
  });

  test('播完当前首停止优先于待播与私人 FM 续杯', () async {
    await player.startPersonalFm(initialSongs: [localA]);
    await player.addToQueue(localB);
    player.setSleepTimerFinishSong(Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    handler.audioPlayer.complete();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.loadedSong, localA);
    expect(player.pendingSongs, [localB]);
  });

  test('FM 续杯中新增点播优先，随后恢复推荐', () async {
    await player.startPersonalFm(initialSongs: [localA]);
    api.recommendations = Completer<List<Song>>();
    final refill = player.next();
    await player.addToQueue(localC);
    api.recommendations!.complete([localB]);
    await refill;
    expect(handler.loadedSong, localC);
    await player.next();
    expect(handler.loadedSong, localB);
    expect(player.isPersonalFmActive, isTrue);
  });

  test(
    'a newer cutover restores the volume muted by an older request',
    () async {
      await player.playSong(localA, queue: [localA, localB, localC]);
      await handler.audioPlayer.setVolume(.8);
      handler.sourceLoad = Completer<void>();
      final first = player.next();
      await Future<void>.delayed(Duration.zero);
      expect(handler.audioPlayer.volume, 0);

      // The outgoing song ends before the latest selection takes over.
      handler.audioPlayer.complete();
      final second = player.next();
      handler.sourceLoad!.complete();
      await Future.wait([first, second]);
      expect(handler.loadedSong, same(localC));
      expect(handler.audioPlayer.volume, .8);
    },
  );

  test(
    'switch mute and interruption ducking restore the base volume',
    () async {
      await player.playSong(localA, queue: [localA, localB]);
      await handler.audioPlayer.setVolume(.8);
      handler.sourceLoad = Completer<void>();
      final switching = player.next();
      await Future<void>.delayed(Duration.zero);
      expect(handler.audioPlayer.volume, 0);

      session.interrupt(true, AudioInterruptionType.duck);
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad!.complete();
      await switching;
      expect(handler.audioPlayer.volume, .4);

      session.interrupt(false, AudioInterruptionType.duck);
      await Future<void>.delayed(Duration.zero);
      expect(handler.audioPlayer.volume, .8);
    },
  );

  test(
    'permanent interruption restores ducked volume without a gain event',
    () async {
      await player.playSong(localA);
      await handler.audioPlayer.setVolume(.8);
      session.interrupt(true, AudioInterruptionType.duck);
      await Future<void>.delayed(Duration.zero);
      expect(handler.audioPlayer.volume, .4);

      session.interrupt(true, AudioInterruptionType.unknown);
      await Future<void>.delayed(Duration.zero);
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.audioPlayer.volume, .8);
    },
  );

  test(
    'consecutive completions advance after the previous start finishes',
    () async {
      await player.playSong(localA, queue: [localA, localB, localC]);
      final starting = Completer<void>();
      handler.pendingPlay = starting;
      handler.audioPlayer.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(handler.loadedSong, same(localB));
      handler.audioPlayer.complete();

      handler.pendingPlay = null;
      starting.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(handler.loadedSong, same(localC));
      expect(handler.automaticPlays, 3);
    },
  );

  test('重新点歌直接使用有效的歌词缓存，包括空歌词', () async {
    final cache = CacheService();
    player.cacheService = cache;
    final song = player.currentSong!;
    for (final lines in [
      [const LyricLine(time: Duration.zero, text: '缓存歌词')],
      <LyricLine>[],
    ]) {
      await cache.write('cache_lyric_${song.hash}', {
        'lines': lines.map((line) => line.toCache()).toList(),
      });
      await player.loadLyrics(song);
      expect(api.lyricRequests, 0);
      expect(
        player.lyrics.map((line) => line.text),
        lines.map((line) => line.text),
      );
    }
    await cache.remove('cache_lyric_${song.hash}');
    await player.loadLyrics(song);
    expect(api.lyricRequests, 1);
  });

  test('过期歌词缓存会重新请求', () async {
    final song = player.currentSong!;
    SharedPreferences.setMockInitialValues({
      'cache_lyric_${song.hash}': jsonEncode({
        'savedAt': DateTime(2020).millisecondsSinceEpoch,
        'payload': {'lines': []},
      }),
    });
    player.cacheService = CacheService();
    await player.loadLyrics(song);
    expect(api.lyricRequests, 1);
  });

  testWidgets('home startup recommendation is marked as automatic', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = null;
    final startupPlayer = _HomePlayer();
    api.daily = Completer<DailyRecommend>();
    final cache = CacheService();
    final auth = AuthController(api, cache)..isRestoring = false;
    final theme = ThemeController();
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(startupPlayer.dispose);
    Future<void> openHome() => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomePage(
            api: api,
            auth: auth,
            player: startupPlayer,
            cache: cache,
            theme: theme,
            downloads: _Downloads(),
            localMusic: _LocalMusic(),
          ),
        ),
      ),
    );

    await openHome();
    api.daily!.complete(const DailyRecommend(title: '每日推荐', songs: [localA]));
    await tester.pump();
    // Run the real homepage's post-frame callback and Windows startup delay.
    await tester.pump(const Duration(milliseconds: 350));
    expect(startupPlayer.requestedSong, same(localA));
    expect(startupPlayer.requestedQueue, [localA]);
    expect(startupPlayer.requestedByUser, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await openHome();
    await tester.pump();
    expect(api.dailyRequests, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('首页只复用当前账号的近期持久缓存，换号与过期均刷新', (tester) async {
    debugDefaultTargetPlatformOverride = null;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => null,
    );
    final homePlayer = _HomePlayer();
    final theme = ThemeController();
    final cache = CacheService();
    final auth = AuthController(api, cache)..isRestoring = false;
    addTearDown(homePlayer.dispose);
    addTearDown(theme.dispose);
    addTearDown(auth.dispose);
    api.daily = Completer<DailyRecommend>()
      ..complete(const DailyRecommend(title: '在线', songs: []));
    api.recommendations = Completer<List<Song>>()..complete([]);
    Future<void> open(String user, {bool stale = false}) async {
      auth.session = LoginSession(token: 'sample', userId: user);
      SharedPreferences.setMockInitialValues({
        'cache_home': jsonEncode({
          'savedAt':
              (stale ? DateTime(2020) : DateTime.now()).millisecondsSinceEpoch,
          'payload': {
            'userId': '7',
            'daily': const DailyRecommend(title: '本地', songs: []).toCache(),
          },
        }),
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HomePage(
              api: api,
              auth: auth,
              player: homePlayer,
              cache: cache,
              theme: theme,
              downloads: _Downloads(),
              localMusic: _LocalMusic(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpWidget(const SizedBox.shrink());
    }

    await open('7');
    expect(api.dailyRequests, 0);
    await open('8');
    expect(api.dailyRequests, 1);
    await open('7', stale: true);
    expect(api.dailyRequests, 2);
    await tester.pump(const Duration(seconds: 2));
  });

  test('automatic song request after disconnect stays paused', () async {
    await Future<void>.delayed(Duration.zero);
    session.noisy.add(null);
    await Future<void>.delayed(Duration.zero);
    await player.playSong(localA, userInitiated: false);
    expect(player.currentSong, same(localA));
    expect(player.errorMessage, isNull);
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.automaticPlays, 0);

    await player.playSong(localA);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('natural completion delay cannot unlock a later disconnect', () async {
    await Future<void>.delayed(Duration.zero);
    await player.playSong(localA, queue: [localA, localB]);
    final baselinePlays = handler.automaticPlays;
    handler.audioPlayer.complete();
    session.noisy.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.automaticPlays, baselinePlays);
    await player.playSong(localB);
    expect(
      handler.audioPlayer.playing,
      isTrue,
      reason: 'a later explicit request may unlock playback',
    );
  });

  test(
    'FM recommendation response cannot unlock a disconnect during the request',
    () async {
      await Future<void>.delayed(Duration.zero);
      await player.startPersonalFm(initialSongs: [localA]);
      final baselinePlays = handler.automaticPlays;
      api.recommendations = Completer<List<Song>>();
      handler.audioPlayer.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      api.recommendations!.complete([localB]);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, baselinePlays);
    },
  );

  test(
    'single-loop seek cannot unlock a disconnect while it is pending',
    () async {
      await Future<void>.delayed(Duration.zero);
      await player.playSong(localA);
      final baselinePlays = handler.automaticPlays;
      player.playbackMode = PlaybackMode.singleLoop;
      handler.pendingSeek = Completer<void>();
      handler.audioPlayer.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      handler.pendingSeek!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, baselinePlays);
    },
  );

  test(
    'source load completion does not grant a new manual play intent',
    () async {
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad = Completer<void>();
      final pending = player.playSong(localA);
      await Future<void>.delayed(Duration.zero);
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad!.complete();
      await pending;
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    },
  );

  test(
    'startup restore auto-play cannot bypass a disconnect during loading',
    () async {
      await Future<void>.delayed(Duration.zero);
      player.currentSong = localA;
      handler.sourceLoad = Completer<void>();
      final pending = player.prepareRestoredSong(autoPlay: true);
      await Future<void>.delayed(Duration.zero);
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad!.complete();
      await pending;
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    },
  );

  test('restoring a song releases a superseded switch mute', () async {
    await player.playSong(localA, queue: [localA, localB, localC]);
    await handler.audioPlayer.setVolume(.8);
    final loading = Completer<void>();
    handler.sourceLoad = loading;
    final switching = player.next();
    await Future<void>.delayed(Duration.zero);
    expect(handler.audioPlayer.volume, 0);

    final restoring = player.prepareRestoredSong(
      autoPlay: true,
      expectedSong: localB,
    );
    loading.complete();
    await Future.wait([switching, restoring]);
    expect(handler.loadedSong, same(localB));
    expect(handler.audioPlayer.volume, .8);

    handler.audioPlayer.complete();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(handler.loadedSong, same(localC));
  });

  test('a delayed quality reload preserves a later song selection', () async {
    final networkSong = player.currentSong!;
    const initialUrl = PlayUrl(
      url: 'https://example.test/standard.mp3',
      hash: 'HASH',
    );
    api.url = Completer<PlayUrl>()..complete(initialUrl);
    await player.playSong(networkSong, queue: [networkSong, localB]);
    final qualityUrl = Completer<PlayUrl>();
    api.url = qualityUrl;
    final reloading = player.setAudioQuality(
      AudioQuality.high,
      reloadCurrent: true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(player.isPreparing, isTrue);

    await player.next();
    qualityUrl.complete(
      const PlayUrl(url: 'https://example.test/high.mp3', hash: 'HASH'),
    );
    await reloading;
    expect(player.currentSong, same(localB));
    expect(handler.loadedSong, same(localB));
    expect(handler.automaticPlays, 2);
  });

  test('网易云切音质走 wyy /song/url 解析链，不再使用旧 163 外链', () async {
    const neteaseSong = Song(
      id: '5',
      title: '网易云曲',
      artist: '歌手',
      hash: 'ne_5',
      source: SongSource.netease,
    );
    player.currentSong = neteaseSong;
    api.url = Completer<PlayUrl>()
      ..complete(const PlayUrl(url: 'test://ne_5', hash: 'ne_5'));
    await player.playSong(neteaseSong, queue: [neteaseSong]);

    api.neteaseQualities.clear();
    await player.setAudioQuality(AudioQuality.high, reloadCurrent: true);

    expect(api.neteaseQualities, [
      AudioQuality.high,
    ], reason: '切音质必须用目标音质重新走 wyy 解析');
    expect(handler.loadedSong?.hash, 'ne_5');
  });

  test(
    'quality reload does not resume after a disconnect during URL resolution',
    () async {
      await Future<void>.delayed(Duration.zero);
      handler.audioPlayer.setPlaying(true);
      api.url = Completer<PlayUrl>();
      final pending = player.setAudioQuality(
        AudioQuality.high,
        reloadCurrent: true,
      );
      await Future<void>.delayed(Duration.zero);
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      api.url!.complete(
        PlayUrl(url: 'https://example.test/audio.mp3', hash: 'HASH'),
      );
      await pending;
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    },
  );

  test(
    'source load completion waits while a pause interruption is active',
    () async {
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad = Completer<void>();
      final pending = player.playSong(localA);
      await Future<void>.delayed(Duration.zero);
      session.interrupt(true);
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad!.complete();
      await pending;
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    },
  );

  test('duck allows an explicit song change to start playing', () async {
    await Future<void>.delayed(Duration.zero);
    handler.audioPlayer.setPlaying(true);
    session.interrupt(true, AudioInterruptionType.duck);
    await Future<void>.delayed(Duration.zero);
    await player.playSong(localB);
    expect(handler.audioPlayer.playing, isTrue);
    expect(player.currentSong, same(localB));
  });

  test(
    'a song loaded during a call resumes only after the call ends',
    () async {
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad = Completer<void>();
      final pending = player.playSong(localA);
      await Future<void>.delayed(Duration.zero);
      session.interrupt(true);
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad!.complete();
      await pending;
      expect(handler.audioPlayer.playing, isFalse);
      session.interrupt(false);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(handler.audioPlayer.playing, isTrue);
      expect(handler.automaticPlays, 1);
    },
  );

  test(
    'disabled auto-resume revokes a source that finishes after the call',
    () async {
      await Future<void>.delayed(Duration.zero);
      player.autoResumeAfterInterruption = false;
      handler.sourceLoad = Completer<void>();
      final pending = player.playSong(localA);
      await Future<void>.delayed(Duration.zero);
      session.interrupt(true);
      await Future<void>.delayed(Duration.zero);
      session.interrupt(false);
      await Future<void>.delayed(Duration.zero);
      handler.sourceLoad!.complete();
      await pending;
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.automaticPlays, 0);
    },
  );

  test('来电结束后关闭自动恢复，迟到的音源不能自行起播', () async {
    await Future<void>.delayed(Duration.zero);
    handler.sourceLoad = Completer<void>();
    final pending = player.playSong(localA);
    await Future<void>.delayed(Duration.zero);
    session.interrupt(true);
    await Future<void>.delayed(Duration.zero);
    session.interrupt(false);
    await Future<void>.delayed(Duration.zero);
    await player.setAutoResumeAfterInterruption(false);
    handler.sourceLoad!.complete();
    await pending;
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.automaticPlays, 0);
    await player.togglePlay();
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('永久焦点丢失后手动恢复，曲终可以自动切到下一首', () async {
    await player.playSong(localA, queue: [localA, localB]);
    session.interrupt(true, AudioInterruptionType.unknown);
    await Future<void>.delayed(Duration.zero);
    expect(handler.audioPlayer.playing, isFalse);
    await player.togglePlay();
    expect(handler.audioPlayer.playing, isTrue);
    handler.audioPlayer.complete();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(handler.loadedSong, same(localB));
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('unknown end revokes a source that is still loading', () async {
    await Future<void>.delayed(Duration.zero);
    handler.sourceLoad = Completer<void>();
    final pending = player.playSong(localA);
    await Future<void>.delayed(Duration.zero);
    session.interrupt(true, AudioInterruptionType.unknown);
    await Future<void>.delayed(Duration.zero);
    session.interrupt(false, AudioInterruptionType.unknown);
    await Future<void>.delayed(Duration.zero);
    handler.sourceLoad!.complete();
    await pending;
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.automaticPlays, 0);
  });
}
