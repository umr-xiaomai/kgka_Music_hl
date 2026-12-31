import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_lyric/render/lyric_painter.dart';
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
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/lyric_converter.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:kgka_music_hl/ui/pages/settings_page.dart';
import 'package:kgka_music_hl/ui/widgets/car_left_player_panel.dart';
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';
import 'package:kgka_music_hl/ui/widgets/crossfade_artwork.dart';
import 'package:kgka_music_hl/ui/widgets/macos_window_drag_area.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';
import 'package:kgka_music_hl/ui/widgets/player_queue_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AudioHandler extends MusicAudioHandler {
  @override
  Future<void> seek(Duration position) async {}
}

class _TapPlayer extends PlayerController {
  _TapPlayer(MusicApi api) : super(api, _AudioHandler());

  final taps = <String>[];

  @override
  Future<void> togglePlay({PlayOrigin origin = PlayOrigin.userTap}) async {
    taps.add(isPlaying ? '暂停' : '播放');
    isPlaying = !isPlaying;
    notifyListeners();
  }

  @override
  Future<void> previous() async => taps.add('上一首');

  @override
  Future<void> next() async => taps.add('下一首');
}

class _TickerProbe extends StatelessWidget {
  const _TickerProbe(this.onChanged);

  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final enabled = TickerMode.valuesOf(context).enabled;
    WidgetsBinding.instance.addPostFrameCallback((_) => onChanged(enabled));
    return Text(enabled ? 'ticker-on' : 'ticker-off');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channels = [
    'com.ryanheise.just_audio.methods',
    'com.ryanheise.audio_service.client.methods',
    'com.ryanheise.audio_service.handler.methods',
    'kgka_music_hl/audio_effects',
    'kgka_music_hl/super_lyric',
    'kgka_music_hl/bluetooth_lyrics',
    'kgka_music_hl/desktop_lyrics',
  ];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    for (final name in channels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), (call) async {
            if (name == 'com.ryanheise.just_audio.methods') {
              return call.method == 'init'
                  ? {'id': 'player-interaction-test'}
                  : {};
            }
            if (call.method == 'checkPermission') return true;
            if (name == 'kgka_music_hl/super_lyric') return true;
            return null;
          });
    }
  });

  tearDown(() {
    for (final name in channels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), null);
    }
  });

  Future<PlayerController> openPlayer(
    WidgetTester tester, {
    Size size = const Size(412, 915),
    VoidCallback? onClose,
    bool mini = false,
    bool carMode = false,
    bool macFrame = false,
    AnimationController? transition,
    PlayerController Function(MusicApi)? createPlayer,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final theme = ThemeController();
    await theme.setCarModeEnabled(carMode);
    final client = ApiClient();
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService());
    final player =
        createPlayer?.call(api) ?? PlayerController(api, _AudioHandler());
    await player.settingsRestored;
    player.currentSong = Song(
      id: 'song',
      title: '测试',
      artist: '歌手',
      hash: 'test',
    );
    player.duration = const Duration(minutes: 3);
    player.lyrics = List.generate(
      60,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Line $i',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        builder: macFrame
            ? (context, child) => MacosWindowFrame(child: child!)
            : null,
        home: mini
            ? Scaffold(
                body: MiniPlayer(player: player, auth: auth),
              )
            : PlayerPage(
                player: player,
                auth: auth,
                onClose: onClose,
                transition: transition,
              ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() {
      player.dispose();
      auth.dispose();
      theme.dispose();
      client.close();
    });
    return player;
  }

  Future<({PlayerController player, FocusNode trigger})> openShell(
    WidgetTester tester, {
    required bool carMode,
    FocusNode? trigger,
  }) async {
    tester.view.physicalSize = carMode
        ? const Size(1280, 800)
        : const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService())
      ..session = const LoginSession(userId: 'test', token: 'test')
      ..isRestoring = false;
    final theme = ThemeController();
    await theme.setCarModeEnabled(carMode);
    final service = DownloadService();
    final downloads = DownloadController(service, api);
    final localMusic = LocalMusicController(autoInit: false);
    final player = _TapPlayer(api);
    await player.settingsRestored;
    player.currentSong = const Song(
      id: 'shell-song',
      title: '测试',
      artist: '歌手',
      hash: 'shell-test',
    );
    player.duration = const Duration(minutes: 3);
    player.notifyListeners();
    final focus = trigger ?? FocusNode(debugLabel: 'player-trigger');
    if (trigger == null) addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Focus(
          focusNode: focus,
          autofocus: true,
          child: AppShell(
            api: api,
            auth: auth,
            player: player,
            cache: CacheService(),
            downloads: downloads,
            theme: theme,
            localMusic: localMusic,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() async {
      player.dispose();
      auth.dispose();
      theme.dispose();
      downloads.dispose();
      service.dispose();
      localMusic.dispose();
      client.close();
    });
    return (player: player, trigger: focus);
  }

  for (final (key, modifier, page) in [
    (LogicalKeyboardKey.keyF, LogicalKeyboardKey.metaLeft, SearchPage),
    (LogicalKeyboardKey.comma, LogicalKeyboardKey.metaLeft, SettingsPage),
  ]) {
    testWidgets('播放器关闭后 $key 路由焦点不回到旧触发节点', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final shell = await openShell(tester, carMode: false);
        expect(FocusManager.instance.primaryFocus, same(shell.trigger));
        await tester.tap(find.byTooltip('全屏歌词'));
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();

        expect(find.byType(page), findsOneWidget);
        expect(FocusManager.instance.primaryFocus, isNot(same(shell.trigger)));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('车机播放器浮层覆盖内层路由时隔离 TickerMode，收起后恢复', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final shell = await openShell(tester, carMode: true);
      final ticker = ValueNotifier<bool?>(null);
      addTearDown(ticker.dispose);
      final innerNavigator = tester.state<NavigatorState>(
        find.byType(Navigator).last,
      );
      innerNavigator.push(
        MaterialPageRoute<void>(
          builder: (_) => _TickerProbe((enabled) => ticker.value = enabled),
        ),
      );
      await tester.pumpAndSettle();
      expect(ticker.value, isTrue);

      final artwork = find.descendant(
        of: find.byType(CarLeftPlayerPanel),
        matching: find.byType(CrossfadeArtwork),
      );
      await tester.tap(artwork.hitTestable());
      await tester.pumpAndSettle();
      expect(ticker.value, isFalse);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(ticker.value, isTrue);
      expect(shell.player.currentSong, isNotNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('播放页同曲更新资源和封面时，前景和背景同步收到新地址', (tester) async {
    final player = await openPlayer(tester);
    const updated = Song(
      id: 'song',
      title: '测试',
      artist: '歌手',
      hash: 'test',
      albumAudioId: 'new-audio',
      coverUrl: 'https://example.invalid/new.png',
    );
    player.currentSong = updated;
    player.notifyListeners();
    await tester.pump();
    expect(
      tester.widget<ArtworkBackground>(find.byType(ArtworkBackground)).song,
      same(updated),
    );
    expect(
      tester.widget<CrossfadeArtwork>(find.byType(CrossfadeArtwork)).song,
      same(updated),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> swipe(WidgetTester tester, double dx) async {
    await tester.drag(find.byType(PageView).first, Offset(dx, 0));
    await tester.pumpAndSettle();
  }

  final view = find.byType(BlurredLyricView);

  bool lyricWaveActive(WidgetTester tester) {
    for (final w in tester.widgetList<CustomPaint>(
      find.descendant(of: view, matching: find.byType(CustomPaint)),
    )) {
      final p = w.painter;
      if (p != null && p.runtimeType.toString().contains('StaticBlurred')) {
        if ((p as dynamic).waveParams != null) return true;
      }
    }
    return false;
  }

  testWidgets('歌词页可见时切歌不误触发换句波浪，落位后换句恢复波浪', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    await player.seek(const Duration(seconds: 60));
    await tester.pumpAndSettle();
    await swipe(tester, -340);
    expect(view, findsOneWidget);
    await player.seek(const Duration(seconds: 60));
    await tester.pumpAndSettle();

    // 切歌：新歌词行距 5s，进度归零；中间 activeIndex 变化不得触发换句波浪。
    player.currentSong = const Song(
      id: 'song-2',
      title: '第二首',
      artist: '歌手',
      hash: 'test-2',
    );
    player.lyrics = List.generate(
      40,
      (i) => LyricLine(
        time: Duration(seconds: i * 5),
        text: '新歌 Line $i',
      ),
    );
    player.position = Duration.zero;
    player.notifyListeners();
    var waveSeen = false;
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 32));
      waveSeen = waveSeen || lyricWaveActive(tester);
    }
    await tester.pumpAndSettle();
    expect(waveSeen, isFalse, reason: '切歌过程中的同步行号变化不应触发换句波浪');

    // 落位后下一次换句仍走正常波浪。
    final controller = tester.widget<BlurredLyricView>(view).controller;
    final current = controller.activeIndexNotifiter.value;
    controller.setProgress(Duration(seconds: (current + 1) * 5));
    await tester.pump(const Duration(milliseconds: 16));
    expect(lyricWaveActive(tester), isTrue);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('歌词页不可见时切歌再进入，直接落位且后续第一次换句走波浪', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    await player.seek(const Duration(seconds: 30));
    await tester.pumpAndSettle();

    // 停留在封面页（歌词页不可见）时切歌并换一份不同行距的歌词。
    player.currentSong = const Song(
      id: 'song-hidden',
      title: '隐藏时切歌',
      artist: '歌手',
      hash: 'test-hidden',
    );
    player.lyrics = List.generate(
      40,
      (i) => LyricLine(
        time: Duration(seconds: i * 4),
        text: '新歌 Line $i',
      ),
    );
    player.position = const Duration(seconds: 44); // index 11
    player.notifyListeners();
    await tester.pumpAndSettle();

    await swipe(tester, -340);
    expect(view, findsOneWidget);
    await tester.pumpAndSettle();
    expect(lyricWaveActive(tester), isFalse, reason: '进入歌词页应直接落位当前句，不播换句波浪');
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.activeIndexNotifiter.value, 11);

    // 进入后的第一次自然换句应正常走波浪。
    controller.setProgress(const Duration(seconds: 48)); // index 12
    await tester.pump(const Duration(milliseconds: 16));
    expect(lyricWaveActive(tester), isTrue, reason: '进入歌词页后的第一次换句应有波浪动画');
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('播放追上预选双语长句时，正文与高亮的字号、换行保持一致', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    player.lyrics = List.generate(
      12,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: i == 4
            ? "Samsara is over we're ready for the new life"
            : 'Line $i',
        translation: '第 $i 句',
      ),
    );
    await player.seek(const Duration(milliseconds: 11700));
    await swipe(tester, -310);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    player.isPlaying = true;
    player.notifyListeners();
    await tester.pump();
    await tester.drag(view, const Offset(0, -124));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(controller.selectedIndexNotifier.value, 4);
    expect(controller.activeIndexNotifiter.value, 3);

    player.position = const Duration(seconds: 12);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.activeIndexNotifiter.value, 4);
    expect(controller.isSelectingNotifier.value, isTrue);
    expect(controller.selectedIndexNotifier.value, 4);
    final layer = find.descendant(
      of: view,
      matching: find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is LyricPainter,
      ),
    );
    final paint = tester.widget<CustomPaint>(layer).painter! as LyricPainter;
    final metric = paint.layout.metrics[4];
    expect(metric.activeHeight, greaterThan(metric.height));
    final canvas = TestRecordingCanvas();
    paint.paint(canvas, tester.getSize(layer));
    final paragraphs = [
      for (final call in canvas.invocations)
        if (call.invocation.memberName == #drawParagraph)
          call.invocation.positionalArguments.first as ui.Paragraph,
    ];
    expect(paragraphs.first.height, metric.activeTextPainter.height);
    player.isPlaying = false;
    player.notifyListeners();
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('竖屏双语长句换行后高亮连续，切句与暂停缩放保持定位', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    const text = 'one two three four five six seven eight nine';
    player.lyrics = List.generate(12, (i) {
      final time = Duration(seconds: i * 3);
      return LyricLine(
        time: time,
        text: text,
        translation: '第 $i 句',
        words: [
          LyricWord(
            text: text,
            time: time,
            duration: const Duration(seconds: 3),
          ),
        ],
      );
    });
    await player.seek(const Duration(seconds: 9));
    await swipe(tester, -310);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    final state = tester.state(view) as dynamic;
    expect(state.layout.metrics[3].activeMetrics.length, greaterThan(1));
    final double width = state.layout.metrics[3].words.first.highlightWidth;
    expect(width, greaterThan(0));

    player.isPlaying = true;
    player.notifyListeners();
    await tester.pump();
    for (var step = 1; step <= 12; step++) {
      player.position = Duration(milliseconds: 9000 + step * 250);
      await tester.pump(const Duration(milliseconds: 250));
      if (step < 12) {
        expect(controller.activeIndexNotifiter.value, 3);
        expect(
          state.activeHighlightWidthNotifier.value,
          closeTo(width * step / 12, .1),
        );
      }
    }
    expect(controller.activeIndexNotifiter.value, 4);
    final double before = state.scrollY;
    for (var frame = 1; frame <= 32; frame++) {
      player.position = Duration(milliseconds: 12000 + frame * 16);
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.activeIndexNotifiter.value, 4);
      expect(
        state.activeHighlightWidthNotifier.value,
        closeTo(width * frame * 16 / 3000, .1),
      );
    }
    expect(state.scrollY, greaterThan(before));
    player.isPlaying = false;
    player.notifyListeners();
    await tester.pumpAndSettle();
    final position = player.position;
    await tester.drag(view, const Offset(0, -310));
    await tester.pumpAndSettle();
    final selected = controller.selectedIndexNotifier.value;
    expect(selected, greaterThan(4));
    await tester.tap(find.byTooltip('放大歌词'));
    await tester.pumpAndSettle();
    expect(controller.selectedIndexNotifier.value, selected);
    await tester.tap(find.byTooltip('回到当前歌词'));
    await tester.pumpAndSettle();
    expect(controller.isSelectingNotifier.value, isFalse);
    expect(controller.activeIndexNotifiter.value, 4);
    expect(player.position, position);
    expect(player.isPlaying, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('暂停时调整补偿，封面和歌词页同步换行且不改变播放进度', (tester) async {
    final player = await openPlayer(tester);
    const position = Duration(milliseconds: 30100);
    await player.seek(position);
    await tester.pumpAndSettle();
    expect(find.text('Line 10', findRichText: true), findsOneWidget);
    await player.setLyricOffsetMs(500);
    await tester.pumpAndSettle();
    expect(find.text('Line 9', findRichText: true), findsOneWidget);
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.activeIndexNotifiter.value, 9);
    await player.setLyricOffsetMs(0);
    await tester.pumpAndSettle();
    expect(controller.activeIndexNotifiter.value, 10);
    expect(player.position, position);
    expect(player.isPlaying, isFalse);
  });

  testWidgets('暂停时切页、跳转和返回封面都同步当前歌词', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.activeIndexNotifiter.value, 20);
    await player.seek(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(controller.activeIndexNotifiter.value, 10);
    await swipe(tester, 340);
    expect(find.text('Line 10', findRichText: true), findsOneWidget);
    expect(player.isPlaying, isFalse);
  });
  testWidgets('暂停浏览不回弹，点击选中时间立即跳转并保持暂停', (tester) async {
    final player = await openPlayer(tester);
    await player.setLyricOffsetMs(500);
    await player.seek(const Duration(seconds: 61));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    await tester.drag(view, const Offset(0, -210));
    await tester.pumpAndSettle();
    final selected = controller.selectedIndexNotifier.value;
    expect(selected, greaterThan(20));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(controller.selectedIndexNotifier.value, selected);
    expect(controller.activeIndexNotifiter.value, 20);
    expect(player.position, const Duration(seconds: 61));
    expect(find.byTooltip('继续播放'), findsOneWidget);
    final jump = find.byTooltip(
      '跳转到 ${formatDuration(Duration(seconds: selected * 3, milliseconds: 500))}',
    );
    expect(jump, findsOneWidget);
    await tester.tap(jump);
    await tester.pumpAndSettle();
    expect(controller.isSelectingNotifier.value, isFalse);
    expect(controller.activeIndexNotifiter.value, selected);
    expect(player.position, Duration(seconds: selected * 3, milliseconds: 500));
    expect(player.isPlaying, isFalse);
  });

  testWidgets('点歌词文字跳转、点右侧空白切换控件不误跳、回到当前只移动视口', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(seconds: 60));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    // 左下角 A- / A+ 保持原版左对齐紧凑排布。
    final decreaseRect = tester.getRect(find.byTooltip('缩小歌词'));
    final increaseRect = tester.getRect(find.byTooltip('放大歌词'));
    expect(decreaseRect.left, lessThan(40));
    expect(increaseRect.left - decreaseRect.right, closeTo(8, 2));

    await tester.drag(view, const Offset(0, 220));
    await tester.pumpAndSettle();
    final revision = player.seekRevision;
    await tester.tap(find.byTooltip('回到当前歌词'));
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(controller.isSelectingNotifier.value, isFalse);

    // 点击右侧空白区切换底部控件显隐，不触发误跳转。
    final rect = tester.getRect(view);
    final rightEmpty = Offset(rect.right - 16, rect.top + rect.height * 0.43);
    await tester.tapAt(rightEmpty);
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: find.byTooltip('缩小歌词'),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      0.0,
    );
    await tester.tapAt(rightEmpty);
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: find.byTooltip('缩小歌词'),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      1.0,
    );

    await tester.drag(view, const Offset(0, -180));
    await tester.pumpAndSettle();
    final target = controller.selectedIndexNotifier.value;
    await tester.tapAt(Offset(rect.left + 48, rect.top + rect.height * 0.43));
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision + 1);
    expect(player.position, Duration(seconds: target * 3));
    expect(controller.isSelectingNotifier.value, isFalse);
  });

  testWidgets('车机歌词跳转叠加补偿，负值不越过开头', (tester) async {
    final player = await openPlayer(
      tester,
      size: const Size(1280, 720),
      carMode: true,
    );
    await player.setLyricOffsetMs(500);
    await player.seek(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    final lyricFinder = find.byWidgetPredicate(
      (w) => w is LyricView || w is BlurredLyricView,
    );
    final lyricWidget = tester.widget(lyricFinder);
    final controller = lyricWidget is LyricView
        ? lyricWidget.controller
        : (lyricWidget as BlurredLyricView).controller;
    controller.notifyEvent(LyricEvent.tapLine, 10);
    await tester.pumpAndSettle();
    expect(player.position, const Duration(milliseconds: 30500));
    await player.setLyricOffsetMs(-500);
    controller.notifyEvent(LyricEvent.tapLine, 0);
    await tester.pumpAndSettle();
    expect(player.position, Duration.zero);
  });

  for (final tapBlank in [false, true]) {
    testWidgets('播放中浏览继续更新当前行，停止浏览后恢复跟随（点击空白 $tapBlank）', (tester) async {
      final player = await openPlayer(tester);
      await player.seek(const Duration(seconds: 60));
      await swipe(tester, -340);
      final controller = tester.widget<BlurredLyricView>(view).controller;
      player.isPlaying = true;
      await player.seek(const Duration(seconds: 60));
      await tester.pump();
      await tester.drag(view, const Offset(0, 230));
      await tester.pump(const Duration(milliseconds: 500));
      player.position = const Duration(seconds: 66);
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(controller.activeIndexNotifiter.value, 22);
      expect(controller.selectedIndexNotifier.value, isNot(22));
      if (tapBlank) {
        final rect = tester.getRect(view);
        final revision = player.seekRevision;
        await tester.tapAt(
          Offset(rect.right - 18, rect.top + rect.height * .23),
        );
        await tester.pump();
        // 点右侧空白只切换控件显隐，不跳转也不退出浏览。
        expect(player.seekRevision, revision);
        expect(controller.isSelectingNotifier.value, isTrue);
      }
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(controller.selectedIndexNotifier.value, 22);
      player.isPlaying = false;
      await player.seek(const Duration(seconds: 66));
      await tester.pumpAndSettle();
    });
  }

  final cover = find.byWidgetPredicate(
    (w) => w is Hero && w.tag == 'player_cover',
  );
  for (final size in [const Size(360, 784), const Size(360, 640)]) {
    testWidgets('切歌准备、暂无歌词和歌词到达时封面位置与大小稳定 $size', (tester) async {
      final player = await openPlayer(tester, size: size);
      final bounds = tester.getRect(cover);
      player.currentSong = const Song(
        id: 'next',
        hash: 'next',
        title: '下一曲',
        artist: '歌手',
      );
      player.lyrics = const [];
      player.isPreparing = true;
      player.notifyListeners();
      await tester.pump();
      expect(find.text('歌词加载中...'), findsOneWidget);
      expect(tester.getRect(cover), bounds);

      player.isPreparing = false;
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      expect(find.text('暂无歌词'), findsWidgets);
      expect(tester.getRect(cover), bounds);

      player.lyrics = [LyricLine(time: Duration.zero, text: '晚风')];
      player.notifyListeners();
      await tester.pump();
      expect(tester.getRect(cover), bounds);
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pumpAndSettle();
      expect(tester.getRect(cover), bounds);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets('主歌词与副行靠封面左边缘对齐，超宽歌词从行首滚动', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    const long = '沿着街角走向下一站等月光把远方的树影点亮';
    player.lyrics = [
      LyricLine(time: Duration.zero, text: '晚风', translation: 'Evening breeze'),
      LyricLine(time: const Duration(seconds: 3), text: long),
      LyricLine(time: const Duration(seconds: 6), text: '下一句'),
    ];
    player.notifyListeners();
    await tester.pumpAndSettle();
    final left = tester.getTopLeft(cover).dx;
    expect(tester.getTopLeft(find.text('晚风')).dx, closeTo(left, .1));
    expect(
      tester.getTopLeft(find.text('Evening breeze')).dx,
      closeTo(left, .1),
    );
    await player.seek(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text(long)).dx, closeTo(left, .1));
    expect(tester.getTopLeft(find.text('下一句')).dx, closeTo(left, .1));

    tester.view.physicalSize = const Size(420, 580);
    await tester.pumpAndSettle();
    final resizedLeft = tester.getTopLeft(cover).dx;
    expect(tester.getTopLeft(find.text(long)).dx, closeTo(resizedLeft, .1));
    expect(tester.getTopLeft(find.text('下一句')).dx, closeTo(resizedLeft, .1));
    player.isPlaying = true;
    player.notifyListeners();
    await tester.pump();
    player.position = const Duration(milliseconds: 4500);
    await tester.pump(const Duration(milliseconds: 1500));
    expect(tester.getTopLeft(find.text(long)).dx, lessThan(resizedLeft));
    player.position = const Duration(milliseconds: 5800);
    await tester.pump(const Duration(milliseconds: 1300));
    expect(
      tester.getTopRight(find.text(long)).dx,
      closeTo(tester.getTopRight(cover).dx, .1),
    );
    player.isPlaying = false;
    player.notifyListeners();
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('封面长句跟随补偿后的进度，暂停、回拖、换句不沿用旧位置', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    const long = '一二三四五六七八九十一二三四五六七八九十';
    const translation = 'A long translation that also exceeds the cover width';
    player.lyrics = const [
      LyricLine(
        time: Duration.zero,
        text: long,
        translation: translation,
        duration: Duration(seconds: 6),
      ),
      LyricLine(time: Duration(seconds: 2), text: '短句'),
    ];
    await player.setLyricOffsetMs(500);
    await player.seek(const Duration(milliseconds: 2350));
    await tester.pumpAndSettle();
    final bounds = tester.getRect(cover);
    for (final text in [long, translation]) {
      expect(tester.getTopRight(find.text(text)).dx, closeTo(bounds.right, .1));
    }
    await player.seek(const Duration(milliseconds: 1500));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text(long)).dx, closeTo(bounds.center.dx, .1));
    await tester.pump(const Duration(seconds: 4));
    expect(tester.getCenter(find.text(long)).dx, closeTo(bounds.center.dx, .1));
    await player.seek(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text(long)).dx, closeTo(bounds.left, .1));
    await player.seek(const Duration(milliseconds: 2500));
    await tester.pumpAndSettle();
    expect(find.text(long), findsNothing);
    expect(tester.getTopLeft(find.text('短句')).dx, closeTo(bounds.left, .1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('封面逐字长句跟随快唱、停顿和末词，回拖后回到行首', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    const first = '一二三四五六七八九十一二三四五六七八九十';
    const last = '一二三四五六七八九十';
    player.lyrics = const [
      LyricLine(
        time: Duration.zero,
        text: first + last,
        words: [
          LyricWord(
            text: first,
            time: Duration.zero,
            duration: Duration(seconds: 1),
          ),
          LyricWord(
            text: last,
            time: Duration(seconds: 3),
            duration: Duration(seconds: 1),
          ),
        ],
      ),
      LyricLine(time: Duration(seconds: 4), text: '下一句'),
    ];
    Future<double> scrollAt(int ms) async {
      await player.seek(Duration(milliseconds: ms));
      await tester.pumpAndSettle();
      final preview = find
          .ancestor(of: find.text('下一句'), matching: find.byType(Column))
          .first;
      final layer = find.descendant(
        of: preview,
        matching: find.byType(CustomPaint),
      );
      final canvas = TestRecordingCanvas();
      final size = tester.getSize(layer);
      expect(size.width, closeTo(tester.getSize(cover).width, .1));
      tester.widget<CustomPaint>(layer).painter!.paint(canvas, size);
      final calls = canvas.invocations.map((call) => call.invocation);
      final dx =
          calls
                  .firstWhere((call) => call.memberName == #translate)
                  .positionalArguments
                  .first
              as double;
      final paragraph =
          calls
                  .firstWhere((call) => call.memberName == #drawParagraph)
                  .positionalArguments
                  .first
              as ui.Paragraph;
      return -dx / (paragraph.longestLine - size.width);
    }

    final fast = await scrollAt(1000);
    expect(fast, greaterThan(.5));
    expect(await scrollAt(2900), closeTo(fast, .001));
    expect(await scrollAt(3900), closeTo(1, .001));
    expect(await scrollAt(0), closeTo(0, .001));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  void expectLyricInsets(WidgetTester tester, double width, double inset) {
    final layers = find.descendant(
      of: view,
      matching: find.byType(CustomPaint),
    );
    expect(layers, findsNWidgets(2));
    for (var i = 0; i < 2; i++) {
      final rect = tester.getRect(layers.at(i));
      expect(rect.left, closeTo(inset, .1));
      expect(rect.right, closeTo(width - inset, .1));
    }
  }

  for (final (platform, size, coverWidth) in [
    (TargetPlatform.android, const Size(800, 1280), 400.0),
    (TargetPlatform.iOS, const Size(768, 1024), 400.0),
    (TargetPlatform.macOS, const Size(840, 1050), 400.0),
    (TargetPlatform.windows, const Size(480, 920), 355.2),
    (TargetPlatform.linux, const Size(800, 1000), 400.0),
  ]) {
    testWidgets('平板及桌面竖窗保留原版歌词边距 $platform $size', (tester) async {
      await openPlayer(tester, size: size);
      expect(tester.getSize(cover).width, closeTo(coverWidth, .1));
      for (final line in ['Line 0', 'Line 1']) {
        final label = find.text(line);
        expect(tester.getTopLeft(label).dx, closeTo(28, .1));
        final viewport = find
            .ancestor(
              of: label,
              matching: find.byWidgetPredicate(
                (w) => w is Flow && w.clipBehavior != Clip.none,
              ),
            )
            .first;
        expect(tester.getSize(viewport).width, closeTo(size.width - 56, .1));
      }
      await swipe(tester, -size.width * .8);
      expectLyricInsets(tester, size.width, 40);
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('竖屏窗口跨越平板分界时两页同步切换宽度', (tester) async {
    await openPlayer(tester, size: const Size(599, 1000));
    expect(
      tester.getTopLeft(find.text('Line 0')).dx,
      tester.getTopLeft(cover).dx,
    );
    await swipe(tester, -480);
    expectLyricInsets(tester, 599, 599 * .075);
    tester.view.physicalSize = const Size(600, 1000);
    await tester.pumpAndSettle();
    expectLyricInsets(tester, 600, 40);
    await swipe(tester, 480);
    expect(tester.getTopLeft(find.text('Line 0')).dx, closeTo(28, .1));
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(tester.getSize(cover).width, closeTo(312, .1));
    expect(tester.getTopLeft(find.text('Line 0')).dx, closeTo(39, .1));
    await swipe(tester, -320);
    expectLyricInsets(tester, 390, 390 * .075);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final size in [
    const Size(360, 784),
    const Size(360, 800),
    const Size(412, 915),
    const Size(448, 997),
  ]) {
    testWidgets('长屏封面、评论、播控及第二页歌词排版 $size', (tester) async {
      await openPlayer(tester, size: size);
      final artwork = tester.getSize(cover);
      expect(artwork.height, artwork.width);
      expect(artwork.width, closeTo(size.width * .8, .1));
      expect(tester.getTopLeft(cover).dx, closeTo(size.width * .1, .1));
      final play = tester.getCenter(find.byTooltip('播放').first);
      expect(play.dy / size.height, inInclusiveRange(.81, .90));
      // 评论按钮紧贴进度条上方且与进度条右缘对齐，无多余中段空档。
      final commentRect = tester.getRect(find.byTooltip('查看评论'));
      final sliderRect = tester.getRect(find.byType(Slider).first);
      expect(sliderRect.top - commentRect.bottom, lessThan(24));
      expect((commentRect.right - sliderRect.right).abs(), lessThan(8));

      await swipe(tester, -size.width * .8);
      expectLyricInsets(tester, size.width, size.width * .075);
      expect(find.byTooltip('放大歌词').hitTestable(), findsOneWidget);
      expect(find.byTooltip('继续播放').hitTestable(), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final size in [const Size(320, 568), const Size(240, 240)]) {
    testWidgets('小屏可操作播控并切换歌词 $size', (tester) async {
      await openPlayer(tester, size: size);
      await tester.ensureVisible(find.byTooltip('播放').first);
      await tester.pumpAndSettle();
      expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
      await swipe(tester, -size.width * .8);
      expect(find.byTooltip('继续播放').hitTestable(), findsOneWidget);
    });
  }

  final panel = find.byWidgetPredicate(
    (w) => w is LyricView || w is BlurredLyricView,
  );
  LyricController controllerOf(WidgetTester tester) {
    final widget = tester.widget(panel);
    return widget is LyricView
        ? widget.controller
        : (widget as BlurredLyricView).controller;
  }

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
  ]) {
    testWidgets('$platform 暂停上滑后快速切歌，新歌词出现时立即跟随新曲', (tester) async {
      final desktop =
          platform == TargetPlatform.macOS ||
          platform == TargetPlatform.windows;
      final player = await openPlayer(
        tester,
        size: desktop ? const Size(1080, 720) : const Size(412, 915),
      );
      if (!desktop) await swipe(tester, -340);
      await player.seek(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      await tester.drag(panel, const Offset(0, -240));
      await tester.pump();
      expect(controllerOf(tester).isSelectingNotifier.value, isTrue);
      expect(controllerOf(tester).selectedIndexNotifier.value, greaterThan(20));

      // 切歌先清空歌词，再异步加载，期间歌词视图会被移出组件树。
      player.currentSong = Song(
        id: 'next',
        title: '下一首',
        artist: '歌手',
        hash: 'next',
      );
      player.lyrics = const [];
      player.position = Duration.zero;
      player.notifyListeners();
      await tester.pump();
      expect(panel, findsNothing);
      player.lyrics = List.generate(
        4,
        (i) => LyricLine(
          time: Duration(seconds: i * 3),
          text: '新歌 $i',
        ),
      );
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final controller = controllerOf(tester);
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(find.byTooltip('回到当前歌词'), findsNothing);
      expect(controller.activeIndexNotifiter.value, 0);
      expect(controller.selectedIndexNotifier.value, 0);
      final state = tester.state(panel) as dynamic;
      expect(state.scrollY, closeTo(state.calcActiveLineOffsetY(), .01));
      player.position = const Duration(seconds: 3);
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.activeIndexNotifiter.value, 1);
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(platform));
  }

  group('macOS 分栏歌词', () {
    void expectLineCentered(WidgetTester tester, int index, Rect art) {
      expect(controllerOf(tester).activeIndexNotifiter.value, index);
      final state = tester.state(panel) as dynamic;
      final line =
          state.layout.lineOffsetY(index, index, 0.0, MainAxisAlignment.center)
              as double;
      final y = tester.getTopLeft(panel).dy + line - (state.scrollY as double);
      expect(
        art.center.dy,
        closeTo(y, 1),
        reason: '${tester.view.physicalSize}',
      );
    }

    testWidgets('首句和末句同样居中，切歌和双语选句时底栏不跳动', (tester) async {
      final player = await openPlayer(
        tester,
        size: const Size(840, 580),
        macFrame: true,
      );
      final cover = find.byKey(PlayerPage.landscapeCoverKey);
      final play = find.byTooltip('播放');
      final initialArt = tester.getRect(cover);
      final initialPlay = tester.getRect(play);
      expectLineCentered(tester, 0, initialArt);
      player.currentSong = const Song(
        id: 'other',
        title: '另一首歌',
        artist: '歌手',
        hash: 'other',
      );
      player.lyrics = const [];
      player.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('暂无歌词'), findsOneWidget);
      expect(find.text('测试'), findsNothing);
      expect(
        tester.getBottomLeft(find.text('另一首歌')).dy,
        lessThan(initialArt.top),
      );
      expect(tester.getRect(cover), initialArt);
      expect(tester.getRect(play), initialPlay);
      expect(find.byTooltip('缩小歌词'), findsNothing);
      player.lyrics = List.generate(
        6,
        (i) => LyricLine(
          time: Duration(seconds: i * 3),
          text: 'Verse $i',
          translation: '第 $i 句的翻译',
        ),
      );
      await player.setPlayerGameEnabled(true);
      await player.seek(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('放大歌词'));
      await tester.pumpAndSettle();
      expectLineCentered(tester, 5, initialArt);
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(panel),
          scrollDelta: const Offset(0, -110),
        ),
      );
      await tester.pumpAndSettle();
      for (final label in ['回到当前歌词', '音乐游戏', '查看评论', '播放列表']) {
        expect(find.byTooltip(label).hitTestable(), findsOneWidget);
      }
      expect(tester.getRect(cover), initialArt);
      expect(tester.getRect(play), initialPlay);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('缩放窗口时封面与唱句居中对齐，进度和播控跨栏且歌词工具不遮挡正文', (tester) async {
      final player = await openPlayer(
        tester,
        size: const Size(1059, 708),
        macFrame: true,
      );
      await player.seek(const Duration(seconds: 90));
      for (final size in const [
        Size(1059, 708),
        Size(840, 580),
        Size(1440, 900),
        Size(1536, 640),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        final art = tester.getRect(find.byKey(PlayerPage.landscapeCoverKey));
        final lyric = tester.getRect(panel);
        final back = tester.getRect(find.byTooltip('返回'));
        final title = tester.getRect(find.text('测试'));
        final artist = tester.getRect(find.text('歌手').hitTestable());
        expect(title.left, greaterThan(back.right));
        expect(title.left, lessThan(art.center.dx));
        expect(title.center.dy, inInclusiveRange(back.top, back.center.dy));
        expect(artist.left, closeTo(title.left, 1));
        expect(artist.center.dy, inInclusiveRange(back.center.dy, back.bottom));
        expectLineCentered(tester, 30, art);
        expect(art.width, closeTo(art.height, .1));
        expect(art.right, lessThan(lyric.left));
        final slider = tester.getRect(find.byType(Slider).hitTestable());
        expect(slider.top, greaterThan(lyric.bottom));
        expect(slider.width, greaterThan(size.width * .7));
        final play = tester.getRect(find.byTooltip('播放').hitTestable());
        expect(play.center.dx, closeTo(size.width / 2, 1));
        expect(play.top, greaterThan(slider.bottom));
        expect(
          tester.getTopLeft(find.byTooltip('缩小歌词')).dy,
          greaterThan(lyric.bottom),
        );
        expect(find.byTooltip('查看评论').hitTestable(), findsOneWidget);
        expect(
          tester.getTopLeft(find.byTooltip('返回')).dy,
          greaterThanOrEqualTo(32),
        );
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('暂停微调跨句、补偿与大幅跳转在首帧定位到当前行', (tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      final state = tester.state(panel) as dynamic;
      final controller = controllerOf(tester);
      void expectAligned(int index) {
        expect(controller.activeIndexNotifiter.value, index);
        expect(state.scrollY, closeTo(state.calcActiveLineOffsetY(), .01));
      }

      await player.seek(const Duration(milliseconds: 9010));
      await tester.pump();
      expectAligned(3);
      await player.seek(const Duration(milliseconds: 8910));
      await tester.pump();
      expectAligned(2);
      await player.setLyricOffsetMs(-100);
      await tester.pump();
      expectAligned(3);
      expect(player.position.inMilliseconds, 8910);
      expect(player.isPlaying, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('自然换句在下一短句前完成，播放中跳转立即居中', (tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      final state = tester.state(panel) as dynamic;
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      player.position = const Duration(seconds: 3);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 130));
      expect(state.scrollY, closeTo(state.calcActiveLineOffsetY(), .01));
      await player.seek(const Duration(seconds: 87));
      await tester.pump();
      expect(state.scrollY, closeTo(state.calcActiveLineOffsetY(), .01));
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('浏览选中当前句时保留逐字高亮与未唱部分的对比', (tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      player.lyrics = const [
        LyricLine(
          time: Duration.zero,
          text: 'Testing',
          words: [
            LyricWord(
              text: 'Testing',
              time: Duration.zero,
              duration: Duration(seconds: 3),
            ),
          ],
        ),
      ];
      await player.seek(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(panel),
          scrollDelta: const Offset(0, 9),
        ),
      );
      await tester.pumpAndSettle();
      final paint =
          tester
                  .widget<CustomPaint>(
                    find.descendant(
                      of: panel,
                      matching: find.byWidgetPredicate(
                        (w) => w is CustomPaint && w.painter is LyricPainter,
                      ),
                    ),
                  )
                  .painter!
              as LyricPainter;
      expect(paint.isSelecting, isTrue);
      final line = paint.layout.metrics.first;
      expect(
        paint.activeHighlightWidth,
        closeTo(line.words!.first.highlightWidth / 2, .01),
      );
      // 对比同一行处于选中区域内外时绘制出的文字，左侧标记位于画布外。
      Future<Uint8List> render(bool selected) async {
        final recorder = ui.PictureRecorder();
        paint.drawLine(
          Canvas(recorder),
          line,
          const Size(400, 80),
          0,
          selected,
        );
        final picture = recorder.endRecording();
        final image = await picture.toImage(400, 80);
        final pixels = await image.toByteData();
        image.dispose();
        picture.dispose();
        return pixels!.buffer.asUint8List();
      }

      await tester.runAsync(() async {
        final normal = await render(false);
        final selected = await render(true);
        expect(normal.any((pixel) => pixel != 0), isTrue);
        expect(listEquals(selected, normal), isTrue);
      });
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('逐字高亮随音频时间推进，连续帧不积压动画', (tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      player.lyrics = const [
        LyricLine(
          time: Duration.zero,
          text: 'Testing',
          words: [
            LyricWord(
              text: 'Testing',
              time: Duration.zero,
              duration: Duration(seconds: 3),
            ),
          ],
        ),
      ];
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      await tester.pump();
      final state = tester.state(panel) as dynamic;
      final double width =
          state.layout.metrics.first.words.first.highlightWidth;
      expect(width, greaterThan(0));
      for (var frame = 1; frame <= 150; frame++) {
        player.position = Duration(milliseconds: frame * 16);
        await tester.pump(const Duration(milliseconds: 16));
        if (frame % 50 == 0) {
          final double actual = state.activeHighlightWidthNotifier.value;
          expect(actual / width, closeTo(frame * 16 / 3000, 0.02));
        }
      }
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    Future<PlayerController> bilingual(WidgetTester tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      player.lyrics = List.generate(
        60,
        (i) => LyricLine(
          time: Duration(seconds: i * 3),
          text: 'Verse $i',
          translation: '第 $i 句的翻译',
        ),
      );
      player.notifyListeners();
      await player.seek(const Duration(seconds: 151));
      await tester.pumpAndSettle();
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(panel),
          scrollDelta: const Offset(0, 28),
        ),
      );
      await tester.pumpAndSettle();
      return player;
    }

    testWidgets('浏览双语歌词时定位键与字号、翻译按钮同排等大', (tester) async {
      final player = await bilingual(tester);
      final locate = find.byTooltip('回到当前歌词');
      final rect = tester.getRect(locate);
      for (final button in [
        find.byTooltip('缩小歌词'),
        find.byTooltip('放大歌词'),
        find.byTooltip(RegExp('^切换歌词模式')),
      ]) {
        final other = tester.getRect(button);
        expect(rect.center.dy, closeTo(other.center.dy, 0.5));
        expect(rect.size, other.size);
        expect(rect.overlaps(other), isFalse);
      }
      final rev = player.seekRevision;
      await tester.tap(locate);
      await tester.pumpAndSettle();
      expect(player.seekRevision, rev);
      expect(controllerOf(tester).isSelectingNotifier.value, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('双语歌词时间按钮与实际选句中心对齐，跳转精确到选句起点', (tester) async {
      final player = await bilingual(tester);
      final controller = controllerOf(tester);
      final selected = controller.selectedIndexNotifier.value;
      final state = tester.state(panel) as dynamic;
      final layout = state.layout;
      final offset =
          layout.lineOffsetY(
                selected,
                controller.activeIndexNotifiter.value,
                0.0,
                MainAxisAlignment.center,
              )
              as double;
      final centerY =
          tester.getTopLeft(panel).dy +
          offset -
          (state.scrollYNotifier.value as double);
      final time = find.byTooltip(RegExp('^跳转到 '));
      expect(tester.getCenter(time).dy, closeTo(centerY, 1));
      await tester.tap(time);
      await tester.pumpAndSettle();
      expect(player.position, player.lyrics[selected].time);
      expect(controller.activeIndexNotifiter.value, selected);
      expect(controller.isSelectingNotifier.value, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('暂停浏览后拖动播放页进度，歌词立即预览，松手后定位到新句', (tester) async {
      final player = await bilingual(tester);
      final controller = controllerOf(tester);
      final slider = find.byType(Slider).hitTestable().first;
      final rect = tester.getRect(slider);
      final rev = player.seekRevision;
      final drag = await tester.startGesture(
        rect.center,
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(Offset(-rect.width * 0.28, 0));
      await tester.pump();
      expect(player.isScrubbing, isTrue);
      expect(controller.activeIndexNotifiter.value, player.activeLyricIndex);
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(player.seekRevision, rev);
      await drag.up();
      await tester.pumpAndSettle();
      expect(player.isPlaying, isFalse);
      expect(player.seekRevision, rev + 1);
      expect(controller.selectedIndexNotifier.value, player.activeLyricIndex);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('分栏读屏跟随当前行，浏览时读出选中行', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final player = await openPlayer(tester, size: const Size(1080, 720));
        await player.seek(const Duration(seconds: 120));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel(RegExp('当前歌词：Line 40')), findsOneWidget);
        await tester.drag(panel, const Offset(0, -180));
        await tester.pumpAndSettle();
        final line = controllerOf(tester).selectedIndexNotifier.value;
        expect(line, greaterThan(40));
        expect(
          find.bySemanticsLabel(RegExp('已定位歌词：Line $line')),
          findsOneWidget,
        );
        await tester.tap(find.byTooltip('回到当前歌词'));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel(RegExp('当前歌词：Line 40')), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('上下拖动跨句时，实际播放行继续更新，松手后跟回最新句', (tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      await player.seek(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      final controller = controllerOf(tester);
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      final revision = player.seekRevision;
      final drag = await tester.startGesture(
        tester.getCenter(panel),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(0, 110));
      await tester.pump();
      await drag.moveBy(const Offset(0, 95));
      await tester.pump();
      expect(controller.isSelectingNotifier.value, isTrue);
      final selected = controller.selectedIndexNotifier.value;
      expect(selected, lessThan(20));
      player.position = const Duration(seconds: 66);
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 450));
      expect(controller.activeIndexNotifiter.value, 22);
      expect(controller.selectedIndexNotifier.value, selected);
      await drag.up();
      await tester.pump();
      player.position = const Duration(seconds: 69);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 2));
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(controller.activeIndexNotifiter.value, 23);
      expect(controller.selectedIndexNotifier.value, 23);
      expect(player.seekRevision, revision);
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('触控板浏览时播放跨句，暂停后点时间按补偿跳转', (tester) async {
      final player = await openPlayer(tester, size: const Size(1080, 720));
      await player.setLyricOffsetMs(500);
      await player.seek(const Duration(milliseconds: 60500));
      await tester.pumpAndSettle();
      final controller = controllerOf(tester);
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      final trackpad = await tester.createGesture(
        kind: PointerDeviceKind.trackpad,
      );
      final center = tester.getCenter(panel);
      await trackpad.panZoomStart(center);
      await trackpad.panZoomUpdate(center, pan: const Offset(0, -75));
      await trackpad.panZoomUpdate(center, pan: const Offset(0, -245));
      await tester.pump();
      expect(controller.isSelectingNotifier.value, isTrue);
      await trackpad.panZoomEnd();
      await tester.pump();
      player.position = const Duration(milliseconds: 63500);
      await tester.pump(const Duration(milliseconds: 600));
      expect(controller.activeIndexNotifiter.value, 21);
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      final selected = controller.selectedIndexNotifier.value;
      expect(selected, greaterThan(21));
      final target = Duration(milliseconds: selected * 3000 + 500);
      expect(controller.isSelectingNotifier.value, isTrue);
      await tester.tap(find.byTooltip(RegExp('^跳转到 ')));
      await tester.pumpAndSettle();
      expect(player.position, target);
      expect(player.isPlaying, isFalse);
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(controller.activeIndexNotifiter.value, selected);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('滚轮暂停阅读，恢复播放后自动跟随，回到当前不触发跳转', (tester) async {
      final player = await openPlayer(tester, size: const Size(840, 580));
      await player.seek(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      final controller = controllerOf(tester);
      final revision = player.seekRevision;
      Future<void> scroll(double dy) async {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: tester.getCenter(panel),
            scrollDelta: Offset(0, dy),
          ),
        );
        await tester.pump();
      }

      await scroll(205);
      await tester.pump(const Duration(seconds: 6));
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(controller.selectedIndexNotifier.value, greaterThan(20));
      await tester.tap(find.byTooltip('回到当前歌词'));
      await tester.pumpAndSettle();
      expect(controller.selectedIndexNotifier.value, 20);
      await scroll(-175);
      player.isPlaying = true;
      player.notifyListeners();
      await tester.pump();
      player.position = const Duration(seconds: 69);
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.activeIndexNotifiter.value, 23);
      expect(controller.isSelectingNotifier.value, isTrue);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 2));
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(controller.selectedIndexNotifier.value, 23);
      expect(player.seekRevision, revision);
      player.isPlaying = false;
      player.notifyListeners();
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });

  testWidgets('普通横屏使用左封面右歌词的分栏布局，播控与返回可用', (tester) async {
    var closed = 0;
    await openPlayer(
      tester,
      size: const Size(844, 390),
      onClose: () => closed++,
    );
    expect(find.byType(PageView), findsNothing);
    expect(panel, findsOneWidget);
    final artwork = tester.getRect(find.byKey(PlayerPage.landscapeCoverKey));
    final lyric = tester.getRect(panel);
    expect(artwork.center.dx, lessThan(422));
    expect(lyric.center.dx, greaterThan(422));
    expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
    expect(find.byTooltip('下一首').hitTestable(), findsOneWidget);
    expect(find.byTooltip('播放列表').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets('展开转场未完成时下拉可接管并收起播放页', (tester) async {
    var closed = 0;
    final transition = AnimationController(
      vsync: tester,
      value: 1,
      duration: const Duration(milliseconds: 300),
    );
    addTearDown(transition.dispose);
    await openPlayer(
      tester,
      onClose: () {
        closed++;
        transition.reverse();
      },
      transition: transition,
    );
    transition.forward(from: 0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(transition.isAnimating, isTrue);
    final start = tester.getCenter(cover);
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(0, 30));
    await tester.pump(const Duration(milliseconds: 20));
    expect(tester.getCenter(cover), start);
    await gesture.moveBy(const Offset(0, 190));
    await tester.pump();
    expect(tester.getCenter(cover).dy - start.dy, closeTo(190, 2));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(closed, 1);
    expect(transition.isDismissed, isTrue);
  });

  testWidgets('竖屏封面初始不挂载歌词页，接近歌词页后挂载', (tester) async {
    await openPlayer(tester);
    expect(find.byType(BlurredLyricView), findsNothing);

    await swipe(tester, -340);
    expect(find.byType(BlurredLyricView), findsOneWidget);
  });

  for (final button in [false, true]) {
    testWidgets('封面与歌词往返不挂载队列，${button ? "按钮" : "左滑"}进入后保留当前曲位置', (
      tester,
    ) async {
      var closed = 0;
      final player = await openPlayer(tester, onClose: () => closed++);
      player.queue = [
        for (var i = 0; i < 48; i++)
          Song(id: 's$i', hash: 'h$i', title: '曲目$i', artist: '歌手'),
        player.currentSong!,
      ];
      final queue = find.byType(PlayerQueueView, skipOffstage: false);
      final pages = find.byType(PageView);
      final shell = tester.widget<PageView>(pages);
      if (button) {
        await tester.tap(find.byTooltip('播放列表').hitTestable());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 140));
        expect(queue, findsOneWidget);
        await tester.pumpAndSettle();
      } else {
        for (var i = 0; i < 2; i++) {
          await tester.drag(pages, const Offset(-340, 0));
          await tester.pump();
          expect(queue, findsNothing);
          await tester.pumpAndSettle();
          expect(queue, findsNothing);
          await swipe(tester, 340);
          expect(queue, findsNothing);
        }
        await swipe(tester, -340);
        await swipe(tester, -340);
      }
      expect(find.text('播放队列').hitTestable(), findsOneWidget);
      final state = tester.state(queue);
      await tester.tap(find.byTooltip('定位到当前歌曲').hitTestable());
      await tester.pumpAndSettle();
      final selected = find.byWidgetPredicate(
        (w) => w is ListTile && w.selected,
      );
      expect(selected.hitTestable(), findsOneWidget);
      await tester.drag(selected, const Offset(0, 220));
      await tester.pumpAndSettle();
      expect(selected.hitTestable(), findsNothing);
      expect(closed, 0);
      await tester.tap(find.byTooltip('定位到当前歌曲').hitTestable());
      await tester.pumpAndSettle();
      await swipe(tester, 340);
      await swipe(tester, 340);
      expect(state.mounted, isTrue);
      await swipe(tester, -340);
      await swipe(tester, -340);
      expect(tester.state(queue), same(state));
      expect(selected.hitTestable(), findsOneWidget);
      expect(tester.widget<PageView>(pages), same(shell));
      expect(closed, 0);
    });
  }

  testWidgets('滑回时封面已是当前页，只有按在封面上的下拉才收起', (tester) async {
    var closed = 0;
    await openPlayer(tester, onClose: () => closed++);
    final pages = find.byType(PageView);
    final controller = tester.widget<PageView>(pages).controller!;
    for (final onLyrics in [true, false]) {
      await swipe(tester, -340);
      await tester.drag(pages, const Offset(260, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));
      // 模拟慢帧：落指时仍有超过 5% 的歌词页露在右侧。
      expect(controller.page, allOf(greaterThan(.05), lessThan(.5)));
      final start = onLyrics
          ? tester.getRect(pages).centerRight - const Offset(8, 0)
          : tester.getCenter(pages);
      await tester.dragFrom(start, const Offset(0, 260));
      await tester.pumpAndSettle();
      expect(closed, onLyrics ? 0 : 1);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final delay in [350, 600]) {
    testWidgets('歌词滑回封面后 $delay ms 弹簧尚未停止即可跟手下拉收起', (tester) async {
      var closed = 0;
      final transition = AnimationController(
        vsync: tester,
        value: 1,
        duration: const Duration(milliseconds: 300),
      );
      addTearDown(transition.dispose);
      await openPlayer(
        tester,
        transition: transition,
        onClose: () {
          closed++;
          transition.reverse();
        },
      );
      tester.view.physicalSize *= 3;
      tester.view.devicePixelRatio = 3;
      await swipe(tester, -340);
      final pages = find.byType(PageView);
      final controller = tester.widget<PageView>(pages).controller!;
      await tester.drag(pages, const Offset(260, 0));
      await tester.pump();
      await tester.pump(Duration(milliseconds: delay));
      expect(controller.position.isScrollingNotifier.value, isTrue);
      expect(controller.page, allOf(greaterThan(0), lessThan(.05)));
      final start = tester.getCenter(cover);
      final drag = await tester.startGesture(start);
      await drag.moveBy(const Offset(0, 30));
      await drag.moveBy(const Offset(0, 200));
      await tester.pump();
      expect(tester.getCenter(cover).dy - start.dy, closeTo(200, 1));
      expect(controller.page, 0);
      await drag.up();
      await tester.pumpAndSettle();
      expect(closed, 1);
      expect(transition.isDismissed, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets('等值歌词样式复用模糊位图，字号、模糊强度和 DPR 变化时重建', (tester) async {
    final controller = LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(
      convertToFlutterLyricModel([
        for (var i = 0; i < 12; i++)
          LyricLine(
            time: Duration(seconds: i),
            text: 'Line $i',
          ),
      ]),
    );
    var hits = 0;
    var created = 0;
    BlurredLyricView.debugOnBlurCacheHit = () => hits++;
    BlurredLyricView.debugOnBlurCacheCreate = () => created++;
    addTearDown(() {
      BlurredLyricView.debugOnBlurCacheHit = null;
      BlurredLyricView.debugOnBlurCacheCreate = null;
    });
    Future<void> draw({
      double font = 18,
      double step = .45,
      double dpr = 1,
    }) async {
      hits = created = 0;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData(devicePixelRatio: dpr),
            child: Center(
              child: BlurredLyricView(
                width: 320,
                height: 440,
                controller: controller,
                style: LyricStyles.default1.copyWith(
                  textStyle: TextStyle(fontSize: font, color: Colors.white),
                  fadeRange: FadeRange(top: 0, bottom: 0),
                ),
                blurStep: step,
              ),
            ),
          ),
        ),
        duration: const Duration(milliseconds: 16),
      );
    }

    Future<void> repaint() async {
      final layers = find.descendant(
        of: view,
        matching: find.byType(CustomPaint),
      );
      tester.renderObject(layers.first).markNeedsPaint();
      await tester.pump(const Duration(milliseconds: 16));
    }

    await draw();
    await tester.pumpAndSettle();
    for (var frame = 0; frame < 12; frame++) {
      await repaint();
    }
    expect(created, greaterThan(1));
    final before = tester.widget<BlurredLyricView>(view).style;
    await draw();
    expect(tester.widget<BlurredLyricView>(view).style, isNot(same(before)));
    await repaint();
    expect(hits, greaterThan(1));
    expect(created, 0);
    await draw(font: 20);
    expect(created, 1);
    expect(hits, 0);
    await draw(font: 20, step: .6);
    expect(created, 1);
    expect(hits, 0);
    await draw(font: 20, step: .6, dpr: 2);
    expect(created, 1);
    expect(hits, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Android 横屏/车机暂停浏览保持选行且显示回到当前歌词，车机模式隐藏音乐游戏开关', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      final player = await openPlayer(tester, size: const Size(960, 440));
      await player.seek(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      expect(find.byType(BlurredLyricView), findsOneWidget);
      final controller = tester
          .widget<BlurredLyricView>(find.byType(BlurredLyricView))
          .controller;
      await tester.drag(find.byType(BlurredLyricView), const Offset(0, 220));
      await tester.pump(const Duration(milliseconds: 400));
      expect(controller.isSelectingNotifier.value, isTrue);
      // 暂停态等待超过自动回弹超时后仍应停留在浏览位置（LYRIC-02）。
      await tester.pump(const Duration(seconds: 5));
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(find.byTooltip('回到当前歌词'), findsOneWidget);
      await tester.tap(find.byTooltip('回到当前歌词'));
      await tester.pumpAndSettle();
      expect(controller.isSelectingNotifier.value, isFalse);

      // 非车机 Android 横屏恢复「播放页音乐游戏」入口。
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('播放页音乐游戏'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('播放页音乐游戏'), findsOneWidget);
      Navigator.of(tester.element(find.byType(PlayerPage))).pop();
      await tester.pumpAndSettle();

      // 车机模式下更多菜单中「进入音乐游戏」与「播放页音乐游戏」保持隐藏。
      await ThemeController.instance.setCarModeEnabled(true);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('进入音乐游戏'), findsNothing);
      expect(find.text('播放页音乐游戏'), findsNothing);
      Navigator.of(tester.element(find.byType(PlayerPage))).pop();
      await tester.pumpAndSettle();
    } finally {
      await ThemeController.instance.setCarModeEnabled(false);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('竖屏抖动未过触摸阈值时封面、播控、队列及返回均可点按', (tester) async {
    var closed = 0;
    final transition = AnimationController(vsync: tester, value: 1);
    addTearDown(transition.dispose);
    final player =
        await openPlayer(
              tester,
              transition: transition,
              onClose: () => closed++,
              createPlayer: _TapPlayer.new,
            )
            as _TapPlayer;
    Future<void> tap(Finder target) async {
      final gesture = await tester.startGesture(
        tester.getCenter(target.hitTestable()),
      );
      await gesture.moveBy(const Offset(-2, 7));
      await gesture.moveBy(const Offset(2, 5));
      await tester.pump();
      expect(transition.isCompleted, isTrue);
      await gesture.up();
      await tester.pump();
    }

    await tap(cover);
    await tester.pumpAndSettle();
    expect(find.text('定时关闭'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    const controls = ['播放', '暂停', '上一首', '下一首'];
    for (final label in controls) {
      await tap(find.byTooltip(label));
    }
    expect(player.taps, controls);
    await tap(find.byTooltip('播放列表'));
    await tester.pumpAndSettle();
    expect(find.text('播放队列').hitTestable(), findsOneWidget);
    expect(closed, 0);
    await swipe(tester, 340);
    await swipe(tester, 340);
    await tap(find.byTooltip('返回'));
    expect(closed, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('手表封面上下滑动只滚动内容', (tester) async {
    var closed = 0;
    await openPlayer(
      tester,
      size: const Size(240, 240),
      onClose: () => closed++,
    );
    final start = tester.getTopLeft(cover).dy;
    await tester.drag(cover, const Offset(0, -110));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(cover).dy, lessThan(start));
    await tester.drag(find.byType(PageView), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(cover).dy, start);
    expect(closed, 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('下拉锁定后向左偏移不会拖动封面，取消和多指抬起后能再次收起', (tester) async {
    var closed = 0;
    final transition = AnimationController(vsync: tester, value: 1);
    addTearDown(transition.dispose);
    await openPlayer(tester, onClose: () => closed++, transition: transition);
    final start = tester.getCenter(cover);
    final pages = tester.widget<PageView>(find.byType(PageView)).controller!;
    final drag = await tester.startGesture(start);
    await drag.moveBy(const Offset(-4, 30));
    await drag.moveBy(const Offset(-36, 90));
    await drag.moveBy(const Offset(-42, 110));
    await tester.pump();
    expect(pages.page, 0);
    expect(tester.getCenter(cover) - start, const Offset(0, 200));
    await drag.cancel();
    await tester.pumpAndSettle();
    expect(closed, 0);
    expect(tester.getCenter(cover), start);
    final first = await tester.startGesture(start);
    await first.moveBy(const Offset(0, 30));
    await first.moveBy(const Offset(0, 200));
    final other = await tester.startGesture(start);
    await first.up();
    await other.moveBy(const Offset(0, 280));
    await tester.pumpAndSettle();
    expect(closed, 0);
    await tester.drag(cover, const Offset(0, 250));
    await other.up();
    await tester.pumpAndSettle();
    expect(closed, 0);
    expect(tester.getCenter(cover), start);
    final retry = await tester.startGesture(Offset(12, start.dy));
    await retry.moveBy(const Offset(-4, 6));
    await retry.moveBy(const Offset(0, 24));
    await retry.moveBy(const Offset(0, 220));
    await retry.up();
    expect(closed, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('进度条与横向翻页锁定后向下偏移不收起播放页', (tester) async {
    var closed = 0;
    final player = await openPlayer(tester, onClose: () => closed++);
    final pages = tester.widget<PageView>(find.byType(PageView)).controller!;
    final slider = find.byType(Slider).hitTestable();
    final rev = player.seekRevision;
    final scrub = await tester.startGesture(tester.getCenter(slider));
    await scrub.moveBy(const Offset(30, 4));
    await scrub.moveBy(const Offset(60, 220));
    await tester.pump();
    expect(player.isScrubbing, isTrue);
    await scrub.up();
    await tester.pumpAndSettle();
    expect(player.seekRevision, rev + 1);
    expect(
      player.positionNotifier.value,
      greaterThan(const Duration(seconds: 90)),
    );
    expect(pages.page, 0);
    expect(closed, 0);
    final swipe = await tester.startGesture(tester.getCenter(cover));
    await swipe.moveBy(const Offset(-30, 4));
    await swipe.moveBy(const Offset(-260, 300));
    await swipe.up();
    await tester.pumpAndSettle();
    expect(pages.page, 1);
    expect(closed, 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('短促下拉后停住回弹，直接快速松手可收起', (tester) async {
    var closed = 0;
    await openPlayer(tester, onClose: () => closed++);
    for (final pause in [true, false]) {
      final drag = await tester.startGesture(tester.getCenter(cover));
      for (var i = 1; i <= 8; i++) {
        await drag.moveBy(
          const Offset(0, 10),
          timeStamp: Duration(milliseconds: 8 * i),
        );
        await tester.pump(const Duration(milliseconds: 8));
      }
      if (pause) await tester.pump(const Duration(milliseconds: 300));
      await drag.up(timeStamp: Duration(milliseconds: pause ? 364 : 64));
      await tester.pumpAndSettle();
      expect(closed, pause ? 0 : 1);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('覆盖层跟手下拉，短拖回弹，翻页与歌词滚动不收起', (tester) async {
    var closed = 0;
    final transition = AnimationController(
      vsync: tester,
      value: 1,
      duration: const Duration(milliseconds: 300),
    );
    addTearDown(transition.dispose);
    await openPlayer(tester, onClose: () => closed++, transition: transition);
    final start = tester.getCenter(cover);
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(0, 30));
    await gesture.moveBy(const Offset(0, 60));
    await tester.pump();
    expect(tester.getCenter(cover).dy - start.dy, closeTo(60, 1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(cover), start);
    await swipe(tester, -340);
    await tester.drag(view, const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(closed, 0);
    await swipe(tester, 340);
    await tester.drag(cover, const Offset(0, 250));
    await tester.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets('桌面迷你播放器展开建立独立读屏范围，返回后还原', (tester) async {
    await openPlayer(tester, mini: true, size: const Size(1080, 720));
    final miniLabel = find.bySemanticsLabel(RegExp('测试，歌手'));
    expect(miniLabel, findsOneWidget);
    final lyric = find.semantics.byLabel(RegExp('当前歌词：Line 0'));
    await tester.tap(miniLabel);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    expect(lyric, findsNothing);
    await tester.pumpAndSettle();
    expect(miniLabel, findsNothing);
    expect(lyric, findsOne);
    var node = lyric.evaluate().single.parent;
    while (node != null &&
        !node.getSemanticsData().flagsCollection.scopesRoute) {
      node = node.parent;
    }
    expect(node, isNotNull);
    await tester.tap(find.byTooltip('返回').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(lyric, findsNothing);
    await tester.pumpAndSettle();
    expect(lyric, findsNothing);
    expect(miniLabel, findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('迷你播放器纵向展开，下拉或返回后只关闭当前路由', (tester) async {
    await openPlayer(tester, mini: true);
    for (final drag in [true, false]) {
      await tester.tap(find.text('测试\n歌手', findRichText: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final during = tester.getCenter(cover);
      await tester.pumpAndSettle();
      final open = tester.getCenter(cover);
      expect(during.dx, open.dx);
      expect(during.dy, greaterThan(open.dy));
      if (drag) {
        await tester.drag(cover, const Offset(0, 250));
      } else {
        await tester.tap(find.byTooltip('返回').first);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getCenter(cover).dy, greaterThan(open.dy));
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsNothing);
      expect(find.byType(MiniPlayer), findsOneWidget);
    }
  });

  testWidgets('PlayerRoute 在 448x997 dp 上可用 500ms 长程下拉收起纯封面页', (tester) async {
    final player = await openPlayer(
      tester,
      mini: true,
      size: const Size(448, 997),
    );
    player.lyrics = const [];
    player.notifyListeners();
    await tester.pump();
    await tester.tap(find.text('测试\n歌手', findRichText: true));
    await tester.pumpAndSettle();

    await tester.timedDragFrom(
      const Offset(224, 166),
      const Offset(0, 600),
      const Duration(milliseconds: 500),
      frequency: 120,
    );
    await tester.pumpAndSettle();

    expect(find.byType(PlayerPage), findsNothing);
    expect(find.byType(MiniPlayer), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('封面下拉途中收到同尺寸窗口通知，继续跟手并按累计距离收起', (tester) async {
    await openPlayer(tester, mini: true);
    tester.view.physicalSize = const Size(1344, 2992);
    tester.view.devicePixelRatio = 3;
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试\n歌手', findRichText: true));
    await tester.pumpAndSettle();

    final start = tester.getCenter(cover);
    final drag = await tester.startGesture(const Offset(224, 166));
    await drag.moveBy(const Offset(0, 24));
    await drag.moveBy(const Offset(0, 53));
    await tester.pump();
    tester.binding.handleMetricsChanged();
    await tester.pump();
    expect(tester.getCenter(cover).dy - start.dy, closeTo(53, 1));

    // 两段分别不足屏高的 18%，合计超过阈值。
    await drag.moveBy(const Offset(0, 140));
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.byType(PlayerPage), findsNothing);
    expect(find.byType(MiniPlayer), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('下拉未松手时按系统返回，短拖不残留在屏幕上、长拖不多退一级', (tester) async {
    await openPlayer(tester, mini: true);
    final miniWidget = tester.widget<MiniPlayer>(find.byType(MiniPlayer));
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: MiniPlayer(player: miniWidget.player, auth: miniWidget.auth),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final priorRoute = ModalRoute.of(
      tester.element(find.byType(MiniPlayer).last),
    )!;

    for (final pullDy in [60.0, 220.0]) {
      await tester.tap(find.text('测试\n歌手', findRichText: true).last);
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsOneWidget);

      final gesture = await tester.startGesture(tester.getCenter(cover));
      await gesture.moveBy(const Offset(0, 24));
      await gesture.moveBy(Offset(0, pullDy));
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 20));
      await gesture.moveBy(const Offset(0, 12));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(find.byType(PlayerPage), findsNothing);
      expect(priorRoute.isCurrent, isTrue);
      expect(priorRoute.isActive, isTrue);
      expect(nav.canPop(), isTrue);
    }
  });

  testWidgets('下拉过程中旋转横屏自动结束拖动，不会停在半展开偏移位置', (tester) async {
    await openPlayer(tester, mini: true);
    await tester.tap(find.text('测试\n歌手', findRichText: true));
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(tester.getCenter(cover));
    await gesture.moveBy(const Offset(0, 24));
    await gesture.moveBy(const Offset(0, 160));
    await tester.pump();

    tester.view.physicalSize = const Size(915, 412);
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.byType(PlayerPage), findsOneWidget);
    final pageBox = tester.getRect(find.byType(Scaffold).last);
    expect(pageBox.left, closeTo(0, 1));
    expect(pageBox.top, closeTo(0, 1));
  });

  testWidgets('拖动歌词期间后台刷新歌词后废弃旧手势，自动跟随保持有效', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(seconds: 75));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    player.isPlaying = true;
    await player.seek(const Duration(seconds: 75));
    await tester.pump();

    final gesture = await tester.startGesture(tester.getCenter(view));
    await gesture.moveBy(const Offset(0, -180));
    await tester.pump();
    expect(controller.isSelectingNotifier.value, isTrue);

    // 模拟后台静默刷新替换歌词列表
    player.lyrics = List.generate(
      60,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Refreshed Line $i',
      ),
    );
    player.notifyListeners();
    await tester.pump();

    // 旧手势继续移动并抬手，不能再次写入无效偏移
    await gesture.moveBy(const Offset(0, -120));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));

    expect(controller.isSelectingNotifier.value, isFalse);
    final state = tester.state(view) as dynamic;
    final scrollBefore = state.scrollYNotifier.value as double;
    player.position = const Duration(seconds: 120);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    expect(controller.activeIndexNotifiter.value, 40);
    expect(state.scrollYNotifier.value as double, greaterThan(scrollBefore));

    player.isPlaying = false;
    await player.seek(const Duration(seconds: 120));
    await tester.pumpAndSettle();
  });

  testWidgets('暂停浏览时连续缩放字号保持阅读句不漂移，末尾缩小时不越界，读屏语义可见', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final player = await openPlayer(tester);
      await player.seek(const Duration(seconds: 120));
      await swipe(tester, -340);
      final controller = tester.widget<BlurredLyricView>(view).controller;
      expect(find.bySemanticsLabel(RegExp('当前歌词：Line 40')), findsOneWidget);

      await tester.drag(view, const Offset(0, -180));
      await tester.pumpAndSettle();
      final initialSelected = controller.selectedIndexNotifier.value;
      expect(initialSelected, greaterThan(40));
      expect(
        find.bySemanticsLabel(RegExp('已定位歌词：Line $initialSelected')),
        findsOneWidget,
      );

      for (var i = 0; i < 5; i++) {
        await tester.tap(find.byTooltip('放大歌词'));
        await tester.pumpAndSettle();
      }
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(controller.selectedIndexNotifier.value, initialSelected);

      // 滑到末尾再连续缩小字号，不应漂移越界
      await tester.drag(view, const Offset(0, -2400));
      await tester.pumpAndSettle();
      final nearEndSelected = controller.selectedIndexNotifier.value;
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.byTooltip('缩小歌词'));
        await tester.pumpAndSettle();
      }
      expect(controller.selectedIndexNotifier.value, nearEndSelected);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('无正在播放歌曲时打开 PlayerPage 显示深色空态且可关闭，不白屏', (tester) async {
    tester.view.physicalSize = const Size(360, 784);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ApiClient();
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService());
    final player = PlayerController(api, _AudioHandler());
    await player.settingsRestored;
    var closed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(player: player, auth: auth, onClose: () => closed++),
      ),
    );
    await tester.pumpAndSettle();
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(scaffold.backgroundColor, Colors.black);
    expect(find.text('暂无正在播放的歌曲'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(closed, 1);
    player.dispose();
    auth.dispose();
    client.close();
  });

  testWidgets('音乐游戏按钮默认关闭，可在右上角更多菜单中即时开关', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    expect(player.playerGameEnabled, isFalse);
    expect(find.byTooltip('音乐游戏'), findsNothing);

    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('播放页音乐游戏'),
      160,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('播放页音乐游戏'));
    await tester.pumpAndSettle();
    expect(player.playerGameEnabled, isTrue);
    expect(find.byTooltip('音乐游戏'), findsOneWidget);

    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('播放页音乐游戏'),
      160,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('播放页音乐游戏'));
    await tester.pumpAndSettle();
    expect(player.playerGameEnabled, isFalse);
    expect(find.byTooltip('音乐游戏'), findsNothing);
  });

  testWidgets('播放无翻译歌曲后再播有翻译歌曲，翻译开关记忆不丢失且可持久化', (tester) async {
    final translatedLyrics = List.generate(
      10,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Line $i',
        translation: '翻译 $i',
      ),
    );
    final plainLyrics = List.generate(
      10,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Plain $i',
      ),
    );

    final player = await openPlayer(tester, size: const Size(360, 784));
    player.lyrics = translatedLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    await swipe(tester, -340);

    expect(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'), findsOneWidget);

    // 切到加载中空歌词，再切到无翻译歌曲
    player.lyrics = const [];
    player.notifyListeners();
    await tester.pumpAndSettle();
    player.currentSong = Song(
      id: 'song2',
      title: '纯歌词歌曲',
      artist: '歌手',
      hash: 'plain',
    );
    player.lyrics = plainLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'), findsNothing);

    // 再切回有翻译的歌曲：应自动恢复“歌词 + 翻译”
    player.currentSong = Song(
      id: 'song3',
      title: '翻译歌曲',
      artist: '歌手',
      hash: 'trans2',
    );
    player.lyrics = translatedLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'), findsOneWidget);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.lyricNotifier.value?.lines.first.translation, '翻译 0');

    // 用户主动关闭翻译 -> 经无翻译歌曲切回后仍保持“仅歌词”，并持久化
    await tester.tap(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：仅歌词）'), findsOneWidget);

    player.lyrics = plainLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    player.lyrics = translatedLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：仅歌词）'), findsOneWidget);
    expect(controller.lyricNotifier.value?.lines.first.translation, isNull);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('settings.lyric_display_mode'), 'lyricsOnly');
  });
}
