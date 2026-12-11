import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/audio_route_monitor.dart';

/// 模拟低版本 Android（API 22）：getDevices() 抛 "Requires API level 23"。
///
/// 电视（Android 5.1.1）实测就是这么失败的：
///   java.lang.RuntimeException: Requires API level 23
///     at AndroidAudioManager$Singleton.getDevices
///
/// 而且 audio_session 内部还会在设备 stream 的 onListen 里再调一次
/// getDevices，那处无法从应用层捕获。所以低版本必须整体跳过设备监听，
/// 否则会反复抛未处理异常。
class _OldAndroidSession extends Fake implements AudioSession {
  int getDevicesCalls = 0;
  bool noisySubscribed = false;
  bool devicesChangedSubscribed = false;

  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}

  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async {
    getDevicesCalls++;
    throw Exception('Requires API level 23');
  }

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      const Stream.empty();

  @override
  Stream<void> get becomingNoisyEventStream {
    noisySubscribed = true;
    return const Stream.empty();
  }

  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream {
    devicesChangedSubscribed = true;
    // 模拟 audio_session 的行为：订阅即触发一次 getDevices（无法捕获）。
    getDevicesCalls++;
    return const Stream.empty();
  }
}

/// 现代 Android：枚举正常。
class _ModernSession extends Fake implements AudioSession {
  int getDevicesCalls = 0;
  bool noisySubscribed = false;
  bool devicesChangedSubscribed = false;

  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}

  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async {
    getDevicesCalls++;
    return <AudioDevice>{};
  }

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      const Stream.empty();

  @override
  Stream<void> get becomingNoisyEventStream {
    noisySubscribed = true;
    return const Stream.empty();
  }

  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream {
    devicesChangedSubscribed = true;
    return const Stream.empty();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group('AudioRouteMonitor 低版本兼容', () {
    test('版本探测返回 false：不查询也不订阅任何设备 stream', () async {
      final session = _OldAndroidSession();
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => session,
        supportsDeviceEnumeration: () async => false,
      );
      addTearDown(monitor.dispose);

      await monitor.start();

      expect(
        session.getDevicesCalls,
        0,
        reason: 'API 22 不应调用 getDevices',
      );
      expect(
        session.devicesChangedSubscribed,
        isFalse,
        reason: '订阅会触发 audio_session 内部无法捕获的 getDevices 调用',
      );
      expect(session.noisySubscribed, isFalse);
    });

    test('版本探测返回 true：正常枚举并订阅', () async {
      final session = _ModernSession();
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => session,
        supportsDeviceEnumeration: () async => true,
      );
      addTearDown(monitor.dispose);

      await monitor.start();

      expect(session.getDevicesCalls, greaterThanOrEqualTo(1));
      expect(session.noisySubscribed, isTrue);
      expect(session.devicesChangedSubscribed, isTrue);
    });

    test('未提供版本探测（null）：保持原有行为，正常启动', () async {
      final session = _ModernSession();
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => session,
      );
      addTearDown(monitor.dispose);

      await monitor.start();

      expect(session.noisySubscribed, isTrue);
      expect(session.devicesChangedSubscribed, isTrue);
    });
  });

  group('AudioRouteMonitor 首次枚举失败', () {
    test('getDevices 抛错时不再订阅 devicesChangedEventStream', () async {
      final session = _OldAndroidSession();
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => session,
        supportsDeviceEnumeration: () async => true,
      );
      addTearDown(monitor.dispose);

      await monitor.start();

      expect(session.getDevicesCalls, 1, reason: '只应尝试一次枚举');
      expect(
        session.devicesChangedSubscribed,
        isFalse,
        reason: '枚举失败后订阅 stream 会再次触发 getDevices，变成未处理异常',
      );
      expect(
        session.noisySubscribed,
        isFalse,
        reason: '整体放弃监听，不留半初始化状态',
      );
    });

    test('枚举失败后快照保持 unknown，闸门不做路由拦截', () async {
      final session = _OldAndroidSession();
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => session,
        supportsDeviceEnumeration: () async => true,
      );
      addTearDown(monitor.dispose);

      await monitor.start();

      expect(
        monitor.current.known,
        isFalse,
        reason: '未知路由时闸门应放行，而不是误判为外放',
      );
    });
  });

  group('AudioRouteMonitor 桌面平台', () {
    test('非 Android/iOS 平台直接返回，不触碰 session', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      var providerCalled = false;
      final monitor = AudioRouteMonitor(
        sessionProvider: () async {
          providerCalled = true;
          return _ModernSession();
        },
      );
      addTearDown(monitor.dispose);

      await monitor.start();

      expect(providerCalled, isFalse);
      expect(monitor.current.known, isFalse);
    });
  });
}
