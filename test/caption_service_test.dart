import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kgka_music_hl/services/caption_service.dart';

/// 下沉式标题栏的通道契约与几何换算测试。
///
/// 这些测试锁住两件事：
///
/// 1. **协议**：方法名与参数形状。原生侧（windows/runner/caption.cpp）按同样的
///    名字解析，任一侧改名都会在这里先失败。
/// 2. **几何换算**：Dart 拿到的物理像素如何变成逻辑像素。这里最容易出错，
///    且错了就直接表现为「顶栏和内容重叠」或「顶栏下留一条缝」——正是本次
///    要消除的两个问题。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('kgka_music_hl/caption');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final calls = <MethodCall>[];

  /// 原生 getMetrics 的返回值（物理像素）。各测试按需覆盖。
  Map<String, dynamic> metricsReply = {
    'captionHeight': 31,
    'buttonWidth': 46,
  };

  setUp(() {
    calls.clear();
    metricsReply = {
      'captionHeight': 31,
      'buttonWidth': 46,
    };
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getMetrics':
          return metricsReply;
        case 'isMaximized':
          return false;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('平台支持', () {
    test('Windows 上 isSupported 为真', () {
      expect(CaptionService.isSupported, isTrue);
    });

    test('非 Windows 平台 isSupported 为假', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(CaptionService.isSupported, isFalse);
    });

    test('非 Windows 平台上所有方法都是空操作，不发任何通道调用', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final service = CaptionService();
      await service.initialize();
      expect(await service.getMetrics(), isNull);
      expect(await service.queryMaximized(), isFalse);
      await service.minimize();
      await service.toggleMaximize();
      await service.close();
      await service.startDragMove();
      expect(calls, isEmpty);
    });
  });

  group('getMetrics', () {
    test('读取成功时返回几何，且换算成逻辑像素', () async {
      final service = CaptionService();
      final metrics = await service.getMetrics();
      expect(metrics, isNotNull);
      // 物理像素必须原样保留原生给的值。
      expect(metrics!.heightPx, 31);
      expect(metrics.buttonWidthPx, 46);
      expect(calls.single.method, 'getMetrics');

      // 逻辑像素依赖运行环境的 devicePixelRatio，不能写死成「物理=逻辑」：
      // flutter test 的测试视图像素比并不恒定。这里改为验证**换算关系本身**
      // ——高度等于物理高度除以像素比后向上取整到 0.5 的倍数。
      expect(metrics.devicePixelRatio, greaterThan(0));
      final expectedHeight =
          (metrics.heightPx / metrics.devicePixelRatio * 2).ceilToDouble() / 2;
      expect(metrics.height, closeTo(expectedHeight, 0.001));
      expect(
        metrics.buttonWidth,
        closeTo(metrics.buttonWidthPx / metrics.devicePixelRatio, 0.001),
      );
    });

    test('原生返回 null 时返回 null，不崩溃', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      final service = CaptionService();
      expect(await service.getMetrics(), isNull);
    });

    test('原生返回非法值（0 或负数）时返回 null', () async {
      metricsReply = {'captionHeight': 0, 'buttonWidth': 46};
      expect(await CaptionService().getMetrics(), isNull);

      metricsReply = {'captionHeight': 31, 'buttonWidth': -1};
      expect(await CaptionService().getMetrics(), isNull);
    });

    test('优先使用原生下发的 dpi 换算像素比，不依赖视图 DPR', () async {
      metricsReply = {'captionHeight': 46, 'buttonWidth': 69, 'dpi': 144};
      final metrics = await CaptionService().getMetrics();
      expect(metrics, isNotNull);
      expect(metrics!.devicePixelRatio, closeTo(1.5, 0.0001));
      expect(metrics.height, closeTo(31.0, 0.001));
      expect(metrics.buttonWidth, closeTo(46.0, 0.001));
    });

    test('原生返回缺字段时返回 null', () async {
      metricsReply = {'captionHeight': 31};
      expect(await CaptionService().getMetrics(), isNull);
    });

    test('原生模块缺失（MissingPluginException）时返回 null 而不是抛出', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw MissingPluginException('no native module');
      });
      expect(await CaptionService().getMetrics(), isNull);
    });
  });

  group('几何换算', () {
    test('高度向上取整到 0.5 的倍数，避免留缝', () {
      // 31 / 1.5 = 20.666…，向上取整到 0.5 → 21.0。
      // 若向下取整成 20.5，顶栏会比原生矮，下面露出 1px 未覆盖区域。
      const metrics = CaptionMetrics(
        heightPx: 31,
        buttonWidthPx: 46,
        devicePixelRatio: 1.5,
      );
      expect(metrics.height, closeTo(21.0, 0.001));
      expect(metrics.buttonWidth, closeTo(46 / 1.5, 0.001));
    });

    test('整除时不做多余的取整', () {
      const metrics = CaptionMetrics(
        heightPx: 48,
        buttonWidthPx: 96,
        devicePixelRatio: 2,
      );
      expect(metrics.height, closeTo(24.0, 0.001));
      expect(metrics.buttonWidth, closeTo(48.0, 0.001));
    });

    test('已经是 0.5 倍数时保持不变', () {
      const metrics = CaptionMetrics(
        heightPx: 47,
        buttonWidthPx: 92,
        devicePixelRatio: 2,
      );
      // 47 / 2 = 23.5，正好是 0.5 的倍数。
      expect(metrics.height, closeTo(23.5, 0.001));
    });
  });

  group('按钮动作', () {
    test('minimize / toggleMaximize / close / startDragMove 各发一条对应调用', () async {
      final service = CaptionService();
      await service.minimize();
      await service.toggleMaximize();
      await service.close();
      await service.startDragMove();

      expect(
        calls.map((c) => c.method).toList(),
        ['minimize', 'toggleMaximize', 'close', 'startDragMove'],
      );
    });

    test('关闭走 close（原生发 WM_CLOSE），不走任何其它退出路径', () async {
      await CaptionService().close();
      // 锁住这个约定：原生侧的 close 实现是 PostMessage(WM_CLOSE)，
      // 这样才会经过窗口原有的关闭流程（而不是绕过它直接销毁窗口）。
      expect(calls.single.method, 'close');
      expect(calls.single.arguments, isNull);
    });
  });

  group('最大化状态推送', () {
    test('initialize 之后能收到 onMaximizedChanged 推送', () async {
      final service = CaptionService();
      bool? received;
      service.onMaximizedChanged = (value) => received = value;
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/caption',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onMaximizedChanged', {'maximized': true}),
        ),
        (_) {},
      );

      expect(received, isTrue);
    });

    test('推送 payload 缺少 maximized 字段时忽略，不崩溃', () async {
      final service = CaptionService();
      var called = false;
      service.onMaximizedChanged = (_) => called = true;
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/caption',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onMaximizedChanged', <String, dynamic>{}),
        ),
        (_) {},
      );

      expect(called, isFalse);
    });

    test('initialize 幂等，不会重复注册导致推送被处理两次', () async {
      final service = CaptionService();
      var count = 0;
      service.onMaximizedChanged = (_) => count++;
      await service.initialize();
      await service.initialize();
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/caption',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onMaximizedChanged', {'maximized': true}),
        ),
        (_) {},
      );

      expect(count, 1);
    });

    test('queryMaximized 返回原生给的值', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'isMaximized') return true;
        return null;
      });
      expect(await CaptionService().queryMaximized(), isTrue);
    });

    test('queryMaximized 在原生不可用时返回 false', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'boom');
      });
      expect(await CaptionService().queryMaximized(), isFalse);
    });

    test('onMetricsChanged 用原生附带的 dpi 换算，并过滤非法尺寸', () async {
      final service = CaptionService();
      addTearDown(service.dispose);
      final received = <CaptionMetrics>[];
      service.onMetricsChanged = received.add;
      await service.initialize();

      Future<void> send(Map<String, dynamic> args) => messenger.handlePlatformMessage(
        'kgka_music_hl/caption',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('onMetricsChanged', args),
        ),
        (_) {},
      );

      await send({'captionHeight': 40, 'buttonWidth': 60, 'dpi': 120});
      expect(received, hasLength(1));
      expect(received.single.devicePixelRatio, closeTo(1.25, 0.0001));
      expect(received.single.height, closeTo(32.0, 0.001));
      expect(received.single.buttonWidth, closeTo(48.0, 0.001));

      await send({'captionHeight': 40, 'buttonWidth': 0, 'dpi': 120});
      expect(received, hasLength(1));
    });

    test('dispose 注销静态通道 handler 并清空回调', () async {
      final service = CaptionService();
      var maximizedCalls = 0;
      var metricsCalls = 0;
      service.onMaximizedChanged = (_) => maximizedCalls++;
      service.onMetricsChanged = (_) => metricsCalls++;
      await service.initialize();

      service.dispose();
      expect(service.onMaximizedChanged, isNull);
      expect(service.onMetricsChanged, isNull);

      await messenger.handlePlatformMessage(
        'kgka_music_hl/caption',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onMaximizedChanged', {'maximized': true}),
        ),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        'kgka_music_hl/caption',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onMetricsChanged', {'captionHeight': 31, 'buttonWidth': 46}),
        ),
        (_) {},
      );
      expect(maximizedCalls, 0);
      expect(metricsCalls, 0);
    });
  });

  group('设置项：透明窗口顶栏', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    tearDown(() => SharedPreferences.setMockInitialValues({}));

    test('默认关闭（使用系统原生标题栏）', () async {
      expect(await CaptionService.isEnabled(), isFalse);
    });

    test('setEnabled 写入后可读回', () async {
      await CaptionService.setEnabled(true);
      expect(await CaptionService.isEnabled(), isTrue);

      await CaptionService.setEnabled(false);
      expect(await CaptionService.isEnabled(), isFalse);
    });

    test('persistent key 与其它设置同前缀', () {
      expect(CaptionService.enabledKey, 'settings.caption_bar_enabled');
    });

    test('applyNativeEnabled 开启时向原生下发 setEnabled(true)', () async {
      calls.clear();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });

      await CaptionService.applyNativeEnabled(true);

      expect(calls.single.method, 'setEnabled');
      expect(calls.single.arguments, {'enabled': true});
    });

    test('applyNativeEnabled 关闭时向原生下发 setEnabled(false)', () async {
      calls.clear();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });

      await CaptionService.applyNativeEnabled(false);

      expect(calls.single.method, 'setEnabled');
      expect(calls.single.arguments, {'enabled': false});
    });

    test('非 Windows 平台 isEnabled 返回 false，不读设置', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SharedPreferences.setMockInitialValues({
        CaptionService.enabledKey: true,
      });
      expect(await CaptionService.isEnabled(), isFalse);
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    });
  });
}
