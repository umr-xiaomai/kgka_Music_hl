import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/tray_menu.dart';
import 'package:kgka_music_hl/services/tray_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kgka_music_hl/services/window_service.dart';

/// 托盘与窗口服务的通道契约测试。
///
/// 这些测试锁住的是「Dart 与原生之间的协议」：方法名、参数形状、key 的
/// 编码方式。原生侧（windows/runner/tray.cpp）按同样的名字解析，任一侧
/// 改名都会在这里先失败，而不是等到装到机器上才发现菜单点不动。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const trayChannel = MethodChannel('kgka_music_hl/tray');
  const windowChannel = MethodChannel('kgka_music_hl/window');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// 记录所有从 Dart 发往原生的调用。
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      calls.add(call);
      // 原生侧 install 返回 bool，模拟成功。
      if (call.method == 'install') return true;
      return null;
    });
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      calls.add(call);
      if (call.method == 'isVisible') return true;
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(trayChannel, null);
    messenger.setMockMethodCallHandler(windowChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('TrayService', () {
    test('Windows 上 initialize 会调用 install', () async {
      final service = TrayService();
      final ok = await service.initialize();
      expect(ok, isTrue);
      expect(calls.single.method, 'install');
      await service.remove();
    });

    test('非 Windows 平台全部退化为空操作，不发任何调用', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final service = TrayService();
      expect(TrayService.isSupported, isFalse);
      expect(await service.initialize(), isFalse);

      await service.setMenu([
        const TrayMenuItem(action: TrayAction.togglePlay, label: '播放'),
      ]);
      await service.setToolTip('x');
      await service.remove();

      expect(calls, isEmpty);
    });

    test('未 initialize 时 setMenu 不发调用', () async {
      final service = TrayService();
      await service.setMenu([
        const TrayMenuItem(action: TrayAction.togglePlay, label: '播放'),
      ]);
      expect(calls, isEmpty);
    });

    test('setMenu 用枚举名作为 key，并把 enabled 一起下发', () async {
      final service = TrayService();
      await service.initialize();
      calls.clear();

      await service.setMenu([
        const TrayMenuItem(action: TrayAction.togglePlay, label: '播放'),
        const TrayMenuItem(action: TrayAction.next, label: '下一首', enabled: false),
        const TrayMenuItem.separator(),
        const TrayMenuItem(action: TrayAction.quit, label: '退出'),
      ]);

      expect(calls.single.method, 'setMenu');
      final items = (calls.single.arguments as Map)['items'] as List;
      expect(items, hasLength(4));

      // 普通项：key 必须是枚举名，原生侧据此映射回 TrayAction。
      expect(items[0]['key'], 'togglePlay');
      expect(items[0]['label'], '播放');
      expect(items[0]['type'], 'normal');
      expect(items[0]['enabled'], isTrue);

      // 置灰项也要带 key，只是 enabled=false。
      expect(items[1]['key'], 'next');
      expect(items[1]['enabled'], isFalse);

      // 分隔线只有 type，没有 key——原生侧对这种条目不加命令 ID。
      expect(items[2], {'type': 'separator'});

      expect(items[3]['key'], 'quit');

      await service.remove();
    });

    test('setToolTip 只下发 tooltip 字段', () async {
      final service = TrayService();
      await service.initialize();
      calls.clear();

      await service.setToolTip('KA Music - 歌名 / 歌手');

      expect(calls.single.method, 'setToolTip');
      expect(calls.single.arguments, {'tooltip': 'KA Music - 歌名 / 歌手'});
      await service.remove();
    });

    test('原生侧推来的菜单 key 能映射回对应的 TrayAction', () async {
      final service = TrayService();
      final received = <TrayAction>[];
      service.onAction = received.add;
      await service.initialize();

      // 模拟原生 side 的 InvokeMethod。
      for (final action in TrayAction.values) {
        await messenger.handlePlatformMessage(
          'kgka_music_hl/tray',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('onMenuCommand', action.name),
          ),
          (_) {},
        );
      }

      expect(received, TrayAction.values);
      await service.remove();
    });

    test('未知的菜单 key 被忽略，不抛异常', () async {
      final service = TrayService();
      final received = <TrayAction>[];
      service.onAction = received.add;
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onMenuCommand', 'somethingRemoved'),
        ),
        (_) {},
      );

      expect(received, isEmpty);
      await service.remove();
    });

    test('onActivate 回调会被触发（左键单击图标）', () async {
      final service = TrayService();
      var activated = 0;
      service.onActivate = () => activated++;
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('onActivate')),
        (_) {},
      );

      expect(activated, 1);
      await service.remove();
    });

    test('remove 会调用原生 remove 并允许再次 initialize', () async {
      final service = TrayService();
      await service.initialize();
      calls.clear();

      await service.remove();
      expect(calls.single.method, 'remove');

      // 再次初始化应当重新 install（退出后再显示托盘等场景）。
      calls.clear();
      expect(await service.initialize(), isTrue);
      expect(calls.single.method, 'install');
      await service.remove();
    });

    test('原生模块缺失时 initialize 返回 false 而不抛异常', () async {
      messenger.setMockMethodCallHandler(trayChannel, null);
      // 没有任何 handler 的 channel 会抛 MissingPluginException。
      final service = TrayService();
      expect(await service.initialize(), isFalse);
    });

    test('原生 install 返回 false 时视为未初始化，不再下发菜单', () async {
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        calls.add(call);
        if (call.method == 'install') return false;
        return null;
      });

      final service = TrayService();
      expect(await service.initialize(), isFalse);
      expect(service.isInitialized, isFalse);

      calls.clear();
      await service.setMenu([
        const TrayMenuItem(action: TrayAction.togglePlay, label: '播放'),
      ]);
      expect(calls, isEmpty, reason: '图标没挂上时不该下发菜单内容');
    });

    test('remove 在未成功 initialize 时也下发原生 remove 并断开回调', () async {
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        calls.add(call);
        if (call.method == 'install') return false;
        return null;
      });

      final service = TrayService();
      var activated = 0;
      service.onActivate = () => activated++;
      expect(await service.initialize(), isFalse);

      calls.clear();
      await service.remove();
      expect(calls.single.method, 'remove');
      expect(service.isInitialized, isFalse);
      expect(service.onActivate, isNull);

      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('onActivate')),
        (_) {},
      );
      expect(activated, 0);
    });

    test('install 在途时调用 remove：迟到的 install 结果不把状态改回已初始化', () async {
      final gate = Completer<bool>();
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        calls.add(call);
        if (call.method == 'install') return gate.future;
        return null;
      });

      final service = TrayService();
      final pendingInit = service.initialize();
      await service.remove();

      gate.complete(true);
      expect(await pendingInit, isFalse);
      expect(service.isInitialized, isFalse);
      expect(calls.map((c) => c.method).toList(), ['install', 'remove']);
    });

    test('initialize 在途→remove→再次 initialize→旧 initialize 迟到：新 handler 仍有效', () async {
      final firstInstall = Completer<bool>();
      final secondInstall = Completer<bool>();
      var installCount = 0;
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        calls.add(call);
        if (call.method == 'install') {
          installCount++;
          return installCount == 1 ? firstInstall.future : secondInstall.future;
        }
        return null;
      });

      final service = TrayService();
      final firstInit = service.initialize();
      await service.remove();

      final actions = <TrayAction>[];
      var activated = 0;
      service.onAction = actions.add;
      service.onActivate = () => activated++;
      final secondInit = service.initialize();
      for (var i = 0; i < 5 && installCount < 2; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(installCount, 2, reason: '第二次 install 应已开始但尚未完成');

      firstInstall.complete(true);
      expect(await firstInit, isFalse);

      secondInstall.complete(true);
      expect(await secondInit, isTrue);
      expect(service.isInitialized, isTrue);

      for (final method in const ['onMenuCommand', 'onActivate']) {
        await messenger.handlePlatformMessage(
          'kgka_music_hl/tray',
          const StandardMethodCodec().encodeMethodCall(
            method == 'onMenuCommand'
                ? const MethodCall('onMenuCommand', 'quit')
                : const MethodCall('onActivate'),
          ),
          (_) {},
        );
      }

      expect(actions, [TrayAction.quit]);
      expect(activated, 1);
      await service.remove();
    });
  });

  group('托盘重建失败', () {
    test('原生推来的 onUnavailable 会触发回调', () async {
      final service = TrayService();
      var unavailable = 0;
      service.onUnavailable = () => unavailable++;
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('onUnavailable')),
        (_) {},
      );

      expect(unavailable, 1);
      await service.remove();
    });

    test('未设置 onUnavailable 时收到事件也不抛异常', () async {
      final service = TrayService();
      await service.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('onUnavailable')),
        (_) {},
      );
      await service.remove();
    });
  });

  group('WindowService', () {
    test('hide / show 分别下发对应方法名', () async {
      final service = WindowService();
      await service.hide();
      await service.show();
      expect(calls.map((c) => c.method), ['hide', 'show']);
    });

    test('isVisible 读取原生返回值', () async {
      final service = WindowService();
      expect(await service.isVisible(), isTrue);
      expect(calls.single.method, 'isVisible');
    });

    test('isVisible 在原生异常时按「可见」处理', () async {
      messenger.setMockMethodCallHandler(windowChannel, (call) async {
        throw PlatformException(code: 'boom');
      });
      final service = WindowService();
      // 误判成「已可见」只是少做一次显示；误判成「已隐藏」
      // 会让用户面对一个看不见的窗口，所以这里必须偏保守。
      expect(await service.isVisible(), isTrue);
    });

    test('close 下发 close（托盘退出用）', () async {
      final service = WindowService();
      await service.close();
      expect(calls.single.method, 'close');
    });

    test('非 Windows 平台 hide/show 不发调用', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final service = WindowService();
      expect(WindowService.isSupported, isFalse);
      await service.hide();
      await service.show();
      await service.close();
      expect(calls, isEmpty);
    });
  });

  group('关闭行为设置', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('默认值必须是「关闭窗口即退出」', () async {
      // 用户明确要求：默认退出程序；开启该设置项后才是只关窗口。
      expect(await WindowService.isCloseToTrayEnabled(), isFalse);
    });

    test('写入后能读回', () async {
      await WindowService.setCloseToTrayEnabled(true);
      expect(await WindowService.isCloseToTrayEnabled(), isTrue);

      await WindowService.setCloseToTrayEnabled(false);
      expect(await WindowService.isCloseToTrayEnabled(), isFalse);
    });

    test('键名与设置页共用同一个常量', () async {
      await WindowService.setCloseToTrayEnabled(true);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(WindowService.closeToTrayKey), isTrue);
      expect(WindowService.closeToTrayKey, 'settings.close_to_tray');
    });

    test('非 Windows 平台始终视为关闭', () async {
      await WindowService.setCloseToTrayEnabled(true);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      // Android 没有托盘，关窗即退出是唯一正确语义。
      expect(await WindowService.isCloseToTrayEnabled(), isFalse);
    });
  });
}
