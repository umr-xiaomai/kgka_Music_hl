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
import 'package:kgka_music_hl/ui/design_tokens.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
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

  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: Toast.navigatorKey,
      theme: ThemeData(platform: platform, useMaterial3: true),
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
    MacosSystemService.isFullScreen.value = false;
  });

  tearDown(() {
    MacosSystemService.isFullScreen.value = false;
  });

  testWidgets(
    '3-platform desktop shell renders floating Dock in Stack with content inset and full-width highlights',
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

      // Floating Dock geometry & outer margin.
      final dockRect = tester.getRect(dockFinder);
      expect(dockRect.left, AppLayout.desktopDockMarginLeft);
      expect(dockRect.width, AppLayout.desktopDockWidth);
      expect(dockRect.top, platform == TargetPlatform.macOS ? 38.0 : 12.0);
      expect(
        dockRect.bottom,
        closeTo(
          720.0 -
              AppLayout.desktopPlayerBarHeight -
              AppLayout.desktopDockMarginBottom,
          0.01,
        ),
      );

      // Page content has proper left inset so it is not obscured by the floating Dock.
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
          of: find.text('首页'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('排行榜'),
          matching: find.byType(AnimatedContainer),
        ),
        find.ancestor(
          of: find.text('我的'),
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
    'Windows/Linux floating Dock uses BackdropFilter, respects liquidGlassEnabled toggle, and freezes during player transition',
    (tester) async {
      final platform = defaultTargetPlatform;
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

      // Liquid glass enabled -> BackdropFilter active, no macOS cutout.
      expect(dockBlurFinder, findsOneWidget);
      final bg = tester.widget<LiquidGlassBackground>(
        find.byType(LiquidGlassBackground),
      );
      expect(bg.transparentCutout, isNull);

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

      // Disable liquid glass -> BackdropFilter removed.
      await env.theme.setLiquidGlassEnabled(false);
      await tester.pump();
      expect(dockBlurFinder, findsNothing);

      // Re-enable liquid glass -> BackdropFilter restored.
      await env.theme.setLiquidGlassEnabled(true);
      await tester.pump();
      expect(dockBlurFinder, findsOneWidget);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'macOS floating Dock syncs native NSVisualEffectView, punches out LiquidGlassBackground, and falls back gracefully on fullscreen/toggle/overlay/resize',
    (tester) async {
      const channel = MethodChannel('kgka_music_hl/macos_system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final glassCalls = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setSidebarGlass') {
          glassCalls.add(Map<Object?, Object?>.from(call.arguments as Map));
        } else if (call.method == 'isFullScreen') {
          return false;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      const song = Song(id: '2', hash: 'h2', title: 'macOS测试', artist: '歌手');
      final env = await _pumpDesktopShell(
        tester,
        platform: TargetPlatform.macOS,
        initialSong: song,
      );

      final dockFinder = find.byKey(_dockKey);
      final dockBlurFinder = find.descendant(
        of: dockFinder,
        matching: find.byType(BackdropFilter),
      );

      // Native glass active: Flutter BackdropFilter skipped, background cutout active, native channel synced.
      expect(dockBlurFinder, findsNothing);
      final bg = tester.widget<LiquidGlassBackground>(
        find.byType(LiquidGlassBackground),
      );
      expect(bg.transparentCutout, isNotNull);
      expect(bg.transparentCutout!.tlRadiusX, AppRadius.xxl);
      expect(glassCalls, isNotEmpty);
      expect(glassCalls.last['visible'], isTrue);
      expect(glassCalls.last['x'], AppLayout.desktopDockMarginLeft);
      expect(glassCalls.last['width'], AppLayout.desktopDockWidth);
      expect(glassCalls.last['cornerRadius'], AppRadius.xxl);
      final initialHeight = glassCalls.last['height'] as double;
      expect(initialHeight, greaterThan(0));

      // Window resize -> native glass frame updates with new height.
      tester.view.physicalSize = const Size(1200, 860);
      await tester.pump();
      await tester.pump();
      expect(glassCalls.last['visible'], isTrue);
      expect(glassCalls.last['height'] as double, greaterThan(initialHeight));

      // Fullscreen fallback -> hides native glass, removes cutout, activates Flutter BackdropFilter.
      MacosSystemService.isFullScreen.value = true;
      await tester.pump();
      await tester.pump();
      expect(glassCalls.last['visible'], isFalse);
      expect(
        tester
            .widget<LiquidGlassBackground>(find.byType(LiquidGlassBackground))
            .transparentCutout,
        isNull,
      );
      expect(dockBlurFinder, findsOneWidget);

      // Exit fullscreen -> native glass restores.
      MacosSystemService.isFullScreen.value = false;
      await tester.pump();
      await tester.pump();
      expect(glassCalls.last['visible'], isTrue);
      expect(
        tester
            .widget<LiquidGlassBackground>(find.byType(LiquidGlassBackground))
            .transparentCutout,
        isNotNull,
      );
      expect(dockBlurFinder, findsNothing);

      // Player overlay open -> hides native glass and removes cutout.
      AppEvents.requestOpenPlayer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(glassCalls.last['visible'], isFalse);
      expect(
        tester
            .widget<LiquidGlassBackground>(find.byType(LiquidGlassBackground))
            .transparentCutout,
        isNull,
      );

      // Close player overlay -> native glass restores.
      await tester.pump(const Duration(milliseconds: 350));
      AppEvents.requestEscape();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(glassCalls.last['visible'], isTrue);

      // Custom background enabled -> falls back to Flutter BackdropFilter.
      await env.theme.setBackgroundEnabled(true);
      await tester.pump();
      await tester.pump();
      expect(glassCalls.last['visible'], isFalse);
      expect(dockBlurFinder, findsOneWidget);
      await env.theme.setBackgroundEnabled(false);
      await tester.pump();
      await tester.pump();
      expect(glassCalls.last['visible'], isTrue);

      // Disable liquidGlassEnabled -> hides native glass and keeps no BackdropFilter.
      await env.theme.setLiquidGlassEnabled(false);
      await tester.pump();
      await tester.pump();
      expect(glassCalls.last['visible'], isFalse);
      expect(dockBlurFinder, findsNothing);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );
}
