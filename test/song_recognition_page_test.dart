import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/song_recognition_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/main.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/song_recognition_service.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:kgka_music_hl/ui/pages/song_recognition_page.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/home.dart';
import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

const _phone = Size(390, 844);
const _desktop = Size(1280, 800);

void _size(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

void main() {
  for (final size in [_phone, _desktop]) {
    final platform = TargetPlatformVariant.only(
      size == _phone ? TargetPlatform.android : TargetPlatform.macOS,
    );
    for (final brightness in Brightness.values) {
      group('${size.width} × ${size.height} ${brightness.name}', () {
        void pageTest(String name, Future<void> Function(_Scene) run) {
          testWidgets(name, (tester) async {
            _size(tester, size);
            SharedPreferences.setMockInitialValues({});
            final scene = _Scene(tester, brightness);
            try {
              await run(scene);
              expect(tester.takeException(), isNull);
            } finally {
              await scene.close();
            }
          }, variant: platform);
        }

        pageTest('手动开始、低音量、两轮聆听、识别中、未命中与两处停止', _listen);
        pageTest('命中不抢播，主次候选支持点播、待播、跳搜与再识一首', _matched);
        pageTest('拒绝、永久拒绝、系统设置、重新检测、采集错误与不支持', _permissions);
        pageTest('系统返回关闭麦克风并恢复临停歌曲，外部控制器仍可用', _back);
        pageTest('原曲恢复重试时快速重开识曲并退后台，不能继续上传', _restartThenHide);
        pageTest('旧页销毁后新会话继续收帧并保持临停', _overlappingSessions);
        if (size == _desktop) {
          pageTest('macOS 窗口关闭是取消，重新显示时可直接开始', _windowClosed);
        }
        pageTest('路由被覆盖、切入后台或直接卸载后不再录音', _leave);
        pageTest('TickerMode 关闭时自动停止采集', _tickerModeStopsCapture);
        pageTest('restricted 权限展示系统限制提示', _restrictedPermission);
        pageTest('无 hash 候选只能搜索更多音源', _unplayableCandidate);
        testWidgets('首页和搜索页均可识曲并自动跳搜单曲', (tester) async {
          _size(tester, size);
          await _entryFlow(tester, brightness);
        }, variant: platform);
      });
    }
  }
}

// 从真实应用入口走到识曲上传、结果确认、搜索请求，隔离平台、网络和账号。
Future<void> _entryFlow(WidgetTester tester, Brightness brightness) async {
  final home = HomeCase(tester, '812');
  SharedPreferences.setMockInitialValues({
    'ka_music_user_id': home.user,
    'ka_music_token': 'test-only',
    'settings.auto_claim_vip_enabled': false,
    'settings.auto_play_on_startup': false,
  });
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (call) async => throw MissingPluginException(call.method),
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('com.ryanheise.audio_session'),
    (_) async => null,
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel(WidgetSyncService.channelName),
    (_) async => true,
  );
  final mic = _Microphone(tester);

  final searches = <(String?, String?)>[];
  var matches = 0;
  final client = ApiClient(
    client: MockClient((request) async {
      switch (request.url.path) {
        case '/login/token':
          return jsonResponse({'userid': home.user, 'token': 'test-only'});
        case '/audio/match':
          matches++;
          return jsonResponse({
            'status': 1,
            'error_code': 0,
            'data': [
              {
                'mixsongid': 'match-$matches',
                'songname': '命中$matches',
                'songNameSuffix': '(Live)',
                'singername': '歌手',
                'hash_128': 'H$matches',
              },
            ],
          });
        case '/search':
          final query = request.url.queryParameters;
          searches.add((query['type'], query['keywords']));
          return jsonResponse({'lists': []});
        default:
          return home.respond(request);
      }
    }),
  );
  final theme = ThemeController();
  addTearDown(theme.dispose);
  await theme.setThemeMode(
    brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
  );
  final audio = ControllableAudioPlayer();
  try {
    await tester.pumpWidget(
      KaMusicApp(
        client: client,
        api: MusicApi(client),
        audioHandler: MusicAudioHandler(player: audio),
        themeController: theme,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(HomePage), findsOneWidget);
    expect(mic.starts, 0);
    for (var round = 1; round <= 2; round++) {
      if (round == 2) {
        await tester.tap(find.text('专辑'));
        await tester.pumpAndSettle();
        expect(searches.last, ('album', '命中1 歌手'));
      }
      expect(find.byTooltip('听歌识曲'), findsOneWidget);
      await tester.tap(find.byTooltip('听歌识曲'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(SongRecognitionPage), findsOneWidget);
      expect(find.text('正在聆听周围音乐…'), findsOneWidget);
      expect(mic.starts, round);
      mic.emit(80000);
      await _flushCapture(tester);
      await tester.pumpAndSettle();
      expect(matches, round);
      expect(find.text('命中$round'), findsOneWidget);
      expect(find.text('更多候选'), findsNothing);
      expect(audio.playCallCount, 0);
      await tester.tap(find.text('搜索更多音源'));
      await tester.pumpAndSettle();
      expect(find.byType(SongRecognitionPage), findsNothing);
      expect(find.byType(SearchPage), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '命中$round 歌手',
      );
      expect(find.text('没有找到「命中$round 歌手」相关歌曲'), findsOneWidget);
      expect(searches.last, ('song', '命中$round 歌手'));
      expect(find.text('网易云'), findsOneWidget);
    }
    expect(searches, hasLength(3));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(HomePage), findsOneWidget);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }
}

// EventChannel 的广播订阅取消会跨出测试的模拟时钟。
Future<void> _flushCapture(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
}

class _Microphone {
  _Microphone(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.hoilai.mm.music/song_recognition'),
      (call) async {
        switch (call.method) {
          case 'isSupported':
            return supported;
          case 'checkPermission':
            return permission;
          case 'requestPermission':
            return request == null ? permission : await request!.future;
          case 'start':
            sessionId = call.arguments['sessionId'] as String;
            starts++;
            return true;
          case 'stop':
            stops++;
            return true;
          default:
            throw MissingPluginException(call.method);
        }
      },
    );
    messenger.setMockStreamHandler(
      const EventChannel('com.hoilai.mm.music/song_recognition_stream'),
      MockStreamHandler.inline(
        onListen: (_, events) {
          sink = events;
        },
      ),
    );
  }

  late MockStreamHandlerEventSink sink;
  String permission = 'granted';
  Completer<String>? request;
  bool supported = true;
  String? sessionId;
  int starts = 0;
  int stops = 0;

  void emit(int bytes, {double rms = .4}) {
    final pcm = Uint8List(bytes);
    if (rms > 0) pcm.fillRange(0, pcm.length, 0x40);
    sink.success({
      'type': 'chunk',
      'pcm': pcm,
      'rms': rms,
      'sessionId': sessionId,
    });
  }
}

const _hits = [
  SongRecognitionCandidate(
    song: Song(
      id: 'a',
      hash: 'HA',
      title: '夜航 (Live)',
      artist: '歌手甲',
      albumName: '现场专辑',
      duration: Duration(minutes: 3),
    ),
    rawAlbumName: '{albumid: 1645030, albumname: 现场专辑}',
    rank: 1,
    timeOffsetMs: 30016,
    versionSuffix: '(Live)',
  ),
  SongRecognitionCandidate(
    song: Song(
      id: 'b',
      hash: 'HB',
      title: '灯塔',
      artist: '歌手乙',
      duration: Duration(minutes: 3),
    ),
    rank: 2,
    timeOffsetMs: 65024,
    versionSuffix: '录音室版',
  ),
  SongRecognitionCandidate(
    song: Song(
      id: 'c',
      hash: 'HC',
      title: '很长的一首候选歌曲名用于检查小屏布局',
      artist: '很长的合作歌手组合名字',
    ),
    rank: 3,
    timeOffsetMs: 0,
  ),
  SongRecognitionCandidate(
    song: Song(
      id: 'd',
      hash: 'HD',
      title: '越界候选',
      artist: '歌手丙',
      duration: Duration(minutes: 1),
    ),
    rank: 4,
    timeOffsetMs: 100000,
  ),
];

class _Scene implements SongRecognitionProvider {
  _Scene(this.tester, this.brightness) {
    mic = _Microphone(tester);
    client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path == '/song/url') {
          final hash = request.url.queryParameters['hash'];
          if (hash == 'HC' || hash == 'HD') return denied();
          return jsonResponse({
            'url': ['https://audio.invalid/$hash.flac'],
          });
        }
        return jsonResponse({});
      }),
    );
    final api = MusicApi(client);
    auth = AuthController(api, CacheService(store: NoDiskStore()));
    rig = PlaybackRig(api);
    controller = SongRecognitionController(
      player: rig.player,
      captureSource: PlatformAudioCaptureSource(),
      provider: this,
      now: () => now,
    );
  }

  final WidgetTester tester;
  final Brightness brightness;
  late final ApiClient client;
  late final AuthController auth;
  late final PlaybackRig rig;
  late final SongRecognitionController controller;
  late final _Microphone mic;
  final searches = <String>[];
  final secondRound = Completer<SongRecognitionResult>();
  int matches = 0;
  var now = DateTime(2026);
  var hits = const <SongRecognitionCandidate>[];

  @override
  Future<SongRecognitionResult> recognize(
    Uint8List pcmBytes, {
    int sampleRate = 8000,
    int channels = 1,
    Future<void>? cancelToken,
  }) async {
    matches++;
    if (pcmBytes.length == 160000) return secondRound.future;
    return SongRecognitionResult(
      candidates: hits,
      pcmSeconds: 5,
      elapsedMs: 45,
    );
  }

  Future<void> open({bool autoStart = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        theme: brightness == Brightness.dark
            ? AppTheme.dark()
            : AppTheme.light(),
        home: const Scaffold(),
      ),
    );
    unawaited(
      Toast.navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => SongRecognitionPage(
            auth: auth,
            player: rig.player,
            controller: controller,
            autoStart: autoStart,
            onSearchSong: searches.add,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('听歌识曲'), findsOneWidget);
    expect(find.text('仅内存识别 · 不保存录音'), findsNothing);
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _flushCapture(tester);
    controller.dispose();
    auth.dispose();
    await rig.dispose();
    client.close();
    await tester.pump(const Duration(seconds: 4));
  }
}

Future<void> _listen(_Scene scene) async {
  final tester = scene.tester;
  final mic = scene.mic;
  await scene.open(autoStart: false);
  await tester.pumpAndSettle();
  expect(mic.starts, 0);
  mic.permission = 'denied';
  mic.request = Completer<String>();
  await tester.tap(find.byTooltip('开始识别'));
  await tester.pumpAndSettle();
  expect(find.text('正在申请麦克风权限…'), findsOneWidget);
  expect(mic.starts, 0);
  mic.permission = 'granted';
  mic.request!.complete('granted');
  await tester.pump();
  expect(mic.starts, 1);
  scene.now = scene.now.add(const Duration(seconds: 3));
  mic.emit(40000, rms: .03);
  await tester.pump();
  expect(find.text('正在聆听周围音乐…'), findsOneWidget);
  expect(find.text('00:03'), findsOneWidget);
  expect(find.text('声音太小，请靠近音源播放'), findsOneWidget);
  final center = tester.getRect(find.byTooltip('停止识别'));
  expect(center.center.dx, closeTo(tester.view.physicalSize.width / 2, 1));
  expect(center.width, greaterThan(120));
  expect(find.text('停止识别').hitTestable(), findsOneWidget);
  scene.now = scene.now.add(const Duration(seconds: 2));
  mic.emit(40000);
  await tester.pump();
  expect(find.text('声音太小，请靠近音源播放'), findsNothing);
  expect(find.text('正在聆听周围音乐…'), findsOneWidget);
  expect(find.text('00:05'), findsOneWidget);
  scene.now = scene.now.add(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
  expect(find.text('继续聆听以提高准确度…'), findsOneWidget);
  expect(tester.binding.hasScheduledFrame, isTrue);
  mic.emit(80000);
  await _flushCapture(tester);
  expect(find.text('正在识别旋律…'), findsOneWidget);
  expect(tester.binding.hasScheduledFrame, isTrue);
  scene.secondRound.complete(
    const SongRecognitionResult(candidates: [], pcmSeconds: 10, elapsedMs: 87),
  );
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(find.text('未识别到歌曲'), findsOneWidget);
  expect(find.text('请靠近音源播放 5–10 秒原声后再试'), findsOneWidget);
  await tester.tap(find.text('重新识别'));
  await tester.pump();
  expect(mic.starts, 2);
  await tester.tap(find.text('停止识别'));
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(scene.controller.phase, SongRecognitionPhase.idle);
  await tester.tap(find.text('开始识别'));
  await tester.pump();
  expect(mic.starts, 3);
  await tester.tap(find.byTooltip('停止识别'));
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(find.text('轻触开始识别'), findsOneWidget);
}

Future<void> _matched(_Scene scene) async {
  final tester = scene.tester;
  final rig = scene.rig;
  scene.hits = _hits;
  await scene.open();
  scene.mic.emit(80000);
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(rig.audio.playCallCount, 0);
  expect(rig.player.queue, isEmpty);
  expect(find.byType(Artwork), findsNWidgets(4));
  for (final label in [
    '夜航',
    '(Live)',
    '歌手甲',
    '现场专辑',
    '匹配位置 00:30',
    '更多候选',
    '灯塔',
    '录音室版',
    '歌手乙',
    '匹配位置 01:05',
  ]) {
    expect(find.text(label), findsOneWidget);
  }
  expect(find.text('夜航 (Live)'), findsNothing);
  expect(find.text('匹配位置 00:00'), findsNothing);
  expect(find.text('{albumid: 1645030, albumname: 现场专辑}'), findsNothing);
  expect(find.text('匹配位置 01:40'), findsNothing);

  await tester.tap(find.byTooltip('立即播放').last);
  await tester.pumpAndSettle();
  expect(find.text('播放失败，请尝试搜索更多音源'), findsOneWidget);
  expect(rig.audio.playCallCount, 0);
  await tester.tap(find.text('立即播放'));
  await tester.pumpAndSettle();
  expect(rig.player.currentSong?.hash, 'HA');
  expect(rig.audio.playing, isTrue);
  expect(find.text('正在播放《夜航 (Live)》'), findsOneWidget);
  await tester.tap(find.byTooltip('下一首播放').first);
  await tester.pumpAndSettle();
  expect(rig.player.pendingSongs.single.hash, 'HB');
  expect(find.text('已加入待播列表'), findsOneWidget);
  await tester.tap(find.byTooltip('立即播放').first);
  await tester.pumpAndSettle();
  expect(rig.player.currentSong?.hash, 'HB');
  await tester.tap(find.text('下一首播放'));
  await tester.pumpAndSettle();
  expect(rig.player.pendingSongs.single.hash, 'HA');
  await tester.tap(find.text('下一首播放'));
  await tester.pumpAndSettle();
  expect(find.text('已是当前歌曲或已在待播列表中'), findsOneWidget);
  await tester.tap(find.text('搜索更多音源'));
  await tester.tap(find.byTooltip('搜索更多音源').first);
  expect(scene.searches, ['夜航 歌手甲', '灯塔 歌手乙']);
  await tester.tap(find.text('再识一首'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  expect(scene.mic.starts, 2);
  expect(find.text('正在聆听周围音乐…'), findsOneWidget);
}

Future<void> _permissions(_Scene scene) async {
  final tester = scene.tester;
  final mic = scene.mic;
  final settings = <String>[];
  for (final channel in [
    'flutter.baseflow.com/permissions/methods',
    'plugins.flutter.io/url_launcher',
  ]) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      MethodChannel(channel),
      (call) async {
        settings.add(
          call.method == 'launch'
              ? call.arguments['url'] as String
              : call.method,
        );
        return true;
      },
    );
  }
  mic.permission = 'denied';
  await scene.open();
  await tester.pumpAndSettle();
  expect(find.text('需要麦克风权限'), findsOneWidget);
  expect(find.text('前往系统设置'), findsNothing);
  mic.permission = 'permanentlyDenied';
  await tester.tap(find.text('允许麦克风权限并重试'));
  await tester.pumpAndSettle();
  expect(mic.starts, 0);
  await tester.tap(find.text('前往系统设置'));
  await tester.pumpAndSettle();
  expect(
    settings.single,
    tester.view.physicalSize == _desktop
        ? endsWith('?Privacy_Microphone')
        : equals('openAppSettings'),
  );
  mic.permission = 'granted';
  await tester.tap(find.text('重新检测'));
  await tester.pump();
  expect(mic.starts, 1);
  mic.sink.success({'type': 'error', 'message': '麦克风被占用'});
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(find.text('麦克风被占用'), findsOneWidget);
  mic.supported = false;
  await tester.tap(find.text('重试'));
  await tester.pumpAndSettle();
  expect(find.text('当前平台暂不支持麦克风听歌识曲（Android 与 macOS 已支持）'), findsOneWidget);
  await tester.tap(find.text('返回'));
  await tester.pumpAndSettle();
  expect(find.byType(SongRecognitionPage), findsNothing);
}

Future<void> _back(_Scene scene) async {
  final rig = scene.rig;
  final tester = scene.tester;
  await advancePlayback(tester, rig.player.playSong(restoredSong));
  expect(rig.audio.playing, isTrue);
  await scene.open();
  expect(scene.mic.starts, 1);
  expect(rig.audio.playing, isFalse);
  await tester.binding.handlePopRoute();
  await _flushCapture(tester);
  expect(scene.mic.stops, 1, reason: '退场动画结束前必须停录');
  await tester.pumpAndSettle();
  expect(find.byType(SongRecognitionPage), findsNothing);
  expect(rig.player.currentSong?.hash, restoredSong.hash);
  expect(rig.audio.playing, isTrue);
  expect(scene.controller.phase, SongRecognitionPhase.idle);
  await scene.controller.startRecognition();
  expect(scene.mic.starts, 2);
}

Future<void> _restartThenHide(_Scene scene) async {
  final tester = scene.tester;
  final rig = scene.rig;
  await advancePlayback(tester, rig.player.playSong(restoredSong));
  await scene.open();
  // 第一次恢复失败，播放器还在等 200ms 后的重试。
  rig.audio.failFirstPlayAttempt = true;
  await tester.tap(find.byTooltip('停止识别'));
  await _flushCapture(tester);
  await tester.pump(const Duration(milliseconds: 95));
  await tester.tap(find.byTooltip('开始识别'));
  await _flushCapture(tester);
  expect(scene.mic.starts, 2);
  try {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await _flushCapture(tester);
    scene.mic.emit(80000);
    await _flushCapture(tester);
    expect(scene.matches, 0);
    expect(scene.mic.stops, 2);
    expect(scene.controller.phase, SongRecognitionPhase.idle);
    expect(rig.player.isRecognitionActive, isFalse);
  } finally {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }
}

Future<void> _overlappingSessions(_Scene scene) async {
  final tester = scene.tester;
  final rig = scene.rig;
  await advancePlayback(tester, rig.player.playSong(restoredSong));
  final old = SongRecognitionController(
    player: rig.player,
    captureSource: PlatformAudioCaptureSource(),
    provider: scene,
  );
  await old.startRecognition();
  final previous = scene.mic.sessionId;
  await scene.open();
  expect(scene.mic.sessionId, isNot(previous));
  old.dispose();
  await _flushCapture(tester);
  scene.mic.sink.success({
    'type': 'error',
    'sessionId': previous,
    'message': '旧会话错误',
  });
  scene.mic.emit(2400);
  await _flushCapture(tester);
  expect(scene.controller.amplitude, greaterThan(0));
  expect(scene.controller.phase, SongRecognitionPhase.listening);
  expect(rig.player.isRecognitionActive, isTrue);
  expect(rig.audio.playing, isFalse);
  await tester.tap(find.byTooltip('停止识别'));
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(rig.audio.playing, isTrue);
  expect(rig.player.isRecognitionActive, isFalse);
}

Future<void> _windowClosed(_Scene scene) async {
  await scene.open();
  scene.mic.sink.success({
    'type': 'cancelled',
    'code': 'WINDOW_CLOSED',
    'sessionId': scene.mic.sessionId,
    'message': '识曲窗口已关闭',
  });
  await _flushCapture(scene.tester);
  await scene.tester.pumpAndSettle();
  expect(scene.controller.phase, SongRecognitionPhase.idle);
  expect(find.text('识别失败'), findsNothing);
  expect(find.byTooltip('开始识别'), findsOneWidget);
}

Future<void> _leave(_Scene scene) async {
  final tester = scene.tester;
  await scene.open();
  expect(scene.mic.starts, 1);
  final navigator = Toast.navigatorKey.currentState!;
  unawaited(
    navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
  );
  await _flushCapture(tester);
  await tester.pumpAndSettle();
  expect(scene.mic.stops, 1);
  navigator.pop();
  await tester.pumpAndSettle();
  expect(scene.controller.phase, SongRecognitionPhase.idle);

  await tester.tap(find.text('开始识别'));
  await tester.pump();
  expect(scene.mic.starts, 2);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  await _flushCapture(tester);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpAndSettle();
  expect(scene.mic.stops, 2);
  await tester.tap(find.text('开始识别'));
  await tester.pump();
  expect(scene.mic.starts, 3);
  await tester.pumpWidget(const SizedBox.shrink());
  await _flushCapture(tester);
  expect(scene.mic.stops, 3);
  expect(scene.controller.phase, SongRecognitionPhase.idle);
}

Future<void> _tickerModeStopsCapture(_Scene scene) async {
  final tester = scene.tester;
  Widget build(bool enabled) {
    return MaterialApp(
      navigatorKey: Toast.navigatorKey,
      theme: scene.brightness == Brightness.dark
          ? AppTheme.dark()
          : AppTheme.light(),
      home: TickerMode(
        enabled: enabled,
        child: SongRecognitionPage(
          auth: scene.auth,
          player: scene.rig.player,
          controller: scene.controller,
          autoStart: true,
        ),
      ),
    );
  }

  await tester.pumpWidget(build(true));
  await tester.pump(const Duration(milliseconds: 500));
  expect(scene.mic.starts, 1);
  await tester.pumpWidget(build(false));
  await _flushCapture(tester);
  expect(scene.mic.stops, 1);
  expect(scene.controller.phase, SongRecognitionPhase.idle);
}

Future<void> _restrictedPermission(_Scene scene) async {
  scene.mic.permission = 'restricted';
  await scene.open();
  await scene.tester.pumpAndSettle();
  expect(find.text('麦克风受系统限制'), findsOneWidget);
  expect(find.text('当前设备或系统策略限制使用麦克风，无法进行听歌识曲。'), findsOneWidget);
}

Future<void> _unplayableCandidate(_Scene scene) async {
  scene.hits = const [
    SongRecognitionCandidate(
      song: Song(id: 'no-hash', title: '没有音源', artist: '歌手', hash: ''),
      timeOffsetMs: 0,
      rank: 1,
    ),
  ];
  await scene.open();
  scene.mic.emit(80000);
  await _flushCapture(scene.tester);
  await scene.tester.pumpAndSettle();
  expect(find.text('该候选暂无可用音源，请搜索更多音源'), findsOneWidget);
  await scene.tester.tap(find.text('立即播放'));
  await scene.tester.tap(find.text('下一首播放'));
  await scene.tester.pumpAndSettle();
  expect(scene.rig.audio.playCallCount, 0);
  expect(scene.rig.player.pendingSongs, isEmpty);
}
