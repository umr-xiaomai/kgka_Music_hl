import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/main.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/models/playback_state.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/playback.dart';

class _HangDisposePlayer extends ControllableAudioPlayer {
  final Completer<void> disposeCompleter = Completer<void>();

  @override
  Future<void> dispose() => disposeCompleter.future;
}

class _GatedPrefsStore extends InMemorySharedPreferencesStore {
  _GatedPrefsStore(this.gate) : super.empty();

  final Completer<void> gate;
  bool getAllStarted = false;

  @override
  Future<Map<String, Object>> getAll() async {
    getAllStarted = true;
    await gate.future;
    return const {'flutter.settings.close_to_tray': true};
  }
}

/// 关闭策略必须等托盘图标真的挂上才生效。
///
/// 通过真实 KaMusicApp 入口 + 模拟 Windows 通道复现：
/// * 安装失败时绝不下发 hideOnClose=true，关闭窗口仍走正常退出；
/// * 安装成功后按启动时的设置生效，之后改设置不影响本次启动；
/// * 运行中托盘重建失败时撤掉隐藏策略并恢复窗口。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const trayChannel = MethodChannel('kgka_music_hl/tray');
  const windowChannel = MethodChannel('kgka_music_hl/window');
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  const sessionChannel = MethodChannel('com.ryanheise.audio_session');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory root;
  final calls = <MethodCall>[];
  var installResult = true;
  var visible = true;

  Future<void> sendNative(String channel, String method, [Object? args]) async {
    await messenger.handlePlatformMessage(
      channel,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );
  }

  List<Object?> policyValues() => [
    for (final call in calls)
      if (call.method == 'setClosePolicy')
        (call.arguments as Map)['hideOnClose'],
  ];

  Future<void> pumpApp(
    WidgetTester tester, {
    ControllableAudioPlayer? audioPlayer,
  }) async {
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(client.close);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    final handler = MusicAudioHandler(
      player: audioPlayer ?? ControllableAudioPlayer(),
    );
    await tester.pumpWidget(
      KaMusicApp(
        client: client,
        api: MusicApi(client),
        audioHandler: handler,
        themeController: theme,
      ),
    );
    // 启动流程里有多处 await 通道/首选项，逐帧推进让它们完成。
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> disposeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }

  setUp(() async {
    calls.clear();
    installResult = true;
    visible = true;
    SharedPreferences.setMockInitialValues({
      'settings.close_to_tray': true,
    });
    root = await Directory.systemTemp.createTemp('ka_close_policy_');
    messenger.setMockMethodCallHandler(pathChannel, (call) async => root.path);
    messenger.setMockMethodCallHandler(sessionChannel, (call) async => null);
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'isVisible':
          return visible;
        case 'hide':
          visible = false;
          return null;
        case 'show':
          visible = true;
          return null;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      calls.add(call);
      if (call.method == 'install') return installResult;
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(pathChannel, null);
    messenger.setMockMethodCallHandler(sessionChannel, null);
    messenger.setMockMethodCallHandler(windowChannel, null);
    messenger.setMockMethodCallHandler(trayChannel, null);
    await root.delete(recursive: true);
  });

  testWidgets('托盘安装失败：从不下发隐藏策略，关闭窗口正常退出', (tester) async {
    installResult = false;
    await pumpApp(tester);

    expect(calls.where((c) => c.method == 'install'), hasLength(1));
    expect(policyValues(), everyElement(isFalse));
    expect(policyValues(), isNotEmpty);

    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 20));

    expect(calls.where((c) => c.method == 'hide'), isEmpty);
    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('托盘安装成功：按启动设置允许隐藏，之后改设置不影响本次启动', (tester) async {
    await pumpApp(tester);

    expect(policyValues(), [false, true]);

    // 启动后用户在设置页关掉「关闭到托盘」：本次启动仍沿用已生效的策略。
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('settings.close_to_tray', false);
    calls.clear();

    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 20));

    expect(calls.where((c) => c.method == 'hide'), hasLength(1));
    expect(calls.where((c) => c.method == 'close'), isEmpty);

    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('恢复被延迟时从窗口关闭退出，磁盘上的队列与进度保持原样', (tester) async {
    // 预写：当前曲 saved + 队列 [saved, other] + 45 秒进度。
    const saved = Song(
      id: 'saved',
      hash: 'HASH_SAVED',
      title: '已保存',
      artist: '歌手',
      source: SongSource.kugou,
    );
    const other = Song(
      id: 'other',
      hash: 'HASH_OTHER',
      title: '另一首',
      artist: '歌手',
      source: SongSource.kugou,
    );
    final store = PlaybackStateStore();
    await tester.runAsync(() async {
      await store.writeQueue(
        mode: PlaybackMode.playlistLoop,
        song: saved,
        queue: const [saved, other],
        origin: null,
        navigation: const {},
      );
      await store.writePosition(
        jsonEncode({'hash': saved.hash, 'ms': 45000}),
      );
    });

    // 暂缓 getTemporaryDirectory：LocalPlaybackPath.clearCache 尚未结束，
    // 播放状态恢复还没开始。
    final gate = Completer<void>();
    messenger.setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getTemporaryDirectory') await gate.future;
      return root.path;
    });
    SharedPreferences.setMockInitialValues({});

    await pumpApp(tester);
    await sendNative(windowChannel.name, 'onCloseRequested');
    // 让退出保存里真实的文件 IO 有机会跑完（若守卫失效，它会覆盖旧快照）。
    for (var i = 0; i < 6 && calls.where((c) => c.method == 'close').isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }

    expect(calls.where((c) => c.method == 'hide'), isEmpty);
    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    // 冷读：队列和 45 秒进度都必须还在。
    final snapshot = await tester.runAsync(() => store.readQueue());
    expect(snapshot!.fromFile, isTrue);
    expect(snapshot.song?.hash, saved.hash);
    expect(snapshot.queue.map((s) => s.hash), ['HASH_SAVED', 'HASH_OTHER']);
    expect(
      await tester.runAsync(() => store.readPosition(saved.hash)),
      const Duration(seconds: 45),
    );

    gate.complete();
    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('运行中托盘重建失败：撤掉隐藏策略并把隐藏的窗口显示出来', (tester) async {
    await pumpApp(tester);
    expect(policyValues(), [false, true]);

    // 用户先关到托盘把窗口藏起来，之后资源管理器重启且重建图标失败。
    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 20));
    expect(visible, isFalse);
    calls.clear();

    await sendNative(trayChannel.name, 'onUnavailable');
    await tester.pump(const Duration(milliseconds: 20));

    expect(visible, isTrue);
    expect(policyValues(), [false]);

    calls.clear();
    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 20));
    expect(calls.where((c) => c.method == 'hide'), isEmpty);
    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('初始化进行中托盘不可用：随后不会重新开启隐藏策略', (tester) async {
    final installGate = Completer<bool>();
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      calls.add(call);
      if (call.method == 'install') return installGate.future;
      return null;
    });
    await pumpApp(tester);
    expect(calls.where((c) => c.method == 'install'), hasLength(1));

    // 卡住隐藏策略的 SharedPreferences 读取，把 onUnavailable 精确放进
    // 「initialize 已成功、hideOnClose 尚未开启」的时间窗口。
    SharedPreferences.setMockInitialValues({'settings.close_to_tray': true});
    final prefsGate = Completer<void>();
    final store = _GatedPrefsStore(prefsGate);
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() {
      if (!prefsGate.isCompleted) prefsGate.complete();
      SharedPreferences.setMockInitialValues({});
    });

    installGate.complete(true);
    for (var i = 0; i < 10 && !store.getAllStarted; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(store.getAllStarted, isTrue, reason: '应已进入隐藏策略读取阶段');

    await sendNative(trayChannel.name, 'onUnavailable');
    await tester.pump(const Duration(milliseconds: 20));
    expect(policyValues(), everyElement(isFalse));
    expect(policyValues(), isNotEmpty);

    prefsGate.complete();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    // 缺陷 1A：若初始化后半段把 hideOnClose 重新写回 true，这里会多出 true。
    expect(policyValues(), everyElement(isFalse));

    calls.clear();
    await sendNative(windowChannel.name, 'onCloseRequested');
    for (var i = 0; i < 10 && calls.where((c) => c.method == 'close').isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(calls.where((c) => c.method == 'hide'), isEmpty);
    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('重复转发关闭请求只走一遍退出流程', (tester) async {
    // 托盘不可用 → 关闭即退出，才能观察到 close 的次数。
    installResult = false;
    await pumpApp(tester);
    calls.clear();

    // 原生侧可能重复转发（用户连点关闭、或关闭与兜底定时器同时到达）。
    // 没有防重入的话会重复落盘并二次销毁窗口。
    await sendNative(windowChannel.name, 'onCloseRequested');
    await sendNative(windowChannel.name, 'onCloseRequested');
    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 50));

    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('卸载 KaMusicApp：释放托盘、注销 window 静态 handler，不再响应关窗回调', (tester) async {
    await pumpApp(tester);
    expect(calls.where((c) => c.method == 'install'), hasLength(1));

    await disposeApp(tester);
    await tester.pump(const Duration(milliseconds: 20));
    expect(calls.where((c) => c.method == 'remove'), isNotEmpty);

    calls.clear();
    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 50));
    expect(calls, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('初始化未完成即卸载：已发起的安装被移除，不残留 window 回调', (tester) async {
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    addTearDown(client.close);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    final handler = MusicAudioHandler(player: ControllableAudioPlayer());

    await tester.pumpWidget(
      KaMusicApp(
        client: client,
        api: MusicApi(client),
        audioHandler: handler,
        themeController: theme,
      ),
    );
    // 不等 _initializeDesktopIntegration 的异步链推进，直接卸载。
    // 注：pumpWidget 与 finalizeTree(unmount) 之间微任务可能已发出 install，
    // 因此锁定的是「卸载后必须清掉已装图标，且不再响应后续关窗回调」。
    await disposeApp(tester);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    final installs = calls.where((c) => c.method == 'install').length;
    expect(calls.where((c) => c.method == 'remove').length, greaterThanOrEqualTo(installs));
    calls.clear();
    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 20));
    expect(calls, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('托盘「退出」时 audioPlayer.dispose 阻塞：2 秒超时后仍继续销毁窗口', (tester) async {
    installResult = false;
    final slowPlayer = _HangDisposePlayer();
    await pumpApp(tester, audioPlayer: slowPlayer);
    calls.clear();

    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 50));
    expect(calls.where((c) => c.method == 'close'), isEmpty);

    // 推进超过 2 秒超时阈值：不应卡在 _quitting=true 而永远关不掉窗口。
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 50));
    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    slowPlayer.disposeCompleter.complete();
    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('托盘退出进行中收到迟到的关窗请求：不再隐藏窗口，且只销毁一次', (tester) async {
    // installResult=true 且 close_to_tray=true：正常关窗是隐藏，但「退出」必须无条件退出。
    await pumpApp(tester);
    expect(policyValues(), [false, true]);
    calls.clear();

    // 先从托盘菜单触发「退出」，紧接着原生又转发了一次 WM_CLOSE（hideOnClose 仍缓存为 true）。
    await sendNative(trayChannel.name, 'onMenuCommand', 'quit');
    await sendNative(windowChannel.name, 'onCloseRequested');
    await tester.pump(const Duration(milliseconds: 50));

    expect(calls.where((c) => c.method == 'hide'), isEmpty);
    expect(calls.where((c) => c.method == 'close'), hasLength(1));

    await disposeApp(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
