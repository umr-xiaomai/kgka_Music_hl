import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';

/// 模拟 just_audio_windows 卡死的播放器：
/// `setUrl` 永不返回（原生 MediaPlayer 停在 Opening），`stop` 可用。
class _WedgedPlayer extends Fake implements AudioPlayer {
  final playbackEvents = StreamController<PlaybackEvent>.broadcast(sync: true);

  bool _playing = false;
  bool stopped = false;
  int urlAttempts = 0;
  int pauseCalls = 0;
  AudioSource? lastSource;

  /// 为 true 时 [setUrl] 永久挂起。
  bool wedge = true;

  @override
  Stream<PlaybackEvent> get playbackEventStream => playbackEvents.stream;

  @override
  bool get playing => _playing;

  @override
  ProcessingState get processingState => ProcessingState.loading;

  @override
  Duration get position => Duration.zero;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  double get speed => 1.0;

  @override
  double get volume => 1.0;

  @override
  Future<void> setVolume(double value) async {}

  @override
  Future<void> pause() async {
    pauseCalls++;
    _playing = false;
  }

  @override
  Future<void> stop() async {
    stopped = true;
    _playing = false;
    wedge = false;
  }

  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    urlAttempts++;
    if (wedge) {
      // 真实表现：原生层不再派发状态变化，Future 永远悬着。
      await Completer<void>().future;
    }
    _playing = true;
    return const Duration(minutes: 3);
  }

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async {
    lastSource = source;
    urlAttempts++;
    if (wedge) {
      await Completer<void>().future;
    }
    _playing = true;
    return const Duration(minutes: 3);
  }
}

const _song = Song(
  id: 'a',
  title: 'A',
  artist: 'Artist',
  hash: 'HASH_A',
  source: SongSource.netease,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _WedgedPlayer player;
  late MusicAudioHandler handler;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    player = _WedgedPlayer();
    handler = MusicAudioHandler(
      player: player,
      sourceLoadTimeout: const Duration(milliseconds: 80),
    );
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await Future<void>.delayed(Duration.zero);
  });

  Future<void> load(String url) {
    player.wedge = false;
    return handler.loadSong(
      song: _song,
      url: url,
      queueSongs: const [_song],
      queueIndex: 0,
    );
  }

  test('macOS 在线和本地渐进音源均以精确时间定位，保留地址参数', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const remote = 'https://example.com/music?id=7&format=flac';
    const local = '/tmp/测试 歌曲.flac';
    for (final address in [remote, local]) {
      await load(address);
      expect(player.lastSource, isA<ProgressiveAudioSource>());
      final source = player.lastSource! as ProgressiveAudioSource;
      expect(
        source.uri,
        address == remote ? Uri.parse(remote) : Uri.file(local),
      );
      expect(
        source.options?.darwinAssetOptions?.preferPreciseDurationAndTiming,
        isTrue,
      );
    }
  });

  test('macOS 保留 HLS 和 DASH 的音源类型', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await load('https://example.com/a.m3u8?id=7');
    expect(player.lastSource, isA<HlsAudioSource>());
    await load('https://example.com/a.mpd');
    expect(player.lastSource, isA<DashAudioSource>());
  });

  test('Android 无损播放继续使用原网络和文件入口', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await load('https://example.com/a.flac');
    expect(player.urlAttempts, 1);
    expect(player.lastSource, isNull);
    await load('/tmp/song.flac');
    expect((player.lastSource! as ProgressiveAudioSource).options, isNull);
  });

  test('Android 媒体库 URI 保留 content 协议', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const uri = 'content://media/external/audio/media/42';
    await load(uri);
    expect((player.lastSource! as ProgressiveAudioSource).uri, Uri.parse(uri));
  });

  test('音源加载卡死时抛出可识别的超时异常，而不是永久挂起', () async {
    await expectLater(
      handler.loadSong(
        song: _song,
        url: 'https://example.com/a.mp3',
        queueSongs: const [_song],
        queueIndex: 0,
      ),
      throwsA(isA<SourceSwapTimeoutException>()),
    );
    // 切换失败时不得谎报「已加载歌曲」
    expect(handler.loadedSong, isNull);
  });

  test('重置原生播放器后，下一次音源加载能正常完成', () async {
    await expectLater(
      handler.loadSong(
        song: _song,
        url: 'https://example.com/a.mp3',
        queueSongs: const [_song],
        queueIndex: 0,
      ),
      throwsA(isA<SourceSwapTimeoutException>()),
    );

    expect(await handler.resetAudioPlatform(), isTrue);
    expect(player.stopped, isTrue);

    // 重建后的播放器不再卡死
    await handler.loadSong(
      song: _song,
      url: 'https://example.com/a.mp3',
      queueSongs: const [_song],
      queueIndex: 0,
    );
    expect(handler.loadedSong, same(_song));
  });

  test('播放中替换音源前先暂停一次', () async {
    player.wedge = false;
    player._playing = true;

    await handler.loadSong(
      song: _song,
      url: 'https://example.com/a.mp3',
      queueSongs: const [_song],
      queueIndex: 0,
    );

    expect(player.pauseCalls, 1);
    expect(player.urlAttempts, 1);
  });

  test('本已暂停时不额外调用 pause', () async {
    player.wedge = false;
    player._playing = false;

    await handler.loadSong(
      song: _song,
      url: 'https://example.com/a.mp3',
      queueSongs: const [_song],
      queueIndex: 0,
    );

    expect(player.pauseCalls, 0);
  });
}
