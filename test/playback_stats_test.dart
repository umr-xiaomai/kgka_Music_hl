import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';
import 'package:kgka_music_hl/ui/pages/playback_stats_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

class _StatsStore extends InMemorySharedPreferencesStore {
  _StatsStore([super.data = const <String, Object>{}]) : super.withData();

  Future<bool> Function()? onStatsWrite;
  Future<bool>? removeResult;

  @override
  Future<bool> remove(String key) async {
    final result = removeResult;
    if (key == 'flutter.playback_stats' && result != null && !await result) {
      return false;
    }
    return super.remove(key);
  }

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    final check = onStatsWrite;
    if (key == 'flutter.playback_stats' && check != null && !await check()) {
      return false;
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PlaybackStats 时长格式化', () {
    test('不足一分钟显示秒数，不再统一显示「不足1分钟」', () {
      expect(
        const PlaybackStats(
          totalListenTime: Duration(seconds: 35),
        ).formattedListenTime,
        '35秒',
      );
      expect(
        const PlaybackStats(totalListenTime: Duration.zero).formattedListenTime,
        '0秒',
      );
    });

    test('分钟与小时正常显示', () {
      expect(
        const PlaybackStats(
          totalListenTime: Duration(minutes: 3, seconds: 20),
        ).formattedListenTime,
        '3分钟',
      );
      expect(
        const PlaybackStats(
          totalListenTime: Duration(hours: 2, minutes: 5),
        ).formattedListenTime,
        '2小时5分钟',
      );
    });
  });

  group('PlaybackStatsService 累计', () {
    test('写入未确认时打开统计页，不展示随后被平台拒绝的时长', () async {
      final store = _StatsStore();
      SharedPreferencesStorePlatform.instance = store;
      final service = PlaybackStatsService();
      await service.addListenTime(const Duration(seconds: 10));
      final started = Completer<void>();
      final result = Completer<bool>();
      store.onStatsWrite = () {
        store.onStatsWrite = null;
        started.complete();
        return result.future;
      };
      final saving = expectLater(
        service.addListenTime(const Duration(seconds: 15)),
        throwsStateError,
      );
      await started.future;
      final reading = PlaybackStatsService().getStats();
      await pumpEventQueue();
      result.complete(false);
      await saving;
      expect((await reading).totalListenTime, const Duration(seconds: 10));
    });

    test('多次累加短时长会真实增长，不受服务端上报影响', () async {
      final service = PlaybackStatsService();

      await service.addListenTime(const Duration(seconds: 15));
      await service.addListenTime(const Duration(seconds: 15));
      await service.addListenTime(const Duration(seconds: 15));

      final stats = await service.getStats();
      expect(stats.totalListenTime, const Duration(seconds: 45));
      expect(stats.formattedListenTime, '45秒');
    });

    test('零或负时长不写入，也不影响已有统计', () async {
      final service = PlaybackStatsService();
      await service.addListenTime(const Duration(seconds: 10));

      await service.addListenTime(Duration.zero);
      await service.addListenTime(const Duration(seconds: -5));

      final stats = await service.getStats();
      expect(stats.totalListenTime, const Duration(seconds: 10));
    });

    test('统计可持久化并在下次读取时恢复', () async {
      final service = PlaybackStatsService();
      await service.addListenTime(const Duration(minutes: 12));

      // 新实例走同一条 SharedPreferences 读取路径
      final restored = await PlaybackStatsService().getStats();
      expect(restored.totalListenTime, const Duration(minutes: 12));
      expect(restored.formattedListenTime, '12分钟');
    });
  });

  testWidgets('退出、换号和重新登录各自累计上报时长，设备本地统计仍连续', (tester) async {
    final reports = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path == '/listen/timeadd') {
          if (request.url.queryParameters['diff_sec'] == '300') {
            reports.add(request.headers['x-kg-session-id']!);
          }
          return jsonResponse({
            'status': 1,
            'data': {'d_sec': 100},
          });
        }
        if (request.url.path == '/song/url') {
          return jsonResponse({
            'url': ['https://audio.invalid/a.flac'],
          });
        }
        return jsonResponse({'status': 1, 'data': {}});
      }),
    );
    addTearDown(client.close);
    const first = LoginSession(
      userId: '7',
      token: 'A',
      sessionId: 'A',
      t1: 'a',
    );
    const second = LoginSession(
      userId: '8',
      token: 'B',
      sessionId: 'B',
      t1: 'b',
    );
    final api = MusicApi(client)..setSession(first);
    final auth = AuthController(api, CacheService(store: NoDiskStore()))
      ..session = first;
    addTearDown(auth.dispose);
    await auth.vipClaim.setAutoEnabled(false);
    final rig = PlaybackRig(api);
    try {
      final player = rig.player..listeningTimeNow = tester.binding.clock.now;
      await player.settingsRestored;
      const song = Song(id: 'a', hash: 'a', title: 'A', artist: '歌手');
      final play = player.playSong(song);
      await tester.pump();
      await tester.pump(const Duration(seconds: 285));
      await play;
      await player.pause();
      await auth.logout();
      await auth.loginWithSession(second);
      final resuming = player.play();
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      await resuming;
      expect(reports, isEmpty);
      await auth.logout();
      await auth.loginWithSession(first);
      await tester.pump(const Duration(seconds: 15));
      expect(reports, ['A']);
      expect((await player.getPlaybackStats()).totalListenTime.inSeconds, 315);
    } finally {
      await rig.dispose();
    }
  });

  for (final duringWrite in [false, true]) {
    testWidgets('听歌时长${duringWrite ? "上报" : "查询"}期间切号，迟到响应只影响原账号', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        'settings.pending_listen_time_ms.7': 285000,
        'settings.pending_listen_time_ms': 300000,
      });
      final reports = <String>[];
      final release = Completer<void>();
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/listen/timeadd') {
            final write = request.url.queryParameters.containsKey('diff_sec');
            if (write) reports.add(request.headers['x-kg-session-id']!);
            if (write == duringWrite) await release.future;
            return jsonResponse({
              'status': 1,
              'data': {'d_sec': 100},
            });
          }
          if (request.url.path == '/song/url') {
            return jsonResponse({
              'url': ['https://audio.invalid/a.flac'],
            });
          }
          return jsonResponse({});
        }),
      );
      addTearDown(client.close);
      final api = MusicApi(client)
        ..setSession(const LoginSession(userId: '7', token: 'A'));
      final rig = PlaybackRig(api);
      try {
        final player = rig.player..listeningTimeNow = tester.binding.clock.now;
        await player.settingsRestored;
        final play = player.playSong(
          const Song(id: 'a', hash: 'A', title: 'A', artist: '歌手'),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 15));
        await play;
        api.setSession(null);
        // 仍在 10 秒接口时限内，让原账号的响应真的到达。
        await tester.pump(const Duration(seconds: 3));
        api.setSession(const LoginSession(userId: '8', token: 'B'));
        release.complete();
        await tester.pump();
        await tester.pump(const Duration(seconds: 15));
        await player.pause();
        await tester.pump();
        expect(reports, duringWrite ? ['A'] : isEmpty);
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.getInt('settings.pending_listen_time_ms.7'),
          duringWrite ? null : 300000,
        );
        expect(prefs.getInt('settings.pending_listen_time_ms.8'), 15000);
        expect((await player.getPlaybackStats()).totalListenTime.inSeconds, 33);
      } finally {
        await rig.dispose();
      }
    });
  }

  void listeningTest(
    String name,
    Future<void> Function(
      WidgetTester tester,
      PlaybackRig rig,
      _StatsStore store,
      List<String> reported,
    )
    run,
  ) {
    testWidgets(name, (tester) async {
      // 恢复上一次已计入本地、待同步的 285 秒。第一次计时就会触发上报。
      final store = _StatsStore({
        'flutter.settings.pending_listen_time_ms.7': 285000,
      });
      SharedPreferencesStorePlatform.instance = store;
      final reported = <String>[];
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/listen/timeadd') {
            final delta = request.url.queryParameters['diff_sec'];
            if (delta != null) {
              reported.add(delta);
              await Future<void>.delayed(const Duration(seconds: 3));
            }
            return jsonResponse({
              'status': 1,
              'data': {'d_sec': 100},
            });
          }
          if (request.url.path == '/song/url') {
            return jsonResponse({
              'data': {
                'url': ['https://audio.invalid/A.mp3'],
              },
            });
          }
          return jsonResponse({'data': {}});
        }),
      );
      final rig = PlaybackRig(
        MusicApi(client)
          ..setSession(const LoginSession(userId: '7', token: 'A')),
      );
      try {
        final player = rig.player..listeningTimeNow = tester.binding.clock.now;
        await player.settingsRestored;
        const a = Song(id: '1', hash: 'A', title: 'A', artist: '歌手');
        final play = player.playSong(a, queue: const [a]);
        await tester.pump();
        expect(rig.audio.playing, isTrue);
        // 用完整的一秒跨过起播确认，以下计时从实际播放第 1 秒开始。
        await tester.pump(const Duration(seconds: 1));
        await play;
        expect((await player.getPlaybackStats()).totalPlays, 1);
        await run(tester, rig, store, reported);
      } finally {
        await rig.dispose();
        client.close();
      }
    });
  }

  for (final rejectWrite in [false, true]) {
    listeningTest('上报成功后仍保留${rejectWrite ? '写入失败待重试' : '等待响应期间'}的本地时长', (
      tester,
      rig,
      store,
      reported,
    ) async {
      if (rejectWrite) store.onStatsWrite = () async => false;
      await tester.pump(const Duration(seconds: 14));
      expect(reported, ['300']);
      await tester.pump(const Duration(seconds: 3));
      store.onStatsWrite = null;
      await tester.pump(const Duration(seconds: 12));
      final stats = await rig.player.getPlaybackStats();
      expect(stats.totalListenTime, const Duration(seconds: 30));
      expect(reported, ['300']);
    });
  }

  for (final cleared in [true, false]) {
    listeningTest('播放中清空统计${cleared ? '成功后丢弃' : '失败后保留'}此前待重试的时长', (
      tester,
      rig,
      store,
      reported,
    ) async {
      store.onStatsWrite = () async => false;
      await tester.pump(const Duration(seconds: 14));
      await tester.pump(const Duration(seconds: 5));
      store.onStatsWrite = null;
      store.removeResult = Future.value(cleared);
      await expectLater(
        rig.player.clearPlaybackStats(),
        cleared ? completes : throwsStateError,
      );
      await tester.pump(const Duration(seconds: 10));
      final stats = await rig.player.getPlaybackStats();
      expect(stats.totalListenTime.inSeconds, cleared ? 10 : 30);
      expect(stats.totalPlays, cleared ? 0 : 1);
      expect(reported, ['300']);
    });
  }

  listeningTest('确认清空后离开统计页，清空成功不应误报失败', (tester, rig, store, _) async {
    final result = Completer<bool>();
    store.removeResult = result.future;
    await tester.pumpWidget(
      MaterialApp(navigatorKey: Toast.navigatorKey, home: const Scaffold()),
    );
    final navigator = Toast.navigatorKey.currentState!;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => PlaybackStatsPage(player: rig.player),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('清空统计'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    result.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('未能清空播放统计'), findsNothing);
    expect((await rig.player.getPlaybackStats()).totalPlays, 0);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  test('PlaybackHistoryService 大小写去重并串行化并发写入', () async {
    final service = PlaybackHistoryService();
    const s1Upper = Song(id: '1', title: '歌1', artist: '人', hash: 'ABCDEF');
    const s2 = Song(id: '2', title: '歌2', artist: '人', hash: '123456');
    const s1Lower = Song(id: '1', title: '歌1', artist: '人', hash: 'abcdef');

    await Future.wait([
      service.record(s1Upper),
      service.record(s2),
      service.record(s1Lower),
    ]);

    final history = await service.getHistory();
    expect(history.length, 2);
    expect(history.first.hash.toLowerCase(), 'abcdef');
    expect(history.last.hash.toLowerCase(), '123456');
  });

  group('PlaybackStats 实体键与展示标签', () {
    test('同名不同歌手的歌曲按实体键分别统计并保留可读标签', () async {
      final service = PlaybackStatsService();
      const s1 = Song(
        id: '1',
        hash: 'HASH_A',
        title: '晴天',
        artist: '周杰伦',
        source: SongSource.kugou,
      );
      const s2 = Song(
        id: '2',
        hash: 'HASH_B',
        title: '晴天',
        artist: '翻唱歌手',
        source: SongSource.kugou,
      );

      await service.recordPlay(s1);
      await service.recordPlay(s1);
      await service.recordPlay(s2);

      final stats = await service.getStats();
      expect(stats.totalPlays, 3);
      expect(stats.songPlayCount.length, 2);
      expect(stats.songPlayCount['kugou:hash_a'], 2);
      expect(stats.songPlayCount['kugou:hash_b'], 1);
      expect(stats.songLabelFor('kugou:hash_a'), '晴天 - 周杰伦');
      expect(stats.songLabelFor('kugou:hash_b'), '晴天 - 翻唱歌手');
    });

    test('合唱歌曲按 artists ID 或分隔符分别计入每位歌手', () async {
      final service = PlaybackStatsService();
      const duetWithIds = Song(
        id: '10',
        hash: 'H10',
        title: '珊瑚海',
        artist: '周杰伦、梁心颐',
        artists: [
          ArtistRef(id: '101', name: '周杰伦'),
          ArtistRef(id: '102', name: '梁心颐'),
        ],
      );
      const duetByText = Song(
        id: '11',
        hash: 'H11',
        title: '合唱曲',
        artist: '歌手甲, 歌手乙 / 歌手丙',
      );

      await service.recordPlay(duetWithIds);
      await service.recordPlay(duetByText);

      final stats = await service.getStats();
      expect(stats.artistPlayCount['id:101'], 1);
      expect(stats.artistPlayCount['id:102'], 1);
      expect(stats.artistLabelFor('id:101'), '周杰伦');
      expect(stats.artistLabelFor('id:102'), '梁心颐');

      expect(stats.artistPlayCount['name:歌手甲'], 1);
      expect(stats.artistPlayCount['name:歌手乙'], 1);
      expect(stats.artistPlayCount['name:歌手丙'], 1);
      expect(stats.artistLabelFor('name:歌手甲'), '歌手甲');
      expect(stats.artistLabelFor('name:歌手乙'), '歌手乙');
      expect(stats.artistLabelFor('name:歌手丙'), '歌手丙');
    });

    test('兼容旧版无标签映射的 playback_stats JSON', () {
      final legacy = PlaybackStats.fromJson({
        'totalPlays': 5,
        'totalListenSeconds': 120,
        'artistPlayCount': {'旧歌手': 3},
        'songPlayCount': {'旧歌名': 2},
      });

      expect(legacy.totalPlays, 5);
      expect(legacy.artistPlayCount['旧歌手'], 3);
      expect(legacy.songPlayCount['旧歌名'], 2);
      expect(legacy.artistLabelFor('旧歌手'), '旧歌手');
      expect(legacy.songLabelFor('旧歌名'), '旧歌名');
    });

    testWidgets('PlaybackStatsPage 渲染可读歌名与歌手名而非内部实体键', (tester) async {
      final statsService = PlaybackStatsService();
      await statsService.recordPlay(
        const Song(
          id: '10',
          hash: 'H_RENDER',
          title: '稻香',
          artist: '周杰伦',
          artists: [ArtistRef(id: '9001', name: '周杰伦')],
        ),
      );
      final client = ApiClient(
        client: MockClient(
          (_) async => jsonResponse({'status': 1, 'data': {}}),
        ),
      );
      addTearDown(client.close);
      final rig = PlaybackRig(MusicApi(client));
      try {
        await rig.player.settingsRestored;
        await tester.pumpWidget(
          MaterialApp(home: PlaybackStatsPage(player: rig.player)),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(find.text('周杰伦'), 200);
        expect(find.text('周杰伦'), findsOneWidget);
        expect(find.text('id:9001'), findsNothing);

        await tester.scrollUntilVisible(find.text('稻香 - 周杰伦'), 200);
        expect(find.text('稻香 - 周杰伦'), findsOneWidget);
        expect(find.text('kugou:h_render'), findsNothing);
      } finally {
        await rig.dispose();
      }
    });
  });

  group('PlaybackStats 合并落盘与写入放大消除', () {
    test('兼容旧版 totalListenSeconds JSON 迁移加载', () async {
      SharedPreferences.setMockInitialValues({
        'playback_stats':
            '{"totalPlays":4,"totalListenSeconds":125,"artistPlayCount":{"旧歌手":4},"songPlayCount":{"旧歌":4}}',
      });
      final service = PlaybackStatsService();
      final stats = await service.getStats();
      expect(stats.totalPlays, 4);
      expect(stats.totalListenTime, const Duration(seconds: 125));
      expect(stats.artistLabelFor('旧歌手'), '旧歌手');
      expect(stats.songLabelFor('旧歌'), '旧歌');
    });

    test('延迟模式合并多次 15s 增量，不逐次写入 SharedPreferences，到期或 flush 一次落盘', () async {
      var statsWriteCount = 0;
      final store = _StatsStore()
        ..onStatsWrite = () async {
          statsWriteCount++;
          return true;
        };
      SharedPreferencesStorePlatform.instance = store;

      final service = PlaybackStatsService(
        listenFlushDelay: const Duration(milliseconds: 50),
      );
      await service.addListenTime(
        const Duration(seconds: 15),
        immediate: false,
      );
      await service.addListenTime(
        const Duration(seconds: 15),
        immediate: false,
      );
      await service.addListenTime(
        const Duration(seconds: 15),
        immediate: false,
      );

      expect(statsWriteCount, 0);
      expect(service.pendingListenTime, const Duration(seconds: 45));

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(statsWriteCount, 1);
      expect(service.pendingListenTime, Duration.zero);

      final restored = await PlaybackStatsService().getStats();
      expect(restored.totalListenTime, const Duration(seconds: 45));
    });

    test('recordPlay 切歌吸收缓冲听歌时长，仅触发一次写入', () async {
      var statsWriteCount = 0;
      final store = _StatsStore()
        ..onStatsWrite = () async {
          statsWriteCount++;
          return true;
        };
      SharedPreferencesStorePlatform.instance = store;

      final service = PlaybackStatsService(
        listenFlushDelay: const Duration(seconds: 60),
      );
      await service.addListenTime(
        const Duration(seconds: 30),
        immediate: false,
      );
      expect(statsWriteCount, 0);

      await service.recordPlay(
        const Song(id: '2', hash: 'H2', title: '新歌', artist: '歌手'),
      );
      expect(statsWriteCount, 1);
      expect(service.pendingListenTime, Duration.zero);

      final stats = await PlaybackStatsService().getStats();
      expect(stats.totalPlays, 1);
      expect(stats.totalListenTime, const Duration(seconds: 30));
    });

    test('dispose 取消定时器并落盘剩余缓冲时长', () async {
      var statsWriteCount = 0;
      final store = _StatsStore()
        ..onStatsWrite = () async {
          statsWriteCount++;
          return true;
        };
      SharedPreferencesStorePlatform.instance = store;

      final service = PlaybackStatsService(
        listenFlushDelay: const Duration(seconds: 60),
      );
      await service.addListenTime(
        const Duration(seconds: 22),
        immediate: false,
      );
      expect(statsWriteCount, 0);

      await service.dispose();
      expect(statsWriteCount, 1);
      expect(service.pendingListenTime, Duration.zero);

      final restored = await PlaybackStatsService().getStats();
      expect(restored.totalListenTime, const Duration(seconds: 22));
    });

    testWidgets('连续播放多个 15s 周期不触发逐次写盘，暂停与退后台立即落盘且时长准确', (tester) async {
      var statsWriteCount = 0;
      final store = _StatsStore()
        ..onStatsWrite = () async {
          statsWriteCount++;
          return true;
        };
      SharedPreferencesStorePlatform.instance = store;

      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/song/url') {
            return jsonResponse({
              'url': ['https://audio.invalid/a.mp3'],
            });
          }
          return jsonResponse({'status': 1, 'data': {}});
        }),
      );
      addTearDown(client.close);
      final rig = PlaybackRig(MusicApi(client));
      try {
        final player = rig.player..listeningTimeNow = tester.binding.clock.now;
        await player.settingsRestored;
        const song = Song(id: 'a', hash: 'A', title: 'A', artist: '歌手');
        final play = player.playSong(song, queue: const [song]);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await play;

        // 起播 recordPlay 写入 1 次。
        expect(statsWriteCount, 1);

        // 连续推进 3 个 15s 周期（共 45s，尚未达到 60s 合并落盘窗口）。
        await tester.pump(const Duration(seconds: 14));
        await tester.pump(const Duration(seconds: 15));
        await tester.pump(const Duration(seconds: 15));
        expect(statsWriteCount, 1);

        // 退到后台立即落盘。
        player.setAppForeground(false);
        await tester.pump();
        expect(statsWriteCount, 2);
        expect(
          (await PlaybackStatsService().getStats()).totalListenTime,
          const Duration(seconds: 45),
        );

        // 回到前台继续播放 10s 后暂停，暂停立即落盘。
        player.setAppForeground(true);
        await tester.pump(const Duration(seconds: 10));
        expect(statsWriteCount, 2);

        await player.pause();
        await tester.pump();
        expect(statsWriteCount, 3);
        expect(
          (await PlaybackStatsService().getStats()).totalListenTime,
          const Duration(seconds: 55),
        );
      } finally {
        await rig.dispose();
      }
    });
  });
}
