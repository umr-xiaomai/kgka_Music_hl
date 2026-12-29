import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/core/playback_queue.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

const a = Song(id: '1', hash: 'HA', title: 'A', artist: '甲');
const b = Song(id: '2', hash: 'HB', title: 'B', artist: '乙');
const c = Song(id: '3', hash: 'HC', title: 'C', artist: '丙');
const songs = [a, b, c];
const saved = Duration(seconds: 35);

Future<void> _saveB() async {
  // 上次退出时 B 已是导航历史的当前步骤。这次启动的首次播放仍须记账。
  final order = PlaybackQueue()..reset(songs);
  order.select(order.normal(b));
  expect(order.confirm(b), isTrue);
  final store = PlaybackStateStore();
  await store.writeQueue(
    mode: PlaybackMode.playlistLoop,
    song: b,
    queue: songs,
    origin: null,
    navigation: order.snapshot(),
  );
  await store.writePosition('{"hash":"HB","ms":35000}');
}

class _Session {
  _Session(this.tester, this.rig);

  final WidgetTester tester;
  final PlaybackRig rig;
  final initialRevision = PlaybackHistoryService.revision.value;
  PlayerController get player => rig.player;
  ControllableAudioPlayer get audio => rig.audio;
  Future<void> run(Future<void> op) => advancePlayback(tester, op);

  Future<void> restore() async {
    expect(await player.restoreQueueState(), isTrue);
    expect(player.queue.map((s) => s.hash), ['HA', 'HB', 'HC']);
    expect(player.currentSong?.hash, 'HB');
    expect(player.currentIndex, 1);
    expect(player.position, saved);
    expect(audio.loadAttempts, isEmpty);
    expect(rig.handler.loadedSong, isNull);
    expect(rig.handler.publishedSong, isNull);
    await records([]);
  }

  Future<void> prepare({bool autoPlay = false, bool fail = false}) async {
    audio.failNextSetUrl = fail;
    await run(
      player.prepareRestoredSong(
        expectedSong: player.currentSong!,
        autoPlay: autoPlay,
      ),
    );
    if (fail) {
      expect(player.currentSong?.hash, 'HB');
      expect(player.currentIndex, 1);
      expect(player.position, saved);
      expect(audio.loadAttempts.single, endsWith('/HB.flac'));
      expect(audio.loadedUrl, isNull);
      expect(rig.handler.loadedSong, isNull);
      expect(rig.handler.publishedSong, isNull);
      expect(audio.playing, isFalse);
      expect(audio.playCallCount, 0);
      expect(player.pendingSongs, isEmpty);
      await records([]);
    } else if (!autoPlay) {
      await checkB([], plays: 0, playing: false);
    }
  }

  Future<void> records(List<Song> plays) async {
    // 通过页面使用的读取入口等两条独立的写入队列排空。
    final history = await player.getPlaybackHistory();
    final stats = await player.getPlaybackStats();
    final ids = plays.reversed.map((song) => song.hash).toSet();
    Map<String, int> counts(String Function(Song) key) {
      final result = <String, int>{};
      for (final song in plays) {
        result.update(key(song), (n) => n + 1, ifAbsent: () => 1);
      }
      return result;
    }

    expect(
      {
        '历史': history.map((s) => s.hash).toList(),
        '总次数': stats.totalPlays,
        '歌曲': stats.songPlayCount,
        '歌手': stats.artistPlayCount,
        '历史写入': PlaybackHistoryService.revision.value - initialRevision,
      },
      {
        '历史': ids.toList(),
        '总次数': plays.length,
        '歌曲': counts(PlaybackStatsService.songKeyFor),
        '歌手': () {
          final result = <String, int>{};
          for (final song in plays) {
            for (final key in PlaybackStatsService.artistKeysFor(song)) {
              result.update(key, (n) => n + 1, ifAbsent: () => 1);
            }
          }
          return result;
        }(),
        '历史写入': plays.length,
      },
    );
    expect(stats.firstPlayDate, plays.isEmpty ? isNull : isNotNull);
  }

  Future<void> checkB(
    List<Song> history, {
    int plays = 1,
    int loads = 1,
    String quality = 'flac',
    Duration position = saved,
    bool playing = true,
    int index = 1,
    List<Song> pending = const [],
  }) async {
    final media = rig.handler;
    expect(player.currentSong?.hash, 'HB');
    expect(player.currentIndex, index);
    expect(player.queue[index].hash, 'HB');
    expect(player.errorMessage, isNull);
    expect(media.loadedSong, same(player.currentSong));
    expect(audio.loadedUrl, 'https://audio.invalid/HB.$quality');
    expect(media.publishedSong, same(player.currentSong));
    expect(media.mediaItem.value?.id, 'HB');
    expect(media.queue.value[index].id, 'HB');
    expect(media.playbackState.value.queueIndex, index);
    expect(player.position, position);
    expect(audio.position, position);
    expect(audio.playing, playing);
    expect(player.isPlaying, playing);
    expect(audio.loadAttempts, hasLength(loads));
    expect(audio.playCallCount, plays);
    expect(player.pendingSongs.map((s) => s.hash), pending.map((s) => s.hash));
    await records(history);
  }

  Future<void> tapB() => run(player.playSong(b, queue: songs));
  Future<void> changeQuality() =>
      run(player.setAudioQuality(AudioQuality.high, reloadCurrent: true));
}

void _test(
  String name,
  Future<void> Function(_Session) body, {
  bool restore = false,
}) {
  testWidgets('P5-A $name', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      paths,
      (call) async => throw MissingPluginException(call.method),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    if (restore) await _saveB();

    final client = ApiClient(
      client: MockClient((request) async {
        final query = request.url.queryParameters;
        final hash = query['hash'];
        switch (request.url.path) {
          case '/song/url':
            return jsonResponse({
              'url': ['https://audio.invalid/$hash.${query['quality']}'],
            });
          case '/search/lyric':
            return jsonResponse({'id': hash, 'accesskey': 'test'});
          case '/lyric':
            return jsonResponse({
              'decodedContent': '[00:00.00]开头\n[00:30.00]第二句',
            });
          default:
            return jsonResponse({});
        }
      }),
    );
    final rig = PlaybackRig(MusicApi(client));
    rig.player.cacheService = CacheService(store: NoDiskStore());
    final session = _Session(tester, rig);
    try {
      await rig.player.settingsRestored;
      if (restore) await session.restore();
      await body(session);
    } finally {
      await rig.dispose();
      client.close();
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

void main() {
  for (final system in [false, true]) {
    _test(system ? 'B 预载后按系统播放' : 'A 预载后按应用播放', (s) async {
      await s.prepare();
      final start = system ? s.rig.handler.play() : s.player.togglePlay();
      await s.tester.pump();
      await s.checkB([]);
      await s.run(start);
      await s.checkB([b]);
    }, restore: true);
  }

  _test('C 普通点播', (s) async {
    await s.tapB();
    await s.checkB([b], position: Duration.zero);
  });

  _test('D 自动恢复起播', (s) async {
    await s.prepare(autoPlay: true);
    await s.checkB([b]);
  }, restore: true);

  _test('E 仅恢复预载，等待后仍未播放', (s) async {
    await s.prepare();
    await s.tester.pump(const Duration(seconds: 1));
    await s.checkB([], plays: 0, playing: false);
  }, restore: true);

  _test('F 首次起播后暂停，系统继续只记一次', (s) async {
    await s.prepare();
    await s.run(s.player.togglePlay());
    await s.player.pause();
    await s.run(s.rig.handler.play());
    await s.checkB([b], plays: 2);
  }, restore: true);

  _test('G 稳定前暂停，随后主动播放', (s) async {
    await s.prepare();
    final start = s.rig.handler.play();
    await s.tester.pump();
    expect(s.audio.playing, isTrue);
    await s.player.pause();
    await s.run(start);
    await s.checkB([], playing: false);
    await s.run(s.player.play());
    await s.checkB([b], plays: 2);
  }, restore: true);

  _test('H 预载失败后按播放重新加载', (s) async {
    await s.prepare(fail: true);
    await s.run(s.player.togglePlay());
    await s.checkB([b], loads: 2);
  }, restore: true);

  _test('I 预载失败后换音质，系统首次播放', (s) async {
    await s.prepare(fail: true);
    await s.changeQuality();
    expect(s.player.activeLyricIndex, 1);
    await s.checkB([], loads: 2, plays: 0, playing: false, quality: '320');
    await s.run(s.rig.handler.play());
    await s.checkB([b], loads: 2, quality: '320');
  }, restore: true);

  _test('已播切换音质，保留播放次数和首次日期', (s) async {
    await s.tapB();
    final first = (await s.player.getPlaybackStats()).firstPlayDate;
    s.audio.emitPosition(saved);
    await s.changeQuality();
    // 播放中的切档按 smoothPosition 定位，含 Stopwatch 的实际流逝时间。
    final target = s.audio.lastSeekTarget!;
    expect(target.inSeconds, saved.inSeconds);
    await s.checkB([b], loads: 2, plays: 2, quality: '320', position: target);
    expect((await s.player.getPlaybackStats()).firstPlayDate, first);
  });

  _test('当前项重新点播及换来源点同一对象，分别记一次', (s) async {
    await s.tapB();
    await s.run(s.player.playQueueAt(1));
    await s.checkB([b, b], loads: 2, plays: 2, position: Duration.zero);
    await s.run(s.player.playSong(b, queue: const [c, b]));
    await s.checkB([b, b, b], loads: 3, plays: 3, position: Duration.zero);
  });

  _test('自然下一首与历史回退均计次，历史去重置顶', (s) async {
    await s.run(s.player.playSong(a, queue: songs));
    s.audio.emitCompleted();
    await s.tester.pump();
    await s.tester.pump(const Duration(milliseconds: 100));
    await s.checkB([a, b], loads: 2, plays: 2, position: Duration.zero);
    await s.run(s.player.previous());
    await s.records([a, b, a]);
  });

  _test('单曲循环回到开头，沿用当前播放', (s) async {
    await s.tapB();
    s.player.playbackMode = PlaybackMode.singleLoop;
    s.audio.emitPosition(saved);
    s.audio.emitCompleted();
    await s.tester.pump();
    await s.tester.pump(const Duration(milliseconds: 100));
    expect(s.audio.lastSeekTarget, Duration.zero);
    await s.checkB([b], plays: 2, position: Duration.zero);
  });

  _test('来源补全和清空保留当前曲，继续不重复', (s) async {
    await s.tapB();
    await s.player.pause();
    expect(
      await s.player.replaceQueueIfMatches(
        expectedQueue: songs,
        newQueue: const [c, a, b],
      ),
      isTrue,
    );
    await s.player.clearUpcoming();
    await s.run(s.player.togglePlay());
    await s.checkB([b], plays: 2, index: 0, position: Duration.zero);
  });

  _test('待播 B 起播前取消，继续时才记账并消费', (s) async {
    await s.run(s.player.playSong(a, queue: const [a, c]));
    await s.player.addToQueue(b);
    final next = s.player.next();
    await s.tester.pump();
    await s.rig.handler.pause();
    await s.run(next);
    await s.checkB(
      [a],
      plays: 2,
      loads: 2,
      position: Duration.zero,
      playing: false,
      pending: [b],
    );
    await s.run(s.player.play());
    await s.checkB([a, b], plays: 3, loads: 2, position: Duration.zero);
  });

  _test('服务端队列首次预载后手动播放', (s) async {
    s.player.restoreFromServerQueue(const [b, c]);
    await s.run(s.player.prepareRestoredSong(expectedSong: b));
    await s.checkB(
      [],
      plays: 0,
      playing: false,
      position: Duration.zero,
      index: 0,
    );
    await s.run(s.player.togglePlay());
    await s.checkB([b], position: Duration.zero, index: 0);
  });

  _test('系统播放接管应用起播后，旧稳定窗口不能提前记账', (s) async {
    await s.prepare();
    final app = s.player.togglePlay();
    await s.tester.pump();
    await s.tester.pump(const Duration(milliseconds: 25));
    final system = s.rig.handler.play();
    await s.tester.pump();
    await s.tester.pump(const Duration(milliseconds: 30));
    await app;
    await s.checkB([], plays: 2);
    await s.rig.handler.pause();
    await s.run(system);
    await s.checkB([], plays: 2, playing: false);
  }, restore: true);
}
