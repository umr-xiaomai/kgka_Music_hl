import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/caption_service.dart';
import 'package:kgka_music_hl/ui/widgets/window_caption_bar.dart';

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
}
