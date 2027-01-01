import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cover_service.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/platform_file_dialog.dart';
import 'package:kgka_music_hl/services/playback_audio_session.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/ui/widgets/audio_quality_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSession extends Fake implements AudioSession {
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

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast(sync: true);
  final processing = StreamController<ProcessingState>.broadcast(sync: true);
  final events = StreamController<PlaybackEvent>.broadcast(sync: true);
  double _volume = 1.0;
  bool _playing = false;

  @override
  bool get playing => _playing;
  @override
  ProcessingState processingState = ProcessingState.ready;
  @override
  Stream<PlayerState> get playerStateStream => states.stream;
  @override
  Stream<ProcessingState> get processingStateStream => processing.stream;
  @override
  Stream<PlaybackEvent> get playbackEventStream => events.stream;
  @override
  PlaybackEvent get playbackEvent => PlaybackEvent();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<int?> get androidAudioSessionIdStream => const Stream.empty();
  @override
  Duration position = Duration.zero;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  double get speed => 1.0;
  @override
  int? get androidAudioSessionId => null;
  @override
  double get volume => _volume;
  @override
  Future<void> setVolume(double value) async {
    _volume = value;
  }

  @override
  Future<void> play() async {
    _playing = true;
    states.add(PlayerState(true, ProcessingState.ready));
  }

  @override
  Future<void> pause() async {
    _playing = false;
    states.add(PlayerState(false, ProcessingState.ready));
  }

  @override
  Future<void> setSpeed(double speed) async {}
}

class _FakeHandler extends Fake implements MusicAudioHandler {
  @override
  final _FakeAudioPlayer audioPlayer = _FakeAudioPlayer();

  final sources = <String>[];
  final publishedQueues = <List<Song>>[];
  final seeks = <Duration>[];
  Song? _loadedSong;
  @override
  Song? get loadedSong => _loadedSong;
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
    sources.add(url);
    _loadedSong = song;
    if (queueOnLoaded == null || queueOnLoaded() != null) publishedSong = song;
  }

  @override
  Future<bool> playInternal(PlayOrigin origin) async {
    await audioPlayer.play();
    return audioPlayer.playing;
  }

  @override
  void cancelPendingPlay() {}

  @override
  Future<void> pause({bool userInitiated = true}) async {
    await audioPlayer.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    await seekGate?.future;
    audioPlayer.position = position;
  }

  Completer<void>? seekGate;

  @override
  Future<void> setSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {
    publishedQueues.add(queueSongs);
    if (currentSong != null) publishedSong = currentSong;
  }

  @override
  void attachTransportControls({
    Future<void> Function()? onNext,
    Future<void> Function()? onPrevious,
    void Function()? onPause,
    void Function()? onPlay,
    void Function()? onSystemPlayStarted,
    Future<void>? Function()? prepareSystemPlay,
    Future<void>? Function(Duration position)? onSeek,
    Future<void> Function(int index)? onSkipToQueueItem,
  }) {}

  @override
  void attachPlaybackGate(dynamic decide) {}

  @override
  void attachGateReady(Future<void> Function() ready) {}

  @override
  void setBluetoothLyricsTitleSync(bool enabled) {}

  @override
  void detachTransportControls() {}

  @override
  Future<void> close() async {}
}

class _ConfigurableMusicApi extends MusicApi {
  _ConfigurableMusicApi() : super(ApiClient());

  final List<AudioQuality> requestedQualities = [];
  bool failLossless = false;
  bool offline = false;
  Completer<void>? urlGate;
  final requested = Completer<void>();
  int? actualBr;
  final requestedSongs = <String>[];
  Completer<SongClimax?>? delayedClimax;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    requestedQualities.add(quality);
    requestedSongs.add(song.hash);
    if (urlGate != null) {
      if (!requested.isCompleted) requested.complete();
      await urlGate!.future;
    }
    if (offline) throw const SocketException('offline');
    if (quality == AudioQuality.lossless && failLossless) {
      throw Exception('无损音质暂时不可用');
    }
    return PlayUrl(
      url: 'https://example.test/${song.hash}_${quality.apiValue}.mp3',
      actualBr: actualBr,
      hash: song.hash,
    );
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];

  @override
  Future<SongClimax?> songClimax(String hash) async =>
      hash == 'HASH_A' ? delayedClimax?.future : null;
}

class _DelayedFile extends Fake implements File {
  _DelayedFile(this.file, this.ready);
  final File file;
  final Future<void> ready;
  @override
  Future<bool> exists() async {
    await ready;
    return file.exists();
  }
}

class _RestoringDownloads extends DownloadController {
  _RestoringDownloads(super.service, super.api);
  final lookingUp = Completer<void>();
  @override
  Future<String?> localPathFor(
    Song song,
    AudioQuality quality, {
    bool restoring = false,
  }) {
    if (!lookingUp.isCompleted) lookingUp.complete();
    return super.localPathFor(song, quality, restoring: restoring);
  }
}

class _DelayedDiscovery extends DownloadService {
  final opened = Completer<void>();
  final release = Completer<void>();

  @override
  Future<DownloadScan> discover(Set<String> known) async {
    final scan = await super.discover(known);
    opened.complete();
    await release.future;
    return scan;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  void target(TargetPlatform platform) {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  Future<Directory> isolatedStorage() async {
    final root = await Directory.systemTemp.createTemp('ka_mac_playback_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    return root;
  }

  // 暂停和定位会异步保存进度。另一个读取方能读到目标值后才可清理隔离目录。
  Future<void> expectSavedPosition(Song song, Duration expected) async {
    final reader = PlaybackStateStore();
    final elapsed = Stopwatch()..start();
    var saved = await reader.readPosition(song.hash);
    while (saved != expected && elapsed.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      saved = await reader.readPosition(song.hash);
    }
    expect(saved, expected, reason: '暂停进度应属于 ${song.hash}');
  }

  test(
    'PlayerController adjusts, mutes, persists, and restores volume',
    () async {
      final handler = _FakeHandler();
      final api = MusicApi(ApiClient());
      final controller = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => _FakeSession(),
      );
      await controller.settingsRestored;

      expect(controller.volume, 1.0);
      expect(controller.isMuted, isFalse);

      await controller.setVolume(0.65);
      expect(controller.volume, closeTo(0.65, 0.001));
      expect(handler.audioPlayer.volume, closeTo(0.65, 0.001));

      await controller.toggleMute();
      expect(controller.isMuted, isTrue);
      expect(handler.audioPlayer.volume, 0.0);

      await controller.toggleMute();
      expect(controller.isMuted, isFalse);
      expect(controller.volume, closeTo(0.65, 0.001));
      expect(handler.audioPlayer.volume, closeTo(0.65, 0.001));

      await controller.adjustVolume(0.1);
      expect(controller.volume, closeTo(0.75, 0.001));

      // 新建控制器从持久化存储恢复音量。
      final handler2 = _FakeHandler();
      final restored = PlayerController(
        api,
        handler2,
        audioSessionProvider: () async => _FakeSession(),
      );
      await restored.settingsRestored;
      expect(restored.volume, closeTo(0.75, 0.001));
      expect(handler2.audioPlayer.volume, closeTo(0.75, 0.001));

      controller.dispose();
      restored.dispose();
    },
  );

  test(
    'low volume (5%) and muted-across-restart (35%) restore exact volume without blasting',
    () async {
      final api = MusicApi(ApiClient());

      // 场景 1：5% 音量静音再取消静音，必须回到 5%（不能跳到 80%）
      final handler1 = _FakeHandler();
      final c1 = PlayerController(
        api,
        handler1,
        audioSessionProvider: () async => _FakeSession(),
      );
      await c1.settingsRestored;
      await c1.setVolume(0.05);
      expect(c1.volume, closeTo(0.05, 0.0001));
      await c1.toggleMute();
      expect(c1.isMuted, isTrue);
      expect(c1.volume, 0.0);
      expect(handler1.audioPlayer.volume, 0.0);
      await c1.toggleMute();
      expect(c1.isMuted, isFalse);
      expect(c1.volume, closeTo(0.05, 0.0001));
      expect(handler1.audioPlayer.volume, closeTo(0.05, 0.0001));

      // 场景 2：35% 音量静音后重启，重启后保持静音；取消静音回到 35%（不能跳到 100%）
      await c1.setVolume(0.35);
      await c1.toggleMute();
      expect(c1.isMuted, isTrue);
      c1.dispose();

      final handler2 = _FakeHandler();
      final c2 = PlayerController(
        api,
        handler2,
        audioSessionProvider: () async => _FakeSession(),
      );
      await c2.settingsRestored;
      expect(c2.isMuted, isTrue);
      expect(c2.volume, 0.0);
      expect(c2.unmutedVolume, closeTo(0.35, 0.0001));
      expect(handler2.audioPlayer.volume, 0.0);

      await c2.toggleMute();
      expect(c2.isMuted, isFalse);
      expect(c2.volume, closeTo(0.35, 0.0001));
      expect(handler2.audioPlayer.volume, closeTo(0.35, 0.0001));
      c2.dispose();
    },
  );

  test(
    'macOS status bar lyrics automatically show after cold-start queue or server restore',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final calls = <String>[];
      const lyricsChannel = MethodChannel('kgka_music_hl/desktop_lyrics');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(lyricsChannel, (call) async {
            calls.add(call.method);
            if (call.method == 'checkPermission') return true;
            return null;
          });

      try {
        const savedSong = Song(
          id: 's1',
          title: '七里香',
          artist: '周杰伦',
          hash: 'hash_qlx',
        );
        SharedPreferences.setMockInitialValues({
          'settings.desktop_lyrics_enabled': true,
          'playback.queue': jsonEncode([savedSong.toCache()]),
          'playback.current_song': jsonEncode(savedSong.toCache()),
        });

        final api = MusicApi(ApiClient());
        final c1 = PlayerController(
          api,
          _FakeHandler(),
          audioSessionProvider: () async => _FakeSession(),
        );
        await c1.settingsRestored;
        await c1.restoreQueueState();
        await Future<void>.delayed(Duration.zero);
        expect(calls, contains('show'));
        c1.dispose();

        // 服务端「继续播放」恢复路径也应自动弹出状态栏歌词。
        calls.clear();
        SharedPreferences.setMockInitialValues({
          'settings.desktop_lyrics_enabled': true,
        });
        final c2 = PlayerController(
          api,
          _FakeHandler(),
          audioSessionProvider: () async => _FakeSession(),
        );
        await c2.settingsRestored;
        c2.restoreFromServerQueue(const [savedSong]);
        await Future<void>.delayed(Duration.zero);
        expect(calls, contains('show'));
        c2.dispose();
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(lyricsChannel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test(
    'PlaybackAudioSession preserves user volume changes during ducking and switch mute',
    () async {
      final player = _FakeAudioPlayer();
      final session = PlaybackAudioSession(player, () async => _FakeSession());

      await session.setUserVolume(0.8);
      expect(player.volume, closeTo(0.8, 0.001));

      session.setDucking(true);
      await Future<void>.delayed(Duration.zero);
      expect(player.volume, closeTo(0.4, 0.001));

      // 临时压低音量期间调整用户音量，引擎按衰减比例更新，结束压低后恢复新音量。
      await session.setUserVolume(0.6);
      expect(player.volume, closeTo(0.3, 0.001));

      session.setDucking(false);
      await Future<void>.delayed(Duration.zero);
      expect(player.volume, closeTo(0.6, 0.001));

      await session.setSwitchMuted(true);
      expect(player.volume, 0.0);
      await session.setUserVolume(0.5);
      expect(player.volume, 0.0);
      await session.setSwitchMuted(false);
      expect(player.volume, closeTo(0.5, 0.001));

      session.dispose();
    },
  );

  test(
    'MusicAudioHandler sets NetEase cover headers and HTTPS artUri for Now Playing',
    () async {
      target(TargetPlatform.macOS);
      final player = _FakeAudioPlayer();
      final handler = MusicAudioHandler(player: player);

      const neteaseSong = Song(
        id: '12345',
        title: '晴天',
        artist: '周杰伦',
        hash: 'ne_12345',
        coverUrl: 'http://p1.music.126.net/abc/123.jpg',
        source: SongSource.netease,
      );

      await handler.setSongQueue(
        queueSongs: const [neteaseSong],
        queueIndex: 0,
        currentSong: neteaseSong,
      );

      final item = handler.mediaItem.value;
      expect(item, isNotNull);
      expect(item!.artUri?.scheme, 'https');
      expect(item.artUri?.host, 'p1.music.126.net');
      expect(item.artHeaders, equals(CoverService.imageHeaders));
    },
  );

  test(
    'playing a missing local song preserves active track, playing state, queue, pending queue, and disk state',
    () async {
      target(TargetPlatform.macOS);
      await isolatedStorage();
      final api = _ConfigurableMusicApi();
      final handler = _FakeHandler();
      final controller = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => _FakeSession(),
      );
      await controller.settingsRestored;
      addTearDown(controller.dispose);

      const songA = Song(id: 'a', title: '歌曲 A', artist: '歌手', hash: 'HASH_A');
      const songB = Song(id: 'b', title: '歌曲 B', artist: '歌手', hash: 'HASH_B');
      const songC = Song(id: 'c', title: '待播 C', artist: '歌手', hash: 'HASH_C');
      const missingLocal = Song(
        id: '/nonexistent_ka_music_dir/missing_track.flac',
        title: '已删除本地曲目',
        artist: '未知',
        hash: '/nonexistent_ka_music_dir/missing_track.flac',
        source: SongSource.local,
      );

      await controller.playSong(songA, queue: const [songA, songB]);
      await controller.addToQueue(songC);
      await Future<void>.delayed(const Duration(milliseconds: 750));
      final store = PlaybackStateStore();
      final before = await store.readQueue();
      expect(before.fromFile, isTrue);
      expect(before.song?.hash, songA.hash);
      expect(before.queue.map((s) => s.hash), ['HASH_A', 'HASH_B']);
      expect(before.navigation['pending'], isNotEmpty);

      expect(controller.currentSong, same(songA));
      expect(handler.loadedSong, same(songA));
      expect(controller.isPlaying, isTrue);
      expect(controller.pendingSongs.map((s) => s.hash), ['HASH_C']);

      // 点击已删除的本地文件：报错但绝不能覆盖原歌曲、原播放态、原队列、待播队列和磁盘记录
      await controller.playSong(missingLocal, queue: const [missingLocal]);

      expect(controller.errorMessage, isNotNull);
      expect(controller.currentSong, same(songA));
      expect(handler.loadedSong, same(songA));
      expect(controller.isPlaying, isTrue);
      expect(controller.queue.map((s) => s.hash), ['HASH_A', 'HASH_B']);
      expect(controller.pendingSongs.map((s) => s.hash), ['HASH_C']);
      await Future<void>.delayed(const Duration(milliseconds: 750));
      final after = await store.readQueue();
      expect(after.fromFile, isTrue);
      expect(after.song?.hash, songA.hash);
      expect(after.queue.map((s) => s.hash), ['HASH_A', 'HASH_B']);
      expect(after.navigation, before.navigation);
    },
  );

  const a = Song(id: 'a', title: 'A', artist: '歌手', hash: 'HASH_A');
  const b = Song(id: 'b', title: 'B', artist: '歌手', hash: 'HASH_B');
  const missing = Song(
    id: '/nonexistent_ka_music_dir/missing.flac',
    title: '失联',
    artist: '歌手',
    hash: 'missing',
    source: SongSource.local,
  );

  group('批量队列编辑', () {
    const c = Song(id: 'c', title: 'C', artist: '歌手', hash: 'HASH_C');
    const d = Song(id: 'd', title: 'D', artist: '歌手', hash: 'HASH_D');
    const e = Song(id: 'e', title: 'E', artist: '歌手', hash: 'HASH_E');
    const x = Song(id: 'x', title: 'X', artist: '歌手', hash: 'HASH_X');
    const y = Song(id: 'y', title: 'Y', artist: '歌手', hash: 'HASH_Y');
    const otherB = Song(id: '2', title: 'B2', artist: '歌手', hash: 'hash_b');
    late _FakeHandler handler;
    late PlayerController p;

    setUp(() async {
      await isolatedStorage();
      handler = _FakeHandler();
      p = PlayerController(
        _ConfigurableMusicApi(),
        handler,
        audioSessionProvider: () async => _FakeSession(),
      );
      addTearDown(p.dispose);
      await p.settingsRestored;
    });

    test('暂停时按批发布，重复点播不移位，追加保留待播、进度和实际历史', () async {
      const origin = QueueOrigin.playlist(id: 'test');
      const source = [a, b, c];
      await p.playSong(a, queue: source, origin: origin);
      await p.playQueueAt(2);
      expect(await p.addToQueue(x), isTrue);
      const position = Duration(seconds: 12);
      await p.seek(position);
      await p.pause();
      await expectSavedPosition(c, position);
      final loads = handler.sources.length;
      handler.publishedQueues.clear();
      var notifications = 0;
      p.addListener(() => notifications++);

      expect(await p.playNextSongs([c, b, x, y, otherB]), 2);
      expect(p.pendingSongs, [x, b, y]);
      expect(p.queueOrigin, origin);
      expect(notifications, 1);
      expect(handler.publishedQueues.single, [a, b, c, x, b, y]);
      expect(await p.addToQueue(otherB), isFalse);
      expect(await p.playNextSongs([y, c]), 0);
      expect(p.canAppendToQueue, isTrue);
      expect(await p.appendToQueue([x, d, otherB, e, d, c, y, a]), 2);
      expect(await p.appendSongToQueue(e), 0);
      expect(p.queue, [a, b, c, d, e]);
      expect(p.pendingSongs, [x, b, y]);
      expect(p.queueOrigin, isNull);
      expect(
        await p.replaceQueueIfMatches(expectedQueue: source, newQueue: [a, c]),
        isFalse,
      );
      expect(notifications, 2);
      expect(handler.publishedQueues, hasLength(2));
      expect(handler.publishedQueues.last, [a, b, c, x, b, y, d, e]);
      expect(handler.sources, hasLength(loads));
      expect(p.isPlaying, isFalse);
      expect(handler.audioPlayer.playing, isFalse);
      expect(p.position, position);
      expect(p.currentSong, c);
      await p.previous();
      expect(p.currentSong, a);
      for (final song in [c, x, b, y, d, e]) {
        await p.next();
        expect(handler.loadedSong, same(song));
      }
    });

    test('临时曲播放中追加不改变当前步骤和来源锚点', () async {
      await p.playSong(a, queue: [a, b]);
      expect(await p.playNextSongs([x, y]), 2);
      await p.next();
      final loads = handler.sources.length;
      expect(await p.appendToQueue([x, y, c, b]), 1);
      expect(p.queue, [a, x, b, c]);
      expect(p.currentIndex, 1);
      expect(handler.publishedQueues.last, [a, x, y, b, c]);
      expect(handler.sources, hasLength(loads));
      expect(handler.audioPlayer.playing, isTrue);
      for (final song in [y, b, c]) {
        await p.next();
        expect(handler.loadedSong, same(song));
      }
      expect(p.queue, [a, b, c]);
    });

    test('批量入队区分音源，旧曲目没有 hash 时仍沿用单曲身份匹配', () async {
      const legacy = Song(id: 'b', title: '旧 B', artist: '歌手', hash: '');
      const local = Song(
        id: 'HASH_B',
        title: '本地 B',
        artist: '歌手',
        hash: 'HASH_B',
        source: SongSource.local,
      );
      await p.addToQueue(a);
      expect(await p.playNextSongs([legacy, b, local, local]), 2);
      expect(p.pendingSongs, [legacy, local]);
      expect(await p.addToQueue(b), isFalse);
      expect(await p.appendToQueue([b, local, c]), 1);
      expect(p.queue, [a, c]);
    });

    test('随机轮次只补入新歌，不重抽已播曲目', () async {
      p.playbackMode = PlaybackMode.shuffle;
      await p.playSong(a, queue: [a, b]);
      await p.next();
      expect(p.currentSong, b);
      expect(await p.appendSongToQueue(c), 1);
      await p.next();
      expect(p.currentSong, c);
      await p.previous();
      expect(p.currentSong, b);
    });

    test('私人 FM 禁用单曲和批量追加，仍允许临时点播', () async {
      expect(await p.startPersonalFm(initialSongs: [a, b]), isTrue);
      expect(p.canAppendToQueue, isFalse);
      handler.publishedQueues.clear();
      var notifications = 0;
      p.addListener(() => notifications++);
      expect(await p.appendToQueue([c, d]), 0);
      expect(await p.appendSongToQueue(e), 0);
      expect(notifications, 0);
      expect(handler.publishedQueues, isEmpty);
      expect(await p.playNextSongs([x, y]), 2);
      expect(p.pendingSongs, [x, y]);
      expect(p.queue, [a, b]);
      expect(p.isPersonalFmActive, isTrue);
    });

    for (final playNext in [true, false]) {
      test('空队列${playNext ? "插播" : "追加"}只选首曲，其余保序且不自动播放', () async {
        var notifications = 0;
        p.addListener(() => notifications++);
        final enqueue = playNext ? p.playNextSongs : p.appendToQueue;
        expect(await enqueue([]), 0);
        expect(p.currentSong, isNull);
        expect(notifications, 0);
        expect(await enqueue([a, b, a, otherB, c]), 3);
        expect(p.currentSong, a);
        expect(p.queue, playNext ? [a] : [a, b, c]);
        expect(p.pendingSongs, playNext ? [b, c] : isEmpty);
        expect(notifications, 1);
        expect(handler.publishedQueues.single, [a, b, c]);
        expect(handler.sources, isEmpty);
        expect(handler.audioPlayer.playing, isFalse);
        await p.togglePlay();
        expect(handler.loadedSong, same(a));
        await p.next();
        expect(handler.loadedSong, same(b));
      });
    }
  });

  const platforms = [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ];
  for (final platform in platforms) {
    group('$platform 播放竞争', () {
      late _FakeHandler handler;
      late _ConfigurableMusicApi api;
      late PlayerController p;

      setUp(() async {
        target(platform);
        await isolatedStorage();
        handler = _FakeHandler();
        api = _ConfigurableMusicApi();
        p = PlayerController(
          api,
          handler,
          audioSessionProvider: () async => _FakeSession(),
        );
        addTearDown(p.dispose);
        await p.settingsRestored;
      });

      for (final restore in [false, true]) {
        test('取源期间最后一次定位优先 restore=$restore', () async {
          if (restore) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(
              'playback.current_song',
              jsonEncode(a.toCache()),
            );
            await prefs.setInt('playback.current_position', 45000);
            expect(await p.restoreQueueState(), isTrue);
          } else {
            await p.setAudioQuality(AudioQuality.high);
            p.restoreFromServerQueue(const [a]);
            await p.prepareRestoredSong();
            await p.seek(const Duration(seconds: 12));
          }
          api.urlGate = Completer<void>();
          final loading = restore
              ? p.prepareRestoredSong()
              : p.setAudioQuality(AudioQuality.lossless, reloadCurrent: true);
          await api.requested.future;
          const target = Duration(seconds: 87);
          await p.seek(target);
          api.urlGate!.complete();
          await loading;
          expect(handler.loadedSong?.hash, a.hash);
          expect(handler.seeks.last, target);
          expect(p.position, target);
          expect(p.isPlaying, isFalse);
          await expectSavedPosition(a, target);
        });
      }

      test('前进历史命中同曲时仅在起播后兑现待播', () async {
        const c = Song(id: 'c', title: 'C', artist: '歌手', hash: 'HASH_C');
        await p.playSong(a, queue: const [a, b, c]);
        await p.next();
        await p.previous();
        await p.addToQueue(b);
        expect(p.pendingSongs, [b]);
        await p.next();
        expect(p.currentSong, b);
        expect(p.pendingSongs, isEmpty);
        await p.next();
        expect(p.currentSong, c);
      });

      test('恢复预载失败后重试保留原进度', () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('playback.current_song', jsonEncode(a.toCache()));
        await prefs.setInt('playback.current_position', 45000);
        await p.restoreQueueState();
        api.offline = true;
        await p.prepareRestoredSong();
        expect(handler.loadedSong, isNull);
        api.offline = false;
        await p.togglePlay();
        expect(handler.seeks, [const Duration(seconds: 45)]);
        expect(p.isPlaying, isTrue);
      });
    });

    test('$platform 预取不消费待播，回退再前进保持顺序，暂停清空不重播', () async {
      target(platform);
      final handler = _FakeHandler();
      final api = _ConfigurableMusicApi();
      final p = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => _FakeSession(),
      );
      addTearDown(p.dispose);
      await p.settingsRestored;
      expect(p.audioQuality, AudioQuality.lossless);
      expect(p.downloadQuality, AudioQuality.lossless);
      const x = Song(id: 'x', title: 'X', artist: '歌手', hash: 'HASH_X');
      const y = Song(id: 'y', title: 'Y', artist: '歌手', hash: 'HASH_Y');
      await p.playSong(a, queue: const [a, b]);
      await p.addToQueue(x);
      await p.addToQueue(y);
      expect(p.pendingSongs, [x, y]);
      api.requestedSongs.clear();
      await p.next();
      await Future<void>.delayed(Duration.zero);
      expect(handler.loadedSong, same(x));
      expect(api.requestedSongs, [x.hash, y.hash]);
      expect(p.pendingSongs, [y]);
      await p.previous();
      await Future<void>.delayed(Duration.zero);
      expect(handler.loadedSong, same(a));
      expect(api.requestedSongs.last, x.hash);
      expect(p.pendingSongs, [y]);
      for (final expected in [x, y, b, a]) {
        await p.next();
        expect(handler.loadedSong, same(expected));
      }
      expect(p.pendingSongs, isEmpty);
      expect(p.queue, [a, b]);
      await p.pause();
      final loads = handler.sources.length;
      await p.clearUpcoming();
      expect(p.queue, [a]);
      expect(p.isPlaying, isFalse);
      expect(p.currentSong, same(a));
      expect(handler.sources, hasLength(loads));
    });
  }

  Future<void> waitForLocalLyrics(PlayerController player) async {
    final loaded = Completer<void>();
    void check() {
      if (player.lyrics.isNotEmpty && !loaded.isCompleted) loaded.complete();
    }

    player.addListener(check);
    try {
      check();
      await loaded.future.timeout(const Duration(seconds: 3));
    } finally {
      player.removeListener(check);
    }
  }

  test('隐藏和恢复正在播放的本地文件不修改共用的来源列表及待播', () async {
    final root = await isolatedStorage();
    final music = await Directory('${root.path}/tracks').create();
    await File('test/fixtures/lyrics.mp3').copy('${music.path}/test.mp3');
    await File('${music.path}/test.lrc').writeAsString('[00:00.00]local');
    final local = LocalMusicController(
      desktopDefaultRootsOverride: [music.path],
      coverCacheDirOverride: '${root.path}/covers',
    );
    addTearDown(local.dispose);
    await local.initialized;
    final song = local.songs.single;
    final handler = _FakeHandler();
    final p = PlayerController(
      _ConfigurableMusicApi(),
      handler,
      audioSessionProvider: () async => _FakeSession(),
    )..localMusic = local;
    addTearDown(p.dispose);
    await p.settingsRestored;
    await p.playSong(song, queue: local.songs);
    await waitForLocalLyrics(p);
    await p.playNextSongs([a, b]);
    expect(await local.hideTracks([song]), 1);
    expect(local.songs, isEmpty);
    expect(p.queue, [song]);
    expect(p.pendingSongs, [a, b]);
    expect(await local.unhideTrack(song.id), isTrue);
    expect(p.queue, [song]);
    expect(p.pendingSongs, [a, b]);
    expect(handler.sources, [song.id]);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('macOS 正常播放跟随引擎时间，回调间隔和缓冲不额外推进歌词', () async {
    target(TargetPlatform.macOS);
    final h = _FakeHandler();
    final p = PlayerController(
      _ConfigurableMusicApi(),
      h,
      audioSessionProvider: () async => _FakeSession(),
    );
    addTearDown(p.dispose);
    await p.settingsRestored;
    await p.playSong(a);
    await p.setLyricOffsetMs(500);
    for (final second in [5, 60, 151]) {
      h.audioPlayer.position = Duration(seconds: second);
      expect(
        p.lyricPosition,
        h.audioPlayer.position - const Duration(milliseconds: 500),
      );
    }
    h.audioPlayer.processingState = ProcessingState.buffering;
    h.audioPlayer.states.add(PlayerState(true, ProcessingState.buffering));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(p.lyricPosition, const Duration(milliseconds: 150500));
    p.previewSeek(const Duration(seconds: 10));
    expect(p.lyricPosition, const Duration(milliseconds: 9500));
  });

  test('macOS 本地文件预检期间启动恢复不得抢占点歌', () async {
    target(TargetPlatform.macOS);
    final dir = await isolatedStorage();
    final handler = _FakeHandler();
    final p = PlayerController(
      _ConfigurableMusicApi(),
      handler,
      audioSessionProvider: () async => _FakeSession(),
    );
    addTearDown(p.dispose);
    await p.settingsRestored;
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${dir.path}/local.mp3');
    await File('${dir.path}/local.lrc').writeAsString('[00:00.00]local');
    final local = Song(
      id: file.path,
      title: 'local',
      artist: '歌手',
      hash: 'local',
      source: SongSource.local,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('playback.current_song', jsonEncode(a.toCache()));
    final release = Completer<void>();
    final zone = Zone.current;
    final restore = p.restoreQueueState();
    final play = IOOverrides.runZoned(
      () => p.playSong(local, queue: [local]),
      createFile: (path) => path == file.path && !release.isCompleted
          ? _DelayedFile(file, release.future)
          : zone.run(() => File(path)),
    );
    final restored = await restore;
    release.complete();
    await play;
    expect(restored, isFalse);
    expect(handler.loadedSong, same(local));
    expect(p.currentSong, same(local));
    await waitForLocalLyrics(p);
  });

  test('macOS 前进历史中已消失的临时歌曲不阻塞来源队列', () async {
    target(TargetPlatform.macOS);
    final dir = await isolatedStorage();
    final handler = _FakeHandler();
    final p = PlayerController(
      _ConfigurableMusicApi(),
      handler,
      audioSessionProvider: () async => _FakeSession(),
    );
    addTearDown(p.dispose);
    await p.settingsRestored;
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${dir.path}/temporary.mp3');
    await File('${dir.path}/temporary.lrc').writeAsString('[00:00.00]X');
    final x = Song(
      id: file.path,
      title: 'X',
      artist: '歌手',
      hash: 'local',
      source: SongSource.local,
    );
    await p.playSong(a, queue: const [a, b]);
    await p.addToQueue(x);
    await p.next();
    expect(p.currentSong, x);
    await waitForLocalLyrics(p);
    await p.previous();
    await file.delete();
    await p.next();
    expect(handler.loadedSong, b);
    expect(p.queue, [a, b]);
    await p.previous();
    expect(p.currentSong, a);
  });

  for (final scenario in ['none', 'pause', 'switch', 'moved']) {
    test('macOS 离线恢复下载，扫描期间遵守播放意图，移走的文件只读发现 $scenario', () async {
      target(TargetPlatform.macOS);
      final dir = await isolatedStorage();
      final folder = await Directory('${dir.path}/tracks').create();
      final file = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${folder.path}/original.mp3');
      final service = _DelayedDiscovery();
      addTearDown(service.dispose);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('settings.custom_download_dir', folder.path);
      await prefs.setString(
        'ka_music_downloads_index',
        jsonEncode([
          {
            'song': a.toCache(),
            'quality': AudioQuality.standard.apiValue,
            'filePath': file.path,
            'playbackStamp': await service.downloadStamp(file.path),
          },
        ]),
      );
      await prefs.setString('playback.current_song', jsonEncode(a.toCache()));
      await prefs.setInt('playback.current_position', 45000);
      final moved = scenario == 'moved'
          ? await file.rename('${folder.path}/new.mp3')
          : null;
      final handler = _FakeHandler();
      final api = _ConfigurableMusicApi()..offline = true;
      final downloads = _RestoringDownloads(service, api);
      addTearDown(downloads.dispose);
      final p = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => _FakeSession(),
      )..downloadController = downloads;
      addTearDown(p.dispose);
      final scan = downloads.initialize();
      await service.opened.future;
      await p.restoreQueueState();
      final prepare = p.prepareRestoredSong(autoPlay: true);
      await downloads.lookingUp.future;
      if (scenario == 'pause') await p.pause();
      if (scenario == 'switch') {
        api.offline = false;
        await p.playSong(b);
      }
      service.release.complete();
      await scan;
      await prepare;
      if (moved != null) {
        expect(downloads.entryFor(a), isNull);
        expect(handler.sources, isEmpty);
        final local = downloads.downloadEntries.single;
        expect(local.discovered, isTrue);
        expect(local.filePath, moved.path);
        await File('${folder.path}/new.lrc').writeAsString('[00:00.00]A');
        await p.playSong(local.song);
        expect(handler.sources, [moved.path]);
        await waitForLocalLyrics(p);
        return;
      }
      expect(downloads.entryFor(a)?.filePath, file.path);
      if (scenario == 'switch') {
        expect(handler.loadedSong, b);
        expect(handler.seeks, isEmpty);
      } else {
        expect(handler.sources, [file.path]);
        expect(handler.seeks, [const Duration(seconds: 45)]);
        expect(p.isPlaying, scenario == 'none');
      }
    }, skip: !Platform.isMacOS);
  }

  for (final platform in platforms) {
    for (final action in [
      'queue',
      'pending',
      'next',
      'previous',
      'completion',
    ]) {
      test('$platform 失联曲目 $action 保留选曲及持久化，自动播完才停下', () async {
        target(platform);
        await isolatedStorage();
        final handler = _FakeHandler();
        final p = PlayerController(
          _ConfigurableMusicApi(),
          handler,
          audioSessionProvider: () async => _FakeSession(),
        );
        addTearDown(p.dispose);
        await p.settingsRestored;
        await p.playSong(a, queue: const [a, missing]);
        if (action == 'pending') await p.addToQueue(missing);
        final notices = <String>[];
        final reported = Completer<void>();
        p.onUnavailableQueueFile = (message) {
          notices.add(message);
          if (!reported.isCompleted) reported.complete();
        };
        final request = p.playRequestSerial;
        switch (action) {
          case 'queue':
            await p.playQueueAt(1);
          case 'pending':
            await p.playPendingAt(0);
          case 'next':
            await p.next();
          case 'previous':
            await p.previous();
          case 'completion':
            handler.audioPlayer.processingState = ProcessingState.completed;
            handler.audioPlayer.processing.add(ProcessingState.completed);
        }
        await reported.future.timeout(const Duration(seconds: 3));
        expect(p.errorMessage, contains('不存在'));
        expect(notices.single, contains('不存在'));
        expect(p.playRequestSerial, request);
        expect(p.currentSong, same(a));
        expect(handler.loadedSong, same(a));
        expect(p.isPlaying, action != 'completion');
        expect(p.queue, [a, missing]);
        if (action == 'pending') expect(p.pendingSongs, [missing]);
        // 失联提示后立即退到后台。通过另一个读取方观察真实落盘结果。
        // 上面的直接点歌用例另行覆盖留在前台时的自动保存。
        // 保存队列后还要写进度。两者均能读回后才允许清理临时目录。
        const position = Duration(seconds: 17);
        handler.audioPlayer.position = position;
        p.setAppForeground(false);
        final store = PlaybackStateStore();
        final deadline = Stopwatch()..start();
        var saved = await store.readQueue();
        var progress = await store.readPosition(a.hash);
        while ((!saved.fromFile || progress != position) &&
            deadline.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          saved = await store.readQueue();
          progress = await store.readPosition(a.hash);
        }
        expect(saved.fromFile, isTrue);
        expect(progress, position);
        expect(saved.song?.hash, a.hash);
        if (action == 'pending') {
          expect(saved.navigation['pending'], isNotEmpty);
        }
      });
    }

    for (final changeSong in [true, false]) {
      test('$platform 高潮响应晚到不覆盖暂停或切歌 changeSong=$changeSong', () async {
        target(platform);
        await isolatedStorage();
        final api = _ConfigurableMusicApi()..delayedClimax = Completer();
        final handler = _FakeHandler();
        final p = PlayerController(
          api,
          handler,
          audioSessionProvider: () async => _FakeSession(),
        );
        addTearDown(p.dispose);
        await p.settingsRestored;
        await p.playSong(a, queue: const [a, b]);
        final preview = p.playClimaxPreview();
        if (changeSong) await p.next();
        const pausedAt = Duration(seconds: 17);
        handler.audioPlayer.position = pausedAt;
        await p.pause();
        p.duration = const Duration(minutes: 4);
        api.delayedClimax!.complete(
          const SongClimax(
            hash: 'HASH_A',
            startTime: Duration(seconds: 67),
            endTime: Duration(seconds: 78),
          ),
        );
        expect(await preview, isFalse);
        expect(handler.seeks, isEmpty);
        expect(p.currentSong, same(changeSong ? b : a));
        expect(p.isPlaying, isFalse);
        if (changeSong) expect(p.climax, isNull);
        await expectSavedPosition(changeSong ? b : a, pausedAt);
      });
    }

    test('$platform 高潮定位期间暂停不恢复播放', () async {
      target(platform);
      await isolatedStorage();
      final handler = _FakeHandler()..seekGate = Completer<void>();
      final p = PlayerController(
        _ConfigurableMusicApi(),
        handler,
        audioSessionProvider: () async => _FakeSession(),
      );
      addTearDown(p.dispose);
      await p.settingsRestored;
      await p.playSong(a);
      p.duration = const Duration(minutes: 4);
      p.climax = const SongClimax(
        hash: 'HASH_A',
        startTime: Duration(seconds: 67),
        endTime: Duration(seconds: 78),
      );
      final preview = p.playClimaxPreview();
      expect(handler.seeks, [const Duration(seconds: 67)]);
      await p.pause();
      handler.seekGate!.complete();
      expect(await preview, isFalse);
      expect(p.isPlaying, isFalse);
      await expectSavedPosition(a, const Duration(seconds: 67));
    });

    test('$platform 手动下载优先，标明下载音质，本地曲不伪报无损', () async {
      target(platform);
      final root = await isolatedStorage();
      final dir = await Directory('${root.path}/tracks').create();
      final file = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${dir.path}/legacy.mp3');
      const track = Song(
        id: '1',
        title: '歌',
        artist: '歌手',
        hash: '0123456789abcdef0123456789abcdef',
      );
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': dir.path,
        'ka_music_downloads_index': jsonEncode([
          {
            'song': track.toCache(),
            'filePath': file.path,
            'quality': AudioQuality.standard.apiValue,
          },
        ]),
      });
      final api = _ConfigurableMusicApi();
      final service = DownloadService();
      addTearDown(service.dispose);
      final downloads = DownloadController(service, api);
      addTearDown(downloads.dispose);
      await downloads.initialize();
      final handler = _FakeHandler();
      final p = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => _FakeSession(),
      )..downloadController = downloads;
      addTearDown(p.dispose);
      await p.settingsRestored;
      await p.playSong(track, queue: const [track]);
      expect(handler.sources.single, file.path);
      await p.setAudioQuality(AudioQuality.lossless, reloadCurrent: true);
      expect(p.audioQuality, AudioQuality.lossless);
      expect(api.requestedQualities, isEmpty);
      expect(handler.sources.last, file.path);
      expect(p.isPlayingDownload, isTrue);
      expect(p.playbackQualityBadge, '128K');
      expect(p.activeAudioQuality, AudioQuality.standard);
      expect(p.displayAudioQuality, AudioQuality.standard);
      expect(handler.sources, [file.path]);
      await p.playSong(track);
      expect(p.activeAudioQuality, AudioQuality.standard);
      await File('${dir.path}/legacy.lrc').writeAsString('[00:01.00]本地歌词');
      final local = Song(
        id: file.path,
        title: '本地',
        artist: '歌手',
        hash: file.path,
        source: SongSource.local,
      );
      final lyricsReady = Completer<void>();
      p.addListener(() {
        if (p.lyrics.isNotEmpty && !lyricsReady.isCompleted) {
          lyricsReady.complete();
        }
      });
      await p.playSong(local);
      await lyricsReady.future.timeout(const Duration(seconds: 3));
      expect(p.activeAudioQuality, isNull);
      expect(p.playbackQualityBadge, '本地');
      final loads = handler.sources.length;
      await p.setAudioQuality(AudioQuality.high, reloadCurrent: true);
      expect(handler.sources, hasLength(loads));
      expect(p.audioQuality, AudioQuality.lossless);
    });
  }

  test('酷狗一次降档不影响同曲重播，手动重试恢复无损', () async {
    target(TargetPlatform.macOS);
    final api = _ConfigurableMusicApi()..failLossless = true;
    final p = PlayerController(
      api,
      _FakeHandler(),
      audioSessionProvider: () async => _FakeSession(),
    );
    addTearDown(p.dispose);
    await p.settingsRestored;
    expect(p.adaptiveQualityEnabled, isFalse);
    expect(p.allowLosslessOnBluetooth, isTrue);
    await p.playSong(a);
    expect(p.activeAudioQuality, AudioQuality.high);
    api.failLossless = false;
    await p.retryOnlineQuality();
    expect(p.activeAudioQuality, AudioQuality.lossless);
    await p.playSong(a);
    expect(api.requestedQualities, [
      AudioQuality.lossless,
      AudioQuality.high,
      AudioQuality.lossless,
      AudioQuality.lossless,
    ]);
  });

  test('macOS 在线降档显示实际码率，偏好和独立下载音质不被覆盖', () async {
    target(TargetPlatform.macOS);
    final api = _ConfigurableMusicApi()..actualBr = 128000;
    final p = PlayerController(
      api,
      _FakeHandler(),
      audioSessionProvider: () async => _FakeSession(),
    );
    addTearDown(p.dispose);
    await p.settingsRestored;
    await p.playSong(a);
    expect(p.audioQuality, AudioQuality.lossless);
    expect(p.downloadQuality, AudioQuality.lossless);
    expect(p.playbackQualityBadge, '128K');
    api.actualBr = 320000;
    await p.setAudioQuality(AudioQuality.lossless, reloadCurrent: true);
    expect(p.audioQuality, AudioQuality.lossless);
    expect(p.playbackQualityBadge, '320K');
    expect(p.currentActualQualityLabel, '320K');
  });

  test(
    'audio quality reload failure keeps real display quality and allows retrying the same quality',
    () async {
      target(TargetPlatform.macOS);
      SharedPreferences.setMockInitialValues({
        'settings.audio_quality': AudioQuality.standard.apiValue,
      });
      final api = _ConfigurableMusicApi();
      final handler = _FakeHandler();
      final controller = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => _FakeSession(),
      );
      await controller.settingsRestored;
      addTearDown(controller.dispose);

      const song = Song(id: 'q1', title: '无损测试', artist: '歌手', hash: 'HASH_Q1');
      await controller.playSong(song, queue: const [song]);
      expect(controller.activeAudioQuality, AudioQuality.standard);
      expect(controller.displayAudioQuality, AudioQuality.standard);

      // 首次切换无损失败：偏好记录为 lossless，但当前实际/展示音质必须仍为 standard
      api.requestedQualities.clear();
      api.failLossless = true;
      await controller.setAudioQuality(
        AudioQuality.lossless,
        reloadCurrent: true,
      );

      expect(api.requestedQualities, [AudioQuality.lossless]);
      expect(controller.audioQuality, AudioQuality.lossless);
      expect(controller.activeAudioQuality, AudioQuality.standard);
      expect(controller.displayAudioQuality, AudioQuality.standard);
      // 当前实际加载档位仍为 standard，不得按目标偏好 lossless 误报降级标签。
      expect(controller.currentActualQualityLabel, isEmpty);
      expect(controller.errorMessage, isNotNull);

      // 再次选择无损重试：必须重新发起接口请求，成功后才更新为 lossless
      api.failLossless = false;
      await controller.setAudioQuality(
        AudioQuality.lossless,
        reloadCurrent: true,
      );

      expect(api.requestedQualities, [
        AudioQuality.lossless,
        AudioQuality.lossless,
      ]);
      expect(controller.activeAudioQuality, AudioQuality.lossless);
      expect(controller.displayAudioQuality, AudioQuality.lossless);
      expect(controller.errorMessage, isNull);
    },
  );

  test(
    'PlatformFileDialog on macOS routes pickDirectory and saveFile through kgka_music_hl/macos_system',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final recordedCalls = <MethodCall>[];
      var failWrite = false;
      const systemChannel = MethodChannel('kgka_music_hl/macos_system');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(systemChannel, (call) async {
            recordedCalls.add(call);
            if (call.method == 'pickDirectory') {
              return '/Users/demo/Music/Lossless';
            }
            if (call.method == 'saveFile') {
              if (failWrite) {
                throw PlatformException(
                  code: 'WRITE_FAILED',
                  message: 'disk full',
                );
              }
              return '/Users/demo/Desktop/export.txt';
            }
            return null;
          });

      try {
        final dir = await PlatformFileDialog.pickDirectory(
          dialogTitle: '选择本地音乐文件夹',
        );
        expect(dir, '/Users/demo/Music/Lossless');
        expect(recordedCalls.last.method, 'pickDirectory');
        expect((recordedCalls.last.arguments as Map)['title'], '选择本地音乐文件夹');

        final payload = Uint8List.fromList(utf8.encode('1. 晴天 - 周杰伦\n'));
        final saved = await PlatformFileDialog.saveFile(
          fileName: '我的歌单.txt',
          bytes: payload,
          mimeType: 'text/plain',
          dialogTitle: '导出歌单',
        );
        expect(saved, '/Users/demo/Desktop/export.txt');
        expect(recordedCalls.last.method, 'saveFile');
        final saveArgs = recordedCalls.last.arguments as Map;
        expect(saveArgs['fileName'], '我的歌单.txt');
        expect(saveArgs['title'], '导出歌单');
        expect(saveArgs['bytes'], payload);

        failWrite = true;
        await expectLater(
          PlatformFileDialog.saveFile(fileName: 'fail.txt', bytes: payload),
          throwsA(isA<PlatformException>()),
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(systemChannel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
