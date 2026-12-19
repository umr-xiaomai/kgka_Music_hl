import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';
import 'package:kgka_music_hl/ui/pages/playback_stats_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/json_response.dart';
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
        'flutter.settings.pending_listen_time_ms': 285000,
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
      final rig = PlaybackRig(MusicApi(client));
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
}
