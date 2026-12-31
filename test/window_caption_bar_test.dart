import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/caption_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';
import 'package:kgka_music_hl/ui/widgets/window_caption_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/playback.dart';

/// 顶栏的拖拽只认鼠标左键。
///
/// 顶栏覆盖在窗口最上方，是唯一能发起「拖动窗口」的区域。原先按下任意键
/// 都记录起点，于是右键或中键在顶栏上按下后移动超过阈值也会调用
/// startDragMove()，窗口跟着光标走 —— 用户只是想在顶栏上点右键就会把窗口
/// 拖走。这里锁定左键这一个条件。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('kgka_music_hl/caption');

  late List<MethodCall> calls;

  setUp(() {
    calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    AppEvents.playerPageOnTop.value = false;
  });

  const metrics = CaptionMetrics(
    heightPx: 32,
    buttonWidthPx: 46,
    devicePixelRatio: 1.0,
  );

  Future<void> pumpBar(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              WindowCaptionBar(
                metrics: metrics,
                service: CaptionService(),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// 在顶栏空白处按下并横向拖动，超过 4 逻辑像素的阈值。
  ///
  /// 用 TestPointer 显式投递事件：startGesture 的 buttons 参数只在按下时
  /// 生效，后续 move 的 buttons 需要自己带，否则 PointerMoveEvent.buttons
  /// 与预期不符。
  Future<void> dragWithButton(WidgetTester tester, int buttons) async {
    final pointer = TestPointer(1, PointerDeviceKind.mouse, null, buttons);
    const start = Offset(60, 16);

    await tester.sendEventToBinding(pointer.down(start));
    await tester.pump();
    await tester.sendEventToBinding(
      pointer.move(start + const Offset(20, 0)),
    );
    await tester.pump();
    await tester.sendEventToBinding(pointer.up());
    await tester.pump();
    // 双击识别器在按下时会挂一个 40ms 计时器，等它走完再结束用例。
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('左键拖动顶栏会发起窗口移动', (tester) async {
    await pumpBar(tester);
    calls.clear();
    await dragWithButton(tester, kPrimaryMouseButton);
    await tester.pump();

    expect(
      calls.where((c) => c.method == 'startDragMove'),
      hasLength(1),
      reason: '左键在顶栏拖动应当触发 startDragMove，实际收到 '
          '${calls.map((c) => c.method).toList()}',
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('右键或中键拖动顶栏不发起窗口移动', (tester) async {
    await pumpBar(tester);
    calls.clear();

    await dragWithButton(tester, kSecondaryMouseButton);
    await tester.pump();
    expect(
      calls.where((c) => c.method == 'startDragMove'),
      isEmpty,
      reason: '右键按下不应触发窗口拖拽',
    );

    await dragWithButton(tester, kTertiaryButton);
    await tester.pump();
    expect(
      calls.where((c) => c.method == 'startDragMove'),
      isEmpty,
      reason: '中键按下不应触发窗口拖拽',
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('浅色主题下播放页盖上来时按钮切成浅色前景', (tester) async {
    await pumpBar(tester);
    Color? iconColor() =>
        tester.widget<Icon>(find.byIcon(Icons.remove_rounded)).color;
    final onSurface = Theme.of(tester.element(find.byType(WindowCaptionBar)))
        .colorScheme
        .onSurfaceVariant;
    expect(iconColor(), onSurface, reason: '普通页面沿用主题前景色');

    AppEvents.playerPageOnTop.value = true;
    await tester.pump();
    expect(iconColor(), Colors.white, reason: '播放页是深色封面背景');

    AppEvents.playerPageOnTop.value = false;
    await tester.pump();
    expect(iconColor(), onSurface, reason: '播放页退出后恢复主题前景色');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('PlayerRoute 被 pushAndRemoveUntil 移除（不走 didPop）时也复位 playerPageOnTop', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(client.close);
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService());
    addTearDown(auth.dispose);
    final rig = PlaybackRig(api);
    addTearDown(rig.dispose);
    final navKey = GlobalKey<NavigatorState>();

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        home: const Scaffold(body: SizedBox()),
      ),
    );
    await tester.pump();

    navKey.currentState!.push(PlayerRoute(rig.player, auth));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(AppEvents.playerPageOnTop.value, isTrue);

    navKey.currentState!.pushAndRemoveUntil(
      MaterialPageRoute<void>(builder: (_) => const SizedBox()),
      (route) => false,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(AppEvents.playerPageOnTop.value, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('AppShell 卸载时复位 playerPageOnTop', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(client.close);
    final api = MusicApi(client);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    final auth = AuthController(api, CacheService());
    addTearDown(auth.dispose);
    final rig = PlaybackRig(api);
    addTearDown(rig.dispose);
    final downloadService = DownloadService();
    addTearDown(downloadService.dispose);
    final downloads = DownloadController(downloadService, api);
    addTearDown(downloads.dispose);
    final local = LocalMusicController(autoInit: false);
    addTearDown(local.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(
          api: api,
          auth: auth,
          player: rig.player,
          theme: theme,
          downloads: downloads,
          cache: CacheService(),
          localMusic: local,
        ),
      ),
    );
    await tester.pump();

    AppEvents.playerPageOnTop.value = true;
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    expect(AppEvents.playerPageOnTop.value, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
