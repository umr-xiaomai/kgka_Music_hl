// ignore_for_file: experimental_member_use
import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/audio_route_monitor.dart';

/// 假 AudioSession：只实现 AudioRouteMonitor 用到的三个接口。
class _MonitorShim implements AudioSession {
  final noisy = StreamController<void>.broadcast();
  final devicesChanged = StreamController<AudioDevicesChangedEvent>.broadcast();
  Set<AudioDevice> devices = {};

  /// 订阅计数：验证「枚举失败后不得订阅任何 stream」。
  int noisySubscriptions = 0;
  int devicesChangedSubscriptions = 0;
  int getDevicesCalls = 0;
  Completer<Set<AudioDevice>>? pendingDevices;

  /// 非 null 时 getDevices() 抛出该异常（模拟 API < 23）。
  Object? enumerationError;

  @override
  Future<Set<AudioDevice>> getDevices({
    bool includeInputs = true,
    bool includeOutputs = true,
  }) async {
    getDevicesCalls++;
    final error = enumerationError;
    if (error != null) throw error;
    if (pendingDevices != null) return pendingDevices!.future;
    return devices;
  }

  @override
  Stream<void> get becomingNoisyEventStream {
    noisySubscriptions++;
    return noisy.stream;
  }

  @override
  Stream<AudioDevicesChangedEvent> get devicesChangedEventStream {
    devicesChangedSubscriptions++;
    return devicesChanged.stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  void close() {
    noisy.close();
    devicesChanged.close();
  }
}

AudioDevice _bt(String id) => AudioDevice(
  id: id,
  name: 'BT $id',
  isInput: false,
  isOutput: true,
  type: AudioDeviceType.bluetoothA2dp,
);

AudioDevice _sco(String id) => AudioDevice(
  id: id,
  name: 'SCO $id',
  isInput: true,
  isOutput: true,
  type: AudioDeviceType.bluetoothSco,
);

final _speaker = AudioDevice(
  id: 'spk',
  name: 'Speaker',
  isInput: false,
  isOutput: true,
  type: AudioDeviceType.builtInSpeaker,
);

final _wired = AudioDevice(
  id: 'wired',
  name: 'Wired',
  isInput: true,
  isOutput: true,
  type: AudioDeviceType.wiredHeadset,
);

Future<AudioRouteMonitor> _start(_MonitorShim session) async {
  final monitor = AudioRouteMonitor(sessionProvider: () async => session);
  await monitor.start();
  return monitor;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group('AudioRouteMonitor', () {
    test('初始快照来自 getDevices', () async {
      final session = _MonitorShim()..devices = {_bt('a'), _speaker};
      final monitor = await _start(session);
      expect(monitor.current.known, isTrue);
      expect(monitor.current.hasExternalOutput, isTrue);
      monitor.dispose();
      session.close();
    });

    test('becomingNoisy 立即广播 abandoned（快通道无防抖）', () async {
      final session = _MonitorShim()..devices = {_bt('a')};
      final monitor = await _start(session);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);

      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);

      expect(
        events.any((e) => e.reason == AudioRouteChangeReason.abandoned),
        isTrue,
        reason: 'becomingNoisy 必须立即产生 abandoned 事件',
      );
      monitor.dispose();
      session.close();
    });

    test('外部设备移除且无 becomingNoisy 时兜底产生 abandoned（B2）', () async {
      final session = _MonitorShim()..devices = {_bt('a')};
      final monitor = await _start(session);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);

      // 只有设备移除事件，没有 noisy 广播。
      session.devices = {_speaker};
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: const {},
          devicesRemoved: {_bt('a')},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(
        events.any((e) => e.reason == AudioRouteChangeReason.abandoned),
        isTrue,
        reason: 'becomingNoisy 缺席时设备移除兜底必须触发 abandoned',
      );
      monitor.dispose();
      session.close();
    });

    test('两个设备连续移除，合并后只发送一次断连', () async {
      final session = _MonitorShim()..devices = {_bt('a'), _wired};
      final monitor = await _start(session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);
      for (final device in session.devices) {
        session.devicesChanged.add(
          AudioDevicesChangedEvent(
            devicesAdded: const {},
            devicesRemoved: {device},
          ),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(monitor.current.externalDeviceIds, isEmpty);
      expect(events.map((e) => e.reason), [AudioRouteChangeReason.abandoned]);
    });

    test('确认查询失败不能把旧设备当作重连证据', () async {
      final session = _MonitorShim()..devices = {_wired};
      final monitor = await _start(session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);
      session.enumerationError = StateError('设备暂不可用');
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: {_bt('a')},
          devicesRemoved: const {},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(session.getDevicesCalls, 2);
      expect(
        events.where((e) => e.reason == AudioRouteChangeReason.ready),
        isEmpty,
      );
    });

    test('新输出设备出现后防抖确认为 ready（B5 修复）', () async {
      final session = _MonitorShim()..devices = {_speaker};
      final monitor = await _start(session);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);

      session.devices = {_speaker, _bt('b')};
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: {_bt('b')},
          devicesRemoved: const {},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        events.any((e) => e.reason == AudioRouteChangeReason.ready),
        isFalse,
        reason: '确认前不得发出 ready',
      );

      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(
        events.any((e) => e.reason == AudioRouteChangeReason.ready),
        isTrue,
      );
      expect(monitor.current.hasExternalOutput, isTrue);
      monitor.dispose();
      session.close();
    });

    test('断连后只加入 SCO，枚举仍报告旧媒体设备时不能当作重连', () async {
      final session = _MonitorShim()..devices = {_bt('a')};
      final monitor = await _start(session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: {_sco('s')},
          devicesRemoved: const {},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(monitor.current.hasExternalOutput, isFalse);
      expect(
        events.where((e) => e.reason == AudioRouteChangeReason.ready),
        isEmpty,
      );
    });

    test('仅 SCO（通话通道）设备出现不产生 ready（B5 修复）', () async {
      final session = _MonitorShim()..devices = {_speaker};
      final monitor = await _start(session);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);

      session.devices = {_speaker, _sco('s')};
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: {_sco('s')},
          devicesRemoved: const {},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(
        events.any((e) => e.reason == AudioRouteChangeReason.ready),
        isFalse,
        reason: 'SCO 不算媒体输出，不得触发自动播放的 ready 信号',
      );
      expect(monitor.current.isAmbiguous, isTrue);
      monitor.dispose();
      session.close();
    });

    test('初始枚举期间断连，迟到的设备列表不能恢复旧耳机', () async {
      final session = _MonitorShim()
        ..pendingDevices = Completer<Set<AudioDevice>>();
      final monitor = AudioRouteMonitor(sessionProvider: () async => session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      monitor.listenForDisconnect(session);
      final started = monitor.start();
      await Future<void>.delayed(Duration.zero);
      expect(session.getDevicesCalls, 1);
      session.noisy.add(null);
      await Future<void>.delayed(Duration.zero);
      session.pendingDevices!.complete({_bt('old')});
      await started;
      expect(monitor.current.hasExternalOutput, isFalse);
    });

    test('查询媒体输出期间移除 SCO，仍能识别媒体断连且不恢复旧通话端点', () async {
      final session = _MonitorShim()..devices = {_bt('music'), _sco('call')};
      final monitor = await _start(session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      session.pendingDevices = Completer<Set<AudioDevice>>();
      final result = monitor.refresh();
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: const {},
          devicesRemoved: {_sco('call')},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      session.pendingDevices!.complete({_speaker, _sco('call')});
      final current = await result;
      expect(current.hasExternalOutput, isFalse);
      expect(current.isAmbiguous, isFalse);
    });

    test('多个通话端点依次移除，最后一个离开才解除限制且不发重连信号', () async {
      final session = _MonitorShim()
        ..devices = {_speaker, _sco('a'), _sco('b')};
      final monitor = await _start(session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);
      for (final id in ['a', 'b']) {
        // 模拟系统设备枚举滞后于移除事件。
        session.devicesChanged.add(
          AudioDevicesChangedEvent(
            devicesAdded: const {},
            devicesRemoved: {_sco(id)},
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(monitor.current.isAmbiguous, id == 'a');
        expect(monitor.current.hasExternalOutput, isFalse);
      }
      expect(events, isNotEmpty);
      expect(
        events.map((e) => e.reason),
        everyElement(AudioRouteChangeReason.snapshot),
      );
    });

    test('媒体蓝牙离开后只剩通话通道，保持外放保护', () async {
      final session = _MonitorShim()
        ..devices = {_speaker, _bt('music'), _sco('call')};
      final monitor = await _start(session);
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      session.devices = {_speaker, _sco('call')};
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: const {},
          devicesRemoved: {_bt('music')},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(monitor.current.hasExternalOutput, isFalse);
      expect(monitor.current.isAmbiguous, isTrue);
    });

    test('快照分类：SCO-only 为 ambiguous，A2DP 为外部输出', () {
      final scoOnly = AudioRouteSnapshot.fromDevices({_speaker, _sco('s')});
      expect(scoOnly.isAmbiguous, isTrue);
      expect(scoOnly.hasExternalOutput, isFalse);

      final withBt = AudioRouteSnapshot.fromDevices({_sco('s'), _bt('a')});
      expect(withBt.isAmbiguous, isFalse);
      expect(withBt.hasExternalOutput, isTrue);

      final wired = AudioRouteSnapshot.fromDevices({_wired});
      expect(wired.hasExternalOutput, isTrue);

      final speakerOnly = AudioRouteSnapshot.fromDevices({_speaker});
      expect(speakerOnly.hasExternalOutput, isFalse);
      expect(speakerOnly.isAmbiguous, isFalse);
    });

    test('Android 车载音频总线与有线线路输出识别为媒体输出，共存 SCO 不误判且不触发蓝牙封顶', () {
      for (final type in [
        AudioDeviceType.bus,
        AudioDeviceType.lineAnalog,
        AudioDeviceType.lineDigital,
        AudioDeviceType.auxLine,
      ]) {
        final device = AudioDevice(
          id: 'out-${type.name}',
          name: type.name,
          isInput: false,
          isOutput: true,
          type: type,
        );
        final snapshot = AudioRouteSnapshot.fromDevices({
          _speaker,
          device,
          _sco('car-hfp'),
        });
        expect(
          snapshot.hasExternalOutput,
          isTrue,
          reason: '${type.name} 应识别为有效媒体输出',
        );
        expect(
          snapshot.isAmbiguous,
          isFalse,
          reason: '${type.name} 与 SCO 共存时不应误判为仅通话蓝牙',
        );
        expect(
          snapshot.hasBluetoothOutput,
          isFalse,
          reason: '${type.name} 不应误计为蓝牙音质封顶',
        );
      }
    });

    test('非移动平台上 start 失败时快照保持 unknown（B9 行为定义）', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => throw StateError('no session'),
      );
      await monitor.start();
      expect(monitor.current.known, isFalse);
      monitor.dispose();
    });

    test('枚举成功时两条 stream 各订阅一次（基线）', () async {
      final session = _MonitorShim()..devices = {_speaker};
      final monitor = await _start(session);
      expect(session.getDevicesCalls, 1);
      expect(session.noisySubscriptions, 1);
      expect(session.devicesChangedSubscriptions, 1);
      monitor.dispose();
      session.close();
    });

    test('设备枚举失败时不订阅任何 stream（API < 23）', () async {
      final session = _MonitorShim()
        ..enumerationError = Exception('Requires API level 23');
      final monitor = AudioRouteMonitor(sessionProvider: () async => session);
      await monitor.start();

      expect(session.getDevicesCalls, 1);
      expect(session.noisySubscriptions, 0, reason: '枚举失败后不得订阅 becomingNoisy');
      expect(
        session.devicesChangedSubscriptions,
        0,
        reason: '枚举失败后不得订阅 devicesChanged —— 其回调会再次枚举',
      );
      expect(
        monitor.current.known,
        isFalse,
        reason: '没有真实路由信息时快照必须保持 unknown，闸门不做拦截',
      );
      monitor.dispose();
      session.close();
    });

    test('枚举失败后 refresh() 不再触发枚举', () async {
      final session = _MonitorShim()
        ..enumerationError = Exception('Requires API level 23');
      final monitor = AudioRouteMonitor(sessionProvider: () async => session);
      await monitor.start();
      final snapshot = await monitor.refresh();

      expect(session.getDevicesCalls, 1, reason: 'refresh 不得重试枚举');
      expect(snapshot.known, isFalse);
      monitor.dispose();
      session.close();
    });

    test(
      'Android LE Audio(26/27/30) 被解码为 unknown 时补识别为蓝牙输出，不被 SCO 误判',
      () async {
        final bleHeadset = AudioDevice(
          id: 'ble-1',
          name: 'Galaxy Buds3 Pro',
          isInput: false,
          isOutput: true,
          type: AudioDeviceType.unknown,
        );
        final session = _MonitorShim()
          ..devices = {_speaker, bleHeadset, _sco('sco-1')};
        final monitor = AudioRouteMonitor(
          sessionProvider: () async => session,
          androidDeviceTypesProvider: () async => {'ble-1': 26},
        );
        addTearDown(session.close);
        addTearDown(monitor.dispose);

        await monitor.start();

        expect(monitor.current.known, isTrue);
        expect(monitor.current.hasExternalOutput, isTrue);
        expect(monitor.current.hasBluetoothOutput, isTrue);
        expect(monitor.current.isAmbiguous, isFalse);
        expect(monitor.current.externalDeviceIds, {'ble-1'});

        expect(resolveAndroidAudioDeviceType(26), AudioDeviceType.bluetoothLe);
        expect(resolveAndroidAudioDeviceType(27), AudioDeviceType.bluetoothLe);
        expect(resolveAndroidAudioDeviceType(30), AudioDeviceType.bluetoothLe);
        expect(resolveAndroidAudioDeviceType(28), isNull);
      },
    );

    test(
      'Android LE Audio 断开与重连（audio_session 上报 unknown）仍触发 abandoned 与 ready',
      () async {
        final ble1 = AudioDevice(
          id: 'ble-1',
          name: 'Galaxy Buds',
          isInput: false,
          isOutput: true,
          type: AudioDeviceType.unknown,
        );
        final ble2 = AudioDevice(
          id: 'ble-2',
          name: 'Galaxy Buds',
          isInput: false,
          isOutput: true,
          type: AudioDeviceType.unknown,
        );
        var rawTypes = <String, int>{'ble-1': 26};
        final session = _MonitorShim()
          ..devices = {_speaker, ble1, _sco('sco-1')};
        final monitor = AudioRouteMonitor(
          sessionProvider: () async => session,
          androidDeviceTypesProvider: () async => rawTypes,
        );
        addTearDown(session.close);
        addTearDown(monitor.dispose);
        await monitor.start();

        final events = <AudioRouteChange>[];
        monitor.changes.listen(events.add);

        // 无 becomingNoisy 时移除 LE Audio：通过已追踪 externalDeviceIds 兜底触发 abandoned。
        rawTypes = {};
        session.devices = {_speaker, _sco('sco-1')};
        session.devicesChanged.add(
          AudioDevicesChangedEvent(
            devicesAdded: const {},
            devicesRemoved: {ble1},
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(
          events.any((e) => e.reason == AudioRouteChangeReason.abandoned),
          isTrue,
        );
        expect(monitor.current.hasExternalOutput, isFalse);
        expect(monitor.current.isAmbiguous, isTrue);

        // 重新连接 LE Audio（unknown 输出）：防抖后经原生类型表确认为 bluetoothLe 并发 ready。
        events.clear();
        rawTypes = {'ble-2': 27};
        session.devices = {_speaker, ble2, _sco('sco-1')};
        session.devicesChanged.add(
          AudioDevicesChangedEvent(
            devicesAdded: {ble2},
            devicesRemoved: const {},
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(
          events.any((e) => e.reason == AudioRouteChangeReason.ready),
          isTrue,
        );
        expect(monitor.current.hasExternalOutput, isTrue);
        expect(monitor.current.hasBluetoothOutput, isTrue);
        expect(monitor.current.isAmbiguous, isFalse);
      },
    );

    test('Android 非媒体 unknown 输出设备不误判为外部媒体输出，不发 ready', () async {
      final nonMedia = AudioDevice(
        id: 'echo-1',
        name: 'Echo Ref',
        isInput: false,
        isOutput: true,
        type: AudioDeviceType.unknown,
      );
      final session = _MonitorShim()..devices = {_speaker};
      final monitor = AudioRouteMonitor(
        sessionProvider: () async => session,
        androidDeviceTypesProvider: () async => {'echo-1': 28},
      );
      addTearDown(session.close);
      addTearDown(monitor.dispose);
      await monitor.start();

      final events = <AudioRouteChange>[];
      monitor.changes.listen(events.add);

      session.devices = {_speaker, nonMedia};
      session.devicesChanged.add(
        AudioDevicesChangedEvent(
          devicesAdded: {nonMedia},
          devicesRemoved: const {},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(
        events.where((e) => e.reason == AudioRouteChangeReason.ready),
        isEmpty,
      );
      expect(monitor.current.hasExternalOutput, isFalse);
    });
  });
}
