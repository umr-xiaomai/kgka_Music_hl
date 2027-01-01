import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/appearance_settings_page.dart';
import 'package:kgka_music_hl/ui/pages/desktop_lyrics_settings_page.dart';
import 'package:kgka_music_hl/ui/pages/local_songs_page.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/pages/settings_page.dart';
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';
import 'package:kgka_music_hl/ui/widgets/desktop_player_bar.dart';
import 'package:kgka_music_hl/ui/widgets/macos_window_drag_area.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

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
  Future<void> pause({bool userInitiated = true}) async {}

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  for (final cold in [true, false]) {
    testWidgets('macOS kgka://player 等待恢复并在顶层打开，冷启动=$cold', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      const channel = MethodChannel('kgka_music_hl/macos_system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var showCount = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'showMainWindow') showCount++;
        return null;
      });
      try {
        tester.view.physicalSize = const Size(1080, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final theme = ThemeController();
        await theme.setCarModeEnabled(false);
        addTearDown(theme.dispose);
        final client = ApiClient(
          client: MockClient((_) async => http.Response('{}', 200)),
        );
        addTearDown(client.close);
        final api = MusicApi(client);
        final auth = AuthController(api, CacheService());
        addTearDown(auth.dispose);
        auth.session = const LoginSession(token: 'test', userId: '1');
        await auth.restore();
        final player = PlayerController(
          api,
          _FakeHandler(),
          audioSessionProvider: () async => _FakeSession(),
        );
        await player.settingsRestored;
        addTearDown(player.dispose);
        final service = DownloadService();
        addTearDown(service.dispose);
        final downloads = DownloadController(service, api);
        addTearDown(downloads.dispose);
        final local = LocalMusicController(autoInit: false);
        addTearDown(local.dispose);
        final restore = Completer<void>();
        const song = Song(id: 'a', hash: 'a', title: '歌曲A', artist: '歌手');
        Future<void> open() => DeepLinkService.handleLink(
          'kgka://player',
          player: player,
          api: api,
          onOpenPlayer: AppEvents.requestOpenPlayer,
        );
        if (cold) {
          await open();
        } else {
          player.currentSong = song;
          restore.complete();
        }
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: Toast.navigatorKey,
            builder: (_, child) => MacosWindowFrame(child: child!),
            home: AppShell(
              api: api,
              auth: auth,
              player: player,
              theme: theme,
              downloads: downloads,
              cache: CacheService(),
              localMusic: local,
              playbackRestored: restore.future,
            ),
          ),
        );
        await tester.pump();
        if (cold) {
          expect(AppEvents.hasPendingOpenPlayer, isTrue);
          expect(find.byType(PlayerPage), findsNothing);
          player.restoreFromServerQueue(const [song]);
          restore.complete();
        } else {
          AppEvents.requestSearch('');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.byType(SearchPage), findsOneWidget);
          for (final size in [const Size(1080, 720), const Size(840, 580)]) {
            tester.view.physicalSize = size;
            await tester.pump();
            expect(
              tester.getTopLeft(find.byType(BackButton)).dy,
              greaterThanOrEqualTo(32),
            );
            expect(
              tester.getTopLeft(find.byType(TextField).first).dy,
              greaterThanOrEqualTo(32),
            );
          }
          await open();
        }
        void checkOverlayParents() {
          // 按实际挂载关系遍历，读屏顺序本身会跳过失去父节点的浮层。
          final parents = <Object>{};
          final children = <Object>{};
          bool visit(SemanticsNode node) {
            if (node.traversalParentIdentifier case final id?) parents.add(id);
            if (node.traversalChildIdentifier case final id?) children.add(id);
            node.visitChildren(visit);
            return true;
          }

          visit(
            tester
                .binding
                .renderViews
                .first
                .owner!
                .semanticsOwner!
                .rootSemanticsNode!,
          );
          expect(children.difference(parents), isEmpty, reason: '浮层节点缺少读屏父节点');
        }

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        checkOverlayParents();
        await tester.pump(const Duration(milliseconds: 380));
        checkOverlayParents();
        expect(showCount, 1);
        expect(AppEvents.hasPendingOpenPlayer, isFalse);
        expect(find.byType(PlayerPage), findsOneWidget);
        expect(find.byType(SearchPage), findsNothing);
        if (!cold) {
          await open();
          await tester.pump();
        }
        // 首页覆盖层与二级页路由的返回动画都应在中途露出约半个窗口，
        // 避免大部分位移集中在转场的最后几帧。
        final back = find.descendant(
          of: find.byType(PlayerPage),
          matching: find.byTooltip('返回'),
        );
        final origin = tester.getCenter(back).dx;
        final width = tester.getSize(find.byType(PlayerPage)).width;
        if (cold) {
          await tester.tap(back);
        } else {
          Toast.navigatorKey.currentState!.pop();
        }
        await tester.pump();
        await tester.pump(Duration(milliseconds: cold ? 150 : 120));
        final fraction = (tester.getCenter(back).dx - origin) / width;
        expect(fraction, inInclusiveRange(.35, .65));
        checkOverlayParents();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(find.byType(PlayerPage), findsNothing);
        expect(find.byType(SearchPage), cold ? findsNothing : findsOneWidget);
        if (cold) {
          expect(find.byType(DesktopPlayerBar), findsOneWidget);
          // 从底栏再次打开，动画中途按 Esc 也要从当前位置连续收回。
          await tester.tap(find.byTooltip('全屏歌词'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 120));
          final interrupted = tester.getCenter(back).dx;
          expect(interrupted, greaterThan(origin));
          AppEvents.requestEscape();
          await tester.pump();
          expect(tester.getCenter(back).dx, closeTo(interrupted, 1));
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          expect(find.byType(PlayerPage), findsNothing);
          expect(find.byTooltip('全屏歌词').hitTestable(), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        AppEvents.consumePendingOpenPlayer();
        AppEvents.pendingSearch.value = null;
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  const landscape = Size(1080, 720);
  const portrait = Size(800, 960);

  Future<PlaybackRig> pumpDesktop(WidgetTester tester) async {
    tester.view.physicalSize = landscape;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path == '/song/url') {
          return jsonResponse({
            'url': ['https://audio.invalid/test.flac'],
          });
        }
        return jsonResponse({});
      }),
    );
    addTearDown(client.close);
    final api = MusicApi(client);
    final cache = CacheService(store: NoDiskStore());
    final auth = AuthController(api, cache)..isRestoring = false;
    final theme = ThemeController();
    final service = DownloadService();
    final downloads = DownloadController(service, api);
    final local = LocalMusicController(autoInit: false);
    addTearDown(auth.dispose);
    addTearDown(theme.dispose);
    addTearDown(service.dispose);
    addTearDown(downloads.dispose);
    addTearDown(local.dispose);
    await theme.setCarModeEnabled(false);
    final rig = PlaybackRig(api);
    try {
      await rig.player.settingsRestored;
      rig.player.restoreFromServerQueue(const [
        Song(id: 'a', hash: 'a', title: '歌曲A', artist: '歌手'),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          builder: (context, child) => AppShortcutScope(
            navigatorKey: Toast.navigatorKey,
            player: rig.player,
            onEscape: AppEvents.requestEscape,
            child: child!,
          ),
          home: AppShell(
            api: api,
            auth: auth,
            player: rig.player,
            theme: theme,
            downloads: downloads,
            cache: cache,
            localMusic: local,
          ),
        ),
      );
      await tester.pump();
      return rig;
    } catch (_) {
      await rig.dispose();
      rethrow;
    }
  }

  testWidgets('桌面键盘展开播放器，改窗后队列弹窗隔离焦点并返回原按钮', (tester) async {
    final rig = await pumpDesktop(tester);
    Future<void> key(LogicalKeyboardKey key, {bool shift = false}) async {
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(key);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
    }

    T? focusedInside<T extends Widget>() =>
        primaryFocus?.context?.findAncestorWidgetOfExactType<T>();
    String? button() => focusedInside<IconButton>()?.tooltip;
    Future<void> tabTo(String tooltip) async {
      final visited = <FocusNode?>{};
      while (button() != tooltip && visited.add(primaryFocus)) {
        await key(LogicalKeyboardKey.tab);
      }
      expect(button(), tooltip);
    }

    try {
      await tabTo('全屏歌词');
      expect(focusedInside<DesktopPlayerBar>(), isNotNull);
      final opener = primaryFocus;
      await key(LogicalKeyboardKey.tab, shift: true);
      expect(button(), '下一首');
      await key(LogicalKeyboardKey.tab);
      expect(primaryFocus, same(opener));
      await key(LogicalKeyboardKey.enter);
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(focusedInside<PlayerPage>(), isNotNull);
      await key(LogicalKeyboardKey.escape);
      expect(find.byType(PlayerPage), findsNothing);
      expect(primaryFocus, same(opener));

      await key(LogicalKeyboardKey.enter);
      expect(focusedInside<PlayerPage>(), isNotNull);
      for (final size in [portrait, landscape]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(find.byType(PlayerPage), findsOneWidget);
      }
      await key(LogicalKeyboardKey.tab);
      expect(focusedInside<PlayerPage>(), isNotNull);
      await tabTo('播放列表');
      expect(focusedInside<PlayerPage>(), isNotNull);
      final queueOpener = primaryFocus;
      await key(LogicalKeyboardKey.enter);
      expect(find.byType(BottomSheet), findsOneWidget);
      await key(LogicalKeyboardKey.tab);
      expect(button(), '定位到当前歌曲');
      final first = primaryFocus;
      for (final size in [const Size(920, 690), landscape]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(primaryFocus, same(first));
        // 从首项反向跨过弹窗边界，再正向返回，不能落到底层播控。
        await key(LogicalKeyboardKey.tab, shift: true);
        expect(focusedInside<BottomSheet>(), isNotNull);
        expect(primaryFocus, isNot(same(first)));
        await key(LogicalKeyboardKey.tab);
        expect(primaryFocus, same(first));
      }
      await key(LogicalKeyboardKey.escape);
      expect(find.byType(BottomSheet), findsNothing);
      expect(primaryFocus, same(queueOpener));
      expect(focusedInside<PlayerPage>(), isNotNull);
      await key(LogicalKeyboardKey.enter);
      expect(find.byType(BottomSheet), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await rig.dispose();
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('从桌面播放栏展开并切换横竖窗口后仍可用语义操作播放器', (tester) async {
    final rig = await pumpDesktop(tester);
    try {
      await tester.tap(find.byTooltip('全屏歌词'));

      // 横向返回键的 Tooltip 和实际执行点击的按钮分属父子语义节点。
      FinderBase<SemanticsNode> control(String tooltip) =>
          find.semantics.descendant(
            of: find.semantics.byPredicate((node) => node.tooltip == tooltip),
            matching: find.semantics.byAction(SemanticsAction.tap),
            matchRoot: true,
          );
      FinderBase<SemanticsNode> reachable(String name) {
        final button = control(name);
        expect(
          button,
          findsOne,
          reason: '${tester.view.physicalSize} 缺少「$name」',
        );
        expect(
          tester.semantics.simulatedAccessibilityTraversal(),
          contains(button.evaluate().single),
          reason: '无法遍历到「$name」',
        );
        return button;
      }

      void tapControl(String name) => tester.semantics.tap(reachable(name));

      for (final size in [landscape, portrait, landscape]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(find.byType(PlayerPage), findsOneWidget);
        expect(control('全屏歌词'), findsNothing);
        expect(rig.player.lyrics, isEmpty);
        for (final name in ['返回', '上一首', '播放', '下一首', '音量 100%', '播放列表']) {
          reachable(name);
        }
      }

      tapControl('播放');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(rig.audio.playing, isTrue);

      rig.player.lyrics = const [
        LyricLine(time: Duration.zero, text: '第一句'),
        LyricLine(time: Duration(seconds: 3), text: '第二句'),
      ];
      rig.player.notifyListeners();
      await tester.pump();
      final prefs = await SharedPreferences.getInstance();
      tapControl('放大歌词');
      await tester.pump();
      expect(prefs.getDouble('settings.lyric_scale'), 1.1);
      tapControl('缩小歌词');
      await tester.pump();
      expect(prefs.getDouble('settings.lyric_scale'), 1.0);

      // 加长歌词以便实际拖动，先让播放进度跨句，再在浏览时操作播控。
      rig.player.lyrics = [
        rig.player.lyrics.first,
        const LyricLine(
          time: Duration(seconds: 3),
          text: '第二句',
          words: [
            LyricWord(
              time: Duration(seconds: 3),
              duration: Duration(seconds: 1),
              text: '第二',
            ),
            LyricWord(
              time: Duration(seconds: 4),
              duration: Duration(seconds: 2),
              text: '句',
            ),
          ],
        ),
        for (var i = 2; i < 32; i++)
          LyricLine(
            time: Duration(seconds: i * 3),
            text: '第 $i 句',
          ),
      ];
      rig.player.notifyListeners();
      await tester.pump();
      final mac = defaultTargetPlatform == TargetPlatform.macOS;
      final panel = find.byType(mac ? BlurredLyricView : LyricView);
      // 自绘歌词本身可能没有文字节点，另核对绘制区域仍在局部隔离内。
      void expectIsolated(Finder view) {
        expect(
          find.ancestor(
            of: view,
            matching: find.byWidgetPredicate(
              (w) => w is ExcludeSemantics && w.excluding,
            ),
          ),
          findsWidgets,
        );
      }

      expectIsolated(panel);
      final controller = mac
          ? tester.widget<BlurredLyricView>(panel).controller
          : tester.widget<LyricView>(panel).controller;
      expect(controller.activeIndexNotifiter.value, 0);
      rig.audio.emitPosition(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.activeIndexNotifiter.value, 1);
      final lyric = find.semantics.byLabel(RegExp('第.*句'));
      if (mac) {
        expect(find.semantics.byLabel('当前歌词：第二句'), findsOne);
      } else {
        expect(lyric, findsNothing);
      }
      await tester.drag(panel, const Offset(0, -240));
      await tester.pump();
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(controller.selectedIndexNotifier.value, greaterThan(1));
      if (mac) {
        expect(find.semantics.byLabel(RegExp('^已定位歌词：')), findsOne);
      } else {
        expect(lyric, findsNothing);
      }
      tapControl('暂停');
      await tester.pumpAndSettle();
      expect(rig.audio.playing, isFalse);

      tester.view.physicalSize = portrait;
      await tester.pumpAndSettle();
      final preview = find.text('第 2 句');
      expect(preview, findsOneWidget);
      expectIsolated(preview);
      expect(find.semantics.byLabel('第 2 句'), findsNothing);
      await tester.drag(find.byType(PageView), const Offset(-640, 0));
      await tester.pumpAndSettle();
      final portraitLyrics = find.byType(BlurredLyricView).hitTestable();
      expect(portraitLyrics, findsOneWidget);
      expectIsolated(portraitLyrics);
      if (defaultTargetPlatform == TargetPlatform.windows) {
        expect(lyric, findsNothing);
      } else {
        expect(find.semantics.byLabel('当前歌词：第二句'), findsOne);
      }
      tester.view.physicalSize = landscape;
      await tester.pumpAndSettle();
      reachable('播放');
      tapControl('音量 100%');
      await tester.pumpAndSettle();
      tapControl('静音');
      await tester.pumpAndSettle();
      expect(rig.audio.volume, 0);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(control('音量 0%'), findsOne);

      tapControl('播放列表');
      await tester.pumpAndSettle();
      expect(find.text('播放队列'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      tapControl('返回');
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsNothing);
      expect(find.byTooltip('全屏歌词').hitTestable(), findsOneWidget);
      tapControl('全屏歌词');
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsOneWidget);
      tapControl('返回');
      await tester.pumpAndSettle();
      reachable('全屏歌词');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await rig.dispose();
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.desktop());

  testWidgets(
    'DesktopPlayerBar renders controls, mute, and queue toggle on macOS',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(1100, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = ThemeController();
        addTearDown(theme.dispose);
        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService());
        final player = PlayerController(
          api,
          _FakeHandler(),
          audioSessionProvider: () async => _FakeSession(),
        );
        await player.settingsRestored;
        addTearDown(player.dispose);
        addTearDown(auth.dispose);

        player.currentSong = const Song(
          id: 'mac-song',
          title: '夜曲',
          artist: '周杰伦',
          hash: 'hash-mac-song',
        );
        player.duration = const Duration(minutes: 3, seconds: 46);

        var openedPlayer = false;
        var toggledQueue = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: const SizedBox.expand(),
              bottomNavigationBar: DesktopPlayerBar(
                player: player,
                auth: auth,
                onOpenPlayer: () => openedPlayer = true,
                onToggleQueue: () => toggledQueue = true,
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('夜曲'), findsOneWidget);
        expect(find.text('周杰伦'), findsOneWidget);
        expect(find.byTooltip('上一首'), findsOneWidget);
        expect(find.byTooltip('下一首'), findsOneWidget);
        expect(find.byTooltip('状态栏歌词'), findsOneWidget);
        expect(find.byTooltip('播放队列'), findsOneWidget);

        player.isPreparing = true;
        for (final playing in [false, true]) {
          player.isPlaying = playing;
          player.notifyListeners();
          await tester.pump();
          final control = tester.widget<IconButton>(
            find.byWidgetPredicate(
              (w) =>
                  w is IconButton &&
                  w.tooltip == (playing ? '暂停 (空格)' : '播放 (空格)'),
            ),
          );
          expect(control.onPressed != null, playing);
        }
        player.isPreparing = player.isPlaying = false;
        player.notifyListeners();
        await tester.pump();
        await tester.tap(find.text('夜曲'));
        expect(openedPlayer, isTrue);

        await tester.tap(find.byTooltip('播放队列'));
        expect(toggledQueue, isTrue);

        await tester.tap(find.byIcon(Icons.volume_up_rounded));
        await tester.pump();
        expect(player.isMuted, isTrue);
        expect(find.byIcon(Icons.volume_off_rounded), findsOneWidget);

        player.currentSong = const Song(
          id: '/test/local.mp3',
          hash: 'local',
          source: SongSource.local,
          title: '本地曲目',
          artist: '歌手',
        );
        await player.toggleMute();
        await tester.pump();
        expect(find.text('本地'), findsOneWidget);
        await tester.tap(find.text('本地'));
        await tester.pump();
        expect(find.text('切换音质'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('SettingsPage & AppearanceSettingsPage align options for macOS', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      tester.view.physicalSize = const Size(1000, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final api = MusicApi(ApiClient());
      final auth = AuthController(api, CacheService());
      final theme = ThemeController();
      addTearDown(theme.dispose);
      final player = PlayerController(
        api,
        _FakeHandler(),
        audioSessionProvider: () async => _FakeSession(),
      );
      await player.settingsRestored;
      addTearDown(player.dispose);
      addTearDown(auth.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(
            api: api,
            auth: auth,
            player: player,
            theme: theme,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('状态栏歌词'), findsOneWidget);
      expect(find.text('播放页面阻止屏幕休眠'), findsOneWidget);
      expect(find.text('音效'), findsNothing);
      expect(find.text('音量均衡'), findsNothing);
      expect(find.text('连接新音频设备自动播放'), findsNothing);
      expect(find.text('与其他应用同时播放'), findsNothing);
      expect(find.text('蓝牙也播放无损'), findsNothing);

      await tester.ensureVisible(find.text('歌词延迟'));
      await tester.tap(find.text('歌词延迟'));
      await tester.pumpAndSettle();
      expect(find.textContaining('歌词比声音慢时向左调（提前）'), findsOneWidget);
      final slider = tester.widget<Slider>(find.byType(Slider).last);
      slider.onChanged!(-300);
      await tester.pump();
      expect(find.text('提前 0.3s（-300 ms）'), findsOneWidget);
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(player.lyricOffsetMs, -300);
      expect(
        player.lyricPosition.inMilliseconds,
        player.position.inMilliseconds + 300,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: AppearanceSettingsPage(theme: theme, player: player),
        ),
      );
      await tester.pump();

      expect(find.text('横屏模式'), findsNothing);
      expect(find.text('车机模式'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'DesktopPlayerBar fits minimum 840x580 window at 120% text scale and reloads quality immediately',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(840, 580);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = ThemeController();
        addTearDown(theme.dispose);
        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService());
        addTearDown(auth.dispose);

        var reloadCurrentSeen = false;
        AudioQuality? qualitySeen;
        final player = _QualitySpyPlayer(
          api,
          onSetQuality: (q, reloadCurrent) {
            qualitySeen = q;
            reloadCurrentSeen = reloadCurrent;
          },
        );
        await player.settingsRestored;
        addTearDown(player.dispose);
        player.currentSong = const Song(
          id: 's-narrow',
          title: '一首非常长非常长用于测试窄窗口截断不溢出的测试歌曲名称',
          artist: '歌手名字也很长用于测试布局边界',
          hash: 'hash-narrow',
        );
        player.duration = const Duration(minutes: 4, seconds: 20);

        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(840, 580),
                textScaler: TextScaler.linear(1.2),
              ),
              child: Scaffold(
                body: const SizedBox.expand(),
                bottomNavigationBar: DesktopPlayerBar(
                  player: player,
                  auth: auth,
                  onOpenPlayer: () {},
                  onToggleQueue: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(DesktopVolumeButton), findsOneWidget);

        // 点击音质徽标切换音质，验证 reloadCurrent == true
        await tester.tap(find.text(player.audioQuality.badge));
        await tester.pumpAndSettle();
        await tester.tap(find.text('高品音质'));
        await tester.pumpAndSettle();
        expect(qualitySeen, AudioQuality.high);
        expect(reloadCurrentSeen, isTrue);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'default macOS 1080x720 PlayerPage has desktop split layout, volume, drag area, and releases wakelock on hidden',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final screenCalls = <bool>[];
      const screenChannel = MethodChannel('kgka_music_hl/screen');
      const lyricsChannel = MethodChannel('kgka_music_hl/desktop_lyrics');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(screenChannel, (call) async {
            if (call.method == 'setKeepScreenOn') {
              screenCalls.add(call.arguments as bool);
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(lyricsChannel, (call) async {
            if (call.method == 'checkPermission') return true;
            return null;
          });

      try {
        tester.view.physicalSize = const Size(1080, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = ThemeController();
        await theme.setCarModeEnabled(false); // 明确关闭车机模式，验证普通 Mac 默认配置
        addTearDown(theme.dispose);

        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService());
        final player = PlayerController(
          api,
          _FakeHandler(),
          audioSessionProvider: () async => _FakeSession(),
        );
        await player.settingsRestored;
        await player.setKeepScreenOnEnabled(true);
        addTearDown(player.dispose);
        addTearDown(auth.dispose);

        player.currentSong = const Song(
          id: 'mac-default-player',
          title: '晴天',
          artist: '周杰伦',
          hash: 'hash-mac-default',
        );
        player.duration = const Duration(minutes: 4);

        await tester.pumpWidget(
          MaterialApp(
            builder: (_, child) => MacosWindowFrame(child: child!),
            home: PlayerPage(player: player, auth: auth, onClose: () {}),
          ),
        );
        await tester.pump();

        expect(find.byType(DesktopVolumeButton), findsOneWidget);
        expect(find.byType(MacosWindowDragArea), findsOneWidget);
        expect(screenCalls, [true]);

        // 模拟隐藏窗口（orderOut / AppLifecycleState.hidden），必须立即释放防休眠断言
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump();
        expect(screenCalls, [true, false]);

        // 恢复前台窗口时重新激活防休眠
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(screenCalls, [true, false, true]);

        // 播放页被其他页面路由覆盖时，必须释放常亮；返回播放页后恢复常亮
        final nav = Navigator.of(tester.element(find.byType(PlayerPage)));
        nav.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('二级覆盖页')),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(screenCalls, [true, false, true, false]);

        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(screenCalls, [true, false, true, false, true]);

        // 默认桌面播放页开启音乐游戏后可见音乐游戏入口和评论入口；更多菜单含详细信息/评论/游戏且隐藏 macOS 无效音效与悬浮歌词设置
        await tester.runAsync(() async {
          await player.setPlayerGameEnabled(true);
          await player.setDesktopLyricsEnabled(true);
        });
        await tester.pump();
        expect(find.byTooltip('音乐游戏'), findsOneWidget);
        expect(find.byTooltip('查看评论'), findsOneWidget);

        await tester.tap(find.byTooltip('更多'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('详细信息'), findsOneWidget);
        expect(find.text('查看评论'), findsOneWidget);
        expect(find.text('进入音乐游戏'), findsOneWidget);
        expect(find.text('状态栏歌词'), findsOneWidget);
        expect(find.text('音效'), findsNothing);
        expect(find.text('歌词设置'), findsNothing);

        // 即使直接进入 DesktopLyricsSettingsPage，macOS 也不得暴露浮窗透明度/颜色/锁位配置
        await tester.pumpWidget(
          MaterialApp(home: DesktopLyricsSettingsPage(player: player)),
        );
        await tester.pump();
        expect(find.text('状态栏歌词设置'), findsOneWidget);
        expect(find.text('背景透明度'), findsNothing);
        expect(find.text('歌词颜色'), findsNothing);
        expect(find.text('锁定位置'), findsNothing);
        expect(find.text('触摸穿透'), findsNothing);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(lyricsChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(screenChannel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'DesktopPlayerBar cancels stale progress drag when song changes before release',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(1080, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = ThemeController();
        addTearDown(theme.dispose);
        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService());
        addTearDown(auth.dispose);

        final seekLog = <(String?, Duration)>[];
        final player = _SeekRecordingPlayer(
          api,
          onSeek: (songHash, position) => seekLog.add((songHash, position)),
        );
        await player.settingsRestored;
        addTearDown(player.dispose);

        const songA = Song(
          id: 'drag-a',
          title: '歌曲 A',
          artist: '歌手',
          hash: 'HASH_DRAG_A',
        );
        const songB = Song(
          id: 'drag-b',
          title: '歌曲 B',
          artist: '歌手',
          hash: 'HASH_DRAG_B',
        );
        player.currentSong = songA;
        player.duration = const Duration(minutes: 3);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: const SizedBox.expand(),
              bottomNavigationBar: DesktopPlayerBar(
                player: player,
                auth: auth,
                onOpenPlayer: () {},
                onToggleQueue: () {},
              ),
            ),
          ),
        );
        await tester.pump();

        final sliderFinder = find.byType(Slider).first;
        final sliderRect = tester.getRect(sliderFinder);
        final start = Offset(sliderRect.left + 8, sliderRect.center.dy);
        final target = Offset(
          sliderRect.left + sliderRect.width * 0.66,
          sliderRect.center.dy,
        );

        // 开始拖动 A 歌进度到约 66%，松手前切到 5 分钟的 B 歌
        final gesture = await tester.startGesture(start);
        await tester.pump();
        await gesture.moveTo(target);
        await tester.pump();

        player.simulateTrackSwitch(songB, const Duration(minutes: 5));
        await tester.pump();

        // 切歌后继续移动，旧手势也不能在第二次 move 时重新绑定到 B。
        for (var i = 0; i < 3; i++) {
          await gesture.moveBy(const Offset(10, 0));
          await tester.pump();
        }
        await gesture.up();
        await tester.pump();

        // B 歌绝不能被旧拖动污染跳转到 03:19
        expect(seekLog, isEmpty);
        expect(player.positionNotifier.value, Duration.zero);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'LocalSongsPage folder sheet scrolls with 12 folders without overflow and reports playback error on missing file',
    (tester) async {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) {
        return;
      }
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(1080, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final theme = ThemeController();
        addTearDown(theme.dispose);
        final api = MusicApi(ApiClient());
        final auth = AuthController(api, CacheService());
        final player = PlayerController(
          api,
          _FakeHandler(),
          audioSessionProvider: () async => _FakeSession(),
        );
        await player.settingsRestored;
        addTearDown(auth.dispose);

        final dirs = <Directory>[];
        for (var i = 0; i < 12; i++) {
          dirs.add(Directory.systemTemp.createTempSync('ka_many_dir_${i}_'));
        }
        addTearDown(() {
          for (final d in dirs) {
            if (d.existsSync()) d.deleteSync(recursive: true);
          }
        });

        final localMusic = LocalMusicController(
          autoInit: false,
          desktopScannerOverride: (roots, _) async => DesktopLocalScanResult(
            // 模拟打开面板后旧目录失联，新增根目录仍可读。
            unavailableFolders: roots.length > 12 ? [roots[1]] : const [],
            songs: [
              Song(
                id: '${roots.first}/missing_file.mp3',
                title: '失联歌曲',
                artist: '测试歌手',
                hash: '${roots.first}/missing_file.mp3',
                source: SongSource.local,
              ),
            ],
          ),
        );
        addTearDown(localMusic.dispose);
        await tester.runAsync(() async {
          for (final d in dirs) {
            await localMusic.addFolder(d.path);
          }
        });

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: Toast.navigatorKey,
            builder: (_, child) => MacosWindowFrame(child: child!),
            home: LocalSongsPage(
              player: player,
              localMusic: localMusic,
              auth: auth,
            ),
          ),
        );
        await tester.pump();

        // 打开目录设置面板（12 个自定义根目录 + 子目录列表），零溢出且可滚动到勾选项
        await tester.tap(find.byTooltip('扫描目录设置'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.byType(CheckboxListTile),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.byType(CheckboxListTile), findsOneWidget);

        // 验证 macOS「添加目录」走原生 kgka_music_hl/macos_system 通道 pickDirectory（会自动关闭设置面板）
        final addedDir = Directory.systemTemp.createTempSync('ka_picked_dir_');
        addTearDown(() {
          if (addedDir.existsSync()) addedDir.deleteSync(recursive: true);
        });
        var pickDirectoryCalled = false;
        const macosSystemChannel = MethodChannel('kgka_music_hl/macos_system');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(macosSystemChannel, (call) async {
              if (call.method == 'pickDirectory') {
                pickDirectoryCalled = true;
                return addedDir.path;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(macosSystemChannel, null);
        });
        await tester.tap(find.text('添加目录'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(pickDirectoryCalled, isTrue);
        expect(localMusic.customFolders, contains(addedDir.path));
        expect(find.text('已添加目录，仍有 1 个目录暂不可访问'), findsOneWidget);
        expect(find.textContaining('扫描目录失败'), findsNothing);

        // 点击不存在文件的本地曲目，验证播放报错反馈
        await tester.tap(find.text('失联歌曲'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(player.errorMessage, isNotNull);
        expect(find.textContaining('播放失败'), findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpWidget(const SizedBox.shrink());
        player.dispose();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('macOS 侧边栏菜单项高亮容器铺满统一宽度，不随文字长度缩瘪', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = ThemeController();
      await theme.setCarModeEnabled(false);
      addTearDown(theme.dispose);
      final client = ApiClient(
        client: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(client.close);
      final api = MusicApi(client);
      final auth = AuthController(api, CacheService());
      addTearDown(auth.dispose);
      auth.session = const LoginSession(token: 'test', userId: '1');
      await auth.restore();
      final player = PlayerController(
        api,
        _FakeHandler(),
        audioSessionProvider: () async => _FakeSession(),
      );
      await player.settingsRestored;
      addTearDown(player.dispose);
      final service = DownloadService();
      addTearDown(service.dispose);
      final downloads = DownloadController(service, api);
      addTearDown(downloads.dispose);
      final local = LocalMusicController(autoInit: false);
      addTearDown(local.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: AppShell(
            api: api,
            auth: auth,
            player: player,
            theme: theme,
            downloads: downloads,
            cache: CacheService(),
            localMusic: local,
            playbackRestored: Future<void>.value(),
          ),
        ),
      );
      await tester.pump();

      // 悬浮 Dock 取代固定侧栏后，所有高亮都应铺满两侧各留 8px 的内容区。
      final dock = tester.getRect(
        find.byKey(const ValueKey<String>('desktop_floating_dock')),
      );
      for (final label in ['首页', '排行榜', '电台', '我的']) {
        final highlight = tester.getRect(
          find.ancestor(
            of: find.text(label),
            matching: find.byType(AnimatedContainer),
          ),
        );
        expect(highlight.left, closeTo(dock.left + 8, 0.01), reason: label);
        expect(highlight.right, closeTo(dock.right - 8, 0.01), reason: label);
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

class _QualitySpyPlayer extends PlayerController {
  _QualitySpyPlayer(MusicApi api, {required this.onSetQuality})
    : super(
        api,
        _FakeHandler(),
        audioSessionProvider: () async => _FakeSession(),
      );

  final void Function(AudioQuality quality, bool reloadCurrent) onSetQuality;

  @override
  Future<void> setAudioQuality(
    AudioQuality quality, {
    bool reloadCurrent = false,
  }) async {
    onSetQuality(quality, reloadCurrent);
    await super.setAudioQuality(quality, reloadCurrent: false);
  }
}

class _SeekRecordingPlayer extends PlayerController {
  _SeekRecordingPlayer(MusicApi api, {required this.onSeek})
    : super(
        api,
        _FakeHandler(),
        audioSessionProvider: () async => _FakeSession(),
      );

  final void Function(String? songHash, Duration position) onSeek;
  int _fakeRequestSerial = 1;

  @override
  int get playRequestSerial => _fakeRequestSerial;

  void simulateTrackSwitch(Song nextSong, Duration nextDuration) {
    _fakeRequestSerial++;
    currentSong = nextSong;
    duration = nextDuration;
    position = Duration.zero;
    positionNotifier.value = Duration.zero;
    notifyListeners();
  }

  @override
  Future<void> seek(
    Duration position, {
    Song? expectedSong,
    int? expectedPlayRequest,
  }) async {
    if ((expectedSong != null && currentSong?.hash != expectedSong.hash) ||
        (expectedPlayRequest != null &&
            expectedPlayRequest != playRequestSerial)) {
      return;
    }
    onSeek(currentSong?.hash, position);
    this.position = position;
    positionNotifier.value = position;
    notifyListeners();
  }
}
