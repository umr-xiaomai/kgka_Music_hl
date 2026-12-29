import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/macos_system_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';
import 'package:kgka_music_hl/ui/design_tokens.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
import 'package:kgka_music_hl/ui/pages/library_page.dart';
import 'package:kgka_music_hl/ui/pages/radio_page.dart';
import 'package:kgka_music_hl/ui/pages/rank_page.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:kgka_music_hl/ui/pages/settings_page.dart';
import 'package:kgka_music_hl/ui/widgets/desktop_player_bar.dart';
import 'package:kgka_music_hl/ui/widgets/liquid_glass_ui.dart';
import 'package:kgka_music_hl/ui/widgets/macos_window_drag_area.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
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
  Future<void> pause({bool userInitiated = true}) async {}
  @override
  Future<void> close() async {}
}

const _dockKey = ValueKey<String>('desktop_floating_dock');

Future<({ThemeController theme, PlayerController player})> _pumpDesktopShell(
  WidgetTester tester, {
  required TargetPlatform platform,
  Size size = const Size(1080, 720),
  bool liquidGlassEnabled = true,
  Brightness brightness = Brightness.light,
  Song? initialSong,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final theme = ThemeController();
  await theme.setCarModeEnabled(false);
  await theme.setLiquidGlassEnabled(liquidGlassEnabled);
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
  if (initialSong != null) {
    player.currentSong = initialSong;
  }
  addTearDown(player.dispose);

  final downloadService = DownloadService();
  addTearDown(downloadService.dispose);
  final downloads = DownloadController(downloadService, api);
  addTearDown(downloads.dispose);
  final localMusic = LocalMusicController(autoInit: false);
  addTearDown(localMusic.dispose);

  final baseTheme = brightness == Brightness.dark
      ? AppTheme.dark()
      : AppTheme.light();

  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: Toast.navigatorKey,
      theme: baseTheme.copyWith(platform: platform),
      builder: (_, child) => platform == TargetPlatform.macOS
          ? MacosWindowFrame(child: child!)
          : child!,
      home: AppShell(
        api: api,
        auth: auth,
        player: player,
        theme: theme,
        downloads: downloads,
        cache: CacheService(),
        localMusic: localMusic,
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  return (theme: theme, player: player);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    MacosSystemService.setWindowResizingForTest(false);
  });

  tearDown(() {
    MacosSystemService.setWindowResizingForTest(false);
  });

  testWidgets(
    '3-platform desktop shell renders floating Dock in Stack with content inset, drag clearance, and full-width highlights',
    (tester) async {
      final platform = defaultTargetPlatform;
      await _pumpDesktopShell(tester, platform: platform);

      final dockFinder = find.byKey(_dockKey);
      expect(dockFinder, findsOneWidget);

      // RepaintBoundary wraps the floating Dock.
      expect(tester.widget(dockFinder), isA<RepaintBoundary>());

      // Rounded ClipRRect with AppRadius.xxl.
      final clipRRect = tester.widget<ClipRRect>(
        find.descendant(of: dockFinder, matching: find.byType(ClipRRect)).first,
      );
      expect(clipRRect.borderRadius, BorderRadius.circular(AppRadius.xxl));

      // Floating Dock geometry & outer margin, non-overlapping with macOS 0..32dp drag area.
      final dockRect = tester.getRect(dockFinder);
      expect(dockRect.left, AppLayout.desktopDockMarginLeft);
      expect(dockRect.width, AppLayout.desktopDockWidth);
      expect(dockRect.top, platform == TargetPlatform.macOS ? 38.0 : 12.0);
      if (platform == TargetPlatform.macOS) {
        final dragRect = tester.getRect(find.byType(MacosWindowDragArea));
        expect(dockRect.top, greaterThanOrEqualTo(dragRect.bottom));
      }
      expect(
        dockRect.bottom,
        closeTo(
          720.0 -
              AppLayout.desktopPlayerBarHeight -
              AppLayout.desktopDockMarginBottom,
          0.01,
        ),
      );

      // Page content has proper left inset (100dp) so it is not obscured by the floating Dock.
      final homeRect = tester.getRect(find.byType(HomePage));
      expect(homeRect.left, AppLayout.desktopDockContentInset);
      expect(homeRect.left, greaterThan(dockRect.right));

      // Destination items span full inner width (80 - 8*2 = 64) so highlights are not squished.
      final animatedContainers = tester
          .widgetList<AnimatedContainer>(
            find.descendant(
              of: dockFinder,
              matching: find.byType(AnimatedContainer),
            ),
          )
          .toList();
      expect(animatedContainers.length, 6);
      for (final finder in [
        find.ancestor(
          of: find.text('搜索'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('首页'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('排行榜'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('电台'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('我的'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('设置'),
          matching: find.byType(AnimatedContainer),
        ),
      ]) {
        expect(tester.getSize(finder).width, closeTo(64.0, 0.01));
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'All 3 desktop platforms use unified Flutter BackdropFilter glass with no native sidebar glass channel calls or background cutout',
    (tester) async {
      final platform = defaultTargetPlatform;
      const channel = MethodChannel('kgka_music_hl/macos_system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final invokedMethods = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        invokedMethods.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      const song = Song(id: '1', hash: 'h1', title: '测试歌曲', artist: '歌手');
      final env = await _pumpDesktopShell(
        tester,
        platform: platform,
        initialSong: song,
      );

      final dockFinder = find.byKey(_dockKey);
      final dockBlurFinder = find.descendant(
        of: dockFinder,
        matching: find.byType(BackdropFilter),
      );

      // Liquid glass enabled -> unified Flutter BackdropFilter active on macOS, Windows, Linux.
      expect(dockBlurFinder, findsOneWidget);
      expect(find.byType(LiquidGlassBackground), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(LiquidGlassBackground),
          matching: find.byType(ClipPath),
        ),
        findsNothing,
      );
      expect(invokedMethods, isNot(contains('setSidebarGlass')));
      expect(invokedMethods, isNot(contains('isFullScreen')));

      // Trigger player overlay transition -> BackdropFilter freezes during animation.
      AppEvents.requestOpenPlayer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(dockBlurFinder, findsNothing);

      // Finish opening and close player overlay -> BackdropFilter resumes.
      await tester.pump(const Duration(milliseconds: 350));
      AppEvents.requestEscape();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(dockBlurFinder, findsOneWidget);

      // Custom background mode keeps unified BackdropFilter active.
      await env.theme.setBackgroundEnabled(true);
      await tester.pump();
      expect(dockBlurFinder, findsOneWidget);
      await env.theme.setBackgroundEnabled(false);
      await tester.pump();
      expect(dockBlurFinder, findsOneWidget);

      // Disable liquid glass -> BackdropFilter removed.
      await env.theme.setLiquidGlassEnabled(false);
      await tester.pump();
      expect(dockBlurFinder, findsNothing);

      // Re-enable liquid glass -> BackdropFilter restored.
      await env.theme.setLiquidGlassEnabled(true);
      await tester.pump();
      expect(dockBlurFinder, findsOneWidget);

      // Still zero native sidebar glass / fullscreen channel calls across all transitions.
      expect(invokedMethods, isNot(contains('setSidebarGlass')));
      expect(invokedMethods, isNot(contains('isFullScreen')));
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'Clicking every floating Dock destination on macOS, Windows, and Linux switches pages and triggers callbacks cleanly',
    (tester) async {
      final platform = defaultTargetPlatform;
      await _pumpDesktopShell(tester, platform: platform);

      final dockFinder = find.byKey(_dockKey);
      expect(find.byType(HomePage), findsOneWidget);
      expect(find.byType(RankPage), findsNothing);
      expect(find.byType(RadioPage), findsNothing);
      expect(find.byType(LibraryPage), findsNothing);

      // Tap 排行榜 -> switches to RankPage (index 1).
      await tester.tap(
        find.descendant(of: dockFinder, matching: find.text('排行榜')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(RankPage), findsOneWidget);
      expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 1);

      // Tap 电台 -> switches to RadioPage (index 2).
      await tester.tap(
        find.descendant(of: dockFinder, matching: find.text('电台')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(RadioPage), findsOneWidget);
      expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 2);

      // Tap 我的 -> switches to LibraryPage (index 3).
      await tester.tap(
        find.descendant(of: dockFinder, matching: find.text('我的')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(LibraryPage), findsOneWidget);
      expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 3);

      // Tap 首页 -> switches back to HomePage (index 0).
      await tester.tap(
        find.descendant(of: dockFinder, matching: find.text('首页')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, 0);

      // Tap 搜索 -> opens SearchPage route, then pop back.
      await tester.tap(
        find.descendant(of: dockFinder, matching: find.text('搜索')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SearchPage), findsOneWidget);
      Navigator.of(tester.element(find.byType(SearchPage))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(SearchPage), findsNothing);

      // Tap 设置 -> opens SettingsPage route, then pop back.
      await tester.tap(
        find.descendant(of: dockFinder, matching: find.text('设置')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SettingsPage), findsOneWidget);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
  );

  testWidgets(
    'Floating Dock adapts surface tint, border, and shadow cleanly for light and dark themes',
    (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        await _pumpDesktopShell(
          tester,
          platform: TargetPlatform.macOS,
          brightness: brightness,
        );
        // Allow MaterialApp's AnimatedTheme to settle when switching brightness.
        await tester.pump(const Duration(milliseconds: 300));

        final dockFinder = find.byKey(_dockKey);
        final outerBox = tester.widget<DecoratedBox>(
          find
              .descendant(of: dockFinder, matching: find.byType(DecoratedBox))
              .first,
        );
        final outerDecoration = outerBox.decoration as BoxDecoration;
        expect(outerDecoration.boxShadow, isNotEmpty);

        final innerBox = tester.widget<DecoratedBox>(
          find
              .descendant(
                of: find.descendant(
                  of: dockFinder,
                  matching: find.byType(BackdropFilter),
                ),
                matching: find.byType(DecoratedBox),
              )
              .first,
        );
        final innerDecoration = innerBox.decoration as BoxDecoration;
        expect(innerDecoration.color, isNotNull);
        expect(innerDecoration.border, isA<Border>());

        if (brightness == Brightness.dark) {
          expect(innerDecoration.color!.a, closeTo(0.72, 0.01));
          expect(
            outerDecoration.boxShadow!.first.color,
            const Color(0x4D000000),
          );
        } else {
          expect(innerDecoration.color!.a, closeTo(0.78, 0.01));
          expect(
            outerDecoration.boxShadow!.first.color,
            const Color(0x16000000),
          );
        }
      }
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'Window resize and zoom freeze BackdropFilter in _KaNavigationRail and restore it when settled',
    (tester) async {
      const channel = MethodChannel('kgka_music_hl/macos_system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var toggleZoomCalls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'toggleWindowZoom') {
          toggleZoomCalls++;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await _pumpDesktopShell(tester, platform: TargetPlatform.macOS);

      final dockFinder = find.byKey(_dockKey);
      final dockBlurFinder = find.descendant(
        of: dockFinder,
        matching: find.byType(BackdropFilter),
      );
      expect(dockBlurFinder, findsOneWidget);

      // Direct resize state helper freezes and restores BackdropFilter.
      MacosSystemService.setWindowResizingForTest(true);
      await tester.pump();
      expect(dockBlurFinder, findsNothing);

      MacosSystemService.setWindowResizingForTest(false);
      await tester.pump();
      expect(dockBlurFinder, findsOneWidget);

      // toggleWindowZoom freezes immediately on the first frame before native round-trip.
      final zoomFuture = MacosSystemService.toggleWindowZoom();
      expect(MacosSystemService.windowResizingNotifier.value, isTrue);
      await tester.pump();
      expect(dockBlurFinder, findsNothing);
      await zoomFuture;
      expect(toggleZoomCalls, 1);

      // Native onWindowResizeStateChanged(false) restores BackdropFilter immediately.
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onWindowResizeStateChanged', false),
        ),
        (_) {},
      );
      await tester.pump();
      expect(MacosSystemService.windowResizingNotifier.value, isFalse);
      expect(dockBlurFinder, findsOneWidget);

      // Safety fallback timer clears resizing if native never sends false.
      await MacosSystemService.toggleWindowZoom();
      await tester.pump();
      expect(dockBlurFinder, findsNothing);
      await tester.pump(const Duration(milliseconds: 700));
      expect(MacosSystemService.windowResizingNotifier.value, isFalse);
      expect(dockBlurFinder, findsOneWidget);

      // Disposing AppShell while fallback timer is active cancels it cleanly.
      await MacosSystemService.toggleWindowZoom();
      expect(MacosSystemService.windowResizingNotifier.value, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(MacosSystemService.windowResizingNotifier.value, isFalse);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'DesktopPlayerBar skips BackdropFilter without custom background and freezes it during window resize when enabled',
    (tester) async {
      final env = await _pumpDesktopShell(
        tester,
        platform: TargetPlatform.macOS,
        liquidGlassEnabled: true,
      );

      final barFinder = find.byType(DesktopPlayerBar);
      final barBlurFinder = find.descendant(
        of: barFinder,
        matching: find.byType(BackdropFilter),
      );
      expect(barFinder, findsOneWidget);

      // Default (backgroundEnabled == false): no BackdropFilter on DesktopPlayerBar.
      expect(env.theme.backgroundEnabled, isFalse);
      expect(barBlurFinder, findsNothing);

      // Enable custom background + liquid glass -> BackdropFilter active.
      await env.theme.setBackgroundEnabled(true);
      await tester.pump();
      expect(barBlurFinder, findsOneWidget);

      // Window resize freezes DesktopPlayerBar BackdropFilter and restores on end.
      MacosSystemService.setWindowResizingForTest(true);
      await tester.pump();
      expect(barBlurFinder, findsNothing);

      MacosSystemService.setWindowResizingForTest(false);
      await tester.pump();
      expect(barBlurFinder, findsOneWidget);

      // Disable liquid glass -> BackdropFilter removed even with custom background on.
      await env.theme.setLiquidGlassEnabled(false);
      await tester.pump();
      expect(barBlurFinder, findsNothing);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'MacosWindowFrame enforces padding.top >= 32 and viewPadding.top >= 32 on macOS',
    (tester) async {
      late MediaQueryData capturedZero;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1080, 720),
            padding: EdgeInsets.zero,
            viewPadding: EdgeInsets.zero,
          ),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MacosWindowFrame(
              child: Builder(
                builder: (context) {
                  capturedZero = MediaQuery.of(context);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );

      expect(capturedZero.padding.top, greaterThanOrEqualTo(32.0));
      expect(capturedZero.viewPadding.top, greaterThanOrEqualTo(32.0));
      expect(find.byType(MacosWindowDragArea), findsOneWidget);

      late MediaQueryData capturedLarger;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1080, 720),
            padding: EdgeInsets.only(top: 44),
            viewPadding: EdgeInsets.only(top: 44),
          ),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MacosWindowFrame(
              child: Builder(
                builder: (context) {
                  capturedLarger = MediaQuery.of(context);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );

      expect(capturedLarger.padding.top, 44.0);
      expect(capturedLarger.viewPadding.top, 44.0);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );
}
