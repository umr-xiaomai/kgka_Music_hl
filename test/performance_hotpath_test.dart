import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lyric/flutter_lyric.dart' as fl;
import 'package:flutter_lyric/render/lyric_painter.dart' show LyricPainter;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/core/pinyin_utils.dart';
import 'package:kgka_music_hl/core/playback_queue.dart';
import 'package:kgka_music_hl/core/shuffle_cycle.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/cover_service.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/lyric_converter.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/netease_image_provider.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';
import 'package:kgka_music_hl/services/super_lyric_service.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';
import 'package:kgka_music_hl/ui/widgets/favorite_button.dart';
import 'package:kgka_music_hl/ui/widgets/marquee_text.dart';
import 'package:kgka_music_hl/ui/widgets/scroll_to_top_button.dart';
import 'package:kgka_music_hl/ui/widgets/state_selector.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/playback.dart';

class _WidgetSyncPlayer extends Fake
    with ChangeNotifier
    implements PlayerController {
  Song? _song;
  bool _playing = true;
  final Duration _position = Duration.zero;
  final Duration _duration = const Duration(minutes: 3);

  @override
  Song? get systemMediaSong => _song;

  @override
  bool get isPlaying => _playing;

  @override
  Duration get duration => _duration;

  @override
  Duration get position => _position;

  void setSong(Song? value) {
    _song = value;
    notifyListeners();
  }

  void setPlaying(bool value) {
    _playing = value;
    notifyListeners();
  }

  void bumpUnrelated() => notifyListeners();
}

class _WidgetSyncAuth extends Fake
    with ChangeNotifier
    implements AuthController {
  @override
  bool get isLoggedIn => true;

  @override
  bool isLiked(Song song) => false;
}

class _TransportFailureApi extends MusicApi {
  _TransportFailureApi()
    : super(
        ApiClient(client: MockClient((_) async => http.Response('{}', 200))),
      );

  final List<AudioQuality> requestedQualities = [];
  Object? errorToThrow;
  Object? lyricsErrorToThrow;
  Map<String, List<LyricLine>> lyricsByHash = const {};
  Map<String, Completer<List<LyricLine>>> lyricsCompleters = {};

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    requestedQualities.add(quality);
    if (errorToThrow != null) throw errorToThrow!;
    return PlayUrl(
      url: 'https://audio.invalid/${song.hash}_${quality.apiValue}.mp3',
      hash: song.hash,
    );
  }

  @override
  Future<SongClimax?> songClimax(String hash) async => null;

  @override
  Future<List<LyricLine>> lyrics(Song song) async {
    final pending = lyricsCompleters[song.hash];
    if (pending != null) return pending.future;
    if (lyricsErrorToThrow != null) throw lyricsErrorToThrow!;
    return lyricsByHash[song.hash] ?? const [];
  }
}

class _GatedLoadHandler extends MusicAudioHandler {
  _GatedLoadHandler({required super.player});

  Completer<void>? gateForNextLoad;
  bool timeoutOnNextLoad = false;
  int resetPlatformCount = 0;

  @override
  Future<void> loadSong({
    required Song song,
    required String url,
    List<Song> queueSongs = const [],
    int queueIndex = 0,
    MediaQueueResolver? queueOnLoaded,
  }) async {
    final gate = gateForNextLoad;
    if (gate != null) {
      gateForNextLoad = null;
      await gate.future;
    }
    if (timeoutOnNextLoad) {
      timeoutOnNextLoad = false;
      throw SourceSwapTimeoutException();
    }
    await super.loadSong(
      song: song,
      url: url,
      queueSongs: queueSongs,
      queueIndex: queueIndex,
      queueOnLoaded: queueOnLoaded,
    );
  }

  @override
  Future<bool> resetAudioPlatform({bool Function()? isStale}) async {
    resetPlatformCount++;
    return super.resetAudioPlatform(isStale: isStale);
  }
}

class _CustomCacheDirDownloadService extends DownloadService {
  _CustomCacheDirDownloadService(this.cacheDir);

  final Directory cacheDir;

  @override
  Future<Directory> playCacheDir() async => cacheDir;
}

class _RejectPrefWrites extends InMemorySharedPreferencesStore {
  _RejectPrefWrites(super.data, this.blockedKeys) : super.withData();

  final Set<String> blockedKeys;

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      blockedKeys.contains(key)
      ? Future<bool>.value(false)
      : super.setValue(valueType, key, value);

  @override
  Future<bool> remove(String key) =>
      blockedKeys.contains(key) ? Future<bool>.value(false) : super.remove(key);
}

/// 还原重构前 `e248141` 的旧版统计服务读写行为（仅读写单一 `playback_stats` 键）。
class _LegacyE248141StatsService {
  static const _key = 'playback_stats';

  Future<PlaybackStats> getStats() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return const PlaybackStats();
    final json = jsonDecode(raw);
    if (json is Map<String, dynamic>) {
      return PlaybackStats.fromJson(json);
    }
    return const PlaybackStats();
  }

  Future<void> addListenTime(Duration duration) async {
    final stats = await getStats();
    final next = stats.copyWith(
      totalListenTime: stats.totalListenTime + duration,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(next.toJson()));
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}

class _ChunkedProgressDownloadService extends DownloadService {
  _ChunkedProgressDownloadService(this.dir);

  final Directory dir;

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    // 模拟高频连续进度块（200 次回调），验证不会每次都触发 DownloadController.notifyListeners
    for (var i = 1; i <= 200; i++) {
      onProgress(i * 100, 20000);
    }
    final target = File(
      '${dir.path}${Platform.pathSeparator}${song.hash}-${quality.apiValue}.mp3',
    );
    await File('test/fixtures/lyrics.mp3').copy(target.path);
    return target.path;
  }

  @override
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
    Uint8List? coverBytes,
  }) async {
    final source = sourcePath ?? filePath;
    if (source != filePath) {
      await File(source).copy(filePath);
    }
    return const DownloadMetadataResult(
      tagsWritten: false,
      lyricsEmbedded: false,
      sidecarWritten: false,
    );
  }
}

class _BufferedNoiseAudioPlayer extends ControllableAudioPlayer {
  Duration _bufferedPos = Duration.zero;
  final StreamController<PlaybackEvent> _rawEvents =
      StreamController<PlaybackEvent>.broadcast(sync: true);

  @override
  Duration get bufferedPosition => _bufferedPos;

  @override
  Stream<PlaybackEvent> get playbackEventStream => _rawEvents.stream;

  @override
  PlaybackEvent get playbackEvent => PlaybackEvent(
    processingState: processingState,
    updatePosition: position,
    bufferedPosition: _bufferedPos,
    duration: duration,
  );

  void emitBufferedOnly(Duration nextBuffered) {
    _bufferedPos = nextBuffered;
    _rawEvents.add(playbackEvent);
  }

  @override
  Future<void> dispose() async {
    await _rawEvents.close();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const songA = Song(
    id: 'a',
    hash: 'HASH_A',
    title: 'Song A',
    artist: 'Artist A',
    duration: Duration(minutes: 3),
  );
  const songB = Song(
    id: 'b',
    hash: 'HASH_B',
    title: 'Song B',
    artist: 'Artist B',
    duration: Duration(minutes: 3),
  );

  group('SuperLyricService 退避与零 IPC', () {
    test(
      '未注册时 sendLyric 退避不反复打 Binder，sendStop 零 IPC，resetRetryBackoff 后允许重试',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final calls = <String>[];
        const channel = MethodChannel('kgka_music_hl/super_lyric');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call.method);
              if (call.method == 'registerPublisher') return false;
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
          debugDefaultTargetPlatformOverride = null;
        });

        final service = SuperLyricService();
        expect(await service.registerPublisher(), isFalse);
        expect(calls, ['registerPublisher']);

        // 退避窗口内连续切句不触发额外 registerPublisher 或 sendLyric
        for (var i = 0; i < 5; i++) {
          await service.sendLyric(
            song: songA,
            line: LyricLine(
              time: Duration(seconds: i),
              text: 'Line $i',
            ),
            lineEndTime: Duration(seconds: i + 1),
          );
        }
        await service.sendStop();
        expect(calls, ['registerPublisher']);

        // 重置退避后（如应用回到前台）允许再次尝试注册一次
        service.resetRetryBackoff();
        await service.sendLyric(
          song: songA,
          line: const LyricLine(time: Duration.zero, text: 'Line retry'),
          lineEndTime: const Duration(seconds: 1),
        );
        expect(calls, ['registerPublisher', 'registerPublisher']);
      },
    );
  });

  group('WidgetSyncService 状态签名去重', () {
    testWidgets('无关 notifyListeners 不触发小部件 IPC，状态真实变化与 15s 周期仍正常推送', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel(WidgetSyncService.channelName);
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'hasWidgets') return true;
        calls.add(call.method);
        return true;
      });
      final player = _WidgetSyncPlayer()..setSong(songA);
      final auth = _WidgetSyncAuth();
      final service = WidgetSyncService(player: player, auth: auth);
      try {
        service.start();
        await tester.pump(const Duration(milliseconds: 150));
        expect(calls, ['update']);

        // 连续 10 次无关刷新（如均衡器/音量/缓冲）不应触发重复 update
        for (var i = 0; i < 10; i++) {
          player.bumpUnrelated();
        }
        await tester.pump(const Duration(milliseconds: 200));
        expect(calls, ['update']);

        // 切歌应立即触发推送（保持播放态，以便验证 15s 周期定时器）
        player.setSong(songB);
        await tester.pump(const Duration(milliseconds: 150));
        expect(calls, ['update', 'update']);

        // 15 秒周期刷新仍正常推送
        await tester.pump(const Duration(seconds: 15));
        await tester.pump(const Duration(milliseconds: 150));
        expect(calls, ['update', 'update', 'update']);
      } finally {
        service.dispose();
        player.dispose();
        auth.dispose();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('PlayerController 细粒度通知与网络快失败', () {
    testWidgets('睡眠定时 1Hz 倒计时、拖动进度与音量滑块不触发整页 notifyListeners', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final api = _TransportFailureApi();
      final rig = PlaybackRig(api);
      try {
        await rig.player.settingsRestored;
        var wholeNotifies = 0;
        var timerTicks = 0;
        var volumeTicks = 0;
        var posTicks = 0;
        rig.player.addListener(() => wholeNotifies++);
        rig.player.sleepTimerRemainingNotifier.addListener(() => timerTicks++);
        rig.player.volumeNotifier.addListener(() => volumeTicks++);
        rig.player.positionNotifier.addListener(() => posTicks++);

        // 1. 睡眠定时：启动触发 1 次 notifyListeners，随后 3 秒倒计时只推细粒度 notifier
        rig.player.setSleepTimer(const Duration(seconds: 30));
        expect(wholeNotifies, 1);
        await tester.pump(const Duration(seconds: 3));
        expect(wholeNotifies, 1);
        expect(timerTicks, 4); // 初始值及三次逐秒更新。
        expect(rig.player.sleepTimerRemaining, const Duration(seconds: 27));

        // 2. 拖动进度条：仅进入 scrubbing 态触发 1 次，后续连续拖动只推 positionNotifier
        rig.player.duration = const Duration(minutes: 3);
        rig.player.previewSeek(const Duration(seconds: 10));
        expect(wholeNotifies, 2);
        for (var s = 11; s <= 20; s++) {
          rig.player.previewSeek(Duration(seconds: s));
        }
        expect(wholeNotifies, 2);
        expect(posTicks, greaterThanOrEqualTo(10));

        // 3. 音量拖动（persist: false 且未改变静音态）只推 volumeNotifier
        await rig.player.setVolume(0.8, persist: false);
        await rig.player.setVolume(0.6, persist: false);
        await rig.player.setVolume(0.4, persist: false);
        expect(wholeNotifies, 2);
        expect(volumeTicks, 3);

        // 4. 滑块松手（onChangeEnd 传入与最后一帧相同的数值 + persist: true）
        // 必须触发 notifyListeners 并持久化到 SharedPreferences
        await rig.player.setVolume(0.4, persist: true);
        expect(wholeNotifies, 3);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getDouble('settings.player_volume'), closeTo(0.4, 0.001));

        await rig.player.setBassBoostStrength(0.65, persist: false);
        expect(wholeNotifies, 3);
        expect(prefs.getDouble('settings.bass_boost_strength'), isNull);
        await rig.player.setBassBoostStrength(0.65, persist: true);
        expect(wholeNotifies, 4);
        expect(
          prefs.getDouble('settings.bass_boost_strength'),
          closeTo(0.65, 0.001),
        );

        await rig.player.setEqualizerBandLevel(0, 300, persist: false);
        final notifiesAfterEqDrag = wholeNotifies;
        expect(prefs.getString('settings.equalizer_levels'), isNull);
        await rig.player.setEqualizerBandLevel(0, 300, persist: true);
        expect(wholeNotifies, notifiesAfterEqDrag + 1);
        expect(prefs.getString('settings.equalizer_levels'), isNotNull);
      } finally {
        await rig.dispose();
      }
    });

    test('切歌并行加载歌词不提前覆盖旧曲，加载完成后原子发布；超时被覆盖仍复位底层播放器', () async {
      SharedPreferences.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.ryanheise.audio_session'),
            (_) async => null,
          );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.ryanheise.audio_session'),
              null,
            );
      });

      final api = _TransportFailureApi()
        ..lyricsByHash = {
          songA.hash: const [LyricLine(time: Duration.zero, text: 'Lyric A')],
          songB.hash: const [LyricLine(time: Duration.zero, text: 'Lyric B')],
        };
      final audio = ControllableAudioPlayer();
      final session = StubSession();
      final handler = _GatedLoadHandler(player: audio);
      final player = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => session,
      );
      addTearDown(() async {
        player.dispose();
        await session.close();
      });
      await player.settingsRestored;

      await player.playSong(songA, queue: const [songA, songB]);
      expect(player.lyrics.single.text, 'Lyric A');

      // 切到 songB 时阻塞 handler.loadSong，让 songB 的并行歌词先到达
      final loadGate = Completer<void>();
      handler.gateForNextLoad = loadGate;
      final swapFuture = player.playSong(songB, queue: const [songA, songB]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // 音源尚未切换完成，songB 歌词虽已返回但须暂存，不得提前闪出
      expect(player.lyrics, isEmpty);

      loadGate.complete();
      await swapFuture;
      expect(player.lyrics.single.text, 'Lyric B');

      // 超时请求即便已被新切歌取代，退出串行队列前仍须复位底层播放器
      final timeoutGate = Completer<void>();
      handler.gateForNextLoad = timeoutGate;
      handler.timeoutOnNextLoad = true;
      final stalePlay = player.playSong(songA, queue: const [songA, songB]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final newerPlay = player.playSong(songB, queue: const [songA, songB]);
      timeoutGate.complete();
      await Future.wait([stalePlay, newerPlay]);
      expect(handler.resetPlatformCount, greaterThanOrEqualTo(1));
      expect(player.currentSong?.hash, songB.hash);
    });

    test('切歌失败后迟到的新歌词不得写入 UI 或污染旧歌曲的系统媒体信息', () async {
      SharedPreferences.setMockInitialValues({
        'settings.bluetooth_lyrics_enabled': true,
        'settings.bluetooth_lyrics_title_sync': true,
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.ryanheise.audio_session'),
            (_) async => null,
          );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('kgka_music_hl/bluetooth_lyrics'),
            (_) async => true,
          );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.ryanheise.audio_session'),
              null,
            );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('kgka_music_hl/bluetooth_lyrics'),
              null,
            );
      });

      final lateLyricsB = Completer<List<LyricLine>>();
      final api = _TransportFailureApi()
        ..lyricsByHash = {songA.hash: const []}
        ..lyricsCompleters = {songB.hash: lateLyricsB};
      final rig = PlaybackRig(api);
      addTearDown(rig.dispose);
      await rig.player.settingsRestored;

      await rig.player.playSong(songA, queue: const [songA, songB]);
      expect(rig.handler.mediaItem.value?.id, songA.hash);
      expect(rig.handler.mediaItem.value?.title, songA.title);

      // 切换 songB 时音源失败，随后 songB 的歌词才姗姗来迟
      api.errorToThrow = http.ClientException('offline');
      await rig.player.playSong(songB, queue: const [songA, songB]);
      expect(rig.player.errorMessage, isNotNull);

      lateLyricsB.complete(const [
        LyricLine(time: Duration.zero, text: 'B 的迟到歌词'),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(rig.player.lyrics, isEmpty);
      expect(rig.handler.mediaItem.value?.id, songA.hash);
      expect(rig.handler.mediaItem.value?.title, songA.title);
      expect(rig.handler.mediaItem.value?.extras?['lyric'], isNull);
    });

    test('过期歌词缓存在切源期间离线刷新失败时保留缓存歌词回退', () async {
      SharedPreferences.setMockInitialValues({
        'cache_lyric_${songB.hash}': jsonEncode({
          'savedAt': DateTime(2020).millisecondsSinceEpoch,
          'payload': {
            'lines': [
              const LyricLine(time: Duration.zero, text: '过期缓存歌词').toCache(),
            ],
          },
        }),
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.ryanheise.audio_session'),
            (_) async => null,
          );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.ryanheise.audio_session'),
              null,
            );
      });

      final api = _TransportFailureApi()
        ..lyricsErrorToThrow = http.ClientException('offline');
      final audio = ControllableAudioPlayer();
      final session = StubSession();
      final handler = _GatedLoadHandler(player: audio);
      final player = PlayerController(
        api,
        handler,
        audioSessionProvider: () async => session,
      )..cacheService = CacheService();
      addTearDown(() async {
        player.dispose();
        await session.close();
      });
      await player.settingsRestored;

      // 阻塞音源切换，让过期缓存读取与随后的离线刷新失败都在 _isChangingSource 期间完成
      final loadGate = Completer<void>();
      handler.gateForNextLoad = loadGate;
      final playFuture = player.playSong(songB, queue: const [songB]);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      loadGate.complete();
      await playFuture;
      expect(player.lyrics.map((l) => l.text).toList(), ['过期缓存歌词']);
    });

    test('同曲切换音质时仍在途的歌词请求不被误判过期而丢失', () async {
      SharedPreferences.setMockInitialValues({
        'settings.audio_quality': AudioQuality.standard.apiValue,
      });
      final slowLyricsB = Completer<List<LyricLine>>();
      final api = _TransportFailureApi()
        ..lyricsCompleters = {songB.hash: slowLyricsB};
      final rig = PlaybackRig(api);
      addTearDown(rig.dispose);
      await rig.player.settingsRestored;

      await rig.player.playSong(songB, queue: const [songB]);
      expect(rig.player.currentSong?.hash, songB.hash);
      expect(rig.player.lyrics, isEmpty);

      // 歌词尚未返回时从 128K 切换到 320K（会递增 _playRequestSerial）
      await rig.player.setAudioQuality(AudioQuality.high, reloadCurrent: true);
      expect(api.requestedQualities, [
        AudioQuality.standard,
        AudioQuality.high,
      ]);

      // 切音质成功后，原曲目在途歌词到达仍应正常显示
      slowLyricsB.complete(const [
        LyricLine(time: Duration.zero, text: '320K 切音质后的在途歌词'),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.player.lyrics.map((l) => l.text).toList(), ['320K 切音质后的在途歌词']);
    });

    test('网络传输异常在 _resolvePlayUrl 中不执行多档降级重试', () async {
      SharedPreferences.setMockInitialValues({
        'settings.audio_quality': AudioQuality.lossless.apiValue,
      });
      final api = _TransportFailureApi()
        ..errorToThrow = http.ClientException('offline');
      final rig = PlaybackRig(api);
      try {
        await rig.player.settingsRestored;
        await rig.player.playSong(songA, queue: const [songA]);
        expect(api.requestedQualities, [AudioQuality.lossless]);
      } finally {
        await rig.dispose();
      }
    });

    testWidgets('/song/url 持续 503 只重试同档两次，失败曲不发布、不记账', (tester) async {
      final quality = AudioQuality.lossless.apiValue;
      SharedPreferences.setMockInitialValues({
        'settings.audio_quality': quality,
      });
      final requests = <(String?, String?)>[];
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path != '/song/url') return http.Response('{}', 200);
          final query = request.url.queryParameters;
          requests.add((query['hash'], query['quality']));
          if (query['hash'] == songA.hash) {
            return http.Response(
              '{"url":["https://audio.invalid/a.flac"]}',
              200,
            );
          }
          return http.Response('unavailable', 503);
        }),
      );
      addTearDown(client.close);
      final rig = PlaybackRig(MusicApi(client));
      final player = rig.player;
      try {
        await player.settingsRestored;
        await advancePlayback(
          tester,
          player.playSong(songA, queue: const [songA]),
        );
        expect(rig.handler.publishedSong, same(songA));
        requests.clear();
        final attempt = player.playSong(songB, queue: const [songB]);
        await tester.pump();
        // 两次退避共 1500ms，另有最多 298ms 抖动。
        await tester.pump(const Duration(seconds: 2));
        await advancePlayback(tester, attempt);
        expect(requests, List.filled(3, (songB.hash, quality)));
        expect(player.currentSong, same(songB));
        expect(player.errorMessage, contains('503'));
        expect(rig.audio.playing, isFalse);
        expect(rig.audio.playCallCount, 1);
        expect(rig.handler.publishedSong, same(songA));
        expect(rig.handler.queue.value.map((item) => item.id), [songA.hash]);
        final history = await player.getPlaybackHistory();
        final stats = await player.getPlaybackStats();
        expect(history.map((s) => s.hash), [songA.hash]);
        expect(stats.totalPlays, 1);
        expect(stats.songPlayCount, {
          PlaybackStatsService.songKeyFor(songA): 1,
        });
      } finally {
        await rig.dispose();
        await tester.pump(const Duration(seconds: 3));
      }
    });
  });

  group('MusicAudioHandler 队列与缓冲事件去重', () {
    test(
      '同队列切歌不重复重建与推送 queue，亚秒级 bufferedPosition 变化不刷屏 playbackState',
      () async {
        final audio = _BufferedNoiseAudioPlayer();
        final handler = MusicAudioHandler(player: audio);
        addTearDown(() async {
          await handler.close();
          await audio.dispose();
        });

        var queueEmissions = 0;
        final qSub = handler.queue.listen((_) => queueEmissions++);
        addTearDown(qSub.cancel);

        final songs = [songA, songB];
        await handler.loadSong(
          song: songA,
          url: 'https://audio.invalid/a.mp3',
          queueSongs: songs,
          queueIndex: 0,
        );
        await handler.loadSong(
          song: songB,
          url: 'https://audio.invalid/b.mp3',
          queueSongs: List<Song>.of(songs),
          queueIndex: 1,
        );
        await Future<void>.delayed(Duration.zero);
        // 1 次初始 BehaviorSubject 空值 + 1 次真正发布（第二次同队列被去重）
        expect(queueEmissions, 2);

        var stateEmissions = 0;
        final sSub = handler.playbackState.listen((_) => stateEmissions++);
        addTearDown(sSub.cancel);
        await Future<void>.delayed(Duration.zero);
        final baseline = stateEmissions;

        // 连续发射 5 次 <1s 的 bufferedPosition 抖动：仅首条/超 1s 的才推送
        audio.emitBufferedOnly(const Duration(milliseconds: 100));
        audio.emitBufferedOnly(const Duration(milliseconds: 300));
        audio.emitBufferedOnly(const Duration(milliseconds: 600));
        audio.emitBufferedOnly(const Duration(milliseconds: 900));
        audio.emitBufferedOnly(const Duration(milliseconds: 1500));
        await Future<void>.delayed(Duration.zero);
        // 首次从 null -> 100ms 发射一次，300..900 被节流，1500ms 跨越 1s 放行一次
        expect(stateEmissions - baseline, 2);
        expect(
          handler.playbackState.value.bufferedPosition,
          const Duration(milliseconds: 1500),
        );

        // 到达曲目末尾（buffered >= duration）即便距离上次增量 <1s 也必须放行
        final fullDuration = audio.duration!;
        audio.emitBufferedOnly(
          fullDuration - const Duration(milliseconds: 400),
        );
        audio.emitBufferedOnly(fullDuration);
        await Future<void>.delayed(Duration.zero);
        expect(handler.playbackState.value.bufferedPosition, fullDuration);
      },
    );
  });

  group('PlaybackQueue 与 ShuffleCycle 算法正确性', () {
    test('replaceSource O(N) 锚点重映射与历史压缩保持精确一致', () {
      final songs = [
        for (var i = 0; i < 6; i++)
          Song(id: '$i', hash: 'H$i', title: 'S$i', artist: 'A'),
      ];
      final q = PlaybackQueue();
      q.reset(songs);
      for (final idx in [0, 2, 4, 5]) {
        final step = q.normal(songs[idx]);
        q.select(step);
        q.confirm(songs[idx]);
      }
      expect(q.visibleIndexOf(songs[5]), 5);

      // 删除 songs[2] 和 songs[4]，保留 [0, 1, 3, 5]
      final reduced = [songs[0], songs[1], songs[3], songs[5]];
      q.replaceSource(reduced, shuffle: false);

      expect(q.visibleIndexOf(songs[5]), 3);
      expect(q.sourceIndexOf(songs[3]), 2);
      expect(q.sourceIndexOf(songs[2]), -1);
      expect(q.anchor, 3);
      // 回退一步应回到 songs[0]（songs[2] 与 songs[4] 已从历史移除）
      final prev = q.previous(shuffle: false, fm: false);
      expect(prev?.song.hash, 'H0');
      expect(prev?.anchor, 0);
    });

    test('ShuffleCycle.consume 命中队尾 O(1) 快路径正确消费元素', () {
      final cycle = ShuffleCycle<String>();
      cycle.reset(const ['a', 'b', 'c', 'd']);
      final first = cycle.preview();
      expect(first, isNotNull);
      cycle.consume(first!);
      expect(cycle.remaining.contains(first), isFalse);
      expect(cycle.remaining.length, 3);
    });
  });

  group('DownloadController 进度广播隔离', () {
    test('200 次高频分块进度回调不触发 DownloadController 全量通知风暴', () async {
      final dir = await Directory.systemTemp.createTemp('ka_perf_dl_');
      addTearDown(() => dir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': dir.path,
      });
      final service = _ChunkedProgressDownloadService(dir);
      final api = _TransportFailureApi();
      final controller = DownloadController(service, api);
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });
      await controller.initialize();

      var controllerNotifies = 0;
      var progressNotifies = 0;
      controller.addListener(() => controllerNotifies++);
      controller
          .progressListenableFor(songA)
          .addListener(() => progressNotifies++);

      await controller.download(songA, AudioQuality.standard);

      // 状态流转（入队/更新档位/首字节/完成）远少于 200 次分块回调
      expect(controllerNotifies, lessThan(10));
      expect(progressNotifies, greaterThan(0));
      expect(controller.isDownloaded(songA), isTrue);
    });

    test(
      'progressListenableFor 在无监听且非下载态时自动回收，prunePlayCache 不清零受保护文件',
      () async {
        final dir = await Directory.systemTemp.createTemp('ka_perf_prune_');
        addTearDown(() => dir.delete(recursive: true));
        SharedPreferences.setMockInitialValues({
          'settings.custom_download_dir': dir.path,
        });
        final service = _ChunkedProgressDownloadService(dir);
        final api = _TransportFailureApi();
        final controller = DownloadController(service, api);
        addTearDown(() {
          controller.dispose();
          service.dispose();
        });
        await controller.initialize();

        // 监听 -> 下载完成 -> 移除监听后，旧 ValueNotifier 应自动移除释放
        final listenable1 = controller.progressListenableFor(songA);
        void noop() {}
        listenable1.addListener(noop);
        await controller.download(songA, AudioQuality.standard);
        listenable1.removeListener(noop);
        final listenable2 = controller.progressListenableFor(songA);
        expect(identical(listenable1, listenable2), isFalse);

        // 非缓存目录（或删盘被跳过的受保护文件）未被删除时，prunePlayCache 不应将其标为 0
        final cacheDir = Directory('${dir.path}${Platform.pathSeparator}cache');
        final outsideDir = Directory(
          '${dir.path}${Platform.pathSeparator}outside',
        );
        await cacheDir.create(recursive: true);
        await outsideDir.create(recursive: true);
        final customService = _CustomCacheDirDownloadService(cacheDir);
        addTearDown(customService.dispose);
        final outsideFile = File(
          '${outsideDir.path}${Platform.pathSeparator}keep.mp3',
        );
        await outsideFile.writeAsBytes(List<int>.filled(1024, 1));
        final returnedSizes = await customService.prunePlayCache([
          (
            cacheKey: 'k1',
            filePath: outsideFile.path,
            cachedAt: DateTime(2025, 1, 1),
          ),
        ], maxBytes: 100);
        expect(outsideFile.existsSync(), isTrue);
        expect(returnedSizes.containsKey(outsideFile.path), isFalse);
      },
    );
  });

  group('MarqueeText / PlaybackStatsService / PinyinUtils / CoverService 边界', () {
    testWidgets('MarqueeText 切换文本与卸载不残留活跃定时器', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 80,
              child: MarqueeText(
                text: '这是一段很长很长一定会超出容器宽度并触发跑马灯滚动的歌曲标题',
                style: TextStyle(fontSize: 16),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 80,
              child: MarqueeText(text: '短标题', style: TextStyle(fontSize: 16)),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    test('PlaybackStatsService 完整保留全部曲目计数，支持 O(N) Top10 与单键读写缓存', () async {
      SharedPreferences.setMockInitialValues({});
      final service = PlaybackStatsService();
      addTearDown(service.clear);
      await service.clear();

      // 预置 551 首播放 1 次的歌曲 + 1 首高频歌曲
      final prefs = await SharedPreferences.getInstance();
      final songs = <String, int>{
        for (var i = 0; i < 551; i++) 'song_$i': 1,
        'favorite_song': 99,
      };
      await prefs.setString(
        'playback_stats',
        '{"totalPlays":650,"totalListenMs":0,"artistPlayCount":{},"songPlayCount":${songs.entries.map((e) => '"${e.key}":${e.value}').join(',').replaceFirst('', '{')}}}',
      );
      await service.recordPlay(
        const Song(
          id: 'new1',
          hash: 'NEW1',
          title: 'brand_new_song',
          artist: 'NewArtist',
        ),
      );
      await service.addListenTime(const Duration(seconds: 15));

      final stats = await service.getStats();
      expect(stats.songPlayCount.length, 553);
      expect(stats.songPlayCount['song_0'], 1);
      expect(stats.songPlayCount['kugou:new1'], 1);
      expect(stats.songPlayCount['favorite_song'], 99);
      expect(stats.totalListenTime, const Duration(seconds: 15));
      expect(stats.topSongs.length, 10);
      expect(stats.topSongs.first.key, 'favorite_song');
      expect(stats.topSongs.first.value, 99);
      expect(() => stats.songPlayCount['mutated'] = 1, throwsUnsupportedError);
      await service.clear();
      expect((await service.getStats()).totalPlays, 0);
    });

    test('PlaybackStatsService 与旧版 e248141 交叉回退/升级不丢时长，写入拒绝时不丢已存数据', () async {
      SharedPreferences.setMockInitialValues({});
      final service = PlaybackStatsService();
      final legacy = _LegacyE248141StatsService();
      addTearDown(service.clear);
      await service.clear();

      // 1. 新版播放并累计 75 秒（未切换下一首），直接回退旧版 e248141 读取并再听 30 秒
      await service.recordPlay(songA);
      await service.addListenTime(const Duration(seconds: 75));
      expect(
        (await legacy.getStats()).totalListenTime,
        const Duration(seconds: 75),
      );

      await legacy.addListenTime(const Duration(seconds: 30));
      expect(
        (await legacy.getStats()).totalListenTime,
        const Duration(seconds: 105),
      );

      // 再次升级回新版并继续播放记录，105 秒必须完整保留
      expect(
        (await PlaybackStatsService().getStats()).totalListenTime,
        const Duration(seconds: 105),
      );
      await service.recordPlay(songB);
      expect(
        (await service.getStats()).totalListenTime,
        const Duration(seconds: 105),
      );

      // 2. 注入平台写入/删除拒绝：不得破坏已持久化的 105 秒数据，也不得污染内存缓存
      final prefs = await SharedPreferences.getInstance();
      final savedBeforeReject = prefs.getString('playback_stats')!;
      final originalStore = SharedPreferencesStorePlatform.instance;
      addTearDown(
        () => SharedPreferencesStorePlatform.instance = originalStore,
      );
      SharedPreferencesStorePlatform.instance = _RejectPrefWrites(
        {for (final k in prefs.getKeys()) 'flutter.$k': prefs.get(k)!},
        const {'flutter.playback_stats'},
      );

      await expectLater(service.recordPlay(songA), throwsStateError);
      await expectLater(
        service.addListenTime(const Duration(seconds: 15)),
        throwsStateError,
      );
      await expectLater(service.clear(), throwsStateError);

      // 拒绝写入后内存与持久化均保持原 105 秒与 2 次播放
      final afterReject = await service.getStats();
      expect(afterReject.totalListenTime, const Duration(seconds: 105));
      expect(afterReject.totalPlays, 2);
      expect(prefs.getString('playback_stats'), savedBeforeReject);

      // 恢复平台存储并重新从持久化层加载，确认零数据丢失
      SharedPreferencesStorePlatform.instance = originalStore;
      await prefs.reload();
      final reloaded = await PlaybackStatsService().getStats();
      expect(reloaded.totalListenTime, const Duration(seconds: 105));
      expect(reloaded.totalPlays, 2);

      // 3. 回退旧版执行清空后升级新版，不得复活旧数据
      await legacy.clear();
      final afterLegacyClear = await PlaybackStatsService().getStats();
      expect(afterLegacyClear.totalPlays, 0);
      expect(afterLegacyClear.totalListenTime, Duration.zero);
    });

    test('PlaybackHistoryService 平台拒绝写入或清空时不更新内存缓存与 revision', () async {
      SharedPreferences.setMockInitialValues({});
      final history = PlaybackHistoryService();
      addTearDown(history.clear);
      await history.clear();

      await history.record(songA);
      final revAfterA = PlaybackHistoryService.revision.value;
      final prefs = await SharedPreferences.getInstance();
      final savedBeforeReject = prefs.getString('playback_history')!;

      final originalStore = SharedPreferencesStorePlatform.instance;
      addTearDown(
        () => SharedPreferencesStorePlatform.instance = originalStore,
      );
      SharedPreferencesStorePlatform.instance = _RejectPrefWrites(
        {for (final k in prefs.getKeys()) 'flutter.$k': prefs.get(k)!},
        const {'flutter.playback_history'},
      );

      await expectLater(history.record(songB), throwsStateError);
      expect(PlaybackHistoryService.revision.value, revAfterA);
      expect((await history.getHistory()).map((s) => s.hash).toList(), [
        songA.hash,
      ]);
      expect(prefs.getString('playback_history'), savedBeforeReject);

      await expectLater(history.clear(), throwsStateError);
      expect(PlaybackHistoryService.revision.value, revAfterA);
      expect((await history.getHistory()).map((s) => s.hash).toList(), [
        songA.hash,
      ]);

      SharedPreferencesStorePlatform.instance = originalStore;
      await prefs.reload();
      expect(
        (await PlaybackHistoryService().getHistory())
            .map((s) => s.hash)
            .toList(),
        [songA.hash],
      );
    });

    test('NeteaseImageProvider 响应体/响应头/非200排空超时后立即释放连接槽不耗尽连接池', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final heldResponses = <HttpResponse>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = HttpClient()
        ..autoUncompress = true
        ..maxConnectionsPerHost = 6
        ..connectionTimeout = const Duration(seconds: 2);
      NeteaseImageProvider.httpClientOverride = client;
      NeteaseImageProvider.requestTimeoutOverride = const Duration(
        milliseconds: 200,
      );
      addTearDown(() async {
        NeteaseImageProvider.httpClientOverride = null;
        NeteaseImageProvider.requestTimeoutOverride = null;
        for (final res in heldResponses) {
          try {
            await res.close();
          } catch (_) {}
        }
        client.close(force: true);
        await server.close(force: true);
        HttpOverrides.global = prevOverrides;
      });

      server.listen((request) async {
        switch (request.uri.path) {
          case '/stall-body':
            request.response.bufferOutput = false;
            request.response.statusCode = HttpStatus.ok;
            request.response.contentLength = 10000;
            // 写入首字节强制把 200 响应头与部分响应体真实发出，再卡住剩余 9999 字节
            request.response.add(const [0x89]);
            await request.response.flush();
            heldResponses.add(request.response);
          case '/stall-404':
            request.response.bufferOutput = false;
            request.response.statusCode = HttpStatus.notFound;
            request.response.contentLength = 10000;
            request.response.add(const [0x45]);
            await request.response.flush();
            heldResponses.add(request.response);
          case '/stall-headers':
            heldResponses.add(request.response);
          case '/ok':
            request.response.statusCode = HttpStatus.ok;
            request.response.add(const [1, 2, 3, 4]);
            await request.response.close();
        }
      });

      final base = 'http://127.0.0.1:${server.port}';

      // 1. 响应头返回后响应体卡死（6 个并发全部打满 maxConnectionsPerHost=6）
      final bodyStalls = List.generate(
        6,
        (i) => NeteaseImageProvider('$base/stall-body?i=$i')
            .fetchBytes(Uri.parse('$base/stall-body?i=$i'))
            .then<Object?>((v) => v, onError: (Object e) => e),
      );
      final bodyResults = await Future.wait(bodyStalls);
      for (final r in bodyResults) {
        expect(
          r,
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            contains('Image response body timed out'),
          ),
        );
      }
      // 不释放前 6 个服务端响应，第 7 个请求必须立即到达并成功
      final seventhAfterBody = await NeteaseImageProvider(
        '$base/ok',
      ).fetchBytes(Uri.parse('$base/ok')).timeout(const Duration(seconds: 2));
      expect(seventhAfterBody, equals(Uint8List.fromList([1, 2, 3, 4])));

      // 2. 非 200 响应体排空卡死（6 个并发全部超时后仍不占槽）
      final drainStalls = List.generate(
        6,
        (i) => NeteaseImageProvider('$base/stall-404?i=$i')
            .fetchBytes(Uri.parse('$base/stall-404?i=$i'))
            .then<Object?>((v) => v, onError: (Object e) => e),
      );
      final drainResults = await Future.wait(drainStalls);
      for (final r in drainResults) {
        expect(r, isA<NetworkImageLoadException>());
      }
      final seventhAfterDrain = await NeteaseImageProvider(
        '$base/ok',
      ).fetchBytes(Uri.parse('$base/ok')).timeout(const Duration(seconds: 2));
      expect(seventhAfterDrain, equals(Uint8List.fromList([1, 2, 3, 4])));

      // 3. 响应头阶段卡死（6 个并发全部超时后仍不占槽）
      final headerStalls = List.generate(
        6,
        (i) => NeteaseImageProvider('$base/stall-headers?i=$i')
            .fetchBytes(Uri.parse('$base/stall-headers?i=$i'))
            .then<Object?>((v) => v, onError: (Object e) => e),
      );
      final headerResults = await Future.wait(headerStalls);
      for (final r in headerResults) {
        expect(r, isA<TimeoutException>());
      }
      final seventhAfterHeaders = await NeteaseImageProvider(
        '$base/ok',
      ).fetchBytes(Uri.parse('$base/ok')).timeout(const Duration(seconds: 2));
      expect(seventhAfterHeaders, equals(Uint8List.fromList([1, 2, 3, 4])));
    });

    test('PinyinUtils 缓存与 CoverService 错误/业务码异常不中毒', () async {
      // 大量不同字符串查询不崩溃且结果稳定
      for (var i = 0; i < 5100; i++) {
        expect(PinyinUtils.getPinyinSortKey('歌$i'), isNotEmpty);
      }
      expect(PinyinUtils.getPinyinSortKey('周杰伦'), contains('zhou'));

      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        if (calls == 1) throw http.ClientException('temporary network glitch');
        if (calls == 2) {
          return http.Response('{"code":-460,"msg":"Cheating"}', 200);
        }
        return http.Response(
          '{"code":200,"songs":[{"al":{"picUrl":"https://p1.music.126.net/ok.jpg"}}]}',
          200,
        );
      });
      addTearDown(client.close);
      final covers = CoverService(client: client);
      const neSong = Song(
        id: '12345',
        hash: 'ne_12345',
        title: 'Test',
        artist: 'Artist',
        source: SongSource.netease,
      );
      // 首次网络异常与次次 HTTP 200 非 200 业务码都不应写入永久负缓存
      expect(await covers.resolve(neSong), isNull);
      expect(await covers.resolve(neSong), isNull);
      expect(await covers.resolve(neSong), 'https://p1.music.126.net/ok.jpg');
      expect(calls, 3);
    });

    testWidgets('ThemeController.dispose 清理单例且 FloatingGlassButton 响应液态玻璃切换', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final theme = ThemeController();
      expect(ThemeController.maybeInstance, same(theme));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FloatingGlassButton(
              icon: Icons.arrow_upward,
              tooltip: 'top',
              onTap: () {},
            ),
          ),
        ),
      );
      expect(find.byType(BackdropFilter), findsOneWidget);

      await theme.setLiquidGlassEnabled(false);
      await tester.pump();
      expect(find.byType(BackdropFilter), findsNothing);

      await theme.setLiquidGlassEnabled(true);
      await tester.pump();
      expect(find.byType(BackdropFilter), findsOneWidget);

      theme.dispose();
      expect(ThemeController.maybeInstance, isNull);
    });

    test('运行时 Logo 与高清母版分离且已移除无引用依赖 liquid_glass_easy', () async {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, isNot(contains('liquid_glass_easy')));
      expect(pubspec, contains('lib/assets/logo_app.png'));
      expect(pubspec, isNot(contains('- lib/assets/logo.png')));

      final master = File('lib/assets/logo.png');
      final runtime = File('lib/assets/logo_app.png');
      expect(master.existsSync(), isTrue);
      expect(runtime.existsSync(), isTrue);
      expect(runtime.lengthSync(), lessThan(200 * 1024));
      expect(runtime.lengthSync(), lessThan(master.lengthSync() ~/ 5));

      final bytes = await runtime.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      try {
        expect(frame.image.width, 256);
        expect(frame.image.height, 256);
      } finally {
        frame.image.dispose();
        codec.dispose();
      }
    });

    testWidgets('ListenableSelector 与 FavoriteIconButton 过滤无关状态广播，仅重建受影响项', (
      tester,
    ) async {
      final auth = _SelectiveAuth();
      addTearDown(auth.dispose);
      var songABuilds = 0;
      var songBBuilds = 0;
      var unrelatedBuilds = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                ListenableSelector<bool>(
                  listenable: auth,
                  selector: () => auth.isLoggedIn,
                  builder: (context, loggedIn, _) {
                    unrelatedBuilds++;
                    return Text('logged=$loggedIn');
                  },
                ),
                ListenableSelector<({bool liked, bool enabled})>(
                  listenable: auth,
                  selector: () => (
                    liked: auth.isLiked(songA),
                    enabled: !auth.isLikePending(songA),
                  ),
                  builder: (context, _, _) {
                    songABuilds++;
                    return FavoriteIconButton(song: songA, auth: auth);
                  },
                ),
                ListenableSelector<({bool liked, bool enabled})>(
                  listenable: auth,
                  selector: () => (
                    liked: auth.isLiked(songB),
                    enabled: !auth.isLikePending(songB),
                  ),
                  builder: (context, _, _) {
                    songBBuilds++;
                    return FavoriteIconButton(song: songB, auth: auth);
                  },
                ),
              ],
            ),
          ),
        ),
      );
      expect(unrelatedBuilds, 1);
      expect(songABuilds, 1);
      expect(songBBuilds, 1);

      // 只切换 songA 收藏：songB 与登录门禁均不应重建
      auth.toggleMockLike(songA);
      await tester.pump();
      expect(songABuilds, 2);
      expect(songBBuilds, 1);
      expect(unrelatedBuilds, 1);

      // 无关 auth 广播：三者均不重建
      auth.bumpUnrelated();
      await tester.pump();
      expect(songABuilds, 2);
      expect(songBBuilds, 1);
      expect(unrelatedBuilds, 1);
    });

    testWidgets('TickerMode 关闭时不可见页暂停高频刷新，恢复可见立即同步最新值', (tester) async {
      final position = ValueNotifier<int>(0);
      final visible = ValueNotifier<bool>(true);
      addTearDown(position.dispose);
      addTearDown(visible.dispose);

      var builderBuilds = 0;
      var selectorBuilds = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (context, enabled, _) => TickerMode(
              enabled: enabled,
              child: Column(
                children: [
                  TickerAwareListenableBuilder(
                    listenable: position,
                    builder: (context, _) {
                      builderBuilds++;
                      return Text('pos=${position.value}');
                    },
                  ),
                  ListenableSelector<int>(
                    listenable: position,
                    selector: () => position.value,
                    builder: (context, v, _) {
                      selectorBuilds++;
                      return Text('sel=$v');
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(builderBuilds, 1);
      expect(selectorBuilds, 1);

      // 可见期间正常响应
      position.value = 1;
      await tester.pump();
      expect(builderBuilds, 2);
      expect(selectorBuilds, 2);

      // 被遮挡（TickerMode=false）后连续 20 次高频进度变化均不触发重建
      visible.value = false;
      await tester.pump();
      final pausedBuilderBuilds = builderBuilds;
      final pausedSelectorBuilds = selectorBuilds;
      for (var i = 2; i <= 21; i++) {
        position.value = i;
        await tester.pump();
      }
      expect(builderBuilds, pausedBuilderBuilds);
      expect(selectorBuilds, pausedSelectorBuilds);

      // 恢复可见后立即显示最新值 21
      visible.value = true;
      await tester.pump();
      expect(find.text('pos=21'), findsOneWidget);
      expect(find.text('sel=21'), findsOneWidget);
    });

    testWidgets('长双语歌词跳到末段只遍历视口附近，逐字高亮和选句仍跟随', (tester) async {
      final controller = fl.LyricController();
      addTearDown(controller.dispose);
      final lines = List.generate(360, (i) {
        final time = Duration(seconds: i * 4);
        final text = i.isEven ? '第 $i 句歌词需要换行并且包含双语翻译' : '短句 $i';
        return LyricLine(
          time: time,
          text: text,
          translation: i % 3 == 0 ? 'Line $i' : null,
          words: [
            LyricWord(
              text: text,
              time: time,
              duration: const Duration(seconds: 4),
            ),
          ],
        );
      });
      controller.loadLyricModel(
        convertToFlutterLyricModel(lines, showTranslation: true),
      );
      var first = 0;
      var activePaints = 0;
      BlurredLyricView.debugOnFirstLayoutLine = (i) => first = i;
      BlurredLyricView.debugOnActivePaint = () => activePaints++;
      addTearDown(() {
        BlurredLyricView.debugOnFirstLayoutLine = null;
        BlurredLyricView.debugOnActivePaint = null;
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: BlurredLyricView(
              controller: controller,
              width: 320,
              height: 560,
              playing: false,
              style: fl.LyricStyles.default1.copyWith(
                textStyle: const TextStyle(fontSize: 19, color: Colors.white),
                activeStyle: const TextStyle(fontSize: 28, color: Colors.white),
                enableSwitchAnimation: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      LyricPainter currentPainter() => tester
          .widgetList<CustomPaint>(
            find.descendant(
              of: find.byType(BlurredLyricView),
              matching: find.byType(CustomPaint),
            ),
          )
          .map((w) => w.painter)
          .whereType<LyricPainter>()
          .single;

      final initial = currentPainter().layout;
      // 首屏只需要附近几行的放大排版。末段的普通行高仍须含换行和译文。
      final distant = initial.metrics[348];
      final originalHeight = initial.getLineHeight(false, 348);
      expect(distant.translationHeight, greaterThan(0));
      expect(originalHeight, greaterThan(distant.height));
      expect(
        initial.metrics.where((m) => m.activeMetrics.isNotEmpty).length,
        lessThan(20),
      );
      controller.setProgress(const Duration(seconds: 1393));
      await tester.pumpAndSettle();
      expect(controller.activeIndexNotifiter.value, 348);
      final painted = currentPainter();
      final active = painted.layout.metrics[348];
      expect(painted.layout.getLineHeight(false, 348), originalHeight);
      expect(active.activeMetrics.length, greaterThan(1));
      expect(
        painted.activeHighlightWidth,
        closeTo(active.words!.single.highlightWidth / 4, .01),
      );
      expect(first, inInclusiveRange(320, 348));
      final before = activePaints;
      controller.setProgress(const Duration(seconds: 1394));
      await tester.pump(const Duration(milliseconds: 16));
      expect(activePaints, greaterThan(before));
      await tester.drag(find.byType(BlurredLyricView), const Offset(0, -155));
      await tester.pumpAndSettle();
      final selected = controller.selectedIndexNotifier.value;
      expect(selected, greaterThan(348));
      await tester.binding.handleSystemMessage({'type': 'fontsChange'});
      await tester.pumpAndSettle();
      expect(controller.selectedIndexNotifier.value, selected);
      expect(controller.activeIndexNotifiter.value, 348);
      final refreshed = currentPainter();
      expect(refreshed.layout.metrics.first.activeMetrics, isEmpty);
      expect(
        refreshed.activeHighlightWidth,
        closeTo(
          refreshed.layout.metrics[348].words!.single.highlightWidth / 2,
          .01,
        ),
      );
      controller.notifyEvent(fl.LyricEvent.stopSelection);
      controller.setProgress(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(first, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('BlurredLyricView 逐字高亮推进不触发静态层重绘与组件重建，滚动期间命中模糊位图缓存且卸载安全释放', (
      tester,
    ) async {
      final controller = fl.LyricController();
      addTearDown(controller.dispose);

      final lyrics = List.generate(14, (i) {
        final start = Duration(seconds: i * 4);
        return LyricLine(
          time: start,
          text: '第 ${i + 1} 句逐字高亮与远端模糊测试歌词',
          translation: 'Line ${i + 1} translated subtitle',
          words: [
            LyricWord(
              text: '第 ${i + 1} 句',
              time: start,
              duration: const Duration(milliseconds: 1200),
            ),
            LyricWord(
              text: '逐字高亮',
              time: start + const Duration(milliseconds: 1200),
              duration: const Duration(milliseconds: 1400),
            ),
            LyricWord(
              text: '与远端模糊测试歌词',
              time: start + const Duration(milliseconds: 2600),
              duration: const Duration(milliseconds: 1400),
            ),
          ],
        );
      });
      controller.loadLyricModel(
        convertToFlutterLyricModel(lyrics, showTranslation: true),
      );

      var staticPaints = 0;
      var activePaints = 0;
      var blurCacheHits = 0;
      var blurCreates = 0;
      BlurredLyricView.debugOnStaticPaint = () => staticPaints++;
      BlurredLyricView.debugOnActivePaint = () => activePaints++;
      BlurredLyricView.debugOnBlurCacheHit = () => blurCacheHits++;
      BlurredLyricView.debugOnBlurCacheCreate = () => blurCreates++;
      addTearDown(() {
        BlurredLyricView.debugOnStaticPaint = null;
        BlurredLyricView.debugOnActivePaint = null;
        BlurredLyricView.debugOnBlurCacheHit = null;
        BlurredLyricView.debugOnBlurCacheCreate = null;
      });

      final style = fl.LyricStyles.default1.copyWith(
        textStyle: TextStyle(
          color: Colors.white.withValues(alpha: 0.42),
          fontSize: 24,
          height: 1.24,
        ),
        activeStyle: TextStyle(
          color: Colors.white.withValues(alpha: 0.55),
          fontSize: 30,
          height: 1.24,
        ),
        translationStyle: TextStyle(
          color: Colors.white.withValues(alpha: 0.40),
          fontSize: 16,
          height: 1.3,
        ),
        translationActiveColor: Colors.white.withValues(alpha: 0.95),
        fadeRange: fl.FadeRange(top: 40, bottom: 40),
        activeHighlightColor: Colors.white,
        enableSwitchAnimation: true,
        scrollDuration: const Duration(milliseconds: 480),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 700,
              child: BlurredLyricView(
                controller: controller,
                playing: true,
                style: style,
                maxBlurSigma: 2.2,
                blurStep: 0.45,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final paintsBefore = tester
          .widgetList<CustomPaint>(
            find.descendant(
              of: find.byType(BlurredLyricView),
              matching: find.byType(CustomPaint),
            ),
          )
          .toList();
      expect(paintsBefore, hasLength(2));

      // 在同一句内连续推进 20 帧逐字进度：仅活跃层重绘，静态层零重绘且 CustomPaint 不重建。
      final staticBefore = staticPaints;
      final activeBefore = activePaints;
      for (var step = 1; step <= 20; step++) {
        controller.setProgress(Duration(milliseconds: step * 150));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final paintsAfter = tester
          .widgetList<CustomPaint>(
            find.descendant(
              of: find.byType(BlurredLyricView),
              matching: find.byType(CustomPaint),
            ),
          )
          .toList();
      expect(staticPaints, staticBefore);
      expect(activePaints, greaterThan(activeBefore));
      expect(identical(paintsBefore[0], paintsAfter[0]), isTrue);
      expect(identical(paintsBefore[1], paintsAfter[1]), isTrue);

      // 切至第 5 句触发 480ms 滚动动画：后续滚动帧命中模糊行位图缓存。
      blurCacheHits = 0;
      blurCreates = 0;
      controller.setProgress(const Duration(seconds: 20, milliseconds: 200));
      for (var frame = 0; frame < 15; frame++) {
        final before = blurCreates;
        await tester.pump(const Duration(milliseconds: 32));
        expect(blurCreates - before, lessThanOrEqualTo(1));
      }
      expect(blurCreates, greaterThan(1));
      expect(blurCacheHits, greaterThan(0));

      // 卸载组件安全释放所有缓存的 ui.Image 与 TextPainter，无异常。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });
}

class _SelectiveAuth extends Fake
    with ChangeNotifier
    implements AuthController {
  final Set<String> _liked = {};

  @override
  bool get isLoggedIn => true;

  @override
  bool isLiked(Song song) => _liked.contains(song.hash);

  @override
  bool isLikePending(Song song) => false;

  void toggleMockLike(Song song) {
    if (!_liked.remove(song.hash)) {
      _liked.add(song.hash);
    }
    notifyListeners();
  }

  void bumpUnrelated() => notifyListeners();
}
