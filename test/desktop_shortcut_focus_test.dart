import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/macos_system_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/macos_window_drag_area.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSession extends Fake implements AudioSession {
  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      const Stream.empty();
  @override
  Stream<void> get becomingNoisyEventStream => const Stream.empty();
  @override
  Stream<Set<AudioDevice>> get devicesStream => const Stream.empty();
  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream =>
      const Stream.empty();
  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}
  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async => {};
}

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast(sync: true);
  final processing = StreamController<ProcessingState>.broadcast(sync: true);
  double _volume = 1.0;

  @override
  bool get playing => false;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Stream<PlayerState> get playerStateStream => states.stream;
  @override
  Stream<ProcessingState> get processingStateStream => processing.stream;
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<int?> get androidAudioSessionIdStream => const Stream.empty();
  @override
  Duration get position => Duration.zero;
  @override
  int? get androidAudioSessionId => null;
  @override
  double get volume => _volume;
  @override
  Future<void> setVolume(double value) async => _volume = value;
  @override
  Future<void> setSpeed(double speed) async {}
}

class _FakeHandler extends Fake implements MusicAudioHandler {
  @override
  final _FakeAudioPlayer audioPlayer = _FakeAudioPlayer();

  @override
  void attachTransportControls({
    Future<void> Function()? onNext,
    Future<void> Function()? onPrevious,
    void Function()? onPause,
    void Function()? onPlay,
    void Function()? onSystemPlayStarted,
    Future<void>? Function()? prepareSystemPlay,
    Future<void>? Function(Duration position)? onSeek,
    Future<void> Function(int index)? onSkipToQueueItem,
  }) {}

  @override
  void attachPlaybackGate(dynamic decide) {}
  @override
  void attachGateReady(Future<void> Function() ready) {}
  @override
  void setBluetoothLyricsTitleSync(bool enabled) {}
  @override
  void detachTransportControls() {}

  @override
  Future<void> close() async {}
}

class _SpyPlayerController extends PlayerController {
  _SpyPlayerController()
    : super(
        MusicApi(ApiClient()),
        _FakeHandler(),
        audioSessionProvider: () async => _FakeSession(),
      );

  int toggleCount = 0;
  int nextCount = 0;
  int previousCount = 0;

  @override
  Future<void> togglePlay({PlayOrigin origin = PlayOrigin.userTap}) async {
    toggleCount++;
  }

  @override
  Future<void> next() async {
    nextCount++;
  }

  @override
  Future<void> previous() async {
    previousCount++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
    'AppShortcutScope triggers playback/escape/volume outside TextField and yields keys when editing',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final theme = ThemeController();
        addTearDown(theme.dispose);
        final player = _SpyPlayerController();
        await player.settingsRestored;
        addTearDown(player.dispose);

        var escapeCount = 0;
        var searchCount = 0;
        var settingsCount = 0;
        final textController = TextEditingController();
        addTearDown(textController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: AppShortcutScope(
              player: player,
              onEscape: () => escapeCount++,
              onOpenSearch: () => searchCount++,
              onOpenSettings: () => settingsCount++,
              child: Scaffold(
                body: Column(
                  children: [
                    const Text('idle area'),
                    TextField(controller: textController),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 非编辑态：空格、左右、Esc、Cmd+Down、Cmd+F、Cmd+, 均正常触发。
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.sendKeyEvent(LogicalKeyboardKey.comma);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();

        expect(player.toggleCount, 1);
        expect(player.nextCount, 1);
        expect(player.previousCount, 1);
        expect(escapeCount, 1);
        expect(searchCount, 1);
        expect(settingsCount, 1);
        expect(player.volume, closeTo(0.95, 0.001));

        // 输入框聚焦态：空格、方向键与 Cmd+Up/Down 必须放行，不得误触播放/切歌/音量。
        await tester.tap(find.byType(TextField));
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();

        expect(player.toggleCount, 1);
        expect(player.nextCount, 1);
        expect(player.previousCount, 1);
        expect(player.volume, closeTo(0.95, 0.001));

        // 中文 IME 组合输入态下按 Esc 必须放行给原生输入法，不能关闭页面或失焦。
        textController.value = const TextEditingValue(
          text: 'nihao',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(escapeCount, 1);

        // 非组合编辑态首次 Esc 仅失焦输入框，二次 Esc 才触发退出页面。
        textController.value = const TextEditingValue(
          text: '你好',
          selection: TextSelection.collapsed(offset: 2),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(escapeCount, 1);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(escapeCount, 2);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('MacosWindowDragArea 单击立即触发窗口拖拽、双击触发缩放', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const channel = MethodChannel('kgka_music_hl/macos_system');
    final methods = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      methods.add(call.method);
      return null;
    });
    try {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 32,
              child: MacosWindowDragArea(),
            ),
          ),
        ),
      );
      final center = tester.getCenter(find.byType(MacosWindowDragArea));
      final g1 = await tester.startGesture(center);
      await g1.up();
      await tester.pump(const Duration(milliseconds: 80));
      final g2 = await tester.startGesture(center);
      await g2.up();
      await tester.pump();
      expect(methods, ['startWindowDrag', 'toggleWindowZoom']);
    } finally {
      MacosSystemService.setWindowResizingForTest(false);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'root AppShortcutScope in MaterialApp.builder handles Space on pushed secondary pages and Esc closes MiniPlayer PlayerPage',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(1080, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = ThemeController();
        addTearDown(theme.dispose);
        final player = _SpyPlayerController();
        await player.settingsRestored;
        addTearDown(player.dispose);

        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService());
        addTearDown(auth.dispose);

        player.currentSong = const Song(
          id: 'sc-1',
          title: '跨页快捷键测试曲',
          artist: '歌手',
          hash: 'HASH_SC_1',
        );
        player.duration = const Duration(minutes: 3);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            builder: (context, child) => AppShortcutScope(
              player: player,
              navigatorKey: navKey,
              child: child ?? const SizedBox.shrink(),
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          appBar: AppBar(title: const Text('本地音乐二级页')),
                          body: Column(
                            children: [
                              const Text('二级页面内容'),
                              const TextField(),
                              MiniPlayer(player: player, auth: auth),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('进入二级页'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. 首页空格生效
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(player.toggleCount, 1);

        // 2. 推入二级页后，空格与切歌依然生效
        await tester.tap(find.text('进入二级页'));
        await tester.pumpAndSettle();
        expect(find.text('本地音乐二级页'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(player.toggleCount, 2);
        expect(player.nextCount, 1);

        // 3. 二级页输入框聚焦后，空格被保护不误触播控
        await tester.tap(find.byType(TextField));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(player.toggleCount, 2);

        // 4. 从迷你播放器打开 PlayerPage 路由后，按 Esc 必须能关闭播放页回到二级页
        await tester.tap(find.byType(MiniPlayer));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(PlayerPage), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(PlayerPage), findsNothing);
        expect(find.text('本地音乐二级页'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
