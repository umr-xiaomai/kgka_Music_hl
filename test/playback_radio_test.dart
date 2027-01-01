import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/radio_page.dart';
import 'package:kgka_music_hl/ui/widgets/app_section.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

void _expectPlayback(
  PlaybackRig rig,
  String? title, {
  required bool playing,
  int? playCalls,
}) {
  final queue = [?title];
  expect(
    {
      '当前': rig.player.currentSong?.title,
      '队列': rig.player.queue.map((song) => song.title).toList(),
      '系统': rig.handler.mediaItem.value?.title,
      '已发布': rig.handler.publishedSong?.title,
      '系统队列': rig.handler.queue.value.map((item) => item.title).toList(),
      '播放中': rig.audio.playing,
      '播放次数': rig.audio.playCallCount,
    },
    {
      '当前': title,
      '队列': queue,
      '系统': title,
      '已发布': title,
      '系统队列': queue,
      '播放中': playing,
      '播放次数': playCalls ?? (title == null ? 0 : 1),
    },
  );
}

Future<void> _playAndPauseB(
  WidgetTester tester,
  PlaybackRig rig,
  MusicApi api,
) async {
  await DeepLinkService.handleLink(
    'kgka://search?keyword=second',
    player: rig.player,
    api: api,
    onOpenSearch: AppEvents.requestSearch,
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.tap(find.text('B'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  _expectPlayback(rig, 'B', playing: true);
  await tester.tap(find.byIcon(Icons.pause_rounded));
  await tester.pump();
  _expectPlayback(rig, 'B', playing: false);
}

class _RadioRequests {
  static const preview = {'hash': 'HP', 'audio_name': 'P', 'author_name': '歌手'};
  final ids = <String?>[];
  final pending = <Completer<String?>>[];
  final urlHashes = <String?>[];

  Future<http.Response> respond(http.Request request) async {
    final query = request.url.queryParameters;
    switch (request.url.path) {
      case '/fm/recommend':
        return jsonResponse([
          {
            'fmid': '42',
            'fmname': '测试电台',
            'rcmdlist': [preview],
          },
        ]);
      case '/fm/songs':
        ids.add(query['fmid']);
        // 先返回首页首帧预览。此后每次点击都能独立控制响应顺序。
        if (ids.length == 1) {
          return jsonResponse([
            {
              'songs': [preview],
            },
          ]);
        }
        final response = Completer<String?>();
        pending.add(response);
        final title = await response.future;
        return jsonResponse([
          {
            'songs': [
              if (title != null)
                {'hash': 'H$title', 'audio_name': title, 'author_name': '歌手'},
            ],
          },
        ]);
      case '/search':
        return jsonResponse({
          'status': 1,
          'data': {
            'lists': [
              {'FileHash': 'HB', 'OriSongName': 'B'},
            ],
          },
        });
      case '/song/url':
        urlHashes.add(query['hash']);
        return jsonResponse({
          'url': ['https://audio.invalid/${query['hash']}.flac'],
        });
      default:
        return jsonResponse({});
    }
  }
}

void _radioTest(
  String name, {
  required bool car,
  Set<AudioDevice> devices = const {},
  required Future<void> Function(
    WidgetTester,
    PlaybackRig,
    MusicApi,
    _RadioRequests,
  )
  run,
}) {
  testWidgets(name, (tester) async {
    SharedPreferences.setMockInitialValues({});
    RadioPage.resetCacheForTest();
    addTearDown(RadioPage.resetCacheForTest);
    addTearDown(() => AppEvents.pendingSearch.value = null);
    tester.view.physicalSize = car
        ? const Size(1280, 800)
        : const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fm = _RadioRequests();
    final client = ApiClient(client: MockClient(fm.respond));
    addTearDown(client.close);
    const login = LoginSession(token: 'test-only', userId: '7');
    final api = MusicApi(client)..setSession(login);
    final cache = CacheService(store: NoDiskStore());
    final auth = AuthController(api, cache)
      ..session = login
      ..isRestoring = false;
    final theme = ThemeController();
    final service = DownloadService();
    final downloads = DownloadController(service, api);
    final localMusic = LocalMusicController(autoInit: false);
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(service.dispose);
    addTearDown(downloads.dispose);
    addTearDown(localMusic.dispose);
    await theme.setCarModeEnabled(car);
    final rig = PlaybackRig(api);
    rig.session.devices = devices;
    try {
      await rig.player.settingsRestored;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          home: AppShell(
            player: rig.player,
            api: api,
            auth: auth,
            theme: theme,
            cache: cache,
            downloads: downloads,
            localMusic: localMusic,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(fm.ids, ['1048']);
      await run(tester, rig, api, fm);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await rig.dispose();
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

enum _Stop {
  timer('睡眠定时到点'),
  finishSong('定时到点后播完当前曲目'),
  noisy('有线耳机断连通知'),
  removed('仅移除蓝牙媒体输出');

  const _Stop(this.label);
  final String label;
}

Future<void> _stopDuringRequest(
  WidgetTester tester,
  PlaybackRig rig,
  _Stop stop,
) async {
  switch (stop) {
    case _Stop.timer:
    case _Stop.finishSong:
      rig.player.setSleepTimer(
        const Duration(seconds: 1),
        finishCurrentSong: stop == _Stop.finishSong,
      );
      expect(rig.player.isSleepTimerActive, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(rig.player.sleepTimerRemaining, isNull);
      if (stop == _Stop.finishSong) {
        _expectPlayback(rig, 'B', playing: true);
        rig.audio.emitCompleted();
        await tester.pump();
      }
      expect(rig.player.debugPlaybackGuard.lastPause, PauseCause.completion);
    case _Stop.noisy:
    case _Stop.removed:
      final session = rig.session;
      final removed = session.devices;
      session.devices = const {};
      if (stop == _Stop.noisy) {
        session.noisy.add(null);
        await tester.pump();
      } else {
        session.devicesChanged.add(
          AudioDevicesChangedEvent(
            devicesAdded: const {},
            devicesRemoved: removed,
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(rig.player.debugPlaybackGuard.lastPause, PauseCause.disconnect);
      expect(await PlayerController.isPausedByDisconnect(), isTrue);
  }
}

void main() {
  for (final car in [false, true]) {
    final entry = car ? '车机首页短视频热歌' : '电台页';

    void stationTest(
      String name, {
      Future<void> Function(WidgetTester, PlaybackRig, MusicApi)? duringLoad,
      bool empty = false,
      required String? expected,
      required bool playing,
    }) {
      _radioTest(
        '$entry · $name',
        car: car,
        run: (tester, rig, api, fm) async {
          if (car) {
            expect(find.text('歌手 · P'), findsOneWidget);
          } else {
            await tester.tap(find.text('电台'));
            await tester.pumpAndSettle();
          }
          final label = find.text(car ? '短视频热歌' : '测试电台');
          final panel = find.ancestor(
            of: label,
            matching: find.byType(AppPanel),
          );
          expect(rig.player.canStartAutomatically, isTrue);
          await tester.tap(label);
          await tester.pump();
          expect(fm.ids, ['1048', car ? '1048' : '42']);
          expect(tester.widget<AppPanel>(panel).onTap, isNull);
          _expectPlayback(rig, null, playing: false);
          if (duringLoad == null) {
            expect(rig.player.canStartAutomatically, isFalse);
          }
          await duringLoad?.call(tester, rig, api);
          fm.pending.single.complete(empty ? null : 'A');
          await tester.pump();
          if (playing) {
            // 取歌结束后电台页可再次点选，车机首页仍在等待起播确认。
            expect(
              tester.widget<AppPanel>(panel).onTap,
              car ? isNull : isNotNull,
            );
          }
          await tester.pump(const Duration(milliseconds: 100));
          _expectPlayback(rig, expected, playing: playing);
          expect(rig.player.isPersonalFmActive, isFalse);
          if (duringLoad == null) {
            expect(tester.widget<AppPanel>(panel).onTap, isNotNull);
          }
          if (car && expected == 'A') {
            expect(find.text('歌手 · A'), findsOneWidget);
          }
        },
      );
    }

    stationTest(
      '深链搜索点播 B 后暂停，迟到的 A 不替换 B',
      duringLoad: _playAndPauseB,
      expected: 'B',
      playing: false,
    );
    stationTest(
      '仅系统暂停，迟到的 A 不起播',
      duringLoad: (tester, rig, api) => rig.handler.pause(),
      expected: null,
      playing: false,
    );
    stationTest('无干预时播放新批次 A', expected: 'A', playing: true);
    stationTest(
      car ? '新批次为空时不播放预览' : '新批次为空时回退到预览',
      empty: true,
      expected: car ? null : 'P',
      playing: !car,
    );

    for (final stop in _Stop.values) {
      final disconnect = stop == _Stop.noisy || stop == _Stop.removed;
      _radioTest(
        '$entry · ${stop.label}，迟到的 A 不覆盖 B，重新点击可播新批次',
        car: car,
        devices: {
          if (disconnect)
            AudioDevice(
              id: 'headphones',
              name: '测试耳机',
              isInput: false,
              isOutput: true,
              type: stop == _Stop.noisy
                  // ignore: experimental_member_use
                  ? AudioDeviceType.wiredHeadphones
                  // ignore: experimental_member_use
                  : AudioDeviceType.bluetoothA2dp,
            ),
        },
        run: (tester, rig, api, fm) async {
          if (!car) {
            await tester.tap(find.text('电台'));
            await tester.pumpAndSettle();
          }
          const b = Song(id: '2', title: 'B', artist: '歌手', hash: 'HB');
          await advancePlayback(
            tester,
            rig.player.playSong(b, queue: const [b]),
          );
          final label = find.text(car ? '短视频热歌' : '测试电台');
          await tester.tap(label);
          await tester.pump();
          expect(fm.ids, ['1048', car ? '1048' : '42']);
          _expectPlayback(rig, 'B', playing: true);
          await _stopDuringRequest(tester, rig, stop);
          _expectPlayback(rig, 'B', playing: false);
          fm.pending.single.complete('A');
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          _expectPlayback(rig, 'B', playing: false);
          expect(fm.urlHashes, ['HB']);
          if (car) expect(find.text('歌手 · P'), findsOneWidget);
          if (disconnect) {
            expect(await PlayerController.isPausedByDisconnect(), isTrue);
            await advancePlayback(tester, rig.handler.play());
            _expectPlayback(rig, 'B', playing: false);
          }
          await tester.tap(label);
          await tester.pump();
          expect(fm.pending, hasLength(2));
          fm.pending.last.complete('C');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          _expectPlayback(rig, 'C', playing: true, playCalls: 2);
          expect(fm.urlHashes, ['HB', 'HC']);
          expect(await PlayerController.isPausedByDisconnect(), isFalse);
        },
      );
    }
  }

  for (final homeFirst in [true, false]) {
    for (final latestFirst in [true, false]) {
      final path = homeFirst ? '短视频热歌 → 电台' : '电台 → 短视频热歌';
      _radioTest(
        '车机 $path · ${latestFirst ? '新请求先返回' : '旧请求先返回'}，只播放后点的 C',
        car: true,
        run: (tester, rig, api, fm) async {
          Future<void> selectTab(String tab) async {
            await tester.tap(find.widgetWithText(ChoiceChip, tab));
            await tester.pump();
            await tester.pump();
          }

          if (!homeFirst) await selectTab('电台');
          await tester.tap(find.text(homeFirst ? '短视频热歌' : '测试电台'));
          await tester.pump();
          expect(fm.pending, hasLength(1));
          await selectTab(homeFirst ? '电台' : '推荐');
          await tester.tap(find.text(homeFirst ? '测试电台' : '短视频热歌'));
          await tester.pump();
          expect(
            fm.ids,
            homeFirst ? ['1048', '1048', '42'] : ['1048', '42', '1048'],
          );
          expect(
            find.text(homeFirst ? '短视频热歌' : '测试电台', skipOffstage: false),
            findsOneWidget,
          );
          _expectPlayback(rig, null, playing: false);
          final first = fm.pending.first;
          final last = fm.pending.last;
          if (latestFirst) {
            last.complete('C');
          } else {
            first.complete('A');
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          _expectPlayback(rig, latestFirst ? 'C' : null, playing: latestFirst);
          if (latestFirst) {
            first.complete('A');
          } else {
            last.complete('C');
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          _expectPlayback(rig, 'C', playing: true);
          expect(fm.urlHashes, ['HC']);
          if (homeFirst) await selectTab('推荐');
          expect(find.text(homeFirst ? '歌手 · P' : '歌手 · C'), findsOneWidget);
        },
      );
    }
  }
}
