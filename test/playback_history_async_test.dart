import 'dart:async';
import 'dart:convert';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';
import 'package:kgka_music_hl/ui/pages/playback_history_page.dart';
import 'package:kgka_music_hl/ui/pages/playback_stats_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

const a = Song(id: '1', hash: 'HA', title: 'A', artist: '甲');
const b = Song(id: '2', hash: 'HB', title: 'B', artist: '乙');
const c = Song(id: '3', hash: 'HC', title: 'C', artist: '丙');
const songs = [a, b, c];
const saved = Duration(seconds: 35);
const _history = 'flutter.playback_history';
const _stats = 'flutter.playback_stats';

// 只阻塞平台回执。两个服务仍执行原来的读改写、缓存、回滚和清空逻辑。
class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.withData({});
  final gates = <String, Completer<bool>>{};
  final attempts = <String>[];
  final committed = <String>[];
  int writes(String key) => committed.where((k) => k == key).length;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    attempts.add(key);
    final gate = gates.remove(key);
    if (gate != null && !await gate.future) return false;
    final ok = await super.setValue(type, key, value);
    if (ok) committed.add(key);
    return ok;
  }

  Future<List<String>> history() async {
    final raw = (await getAll())[_history] as String?;
    return (jsonDecode(raw ?? '[]') as List)
        .map((row) => row['hash'] as String)
        .toList();
  }

  Future<PlaybackStats> stats() async {
    final raw = (await getAll())[_stats] as String?;
    return PlaybackStats.fromJson(jsonDecode(raw ?? '{}'));
  }
}

class _Case {
  _Case(this.t, this.store);
  final WidgetTester t;
  final _Store store;
  final requests = <Uri>[];
  Completer<void>? nextLink;
  bool rejectLink = false;
  late final client = ApiClient(
    client: MockClient((request) async {
      final url = request.url;
      requests.add(url);
      final hash = url.queryParameters['hash'];
      switch (url.path) {
        case '/song/url':
          final gate = nextLink;
          nextLink = null;
          if (gate != null) await gate.future;
          if (rejectLink) return jsonResponse({'url': []});
          return jsonResponse({
            'url': [
              'https://audio.invalid/$hash.${url.queryParameters['quality']}',
            ],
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
  late final api = MusicApi(client);
  late final rig = PlaybackRig(api);
  bool closed = false;
  PlayerController get p => rig.player;
  MusicAudioHandler get media => rig.handler;
  ControllableAudioPlayer get audio => rig.audio;
  int get links => requests.where((url) => url.path == '/song/url').length;
  Future<void> ms(int n) => t.pump(Duration(milliseconds: n));
  Future<void> run(Future<void> op) => advancePlayback(t, op);
  Future<void> quality([AudioQuality q = AudioQuality.high]) =>
      p.setAudioQuality(q, reloadCurrent: true);
  void focus(bool lost) => rig.session.interruptions.add(
    AudioInterruptionEvent(lost, AudioInterruptionType.pause),
  );

  Future<void> close() async {
    if (closed) return;
    closed = true;
    await rig.dispose();
  }

  void track(
    Song song,
    int index, {
    bool playing = true,
    String q = 'flac',
    List<Song> pending = const [],
  }) {
    final id = song.hash.isEmpty ? song.id : song.hash;
    expect(p.currentSong?.id, song.id);
    expect(p.currentIndex, index);
    expect(p.queue[index].hash, song.hash);
    expect(media.loadedSong, same(p.currentSong));
    expect(audio.loadedUrl, endsWith('/${song.hash}.$q'));
    expect(media.publishedSong, same(p.currentSong));
    expect(media.mediaItem.value?.id, id);
    expect(media.queue.value[index].id, id);
    expect(media.playbackState.value.queueIndex, index);
    expect(p.pendingSongs, pending);
    expect(audio.playing, playing);
    expect(p.isPlaying, playing);
  }

  Future<void> records(List<Song> played) async {
    final recent = await p.getPlaybackHistory();
    final stats = await p.getPlaybackStats();
    final ids = played.reversed
        .map((s) => s.hash)
        .where((h) => h.isNotEmpty)
        .toSet()
        .toList();
    expect(recent.map((s) => s.hash), ids);
    expect(await store.history(), ids);
    expect(
      store.writes(_history),
      played.where((s) => s.hash.isNotEmpty).length,
    );
    expect(stats.totalPlays, played.length);
    expect(stats.firstPlayDate, played.isEmpty ? isNull : isNotNull);
    Map<String, int> counts(String Function(Song) key) {
      final result = <String, int>{};
      for (final song in played) {
        result.update(key(song), (v) => v + 1, ifAbsent: () => 1);
      }
      return result;
    }

    final expectedArtists = <String, int>{};
    for (final song in played) {
      for (final key in PlaybackStatsService.artistKeysFor(song)) {
        expectedArtists.update(key, (v) => v + 1, ifAbsent: () => 1);
      }
    }
    expect(stats.artistPlayCount, expectedArtists);
    expect(stats.songPlayCount, counts(PlaybackStatsService.songKeyFor));
    expect((await store.stats()).toJson(), stats.toJson());
  }

  Future<void> selectPendingB() async {
    await run(p.playSong(a, queue: const [a, c]));
    await p.addToQueue(b);
    final next = p.next();
    await t.pump();
    await media.pause();
    await run(next);
    track(b, 1, playing: false, pending: [b]);
    await records([a]);
  }
}

void _test(
  String name,
  Future<void> Function(_Case) body, {
  bool restore = true,
  bool preload = true,
  TargetPlatform platform = TargetPlatform.android,
}) {
  testWidgets('P5-B $name', (t) async {
    SharedPreferences.setMockInitialValues({});
    final store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      paths,
      (call) async => throw MissingPluginException(call.method),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    if (restore) {
      // 无 navigation 的旧快照会在恢复时确认游标，尚不代表已经播放。
      final state = PlaybackStateStore();
      await state.writeQueue(
        mode: PlaybackMode.playlistLoop,
        song: b,
        queue: songs,
        origin: null,
      );
      await state.writePosition('{"hash":"HB","ms":35000}');
    }
    final s = _Case(t, store);
    try {
      s.p.cacheService = CacheService(store: NoDiskStore());
      await s.p.settingsRestored;
      if (restore) {
        expect(await s.p.restoreQueueState(), isTrue);
        expect(s.p.currentIndex, 1);
        expect(s.p.position, saved);
        expect(s.media.loadedSong, isNull);
        expect(s.requests, isEmpty);
        await s.records([]);
        if (preload) {
          await s.run(s.p.prepareRestoredSong(expectedSong: s.p.currentSong));
          s.track(b, 1, playing: false);
          expect(s.audio.position, saved);
          expect(s.audio.playCallCount, 0);
          await s.records([]);
        }
      }
      await body(s);
    } finally {
      await s.close();
      s.client.close();
      await s.ms(3100);
    }
  }, variant: TargetPlatformVariant.only(platform));
}

void main() {
  for (final system in [false, true]) {
    final entry = system ? '系统' : '应用';
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      final window = platform == TargetPlatform.iOS ? 500 : 50;
      _test('$entry 稳定 $window ms 后立即暂停、继续', (s) async {
        final start = system ? s.media.play() : s.p.togglePlay();
        await s.t.pump();
        await s.ms(window - 1);
        s.track(b, 1);
        await s.records([]);
        await s.ms(1);
        await start;
        await s.p.pause();
        await s.records([b]);
        await s.run(system ? s.media.play() : s.p.play());
        s.track(b, 1);
        expect(s.audio.position, saved);
        expect(s.p.position, saved);
        expect(
          (s.links, s.audio.loadAttempts.length, s.audio.playCallCount),
          (1, 1, 2),
        );
        await s.records([b]);
      }, platform: platform);

      _test('$entry 在 $window ms 前回落，只有重试稳定才计数', (s) async {
        final start = system ? s.media.play() : s.p.play();
        await s.t.pump();
        expect(s.audio.playing, isTrue);
        await s.ms(window - 1);
        await s.audio.pause();
        await s.ms(201);
        expect(s.audio.playCallCount, 2);
        await s.records([]);
        await s.ms(window);
        await start;
        s.track(b, 1);
        await s.records([b]);
      }, platform: platform);
    }

    _test('$entry 连续两次播放命令', (s) async {
      final first = system ? s.media.play() : s.p.play();
      final second = system ? s.media.play() : s.p.play();
      await s.run(Future.wait([first, second]).then((_) {}));
      s.track(b, 1);
      expect((s.links, s.audio.loadAttempts.length), (1, 1));
      await s.records([b]);
    });

    _test('$entry 暂停发生在失败后的重试间隔', (s) async {
      s.audio.failFirstPlayAttempt = true;
      final start = system ? s.media.play() : s.p.play();
      await s.t.pump();
      expect(s.audio.playCallCount, 1);
      await s.p.pause();
      await s.run(start);
      s.track(b, 1, playing: false);
      expect(s.audio.playCallCount, 1);
      await s.records([]);
    });

    _test('$entry 起播前销毁，旧结果不得入账', (s) async {
      final start = system ? s.media.play() : s.p.play();
      await s.t.pump();
      await s.close();
      await s.run(start);
      expect(await s.store.history(), isEmpty);
      expect((await s.store.stats()).totalPlays, 0);
    });
  }

  _test('系统播放尚在等待闸门时就收到系统暂停', (s) async {
    final start = s.media.play();
    await s.media.pause();
    await s.run(start);
    s.track(b, 1, playing: false);
    expect(s.audio.playCallCount, 0);
    await s.records([]);
  });

  _test('系统预载失败后重新加载再播', (s) async {
    s.audio.failNextSetUrl = true;
    await s.run(s.p.prepareRestoredSong());
    expect(s.media.loadedSong, isNull);
    await s.records([]);
    await s.run(s.media.play());
    s.track(b, 1);
    expect(s.audio.position, saved);
    expect((s.audio.loadAttempts.length, s.audio.playCallCount), (2, 1));
    await s.records([b]);
  }, preload: false);

  _test('三次失败后仍为零，再按播放才成功', (s) async {
    s.audio.failFirstPlayAttempt = true;
    final failed = expectLater(s.media.play(), throwsStateError);
    await s.t.pump();
    for (var i = 0; i < 2; i++) {
      s.audio.failFirstPlayAttempt = true;
      await s.ms(200);
    }
    await failed;
    s.track(b, 1, playing: false);
    expect(s.audio.playCallCount, 3);
    await s.records([]);
    await s.run(s.p.play());
    await s.records([b]);
  });

  for (final action in ['断连', '焦点归还', '中断后主动暂停']) {
    _test('稳定前$action', (s) async {
      final start = s.media.play();
      await s.t.pump();
      await s.ms(25);
      if (action == '断连') {
        s.rig.session.noisy.add(null);
      } else {
        s.focus(true);
      }
      await s.run(start);
      s.track(b, 1, playing: false);
      await s.records([]);
      if (action == '中断后主动暂停') await s.p.pause();
      if (action == '断连') {
        await s.run(s.media.play());
      } else {
        s.focus(false);
      }
      await s.ms(600);
      final resume = action == '焦点归还';
      s.track(b, 1, playing: resume);
      expect(s.audio.playCallCount, resume ? 2 : 1);
      await s.records(resume ? [b] : []);
      if (!resume) await s.run(s.p.play());
      await s.records([b]);
    });
  }

  _test('应用和系统在同一窗口播放、暂停、播放', (s) async {
    final old = s.media.play();
    await s.t.pump();
    await s.ms(25);
    await s.p.togglePlay();
    final app = s.p.togglePlay();
    await s.t.pump();
    await s.ms(30);
    await old;
    await s.records([]);
    await s.run(app);
    s.track(b, 1);
    await s.records([b]);
  });

  _test('待播同一对象被重新点选，旧系统起播不能提前消费', (s) async {
    await s.selectPendingB();
    final first = s.media.play();
    await s.t.pump();
    await s.ms(25);
    final gate = s.audio.nextLoad = Completer<void>();
    final second = s.p.playQueueAt(1);
    await s.t.pump();
    expect(s.audio.loadAttempts, hasLength(3));
    await s.ms(30);
    await first;
    expect(s.p.pendingSongs, [b]);
    await s.records([a]);
    gate.complete();
    await s.run(second);
    s.track(b, 1);
    await s.records([a, b]);
  }, restore: false);

  _test('旧系统起播不能借用新装入的 C 的播放态', (s) async {
    final old = s.media.play();
    await s.t.pump();
    await s.ms(25);
    final current = s.p.playQueueAt(2);
    await s.t.pump();
    await s.ms(30);
    await old;
    s.track(c, 2);
    await s.records([]);
    await s.run(current);
    await s.records([c]);
  });

  _test('首次点 B 的窗口内手动切档被拒，仍在播放的原源须记账', (s) async {
    final play = s.p.playSong(b, queue: songs);
    await s.t.pump();
    expect(s.audio.playing, isTrue);
    s.rejectLink = true;
    await s.run(s.quality());
    expect(s.p.errorMessage, isNotNull);
    await s.run(play);
    s.track(b, 1);
    expect(s.audio.loadAttempts, hasLength(1));
    await s.records([b]);
  }, restore: false);

  for (final phase in ['取链', '装入', '定位']) {
    _test('预载$phase时选 C，迟到 B 不记账', (s) async {
      final gate = Completer<void>();
      switch (phase) {
        case '取链':
          s.nextLink = gate;
        case '装入':
          s.audio.nextLoad = gate;
        case '定位':
          s.audio.nextSeek = gate;
      }
      final old = s.p.prepareRestoredSong();
      await s.t.pump();
      expect(s.links, 1);
      expect(s.audio.loadAttempts.length, phase == '取链' ? 0 : 1);
      expect(s.audio.seekCount, phase == '定位' ? 1 : 0);
      final current = s.p.playQueueAt(2);
      await s.t.pump();
      expect(s.p.currentSong?.hash, 'HC');
      if (phase == '取链') {
        await s.run(current);
        await s.records([c]);
      } else {
        await s.records([]);
      }
      gate.complete();
      await s.run(old);
      await s.run(current);
      s.track(c, 2);
      expect(s.audio.playCallCount, 1);
      await s.records([c]);
    }, preload: false);
  }

  _test('B → C → 同一 B，第一轮起播和 C 的取链均迟到', (s) async {
    final old = s.media.play();
    await s.t.pump();
    await s.ms(20);
    final selected = s.p.currentSong!;
    final link = s.nextLink = Completer<void>();
    final middle = s.p.playQueueAt(2);
    await s.t.pump();
    expect(s.nextLink, isNull);
    final last = s.p.playSong(selected, queue: s.p.queue);
    await s.t.pump();
    await s.ms(35);
    await old;
    expect(s.p.currentSong, same(selected));
    await s.records([]);
    await s.run(last);
    link.complete();
    await s.run(middle);
    s.track(b, 1);
    expect(s.audio.loadAttempts, hasLength(2));
    expect(s.audio.playCallCount, 2);
    await s.records([b]);
  });

  _test('系统重试前已选 C，旧 B 不得复播', (s) async {
    s.audio.failFirstPlayAttempt = true;
    final start = s.media.play();
    await s.t.pump();
    final gate = s.nextLink = Completer<void>();
    final next = s.p.playQueueAt(2);
    await s.t.pump();
    await s.run(start);
    expect(s.p.currentSong?.hash, 'HC');
    expect(s.media.loadedSong?.hash, 'HB');
    expect(s.media.mediaItem.value?.id, 'HB');
    expect(s.audio.playing, isFalse);
    expect(s.audio.playCallCount, 1);
    gate.complete();
    await s.run(next);
    s.track(c, 2);
    await s.records([c]);
  });

  _test('已装入新档，定位未完成前旧系统会话无权记账', (s) async {
    final first = s.media.play();
    await s.t.pump();
    await s.ms(20);
    final seek = s.audio.nextSeek = Completer<void>();
    final reload = s.quality();
    await s.t.pump();
    expect(s.audio.nextSeek, isNull);
    expect(s.audio.loadedUrl, endsWith('HB.320'));
    await s.ms(40);
    await first;
    await s.records([]);
    seek.complete();
    await s.run(reload);
    s.track(b, 1, q: '320');
    await s.records([b]);
  });

  for (final system in [false, true]) {
    _test('暂停换档中首次按${system ? '系统' : '应用'}播放，新源须独立稳定', (s) async {
      final gate = s.audio.nextLoad = Completer<void>();
      final reload = s.quality();
      await s.t.pump();
      expect(s.audio.nextLoad, isNull);
      final start = system ? s.media.play() : s.p.play();
      await s.t.pump();
      await s.ms(25);
      gate.complete();
      await s.t.pump();
      await s.ms(49);
      await s.records([]);
      await s.ms(1);
      await s.records([b]);
      await s.run(reload);
      await s.run(start);
      s.track(b, 1, q: '320');
      expect(s.audio.position, saved);
      expect(s.audio.loadAttempts, hasLength(2));
      expect(s.audio.playCallCount, 1);
      await s.records([b]);
    });
  }

  _test('两次切档、早期取链迟到，暂停时重载后仍不重记', (s) async {
    final start = s.p.play();
    await s.t.pump();
    final gate = s.nextLink = Completer<void>();
    final high = s.quality();
    await s.t.pump();
    expect(s.nextLink, isNull);
    await s.run(s.quality(AudioQuality.standard));
    await start;
    gate.complete();
    await s.run(high);
    s.track(b, 1, q: '128');
    expect(s.audio.loadAttempts, hasLength(2));
    expect(s.audio.playCallCount, 2);
    await s.records([b]);
    await s.p.pause();
    await s.run(s.quality());
    s.track(b, 1, playing: false, q: '320');
    expect(s.audio.playCallCount, 2);
    await s.run(s.media.play());
    await s.records([b]);
  });

  _test('网络预载超时，重建一次，旧引擎迟到失败', (s) async {
    final old = s.audio.nextLoad = Completer<void>();
    final prepare = s.p.prepareRestoredSong();
    await s.t.pump();
    await s.t.pump(MusicAudioHandler.defaultNetworkSourceLoadTimeout);
    await s.run(prepare);
    s.track(b, 1, playing: false);
    expect(s.audio.stopCallCount, 1);
    expect(s.audio.loadAttempts, hasLength(2));
    expect(s.links, 1);
    await s.records([]);
    await s.run(s.media.play());
    old.completeError(StateError('旧引擎已停止'));
    await s.t.pump();
    s.track(b, 1);
    expect(s.audio.position, saved);
    await s.records([b]);
  }, preload: false);

  _test('补全替换对象、编辑、清空保留当前曲，导航确认不记账', (s) async {
    final original = s.p.currentSong;
    expect(
      await s.p.replaceQueueIfMatches(
        expectedQueue: s.p.queue,
        newQueue: const [c, a, b],
      ),
      isTrue,
    );
    expect(s.p.queue.last, isNot(same(original)));
    expect(s.p.currentSong, same(original));
    s.track(b, 2, playing: false);
    await s.p.addToQueue(a);
    await s.p.removeQueueAt(0);
    s.track(b, 1, playing: false, pending: [a]);
    await s.p.clearUpcoming();
    s.track(b, 0, playing: false);
    await s.records([]);
    await s.run(s.p.play());
    await s.p.clearUpcoming();
    await s.p.pause();
    await s.run(s.media.play());
    s.track(b, 0);
    expect((s.links, s.audio.loadAttempts.length), (1, 1));
    await s.records([b]);
    await s.ms(600);
    final snapshot = await PlaybackStateStore().readQueue();
    expect(snapshot.navigation['selection'], {'at': 0});
    expect(snapshot.navigation['pending'], isEmpty);
  });

  _test('同曲多位置、换来源与重建对象分别计次，系统保持所点锚点', (s) async {
    await s.run(s.p.playSong(b, queue: const [b, a, b, c]));
    await s.run(s.media.skipToQueueItem(2));
    s.track(b, 2);
    await s.run(s.p.next());
    s.track(c, 3);
    final other = Song.fromCache(b.toCache());
    expect(other, isNot(same(b)));
    await s.run(s.p.playSong(other, queue: [c, other]));
    s.track(b, 1);
    await s.run(s.p.playSong(b, queue: songs));
    s.track(b, 1);
    await s.records([b, b, c, b, b]);
    expect((await s.p.getPlaybackHistory(limit: 1)).single.hash, 'HB');
  }, restore: false);

  _test('系统选择待播失败再试，回退保留同曲待播，前进才消费', (s) async {
    await s.run(s.p.playSong(a, queue: const [a, c]));
    await s.p.addToQueue(b);
    s.audio.failNextSetUrl = true;
    await s.run(s.media.skipToQueueItem(1));
    expect(s.p.currentSong, b);
    expect(s.media.publishedSong, a);
    expect(s.p.pendingSongs, [b]);
    await s.records([a]);
    await s.run(s.media.play());
    s.track(b, 1);
    await s.run(s.p.next());
    s.track(c, 1);
    await s.p.addToQueue(Song.fromCache(b.toCache()));
    await s.run(s.p.previous());
    expect(s.p.pendingSongs.single.matchesPlaybackTrack(b), isTrue);
    expect(s.media.queue.value.map((m) => m.id), ['HA', 'HB', 'HC']);
    await s.run(s.p.previous());
    await s.run(s.p.next());
    s.track(b, 1);
    await s.run(s.p.next());
    s.track(c, 1);
    await s.records([a, b, c, b, a, b, c]);
  }, restore: false);

  _test('列表循环回到 A，随机后回退与前进各开一次', (s) async {
    await s.run(s.p.playSong(c, queue: songs));
    s.audio.emitCompleted();
    await s.t.pump();
    await s.ms(100);
    s.track(a, 0);
    await s.records([c, a]);
    s.p.playbackMode = PlaybackMode.shuffle;
    await s.run(s.p.next());
    final next = s.p.currentSong!;
    expect(next, isNot(a));
    await s.run(s.p.previous());
    s.track(a, 0);
    await s.run(s.p.next());
    s.track(next, songs.indexOf(next));
    await s.records([c, a, next, a, next]);
  }, restore: false);

  _test('前后台、会话同步、定位、歌词跳转和时长结算互不重复', (s) async {
    s.p.listeningTimeNow = s.t.binding.clock.now;
    await s.run(s.media.play());
    expect((await s.p.getPlaybackStats()).totalListenTime, Duration.zero);
    s.p.setAppForeground(false);
    await s.ms(14900);
    expect((await s.p.getPlaybackStats()).totalListenTime.inSeconds, 15);
    s.p.setAppForeground(true);
    s.media.resyncMediaSession();
    await s.p.seek(const Duration(seconds: 5));
    expect(s.p.activeLyricIndex, 0);
    await s.p.seek(s.p.lyricSeekTarget(const Duration(seconds: 31)));
    expect(s.p.activeLyricIndex, 1);
    await s.ms(2000);
    await s.p.pause();
    expect((await s.p.getPlaybackStats()).totalListenTime.inSeconds, 17);
    await s.run(s.p.play());
    await s.ms(2900);
    await s.p.pause();
    expect((await s.p.getPlaybackStats()).totalListenTime.inSeconds, 20);
    s.track(b, 1, playing: false);
    expect(
      (s.links, s.audio.loadAttempts.length, s.audio.playCallCount),
      (1, 1, 2),
    );
    await s.records([b]);
  });

  _test('历史与次数同时未提交，继续和换曲都不阻塞，读等各自的回执', (s) async {
    final h = s.store.gates[_history] = Completer<bool>();
    final n = s.store.gates[_stats] = Completer<bool>();
    final rev = PlaybackHistoryService.revision.value;
    await s.run(s.media.play());
    await s.p.pause();
    await s.run(s.p.play());
    await s.run(s.p.playQueueAt(2));
    s.track(c, 2);
    expect(s.store.gates, isEmpty);
    expect(await s.store.history(), isEmpty);
    expect((await s.store.stats()).totalPlays, 0);
    expect(PlaybackHistoryService.revision.value, rev);
    var readHistory = false;
    var readStats = false;
    final history = PlaybackHistoryService().getHistory().whenComplete(
      () => readHistory = true,
    );
    final stats = PlaybackStatsService().getStats().whenComplete(
      () => readStats = true,
    );
    await s.t.pump();
    expect((readHistory, readStats), (false, false));
    n.complete(true);
    await s.t.pump();
    expect((readHistory, readStats), (false, true));
    expect((await stats).totalPlays, 2);
    h.complete(true);
    expect((await history).map((song) => song.hash), ['HC', 'HB']);
    expect(PlaybackHistoryService.revision.value, rev + 2);
    await s.records([b, c]);
  });

  _test('稳定起播后立即销毁，重建服务仍读到两项持久化结果', (s) async {
    await s.run(s.media.play());
    await s.close();

    final history = await PlaybackHistoryService().getHistory();
    final stats = await PlaybackStatsService().getStats();
    expect(history.map((song) => song.hash), ['HB']);
    expect(stats.totalPlays, 1);
    expect(await s.store.history(), ['HB']);
    expect((await s.store.stats()).totalPlays, 1);
  });

  for (final failed in [_history, _stats]) {
    _test('单边拒绝 $failed，另一边成功，续播不重复提交', (s) async {
      final rev = PlaybackHistoryService.revision.value;
      final write = s.store.gates[failed] = Completer<bool>();
      await s.run(s.p.play());
      expect(s.store.gates, isEmpty);
      write.complete(false);
      await s.t.pump();
      await s.p.pause();
      await s.run(s.media.play());
      final history = failed == _history ? <String>[] : ['HB'];
      final total = failed == _stats ? 0 : 1;
      expect(
        (await PlaybackHistoryService().getHistory()).map((song) => song.hash),
        history,
      );
      expect((await PlaybackStatsService().getStats()).totalPlays, total);
      expect(await s.store.history(), history);
      expect((await s.store.stats()).totalPlays, total);
      expect(PlaybackHistoryService.revision.value, rev + history.length);
      for (final key in [_history, _stats]) {
        expect(s.store.attempts.where((k) => k == key), hasLength(1));
        expect(s.store.writes(key), key == failed ? 0 : 1);
      }
      await s.run(s.p.playQueueAt(2));
      expect(await s.store.history(), ['HC', ...history]);
      expect((await s.store.stats()).totalPlays, total + 1);
    });
  }

  _test('清空排在两条待写之后，续播不回填，下一次有效点播重新累计', (s) async {
    final h = s.store.gates[_history] = Completer<bool>();
    final n = s.store.gates[_stats] = Completer<bool>();
    await s.run(s.p.play());
    final clearH = s.p.clearPlaybackHistory();
    final clearN = s.p.clearPlaybackStats();
    h.complete(true);
    await clearH;
    expect(await s.store.history(), isEmpty);
    n.complete(true);
    await clearN;
    expect((await s.store.stats()).totalPlays, 0);
    await s.p.pause();
    await s.run(s.media.play());
    expect((await s.p.getPlaybackHistory()), isEmpty);
    expect((await s.p.getPlaybackStats()).totalPlays, 0);
    await s.run(s.p.playQueueAt(1));
    expect(await s.store.history(), ['HB']);
    expect(s.store.writes(_history), 2);
    expect((await s.store.stats()).totalPlays, 1);
    expect((await s.store.stats()).firstPlayDate, isNotNull);
  });

  _test('同名异曲和空元数据沿用聚合规则', (s) async {
    const sameTitle = Song(id: '4', hash: 'HD', title: 'B', artist: '乙');
    const unnamed = Song(id: '5', hash: 'HE', title: '', artist: '');
    await s.run(s.p.play());
    final first = (await s.store.stats()).firstPlayDate;
    await s.run(s.p.playSong(sameTitle));
    await s.run(s.p.playSong(unnamed));
    await s.records([b, sameTitle, unnamed]);
    expect((await s.store.stats()).firstPlayDate, first);
  });

  _test('无 hash 时历史服务不写入，统计仍计次', (s) async {
    const noHash = Song(
      id: 'content://test/6',
      hash: '',
      title: '本地',
      artist: '丁',
      source: SongSource.local,
    );
    await s.run(s.p.playSong(noHash));
    expect(s.media.loadedSong, noHash);
    expect(s.media.mediaItem.value?.id, noHash.id);
    await s.records([noHash]);
  }, restore: false);

  _test('499 → 500 → 淘汰最早记录，默认 100、历史页 200', (s) async {
    final service = PlaybackHistoryService();
    for (var i = 0; i < 499; i++) {
      await service.record(
        Song(id: '$i', hash: 'old$i', title: '旧$i', artist: '甲'),
      );
    }
    expect(await service.count(), 499);
    await s.run(s.p.play());
    expect(await s.p.getPlaybackHistoryCount(), 500);
    await s.run(s.p.playQueueAt(2));
    final raw = await s.store.history();
    expect(raw, hasLength(500));
    expect(raw.take(2), ['HC', 'HB']);
    expect(raw.last, 'old1');
    expect((await service.getHistory()).last.hash, 'old401');
    expect(await s.p.getPlaybackHistory(limit: 200), hasLength(200));
    expect(s.store.writes(_history), 501);
    expect((await s.store.stats()).totalPlays, 2);
  });

  for (final system in [false, true]) {
    _test('${system ? '系统' : '应用'}首播后重进历史与统计页面、清空', (s) async {
      addTearDown(ThemeController().dispose);
      final auth = AuthController(s.api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      s.t.view.physicalSize = const Size(1080, 2200);
      s.t.view.devicePixelRatio = 2;
      addTearDown(s.t.view.reset);
      Future<void> open(Widget page) async {
        await s.t.pumpWidget(MaterialApp(home: page));
        await s.t.pump();
        await s.ms(300);
      }

      Widget history() =>
          PlaybackHistoryPage(api: s.api, auth: auth, player: s.p);
      Widget stats() => PlaybackStatsPage(player: s.p);
      await open(history());
      expect(find.text('还没有播放记录'), findsOneWidget);
      await s.run(system ? s.media.play() : s.p.togglePlay());
      await s.p.pause();
      for (var i = 0; i < 2; i++) {
        await open(stats());
        expect(find.text('1 次'), findsNWidgets(3));
        expect(find.text('乙'), findsOneWidget);
        expect(find.text('B - 乙'), findsOneWidget);
        await open(history());
        expect(find.text('1 首'), findsOneWidget);
        expect(find.text('B'), findsWidgets);
        expect((await s.p.getPlaybackHistory(limit: 1)).single.hash, 'HB');
        await s.records([b]);
      }
      await s.p.clearPlaybackHistory();
      await open(stats());
      expect(find.text('1 次'), findsNWidgets(3));
      await s.p.clearPlaybackStats();
      await open(history());
      expect(find.text('还没有播放记录'), findsOneWidget);
      await open(stats());
      expect(find.text('暂无播放统计'), findsOneWidget);
      expect(s.store.writes(_history), 1);
      await s.t.pumpWidget(const SizedBox());
    });
  }
}
