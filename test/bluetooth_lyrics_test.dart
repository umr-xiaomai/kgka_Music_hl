import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _IdlePlayer extends Fake implements AudioPlayer {
  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<PlayerState> get playerStateStream => const Stream.empty();
  @override
  Stream<ProcessingState> get processingStateStream => const Stream.empty();
  @override
  Stream<int?> get androidAudioSessionIdStream => const Stream.empty();
  @override
  int? get androidAudioSessionId => null;
  @override
  Duration position = Duration.zero;
  @override
  bool get playing => false;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Future<void> seek(Duration? position, {int? index}) async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> dispose() async {}
}

const _song = Song(id: '1', hash: 'HASH', title: '歌名', artist: '歌手');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('暂停时清空其他歌曲立即同步系统媒体队列下标', () async {
    final engine = _IdlePlayer();
    final handler = MusicAudioHandler(player: engine);
    addTearDown(handler.close);
    const other = Song(id: '2', hash: 'OTHER', title: '另一首', artist: '歌手');
    await handler.setSongQueue(
      queueSongs: [other, _song],
      queueIndex: 1,
      currentSong: _song,
    );
    expect(handler.playbackState.value.queueIndex, 1);
    engine.position = const Duration(milliseconds: 1491);
    await handler.setSongQueue(
      queueSongs: [_song],
      queueIndex: 0,
      currentSong: _song,
    );
    expect(handler.queue.value.single.id, 'HASH');
    expect(handler.playbackState.value.queueIndex, 0);
    expect(handler.playbackState.value.updatePosition, engine.position);
    expect(handler.playbackState.value.playing, isFalse);
  });

  test('暂停调整歌词补偿后车载标题立即跟随当前行', () async {
    final handler = MusicAudioHandler(player: _IdlePlayer());
    final controller = PlayerController(MusicApi(ApiClient()), handler);
    await controller.settingsRestored;
    addTearDown(controller.dispose);
    await handler.setSongQueue(
      queueSongs: [_song],
      queueIndex: 0,
      currentSong: _song,
    );
    controller.currentSong = _song;
    controller.lyrics = const [
      LyricLine(time: Duration.zero, text: '第一句'),
      LyricLine(time: Duration(seconds: 3), text: '第二句'),
    ];
    controller.position = const Duration(milliseconds: 3100);
    await controller.setBluetoothLyricsEnabled(true);
    expect(handler.mediaItem.value!.title, '第二句');
    await controller.setLyricOffsetMs(500);
    expect(controller.activeLyricIndex, 0);
    expect(handler.mediaItem.value!.title, '第一句');
    expect(handler.mediaItem.value!.extras!['currentLyric'], '第一句');
    await controller.seek(const Duration(seconds: 4));
    expect(handler.mediaItem.value!.title, '第二句');
    expect(controller.isPlaying, isFalse);
  });

  test(
    'AVRCP title updates immediately and queue refresh keeps current lyric',
    () async {
      final handler = MusicAudioHandler(player: _IdlePlayer());
      addTearDown(handler.close);
      await handler.setSongQueue(
        queueSongs: [_song],
        queueIndex: 0,
        currentSong: _song,
      );
      handler.updateLyricMetadata(lyricText: '第一句歌词');
      expect(handler.mediaItem.value!.title, '歌名');

      handler.setBluetoothLyricsTitleSync(true);
      expect(handler.mediaItem.value!.title, '第一句歌词');
      const enriched = Song(
        id: '1',
        hash: 'HASH',
        title: '歌名',
        artist: '歌手',
        albumName: '补全的专辑',
        coverUrl: 'https://example.com/cover.jpg',
        duration: Duration(minutes: 3),
      );
      await handler.setSongQueue(
        queueSongs: [enriched],
        queueIndex: 0,
        currentSong: enriched,
      );
      expect(handler.mediaItem.value!.title, '第一句歌词');
      expect(handler.mediaItem.value!.album, '补全的专辑');
      expect(handler.mediaItem.value!.duration, const Duration(minutes: 3));
      expect(handler.mediaItem.value!.artUri, Uri.parse(enriched.coverUrl!));
      handler.updateLyricMetadata(lyricText: '第二句歌词');
      expect(handler.mediaItem.value!.title, '第二句歌词');
      expect(handler.mediaItem.value!.extras!['kaTrackTitle'], '歌名');
      expect(handler.mediaItem.value!.extras!['currentLyric'], '第二句歌词');

      handler.setBluetoothLyricsTitleSync(false);
      expect(handler.mediaItem.value!.title, '歌名');
      handler.setBluetoothLyricsTitleSync(true);
      handler.updateLyricMetadata(lyricText: null);
      expect(handler.mediaItem.value!.title, '歌名');
      handler.updateLyricMetadata(lyricText: '旧歌曲歌词');
      const next = Song(id: '2', hash: 'NEXT', title: '下一首', artist: '歌手');
      await handler.setSongQueue(
        queueSongs: [next],
        queueIndex: 0,
        currentSong: next,
      );
      expect(handler.mediaItem.value!.title, '下一首');
      expect(handler.mediaItem.value!.extras!['kaTrackTitle'], '下一首');
      expect(handler.mediaItem.value!.extras!['currentLyric'], isNull);
    },
  );

  test(
    'car lyrics defaults to AVRCP and master switch restores song title',
    () async {
      SharedPreferences.setMockInitialValues({
        'settings.bluetooth_lyrics_enabled': true,
      });
      final handler = MusicAudioHandler(player: _IdlePlayer());
      final controller = PlayerController(MusicApi(ApiClient()), handler);
      await controller.settingsRestored;
      addTearDown(controller.dispose);
      expect(controller.bluetoothLyricsTitleSyncEnabled, isTrue);
      await handler.setSongQueue(
        queueSongs: [_song],
        queueIndex: 0,
        currentSong: _song,
      );
      handler.updateLyricMetadata(lyricText: '实时歌词');
      expect(handler.mediaItem.value!.title, '实时歌词');
      await controller.setBluetoothLyricsEnabled(false);
      expect(handler.mediaItem.value!.title, '歌名');
      await controller.setBluetoothLyricsEnabled(true);
      expect(handler.mediaItem.value!.title, '实时歌词');
      await controller.setBluetoothLyricsTitleSyncEnabled(false);
      expect(handler.mediaItem.value!.title, '歌名');
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('settings.bluetooth_lyrics_title_sync_enabled'),
        isFalse,
      );
    },
  );

  test(
    'explicit opt-out survives settings restore and master switch gates title sync',
    () async {
      SharedPreferences.setMockInitialValues({
        'settings.bluetooth_lyrics_enabled': true,
        'settings.bluetooth_lyrics_title_sync_enabled': false,
      });
      final handler = MusicAudioHandler(player: _IdlePlayer());
      final controller = PlayerController(MusicApi(ApiClient()), handler);
      await controller.settingsRestored;
      addTearDown(controller.dispose);
      expect(controller.bluetoothLyricsTitleSyncEnabled, isFalse);
      await handler.setSongQueue(
        queueSongs: [_song],
        queueIndex: 0,
        currentSong: _song,
      );
      handler.updateLyricMetadata(lyricText: '实时歌词');
      expect(handler.mediaItem.value!.title, '歌名');
      await controller.setBluetoothLyricsEnabled(false);
      await controller.setBluetoothLyricsTitleSyncEnabled(true);
      expect(handler.mediaItem.value!.title, '歌名');
    },
  );

  test('Android 状态栏歌词独立于车载蓝牙开关同步 MediaSession 当前句', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final handler = MusicAudioHandler(player: _IdlePlayer());
    final controller = PlayerController(MusicApi(ApiClient()), handler);
    await controller.settingsRestored;
    addTearDown(controller.dispose);
    await handler.setSongQueue(
      queueSongs: [_song],
      queueIndex: 0,
      currentSong: _song,
    );
    controller.currentSong = _song;
    controller.lyrics = const [
      LyricLine(time: Duration.zero, text: '状态栏第一句'),
      LyricLine(time: Duration(seconds: 3), text: '状态栏第二句'),
    ];

    await controller.setStatusBarLyricsEnabled(true);
    expect(controller.statusBarLyricsEnabled, isTrue);
    expect(controller.bluetoothLyricsEnabled, isFalse);
    expect(handler.mediaItem.value!.title, '状态栏第一句');
    expect(handler.mediaItem.value!.extras!['kaStatusBarLyrics'], '1');
    expect(handler.mediaItem.value!.extras!['currentLyric'], '状态栏第一句');

    await controller.setStatusBarLyricsEnabled(false);
    expect(handler.mediaItem.value!.title, '歌名');
    expect(handler.mediaItem.value!.extras!['kaStatusBarLyrics'], '0');
    expect(handler.mediaItem.value!.extras!['currentLyric'], isNull);
  });
}
