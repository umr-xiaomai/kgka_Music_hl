import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  bool _playing = false;
  ProcessingState _state = ProcessingState.ready;

  void setPlaying(bool value) {
    _playing = value;
    states.add(PlayerState(value, _state));
  }

  void setProcessingState(ProcessingState value) {
    _state = value;
    processing.add(value);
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
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<int?> get androidAudioSessionIdStream => const Stream.empty();
  @override
  Duration get position => Duration.zero;
  @override
  int? get androidAudioSessionId => null;
  @override
  double get volume => 1.0;
  @override
  Future<void> setVolume(double value) async {}
  @override
  Future<void> setSpeed(double speed) async {}
}

/// 可精确控制「第几次切歌会卡死」的 handler。
class _Handler extends Fake implements MusicAudioHandler {
  @override
  final _Player audioPlayer = _Player();
  @override
  Song? loadedSong;
  @override
  Song? publishedSong;

  /// 非 null 时，loadSong 会等待它。
  Completer<void>? sourceLoad;

  /// 每次调用 loadSong 时抛出（用于模拟超时）。
  Object? throwOnLoad;

  String? loadedUrl;
  int loadCalls = 0;
  int resetCalls = 0;

  /// 重建原生播放器是否成功。
  bool resetSucceeds = true;

  /// 重置动作自身的耗时（模拟 stop() 也需要时间）。
  Duration? resetDelay;

  /// 记录「重置完成」是否早于「下一次 loadSong 开始」。
  bool resetCompletedBeforeNextLoad = true;
  bool _resetInFlight = false;

  @override
  Future<void> loadSong({
    required Song song,
    required String url,
    List<Song> queueSongs = const [],
    int queueIndex = 0,
    MediaQueueResolver? queueOnLoaded,
  }) async {
    loadCalls++;
    // 下一轮开始时若旧重置仍在跑，说明队列被提前放行了（缺陷）。
    if (_resetInFlight) resetCompletedBeforeNextLoad = false;
    final shouldThrow = throwOnLoad;
    if (shouldThrow != null) {
      throwOnLoad = null;
      throw shouldThrow;
    }
    await sourceLoad?.future;
    loadedUrl = url;
    loadedSong = song;
    if (queueOnLoaded == null || queueOnLoaded() != null) publishedSong = song;
    audioPlayer.setProcessingState(ProcessingState.ready);
  }

  @override
  Future<bool> resetAudioPlatform({bool Function()? isStale}) async {
    resetCalls++;
    _resetInFlight = true;
    try {
      if (resetDelay != null) {
        await Future<void>.delayed(resetDelay!);
      }
      // 与真实实现一致：stop() 完成后若已过期，不得清空 loadedSong。
      if (isStale != null && isStale()) return false;
      if (!resetSucceeds) return false;
      sourceLoad = null;
      loadedSong = null;
      return true;
    } finally {
      _resetInFlight = false;
    }
  }

  @override
  Future<void> seek(Duration position) async {}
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
  }) async {
    if (currentSong != null) publishedSong = currentSong;
  }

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
  final qualities = <AudioQuality>[];
  bool failHigher = false;
  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    qualities.add(quality);
    if (failHigher && quality == AudioQuality.lossless) {
      return PlayUrl(url: '', hash: song.hash);
    }
    if (failHigher && quality == AudioQuality.high) {
      throw StateError('高品质无地址');
    }
    return PlayUrl(
      url: 'https://example.test/${song.hash}.mp3',
      hash: song.hash,
    );
  }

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

class _CountingSong extends Song {
  _CountingSong() : super(id: 'a', hash: 'a', title: 'A', artist: 'B');

  int encodes = 0;

  @override
  Map<String, dynamic> toCache() {
    encodes++;
    return super.toCache();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Api api;
  late _Session session;
  late _Handler handler;
  late PlayerController player;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    session = _Session();
    handler = _Handler();
    player = PlayerController(
      api = _Api(),
      handler,
      audioSessionProvider: () async => session,
      sourceChangeCeilingOverride: const Duration(milliseconds: 120),
    );
  });

  tearDown(() async {
    await Future<void>.delayed(Duration.zero);
    player.dispose();
    await handler.audioPlayer.states.close();
    await handler.audioPlayer.processing.close();
    debugDefaultTargetPlatformOverride = null;
  });

  test('无损空地址且高品质报错时按档位逐级尝试，保留用户偏好', () async {
    await player.settingsRestored;
    api.failHigher = true;
    player.audioQuality = AudioQuality.lossless;
    await player.playSong(_song('fallback'));
    expect(api.qualities, [
      AudioQuality.lossless,
      AudioQuality.high,
      AudioQuality.standard,
    ]);
    expect(handler.loadedSong?.hash, 'fallback');
    expect(player.audioQuality, AudioQuality.lossless);
  });

  Future<FileCacheStore> isolatedPlaybackFiles({
    bool Function()? available,
  }) async {
    await player.settingsRestored;
    final root = await Directory.systemTemp.createTemp(
      'ka_playback_migration_',
    );
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => available?.call() == false ? null : root.path,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    return FileCacheStore(directory: root, namespace: 'playback_state');
  }

  group('点播队列', () {
    final abc = ['a', 'b', 'c'].map(_song).toList();

    test('从前面点播 A，按添加顺序播放，下一轮回到原队列', () async {
      await player.playSong(abc[1], queue: abc);
      await player.addToQueue(abc[0]);
      await player.addToQueue(_song('x'));
      for (final expected in ['a', 'x', 'c', 'a', 'b', 'c']) {
        await player.next();
        expect(handler.loadedSong?.hash, expected);
      }
    });

    test('随机仅一首原曲时也优先点播，回退后前进不丢历史', () async {
      await player.playSong(abc.first, queue: [abc.first]);
      player.cyclePlaybackMode();
      await player.addToQueue(_song('x'));
      await player.addToQueue(_song('y'));
      await player.next();
      expect(handler.loadedSong?.hash, 'x');
      await player.next();
      await player.addToQueue(_song('z'));
      await player.previous();
      expect(handler.loadedSong?.hash, 'x');
      await player.next();
      expect(handler.loadedSong?.hash, 'y');
      await player.next();
      expect(handler.loadedSong?.hash, 'z');
      await player.next();
      expect(handler.loadedSong?.hash, 'a');
    });

    test('空队列添加后暂停待播，不能被迟到的恢复覆盖', () async {
      await isolatedPlaybackFiles();
      final restoring = player.restoreQueueState();
      await player.addToQueue(_song('x'));
      await restoring;
      player.restoreFromServerQueue(abc);
      expect(player.currentSong?.hash, 'x');
      expect(handler.loadCalls, 0);
      await player.play();
      expect(handler.loadedSong?.hash, 'x');
    });

    test('私人 FM 保留先前模式，不能切到无效的循环模式', () async {
      await player.startPersonalFm(initialSongs: abc);
      expect(player.cyclePlaybackMode(), PlaybackMode.playlistLoop);
      await player.addToQueue(_song('x'));
      await player.next();
      expect(handler.loadedSong?.hash, 'x');
      await player.next();
      expect(handler.loadedSong?.hash, 'b');
      await player.playSong(_song('only'));
      expect(player.isPersonalFmActive, isFalse);
      expect(player.currentIndex, 0);
    });

    test('点播失败后按播放重试目标，不启动原音源', () async {
      await player.playSong(abc.first, queue: abc);
      await player.addToQueue(_song('x'));
      handler.throwOnLoad = StateError('unavailable');
      await player.next();
      expect(player.errorMessage, isNotNull);
      await player.play();
      expect(handler.loadedSong?.hash, 'x');
      await player.next();
      expect(handler.loadedSong?.hash, 'b');
    });

    test('顺序前移、重复点播与后台补全都不改变来源', () async {
      await player.playSong(abc[1], queue: abc);
      expect(await player.addToQueue(_song('B')), isFalse);
      expect(await player.addToQueue(abc.first), isTrue);
      expect(await player.addToQueue(_song('A')), isFalse);
      await player.next();
      expect(handler.loadedSong?.hash, 'a');
      await player.addToQueue(_song('x'));
      await player.addToQueue(_song('y'));
      final longer = [...abc, _song('y'), _song('x')];
      expect(
        await player.replaceQueueIfMatches(
          expectedQueue: abc,
          newQueue: longer,
        ),
        isTrue,
      );
      for (final name in ['x', 'y', 'c']) {
        await player.next();
        expect(handler.loadedSong?.hash, name);
      }
      expect(player.queue, longer);
      expect(player.pendingSongs, isEmpty);
    });

    test('随机轮次包含点播的原曲，暂停编辑和历史往返不重新洗牌', () async {
      await player.playSong(abc.first, queue: abc);
      player.cyclePlaybackMode();
      await player.pause();
      await player.addToQueue(abc[1]);
      await player.addToQueue(_song('x'));
      await player.movePending(1, 0);
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.loadCalls, 1);
      for (final name in ['x', 'b', 'c']) {
        await player.next();
        expect(handler.loadedSong?.hash, name);
      }
      await player.previous();
      expect(handler.loadedSong?.hash, 'b');
      await player.next();
      expect(handler.loadedSong?.hash, 'c');
      final round = <String>[];
      for (var i = 0; i < abc.length; i++) {
        await player.next();
        round.add(handler.loadedSong!.hash);
      }
      expect(round.toSet(), {'a', 'b', 'c'});
      expect(round.first, isNot('c'));
    });

    test('临时歌曲切换模式、删除前后项、移除最后来源与清空无须重载', () async {
      await player.playSong(
        abc[1],
        queue: abc,
        origin: const QueueOrigin.rank(id: 'R'),
      );
      await player.addToQueue(_song('x'));
      await player.addToQueue(_song('y'));
      await player.next();
      await player.pause();
      player.cyclePlaybackMode();
      await player.removeQueueAt(0);
      await player.removeQueueAt(2);
      await player.removeQueueAt(0);
      expect(player.currentIndex, 0);
      expect(player.pendingSongs.single.hash, 'y');
      await player.clearUpcoming();
      expect(player.pendingSongs, isEmpty);
      expect(player.queue.single.hash, 'x');
      expect(player.queueOrigin, isNull);
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.loadCalls, 2);
    });

    test('连续下一首只确认一次，换来源使在途选择失效', () async {
      await player.playSong(abc.first, queue: abc);
      await player.addToQueue(_song('x'));
      await player.addToQueue(_song('y'));
      final load = handler.sourceLoad = Completer<void>();
      final first = player.next();
      await Future<void>.delayed(Duration.zero);
      final second = player.next();
      expect(player.pendingSongs.length, 2);
      load.complete();
      await Future.wait([first, second]);
      expect(handler.loadedSong?.hash, 'x');
      expect(player.pendingSongs.single.hash, 'y');
      final loading = handler.sourceLoad = Completer<void>();
      final third = player.next();
      await Future<void>.delayed(Duration.zero);
      final other = player.playSong(abc.last, queue: [abc.last]);
      loading.complete();
      await Future.wait([third, other]);
      expect(handler.loadedSong, abc.last);
      expect(player.queue.single, abc.last);
      expect(player.pendingSongs, isEmpty);
      expect(
        await player.replaceQueueIfMatches(expectedQueue: abc, newQueue: abc),
        isFalse,
      );
    });

    test('临时播放时退后台，重启可恢复锚点、待播与实际历史', () async {
      await isolatedPlaybackFiles();
      await player.playSong(abc.first, queue: abc);
      await player.addToQueue(_song('x'));
      await player.addToQueue(_song('y'));
      await player.next();
      player.setAppForeground(false);
      final store = PlaybackStateStore();
      for (var i = 0; i < 100; i++) {
        if ((await store.readQueue()).song?.hash == 'x') break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final restored = PlayerController(
        api,
        _Handler(),
        audioSessionProvider: () async => session,
      );
      addTearDown(restored.dispose);
      expect(await restored.restoreQueueState(), isTrue);
      expect(restored.pendingSongs.single.hash, 'y');
      expect(restored.currentSong?.hash, 'x');
      await restored.previous();
      expect(restored.currentSong?.hash, 'a');
      for (final name in ['x', 'y', 'b']) {
        await restored.next();
        expect(restored.currentSong?.hash, name);
      }
      expect(restored.queue.map((s) => s.hash), ['a', 'b', 'c']);
    });
  });

  test('仅切换当前曲时复用来源编码，换序后重新编码', () async {
    await isolatedPlaybackFiles();
    final store = PlaybackStateStore();
    final song = _CountingSong();
    final songs = [song, _song('b'), _song('c')];
    Future<bool> save(Song current) => store.writeQueue(
      mode: PlaybackMode.playlistLoop,
      song: current,
      queue: songs,
      origin: null,
    );

    await save(songs[1]);
    await save(songs[2]);
    expect(song.encodes, 1);
    songs.insert(1, songs.removeAt(0));
    await save(songs[2]);
    expect(song.encodes, 2);
  });

  test('大队列连续切歌、同 hash 替换元数据、调序和清空保留快照格式', () async {
    await isolatedPlaybackFiles();
    final store = PlaybackStateStore();
    final files = FileCacheStore(namespace: 'playback_state');
    final songs = List.generate(1000, (i) => _song('q$i'));
    const origin = QueueOrigin.playlist(id: 'p', title: '专辑 "\\"');
    Future<void> verify(Song? current) async {
      final nav = {
        'cursor': 1,
        'pending': [_song('next').toCache()],
      };
      expect(
        await store.writeQueue(
          mode: PlaybackMode.shuffle,
          song: current,
          queue: songs,
          origin: origin,
          navigation: nav,
        ),
        isTrue,
      );
      expect(
        await files.readString('playback.state_snapshot'),
        jsonEncode({
          'mode': 'shuffle',
          'navigation': nav,
          'currentSong': current?.toCache(),
          'queue': songs.map((s) => s.toCache()).toList(),
          'origin': origin.toJson(),
        }),
      );
      final restored = await store.readQueue();
      expect(restored.song?.hash, current?.hash);
      expect(restored.navigation, nav);
      expect(restored.queue.map((s) => s.title), songs.map((s) => s.title));
    }

    await verify(songs.first);
    await verify(songs.last);
    songs[0] = const Song(id: 'q0', hash: 'q0', title: '更新后的曲名', artist: '歌手');
    await verify(songs.last);
    songs.insert(3, songs.removeAt(0));
    await verify(songs.last);
    songs.clear();
    await verify(null);
  });

  test('大来源首次编码和随后换歌并发时，较晚的空队列不会被覆盖', () async {
    await isolatedPlaybackFiles();
    final store = PlaybackStateStore();
    final songs = List.generate(1000, (i) => _song('q$i'));
    final first = store.writeQueue(
      mode: PlaybackMode.playlistLoop,
      song: songs.first,
      queue: songs,
      origin: null,
    );
    songs.clear();
    final last = store.writeQueue(
      mode: PlaybackMode.singleLoop,
      song: null,
      queue: songs,
      origin: null,
    );
    expect(await Future.wait([first, last]), [true, true]);
    final restored = await store.readQueue();
    expect(restored.mode, PlaybackMode.singleLoop);
    expect(restored.queue, isEmpty);
    expect(restored.song, isNull);
  });

  test('存储恢复后优先使用较新的备用队列，再次保存后不回退', () async {
    var available = true;
    await isolatedPlaybackFiles(available: () => available);
    Future<bool> save(String hash) => PlaybackStateStore().writeQueue(
      mode: PlaybackMode.singleLoop,
      song: _song(hash),
      queue: [_song(hash), _song('next')],
      origin: null,
    );
    expect(await save('old'), isTrue);
    await PlaybackStateStore().finishQueueMigration();
    available = false;
    expect(await save('new'), isFalse);
    available = true;
    await player.restoreQueueState();
    expect(player.currentSong?.hash, 'new');
    expect(player.queue.map((song) => song.hash), ['new', 'next']);
    expect((await PlaybackStateStore().readQueue()).song?.hash, 'new');
    const key = 'playback.state_snapshot';
    final prefs = await SharedPreferences.getInstance();
    final pending = prefs.getString(key)!;
    expect(await save('latest'), isTrue);
    expect((await PlaybackStateStore().readQueue()).song?.hash, 'latest');
    expect(prefs.containsKey(key), isFalse);
    // 模拟文件替换完成、偏好清理前进程退出。
    await prefs.setString(key, pending);
    expect((await PlaybackStateStore().readQueue()).song?.hash, 'latest');
  });

  test('同一首的备用进度比失效前的文件新，重新写入后以文件为准', () async {
    var available = true;
    await isolatedPlaybackFiles(available: () => available);
    Future<void> save(int ms) => PlaybackStateStore().writePosition(
      jsonEncode({'hash': 'saved', 'ms': ms}),
    );
    await save(1000);
    available = false;
    await save(8000);
    available = true;
    expect(
      await PlaybackStateStore().readPosition('saved'),
      const Duration(seconds: 8),
    );
    expect(await PlaybackStateStore().readPosition('other'), isNull);
    await save(3000);
    expect(
      await PlaybackStateStore().readPosition('saved'),
      const Duration(seconds: 3),
    );
  });

  test('损坏的文件快照不能掩盖或删除可恢复的旧快照', () async {
    final files = await isolatedPlaybackFiles();
    final prefs = await SharedPreferences.getInstance();
    const key = 'playback.state_snapshot';
    final saved = jsonEncode({
      'mode': 'singleLoop',
      'queue': [_song('one').toCache(), _song('two').toCache()],
      'currentSong': _song('two').toCache(),
      'origin': {'kind': 'playlist', 'id': 'saved'},
    });
    await prefs.setString(key, saved);
    await files.writeString(key, '{"queue":[');
    expect(await player.restoreQueueState(), isTrue);
    expect(player.currentSong?.hash, 'two');
    expect(player.queueOrigin?.id, 'saved');
    expect(player.currentIndex, 1);
    expect(prefs.getString(key), saved);
  });

  test('快照已迁移而进度仍在旧偏好时，连续恢复两次均有进度', () async {
    final files = await isolatedPlaybackFiles();
    final song = _song('saved');
    await files.writeString(
      'playback.state_snapshot',
      jsonEncode({
        'queue': [song.toCache()],
        'currentSong': song.toCache(),
      }),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'playback.current_position',
      '{"hash":"saved","ms":45000}',
    );
    for (var i = 0; i < 2; i++) {
      expect(await player.restoreQueueState(), isTrue);
      expect(player.position, const Duration(seconds: 45));
    }
  });

  test('新快照和进度分别落盘后清理对应旧字段，独立文件可以冷读', () async {
    final files = await isolatedPlaybackFiles();
    final prefs = await SharedPreferences.getInstance();
    final store = PlaybackStateStore();
    const oldQueue = 'playback.queue';
    const progress = 'playback.current_position';
    await prefs.setString(oldQueue, jsonEncode([_song('legacy').toCache()]));
    await prefs.setInt(progress, 12500);
    final saved = _song('stored');
    expect(
      await store.writeQueue(
        mode: PlaybackMode.shuffle,
        song: saved,
        queue: [saved, _song('next')],
        origin: const QueueOrigin.playlist(id: 'list'),
      ),
      isTrue,
    );
    await store.finishQueueMigration();
    expect(prefs.containsKey(oldQueue), isFalse);
    expect(prefs.getInt(progress), 12500);
    await store.writePosition('{"hash":"stored","ms":37500}');
    expect(prefs.containsKey(progress), isFalse);
    expect(await files.readString(progress), '{"hash":"stored","ms":37500}');
    expect(await player.restoreQueueState(), isTrue);
    expect(player.queue.map((s) => s.hash), ['stored', 'next']);
    expect(player.queueOrigin?.id, 'list');
    expect(player.playbackMode, PlaybackMode.shuffle);
    expect(player.position, const Duration(milliseconds: 37500));
  });

  test('快照读取期间用户点歌，晚到的旧队列、进度和模式全部失效', () async {
    await player.settingsRestored;
    final root = await Directory.systemTemp.createTemp('ka_playback_race_');
    addTearDown(() => root.delete(recursive: true));
    final files = FileCacheStore(directory: root, namespace: 'playback_state');
    final old = _song('old');
    await files.writeString(
      'playback.state_snapshot',
      jsonEncode({
        'mode': 'singleLoop',
        'queue': [old.toCache()],
        'currentSong': old.toCache(),
      }),
    );
    await files.writeString(
      'playback.current_position',
      '{"hash":"old","ms":45000}',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final reading = Completer<void>();
    final release = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationSupportDirectory' &&
          !reading.isCompleted) {
        reading.complete();
        await release.future;
      }
      return root.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final restore = player.restoreQueueState();
    await reading.future.timeout(const Duration(seconds: 3));
    final chosen = _song('chosen');
    await player.playSong(chosen, queue: [chosen, _song('next')]);
    release.complete();
    expect(await restore, isFalse);
    expect(player.currentSong, same(chosen));
    expect(player.queue.map((s) => s.hash), ['chosen', 'next']);
    expect(player.playbackMode, PlaybackMode.playlistLoop);
    expect(player.hasPendingResumePosition, isFalse);
    expect(handler.loadedSong, same(chosen));
  });

  test('旧版分散字段恢复时补回队列缺失的当前歌曲，并保留待跳转进度', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'playback.queue',
      jsonEncode([_song('first').toCache()]),
    );
    await prefs.setString(
      'playback.current_song',
      jsonEncode(_song('second').toCache()),
    );
    await prefs.setInt('playback.current_position', 45000);
    await prefs.setString('playback.mode', 'singleLoop');
    expect(await player.restoreQueueState(), isTrue);
    expect(player.currentSong?.hash, 'second');
    expect(player.queue.map((s) => s.hash), ['first', 'second']);
    expect(player.currentIndex, 1);
    expect(player.playbackMode, PlaybackMode.singleLoop);
    expect(player.position, const Duration(seconds: 45));
    expect(player.hasPendingResumePosition, isTrue);
    expect(prefs.getInt('playback.current_position'), 45000);
  });

  test('原音频损坏或非音频后，点歌交给音频引擎的是线上地址且保留元数据', () async {
    await isolatedPlaybackFiles();
    final dir = await Directory.systemTemp.createTemp('ka_source_');
    addTearDown(() => dir.delete(recursive: true));
    final audio = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${dir.path}${Platform.pathSeparator}a.mp3');
    final song = _song('a');
    final service = DownloadService();
    addTearDown(service.dispose);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([
        {
          'song': song.toCache(),
          'filePath': audio.path,
          'playbackStamp': await service.downloadStamp(audio.path),
        },
      ]),
    );
    final downloads = DownloadController(service, _Api());
    addTearDown(downloads.dispose);
    await downloads.initialize();
    player.downloadController = downloads;
    await player.playSong(song);
    expect(handler.loadedUrl, audio.path);
    await player.playSong(_song('b'));
    await audio.writeAsString('not-an-audio-file');
    await player.playSong(song);
    expect(handler.loadedUrl, 'https://example.test/a.mp3');
    // 播放路径不做破坏性降级：侧车元数据仍保留，重扫或恢复有效音频后可重新命中。
    expect(downloads.isDownloaded(song), isTrue);
  });

  test('一次音源切换卡死后，后续切歌不会被永久挡住', () async {
    final a = _song('A');
    final b = _song('B');
    final c = _song('C');
    await player.playSong(a, queue: [a, b, c]);
    expect(player.currentSong, same(a));

    // 第一次切歌：模拟原生播放器卡死（loadSong 永不返回）。
    final stalled = Completer<void>();
    handler.sourceLoad = stalled;
    final wedged = player.playSong(b, queue: [a, b, c]);
    await Future<void>.delayed(Duration.zero);
    expect(player.isPreparing, isTrue);

    // 第二次切歌：必须排队但最终能拿到执行权，而不是永远等待。
    final next = player.playSong(c, queue: [a, b, c]);

    await wedged.catchError((_) {});
    await next;

    // 关键断言：链条已放行，后续切歌真正生效。
    expect(player.currentSong, same(c));
    expect(handler.loadedSong, same(c));
    expect(player.isPreparing, isFalse);
    // 卡死那一轮触发了原生播放器重建
    expect(handler.resetCalls, greaterThanOrEqualTo(1));
    if (!stalled.isCompleted) stalled.complete();
  });

  test('loadSong 超时会触发原生播放器重建，并且本轮请求自行恢复', () async {
    final a = _song('A');
    final b = _song('B');
    await player.playSong(a, queue: [a, b]);
    expect(handler.resetCalls, 0);

    // 第一次 load 抛超时异常，之后（重建后）正常。
    handler.throwOnLoad = const SourceSwapTimeoutException();
    await player.playSong(b, queue: [a, b]);

    expect(handler.resetCalls, 1);
    expect(player.currentSong, same(b));
    expect(handler.loadedSong, same(b));
    // 重试成功后不应留下加载中状态
    expect(player.isPreparing, isFalse);
    expect(player.errorMessage, isNull);
  });

  test('重建也失败时上报错误，但不会让播放链卡死', () async {
    final a = _song('A');
    final b = _song('B');
    final c = _song('C');
    await player.playSong(a, queue: [a, b, c]);

    handler.throwOnLoad = const SourceSwapTimeoutException();
    handler.resetSucceeds = false;
    await player.playSong(b, queue: [a, b, c]);

    // 重建失败：本次切歌必须报错收场，不能假装成功。
    expect(handler.resetCalls, 1);
    expect(player.errorMessage, isNotNull);
    expect(player.isPreparing, isFalse);

    // 关键：播放链已释放，下一次切歌仍能正常进行。
    await player.playSong(c, queue: [a, b, c]);
    expect(player.currentSong, same(c));
    expect(handler.loadedSong, same(c));
    expect(player.errorMessage, isNull);
  });

  test('超时后的重置必须等完成才放行队列', () async {
    final a = _song('A');
    final b = _song('B');
    final c = _song('C');
    await player.playSong(a, queue: [a, b, c]);

    // 第一次切歌卡死；重置本身也要等一会儿才完成。
    final stalled = Completer<void>();
    handler.sourceLoad = stalled;
    handler.resetDelay = const Duration(milliseconds: 60);

    final wedged = player.playSong(b, queue: [a, b, c]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final next = player.playSong(c, queue: [a, b, c]);

    await wedged.catchError((_) {});
    await next;

    // 重置在放行之前完成：下一轮不会与它交错。
    expect(handler.resetCalls, greaterThanOrEqualTo(1));
    expect(handler.resetCompletedBeforeNextLoad, isTrue);
    // 最终状态属于最后一轮，而不是被旧重置清掉。
    expect(player.currentSong, same(c));
    expect(handler.loadedSong, same(c));
    if (!stalled.isCompleted) stalled.complete();
  });

  test('旧重置不得覆盖新一轮已成功的状态', () async {
    final a = _song('A');
    final b = _song('B');
    final c = _song('C');
    await player.playSong(a, queue: [a, b, c]);

    // 第一轮卡死并触发重置；第二轮紧接着开始并成功。
    final stalled = Completer<void>();
    handler.sourceLoad = stalled;
    handler.resetDelay = const Duration(milliseconds: 80);

    final wedged = player.playSong(b, queue: [a, b, c]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final next = player.playSong(c, queue: [a, b, c]);

    await wedged.catchError((_) {});
    await next;
    // 给旧重置留出完成时间，确认它不会再清掉新一轮的 loadedSong。
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(player.currentSong, same(c));
    expect(handler.loadedSong, same(c), reason: '迟到的旧重置不得覆盖新一轮的成功状态');
    if (!stalled.isCompleted) stalled.complete();
  });
}
