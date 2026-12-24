import 'dart:async';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/audio_effects_service.dart';
import 'package:kgka_music_hl/services/cover_service.dart';
import 'package:kgka_music_hl/services/device_info_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/widgets/audio_effects_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final _playerState = StreamController<PlayerState>.broadcast();
  final _processingState = StreamController<ProcessingState>.broadcast();
  final _playbackEvent = StreamController<PlaybackEvent>.broadcast();
  final _position = StreamController<Duration>.broadcast();
  final _buffered = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration?>.broadcast();
  final _sessionId = StreamController<int?>.broadcast();

  bool _playing = false;
  double _speed = 1.0;
  double _volume = 1.0;
  Duration _currentPosition = Duration.zero;
  final Duration _currentDuration = const Duration(minutes: 3);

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
  int? get androidAudioSessionId => 42;
  @override
  bool get playing => _playing;
  @override
  double get speed => _speed;
  @override
  double get volume => _volume;
  @override
  Duration get position => _currentPosition;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  Duration? get duration => _currentDuration;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  PlaybackEvent get playbackEvent => PlaybackEvent();

  void emitState({required bool playing}) {
    _playing = playing;
    _playerState.add(PlayerState(playing, ProcessingState.ready));
  }

  void emitPosition(Duration pos) {
    _currentPosition = pos;
    _position.add(pos);
  }

  void emitPlaybackEvent({
    required bool playing,
    ProcessingState? processingState,
    Duration? position,
    DateTime? updateTime,
  }) {
    _playing = playing;
    if (position != null) {
      _currentPosition = position;
    }
    _playbackEvent.add(
      PlaybackEvent(
        processingState: processingState ?? ProcessingState.ready,
        updateTime: updateTime ?? DateTime.now(),
        updatePosition: _currentPosition,
        duration: _currentDuration,
      ),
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
    return _currentDuration;
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
  }

  @override
  Future<void> play() async {
    emitState(playing: true);
  }

  @override
  Future<void> pause() async {
    emitState(playing: false);
  }

  @override
  Future<void> stop() async {
    emitState(playing: false);
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    if (position != null) emitPosition(position);
  }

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

class _OutOfRangeEqPlayer extends Fake
    with ChangeNotifier
    implements PlayerController {
  @override
  final ValueNotifier<int> audioEffectsRevisionNotifier = ValueNotifier(0);
  @override
  bool get isAudioEffectsSupported => true;
  @override
  bool get equalizerEnabled => true;
  @override
  String get equalizerPresetName => '自定义';
  @override
  EqualizerConfig get equalizerConfig => const EqualizerConfig(
    minMillibels: -1500,
    maxMillibels: 1500,
    bands: [
      EqualizerBand(centerHz: 60, levelMillibels: 0),
      EqualizerBand(centerHz: 230, levelMillibels: 0),
      EqualizerBand(centerHz: 910, levelMillibels: 0),
      EqualizerBand(centerHz: 3600, levelMillibels: 0),
      EqualizerBand(centerHz: 14000, levelMillibels: 0),
    ],
  );
  @override
  List<int> get equalizerLevels => const [2400, -2400, 0, 1800, -1800];
  @override
  bool get bassBoostEnabled => false;
  @override
  double get bassBoostStrength => 0;
  @override
  bool get volumeNormalizationEnabled => false;
  @override
  Future<void> setEqualizerEnabled(bool enabled) async {}
  @override
  Future<void> setEqualizerBandLevel(
    int index,
    int levelMillibels, {
    bool persist = true,
  }) async {}
  @override
  Future<void> resetEqualizer() async {}
}

class _MediaStoreLibrary extends LocalMusicController {
  _MediaStoreLibrary() : super(autoInit: false);
  @override
  bool get usesMediaStore => true;
  @override
  bool get isDesktopMode => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('S2-10: Android SuperLyric 暂停播放时发送 sendStop 清除状态栏残影', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({
      'settings.super_lyric_enabled': true,
    });
    final superLyricCalls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kgka_music_hl/super_lyric'),
          (call) async {
            superLyricCalls.add(call.method);
            return true;
          },
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kgka_music_hl/audio_effects'),
          (call) async => null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kgka_music_hl/bluetooth_lyrics'),
          (call) async => true,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kgka_music_hl/desktop_lyrics'),
          (call) async => false,
        );

    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    final fakeAudio = _FakeAudioPlayer();
    final handler = MusicAudioHandler(player: fakeAudio);
    final player = PlayerController(MusicApi(client), handler);
    try {
      await player.settingsRestored;
      player.currentSong = const Song(
        id: 'sl-1',
        hash: 'sl-hash-1',
        title: '测试歌',
        artist: '歌手',
      );
      player.lyrics = const [
        LyricLine(time: Duration.zero, text: '第一句歌词'),
        LyricLine(time: Duration(seconds: 10), text: '第二句歌词'),
      ];
      // 模拟播放 -> 暂停状态转换（不依赖额外 positionStream 推送）
      fakeAudio.emitState(playing: true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(superLyricCalls, contains('sendLyric'));
      superLyricCalls.clear();

      fakeAudio.emitState(playing: false);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(superLyricCalls, contains('sendStop'));
    } finally {
      player.dispose();
      await handler.close();
      client.close();
      for (final ch in const [
        'kgka_music_hl/super_lyric',
        'kgka_music_hl/audio_effects',
        'kgka_music_hl/bluetooth_lyrics',
        'kgka_music_hl/desktop_lyrics',
      ]) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(MethodChannel(ch), null);
      }
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('S2-11: smoothPosition 插值按播放倍速 playbackSpeed 缩放', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    final fakeAudio = _FakeAudioPlayer();
    final handler = MusicAudioHandler(player: fakeAudio);
    final player = PlayerController(MusicApi(client), handler);
    try {
      await player.settingsRestored;
      await player.setPlaybackSpeed(2.0);
      fakeAudio.emitState(playing: true);
      fakeAudio.emitPosition(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final at2x = player.smoothPosition;
      // 120ms 真实耗时在 2x 下应约推进 ~240ms（显著大于 150ms）
      expect(at2x.inMilliseconds, greaterThan(10150));

      await player.setPlaybackSpeed(0.5);
      fakeAudio.emitPosition(const Duration(seconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final atHalf = player.smoothPosition;
      // 120ms 真实耗时在 0.5x 下应约推进 ~60ms（明显小于 115ms）
      expect(atHalf.inMilliseconds, lessThan(20115));
    } finally {
      player.dispose();
      await handler.close();
      client.close();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('S2-12: 均衡器滑块遇到超界持久化增益不崩溃，响度均衡原生返回 false 时自动回滚', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kgka_music_hl/audio_effects'),
          (call) async {
            if (call.method == 'getEqualizerConfig') return null;
            if (call.method == 'configureVolumeNormalization') return false;
            return true;
          },
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('kgka_music_hl/super_lyric'),
          (call) async => false,
        );

    final eqPlayer = _OutOfRangeEqPlayer();
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    final fakeAudio = _FakeAudioPlayer();
    final handler = MusicAudioHandler(player: fakeAudio);
    final realPlayer = PlayerController(MusicApi(client), handler);
    try {
      // 1) 超界增益值渲染 AudioEffectsPage 不应抛出 Slider AssertionError。
      await tester.pumpWidget(
        MaterialApp(home: AudioEffectsPage(player: eqPlayer)),
      );
      await tester.pump();
      expect(find.byType(Slider), findsNWidgets(5));
      for (final slider in tester.widgetList<Slider>(find.byType(Slider))) {
        expect(slider.value, inInclusiveRange(-1500.0, 1500.0));
      }

      // 2) 原生 configureVolumeNormalization 返回 false 时回滚并持久化 false。
      await realPlayer.settingsRestored;
      final ok = await realPlayer.setVolumeNormalizationEnabled(true);
      expect(ok, isFalse);
      expect(realPlayer.volumeNormalizationEnabled, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('settings.volume_normalization_enabled'), isFalse);
    } finally {
      eqPlayer.dispose();
      realPlayer.dispose();
      await handler.close();
      client.close();
      for (final ch in const [
        'kgka_music_hl/audio_effects',
        'kgka_music_hl/super_lyric',
      ]) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(MethodChannel(ch), null);
      }
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test(
    'S2-14: MusicAudioHandler 在 Android 上同样升级网易云封面 HTTPS 并附带防盗链请求头',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final fakeAudio = _FakeAudioPlayer();
      final handler = MusicAudioHandler(player: fakeAudio);
      try {
        const song = Song(
          id: 'ne-1',
          hash: 'ne-hash-1',
          title: '晴天',
          artist: '周杰伦',
          coverUrl: 'http://p1.music.126.net/demo/cover.jpg',
          source: SongSource.netease,
        );
        await handler.loadSong(
          song: song,
          url: 'https://example.com/demo.mp3',
          queueSongs: const [song],
          queueIndex: 0,
        );
        final item = handler.mediaItem.value;
        expect(item?.artUri?.scheme, 'https');
        expect(item?.artHeaders, CoverService.imageHeaders);
      } finally {
        await handler.close();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test(
    'S2-13 & S2-15: DeviceInfoService.androidSdkInt 通过设备通道读取 sdkInt',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      DeviceInfoService.resetCacheForTest();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('kgka_music_hl/device'),
            (call) async {
              if (call.method == 'sdkInt') return 31;
              return false;
            },
          );
      try {
        final sdk = await const DeviceInfoService().androidSdkInt();
        expect(sdk, 31);
      } finally {
        DeviceInfoService.resetCacheForTest();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('kgka_music_hl/device'),
              null,
            );
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test('打开下载文件夹将目录原样交给 Android，无法打开时返回失败', () async {
    const channel = MethodChannel('kgka_music_hl/local_music');
    const dir = '/storage/emulated/0/Download/KA Music/歌曲 #1';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openFolder');
      expect(call.arguments, {'path': dir});
      return true;
    });
    expect(await LocalMusicController.openAndroidFolder(dir), isTrue);
    messenger.setMockMethodCallHandler(channel, null);
    expect(await LocalMusicController.openAndroidFolder(dir), isFalse);
  });

  test('撤权清空媒体库，重新授权后旧扫描不能覆盖新专辑', () async {
    const channel = MethodChannel('kgka_music_hl/local_music');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final library = _MediaStoreLibrary();
    addTearDown(library.dispose);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final started = Completer<void>();
    final previous = Completer<List<Object>>();
    var granted = true;
    var scans = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'hasPermission') return granted;
      if (call.method != 'getLocalSongs') throw MissingPluginException();
      if (++scans == 2) {
        started.complete();
        return previous.future;
      }
      return [
        {'filePath': '/music/$scans.mp3', 'album': '专辑$scans'},
      ];
    });
    await library.refreshPermission();
    expect(library.songs.single.albumName, '专辑1');
    final stale = library.scanLocalMusic();
    await started.future;
    granted = false;
    await library.refreshPermission();
    expect(library.songs, isEmpty);
    granted = true;
    await library.refreshPermission();
    previous.complete([
      {'filePath': '/music/old.mp3', 'album': '旧专辑'},
    ]);
    expect(await stale, isFalse);
    expect(library.songs.single.albumName, '专辑3');
  });

  test(
    'Android 媒体会话自愈：仅在状态跃迁时检查绑定，收到 onServiceRecovered 时补推队列、曲目与播控状态',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel('kgka_music_hl/media_session');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return false;
      });

      final fakeAudio = _FakeAudioPlayer();
      final handler = MusicAudioHandler(player: fakeAudio);
      final emittedQueues = <int>[];
      final emittedTitles = <String>[];
      final emittedStates = <bool>[];
      final queueSub = handler.queue.listen((items) {
        if (items.isNotEmpty) emittedQueues.add(items.length);
      });
      final itemSub = handler.mediaItem.listen((item) {
        if (item != null) emittedTitles.add(item.title);
      });
      final stateSub = handler.playbackState.listen((state) {
        emittedStates.add(state.playing);
      });

      try {
        const song = Song(
          id: 'ms-1',
          hash: 'ms-hash-1',
          title: '流体云控制测试',
          artist: '测试歌手',
          coverUrl: 'https://example.com/cover.jpg',
        );
        await handler.loadSong(
          song: song,
          url: 'https://example.com/test.mp3',
          queueSongs: const [song],
          queueIndex: 0,
        );
        handler.updateLyricMetadata(lyricText: '测试当前歌词');

        // 首次进入播放态应触发一次 ensureListenerBound。
        final t0 = DateTime(2026, 12, 20, 12, 0, 0);
        fakeAudio.emitPlaybackEvent(
          playing: true,
          position: Duration.zero,
          updateTime: t0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, ['ensureListenerBound']);

        // 同状态下的常规进度事件（含大间隔跳变导致 _emitPlaybackState 重发）不应再触发原生绑定自检。
        calls.clear();
        fakeAudio.emitPlaybackEvent(
          playing: true,
          position: const Duration(seconds: 1),
          updateTime: t0.add(const Duration(seconds: 1)),
        );
        fakeAudio.emitPlaybackEvent(
          playing: true,
          position: const Duration(seconds: 30),
          updateTime: t0.add(const Duration(seconds: 2)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, isEmpty);

        // 播放 -> 暂停状态跃迁应再次触发绑定自检。
        fakeAudio.emitPlaybackEvent(
          playing: false,
          position: const Duration(seconds: 30),
          updateTime: t0.add(const Duration(seconds: 3)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, ['ensureListenerBound']);

        // 模拟原生 AudioService.onDestroy + 重建后发回 onServiceRecovered。
        calls.clear();
        emittedQueues.clear();
        emittedTitles.clear();
        emittedStates.clear();
        final codec = const StandardMethodCodec();
        await messenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(const MethodCall('onServiceRecovered')),
          (_) {},
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(emittedQueues, [1]);
        expect(emittedTitles, ['流体云控制测试']);
        expect(handler.mediaItem.value?.extras?['currentLyric'], '测试当前歌词');
        expect(emittedStates, [false]);
        // 恢复补推不能再次递归调用 ensureListenerBound。
        expect(calls, isEmpty);
      } finally {
        await queueSub.cancel();
        await itemSub.cancel();
        await stateSub.cancel();
        await handler.close();
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test('Android 媒体会话自愈：非 Android 平台不注册也不调用原生通道', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const channel = MethodChannel('kgka_music_hl/media_session');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return false;
    });

    final fakeAudio = _FakeAudioPlayer();
    final handler = MusicAudioHandler(player: fakeAudio);
    try {
      fakeAudio.emitPlaybackEvent(playing: true);
      fakeAudio.emitPlaybackEvent(playing: false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(calls, isEmpty);
    } finally {
      await handler.close();
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
