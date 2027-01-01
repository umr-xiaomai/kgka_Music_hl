// ignore_for_file: experimental_member_use
import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';

import 'device_info_service.dart';

/// Android 12/13+ `AudioDeviceInfo.TYPE_*` 原始类型码（`audio_session` 0.2.4 仅定义到 25）。
const int _androidTypeBleHeadset = 26;
const int _androidTypeBleSpeaker = 27;
const int _androidTypeHdmiEarc = 29;
const int _androidTypeBleBroadcast = 30;
const int _androidTypeDockAnalog = 31;

/// 将 `audio_session` 未覆盖的 Android 原始音频输出类型码映射为 [AudioDeviceType]。
///
/// 三星 OneUI 及其他 Android 13+ 机型连接 LE Audio 蓝牙耳机/音箱时，系统上报
/// `TYPE_BLE_HEADSET(26)` / `TYPE_BLE_SPEAKER(27)` / `TYPE_BLE_BROADCAST(30)`，
/// `audio_session` 0.2.4 会将其解码成 `unknown`。在此补映射为 `bluetoothLe`，
/// 避免路由监视器漏认蓝牙输出并叠加 HFP/SCO 误判为「仅通话蓝牙」。
AudioDeviceType? resolveAndroidAudioDeviceType(int rawType) =>
    switch (rawType) {
      _androidTypeBleHeadset ||
      _androidTypeBleSpeaker ||
      _androidTypeBleBroadcast => AudioDeviceType.bluetoothLe,
      _androidTypeHdmiEarc => AudioDeviceType.hdmiArc,
      _androidTypeDockAnalog => AudioDeviceType.dock,
      _ => null,
    };

/// 只把「可作为媒体输出的外部/车载设备」算作媒体输出。
///
/// 修复 B5：原实现不检查 [AudioDevice.isOutput] 且把 bluetoothSco
/// （通话通道）也当作新音频设备，导致只连 HFP 的车机触发自动播放后
/// 直接从手机扬声器外放。
/// 同时纳入 Android Automotive 车载音频总线（[AudioDeviceType.bus]）与有线
/// 模拟/数字/AUX 线路输出（[AudioDeviceType.lineAnalog] /
/// [AudioDeviceType.lineDigital] / [AudioDeviceType.auxLine]），避免车机外接
/// 手机通话蓝牙（SCO/HFP）时被误判为「仅通话蓝牙」而拦截方向盘方控。
bool isMediaOutput(AudioDevice device) {
  if (!device.isOutput) return false;
  return switch (device.type) {
    AudioDeviceType.bluetoothA2dp ||
    AudioDeviceType.bluetoothLe ||
    AudioDeviceType.wiredHeadset ||
    AudioDeviceType.wiredHeadphones ||
    AudioDeviceType.lineAnalog ||
    AudioDeviceType.lineDigital ||
    AudioDeviceType.auxLine ||
    AudioDeviceType.usbAudio ||
    AudioDeviceType.carAudio ||
    AudioDeviceType.bus ||
    AudioDeviceType.hearingAid ||
    AudioDeviceType.airPlay => true,
    _ => false,
  };
}

bool _isSco(AudioDevice device) => device.type == AudioDeviceType.bluetoothSco;

/// 音频路由快照：某一时刻「媒体输出走哪里」的安全归类。
///
/// 不直接暴露设备列表，只暴露闸门关心的三个信号：
/// - [known]：是否有真实路由信息（不支持 audio_session 的桌面平台
///   永远是 false，闸门对此不做路由拦截，沿用旧平台行为）；
/// - [hasExternalOutput]：是否存在耳机/蓝牙/USB/线路/车载总线等媒体输出
///   （A2DP、LE Audio、有线耳机、模拟/数字/AUX 线路、USB、车机总线/CarPlay、
///   助听器、AirPlay，且 isOutput）；注意 SCO（通话通道）不算媒体输出；
/// - [hasCallOnlyBluetooth]：存在 SCO 设备但没有外部媒体输出——
///   典型是车机/耳机「只连了电话（HFP）」：媒体必然走手机扬声器，
///   这是意外外放的高危状态（isAmbiguous）。
@immutable
class AudioRouteSnapshot {
  const AudioRouteSnapshot({
    required this.known,
    this.hasExternalOutput = false,
    this.hasBluetoothOutput = false,
    this.hasCallOnlyBluetooth = false,
    this.externalDeviceIds = const {},
  }) : _scoIds = const {};

  /// 无路由信息（平台不支持/查询失败）。闸门不做路由拦截。
  const AudioRouteSnapshot.unknown()
    : known = false,
      hasExternalOutput = false,
      hasBluetoothOutput = false,
      hasCallOnlyBluetooth = false,
      externalDeviceIds = const {},
      _scoIds = const {};

  /// 从 audio_session 报告的设备集合派生快照。
  factory AudioRouteSnapshot.fromDevices(Set<AudioDevice> devices) {
    final external = devices.where(isMediaOutput).toSet();
    final hasBluetooth = external.any(
      (d) =>
          d.type == AudioDeviceType.bluetoothA2dp ||
          d.type == AudioDeviceType.bluetoothLe,
    );
    return AudioRouteSnapshot._devices(
      external.map((d) => d.id).toSet(),
      devices.where(_isSco).map((d) => d.id).toSet(),
      hasBluetoothOutput: hasBluetooth,
    );
  }

  // SCO 表示通话设备存在，不能据此推断通话开始或结束。媒体输出和
  // 通话端点可能分别移除，即使两者共存也要保留各自的标识。
  AudioRouteSnapshot._devices(
    this.externalDeviceIds,
    this._scoIds, {
    this.hasBluetoothOutput = false,
  }) : known = true,
       hasExternalOutput = externalDeviceIds.isNotEmpty,
       hasCallOnlyBluetooth = externalDeviceIds.isEmpty && _scoIds.isNotEmpty;

  final Set<String> _scoIds;
  final bool known;
  final bool hasExternalOutput;

  /// 当前媒体输出是否为蓝牙（A2DP / LE Audio）。
  ///
  /// 音质策略用它判断「无损经蓝牙传输没有实际收益」，据此封顶 320K。
  final bool hasBluetoothOutput;

  final bool hasCallOnlyBluetooth;
  final Set<String> externalDeviceIds;

  /// 媒体输出会落到手机扬声器的高危状态。
  bool get isAmbiguous => known && hasCallOnlyBluetooth;

  /// 两个快照的媒体输出是否一致（I1 路由一致性判断）。
  bool matches(AudioRouteSnapshot other) {
    if (!known || !other.known) return true;
    if (hasExternalOutput != other.hasExternalOutput) return false;
    if (!hasExternalOutput) return true;
    // 至少一个相同的外部设备仍在，视为路由一致。
    return externalDeviceIds.intersection(other.externalDeviceIds).isNotEmpty;
  }

  String get short => known
      ? (hasExternalOutput
            ? 'external(${externalDeviceIds.length})'
            : hasCallOnlyBluetooth
            ? 'call-only-bt'
            : 'speaker')
      : 'unknown';

  @override
  String toString() => 'AudioRouteSnapshot($short)';
}

/// 路由变化事件的触发原因。
enum AudioRouteChangeReason {
  /// 外部媒体输出丢失（拔耳机/蓝牙断开）——立即暂停信号。
  abandoned,

  /// 外部媒体输出确认可用（重连/插入后经防抖确认）——恢复信号。
  ready,

  /// 普通快照刷新（不含上述两类语义变化）。
  snapshot,
}

/// 一次路由变化。
class AudioRouteChange {
  const AudioRouteChange({
    required this.snapshot,
    required this.reason,
    this.context,
  });

  final AudioRouteSnapshot snapshot;
  final AudioRouteChangeReason reason;

  /// 触发上下文（如 'becomingNoisy'、'removed:12'），仅用于日志。
  final String? context;

  @override
  String toString() =>
      'AudioRouteChange(${reason.name}, ${snapshot.short}, $context)';
}

/// 双源路由监听：becomingNoisy 快通道 + 设备增删兜底通道。
///
/// 单一依赖 ACTION_AUDIO_BECOMING_NOISY 广播是审计 B2 的根因：
/// 通话占线、LE Audio、双设备切换、定制 ROM 上这条广播可能缺席。
/// 本监听器同时订阅：
/// - [AudioSession.becomingNoisyEventStream]：权威的「离开耳机」信号，
///   立即广播 [AudioRouteChangeReason.abandoned]，不做防抖；
/// - [AudioSession.devicesChangedEventStream]：设备级增删事件。
///   移除外部输出 → 同样立即（含短防抖合并抖动）广播 abandoned 兜底；
///   新增输出设备 → 防抖 [confirmationDelay] 后重新查询设备集合，
///   只有确认外部输出存在才广播 [AudioRouteChangeReason.ready]，
///   避免「设备出现 ≠ 路由已生效」造成的瞬间外放（B5）。
class AudioRouteMonitor {
  AudioRouteMonitor({
    required Future<AudioSession> Function() sessionProvider,
    this.confirmationDelay = const Duration(milliseconds: 250),
    Future<Map<String, int>> Function()? androidDeviceTypesProvider,
  }) : _sessionProvider = sessionProvider,
       _androidDeviceTypesProvider =
           androidDeviceTypesProvider ??
           const DeviceInfoService().audioOutputDeviceTypes;

  final Future<AudioSession> Function() _sessionProvider;
  final Future<Map<String, int>> Function() _androidDeviceTypesProvider;

  /// 设备出现后确认路由生效的防抖等待。车机 A2DP 建立需 1~3 秒的场景
  /// 由重连时的设备事件再触发确认，250ms 只用于合并同一抖动窗口。
  final Duration confirmationDelay;

  final _changesController = StreamController<AudioRouteChange>.broadcast();

  StreamSubscription<void>? _noisySub;
  StreamSubscription<AudioDevicesChangedEvent>? _devicesChangedSub;
  Timer? _removalDebounce;
  final _pendingAdditions = <String>{};
  final _pendingRemovals = <String>{};
  int _querySerial = 0;
  Timer? _additionConfirm;
  AudioSession? _session;
  bool _disposed = false;

  AudioRouteSnapshot _current = const AudioRouteSnapshot.unknown();

  /// 当前快照。
  AudioRouteSnapshot get current => _current;

  /// 路由变化流（broadcast）。
  Stream<AudioRouteChange> get changes => _changesController.stream;

  bool get _isSupportedPlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// 播放会话已配置时先接入系统断连信号，不等待或依赖设备枚举。
  /// 独立启动的路由监听器仍只在枚举成功后订阅。
  void listenForDisconnect(AudioSession session) {
    if (_disposed) return;
    _noisySub ??= session.becomingNoisyEventStream.listen((_) {
      _handleBecomingNoisy();
    });
  }

  /// 启动监听并获取初始快照。
  Future<void> start() async {
    if (_disposed || !_isSupportedPlatform) return;
    try {
      final session = await _sessionProvider();
      if (_disposed) return;

      // 枚举失败时不新增订阅，避免设备事件反复触发失败查询。
      final initialSerial = _querySerial;
      final AudioRouteSnapshot initial;
      try {
        initial = AudioRouteSnapshot.fromDevices(
          await _resolveDevices(session),
        );
      } catch (error) {
        debugPrint(
          '[KA Music][route] device enumeration failed, monitor disabled: '
          '$error',
        );
        return;
      }
      if (_disposed) return;
      // 枚举成功后才认定 session 可用：此后的 refresh() 才允许查询设备。
      _session = session;
      // 枚举期间收到断连通知时，迟到的初始快照不能恢复旧输出。
      if (initialSerial == _querySerial) _current = initial;
      _changesController.add(
        AudioRouteChange(
          snapshot: _current,
          reason: AudioRouteChangeReason.snapshot,
          context: 'initial',
        ),
      );

      listenForDisconnect(session);

      _devicesChangedSub = session.devicesChangedEventStream.listen((event) {
        _handleDevicesChanged(event);
      });
    } catch (error) {
      // 获取失败保持 unknown：闸门对该平台不做路由拦截，
      // 行为退化为修复前的旧逻辑，不会更糟。
      debugPrint('[KA Music][route] monitor start failed: $error');
    }
  }

  /// becomingNoisy：权威的「外部输出丢失」信号，立即广播。
  ///
  /// 不做 getDevices 刷新：真机上广播可能先于设备列表更新（竞态），
  /// 刷新会把「已丢失」错误地改回「存在」。合成快照保持到下一次
  /// 设备事件（added 确认/removed 剔除）驱动。
  void _handleBecomingNoisy() {
    if (_disposed) return;
    debugPrint('[KA Music][route] becomingNoisy received');
    _querySerial++;
    _additionConfirm?.cancel();
    _removalDebounce?.cancel();
    _pendingRemovals.clear();
    _pendingAdditions.clear();
    _emitAbandoned('becomingNoisy');
  }

  void _handleDevicesChanged(AudioDevicesChangedEvent event) {
    if (_disposed) return;
    debugPrint(
      '[KA Music][route] devicesChanged '
      'added=${event.devicesAdded.map((d) => d.type.name).join(',')} '
      'removed=${event.devicesRemoved.map((d) => d.type.name).join(',')}',
    );
    final removedExternal = event.devicesRemoved.any(_isRemovedMediaOutput);
    final addedOutput = event.devicesAdded.any(_isPotentialAddedMediaOutput);
    final scoChanged =
        event.devicesAdded.any(_isSco) || event.devicesRemoved.any(_isSco);
    if (scoChanged) {
      // 设备增删事件先于系统枚举更新。仅更新限制，不发出暂停或恢复信号。
      final ids = _current._scoIds.toSet()
        ..removeAll(event.devicesRemoved.where(_isSco).map((d) => d.id))
        ..addAll(event.devicesAdded.where(_isSco).map((d) => d.id));
      _current = AudioRouteSnapshot._devices(
        _current.externalDeviceIds,
        ids,
        hasBluetoothOutput: _current.hasBluetoothOutput,
      );
      _changesController.add(
        AudioRouteChange(
          snapshot: _current,
          reason: AudioRouteChangeReason.snapshot,
          context: 'sco-changed',
        ),
      );
    }
    // 仅通话端点变化不能打断正在进行的媒体断连检查或重连确认。
    if (!removedExternal && !addedOutput) return;
    _querySerial++;
    _additionConfirm?.cancel();
    if (removedExternal) {
      // 同一轮断开可能拆成多次回调。通话设备出现不能撤销媒体断连。
      _pendingRemovals.addAll(
        event.devicesRemoved.where(_isRemovedMediaOutput).map((d) => d.id),
      );
      _pendingAdditions.removeAll(_pendingRemovals);
      _removalDebounce?.cancel();
      _removalDebounce = Timer(const Duration(milliseconds: 60), () {
        if (_disposed) return;
        _applyRemoval(_pendingRemovals);
        _pendingRemovals.clear();
      });
    }

    _pendingAdditions.addAll(
      event.devicesAdded.where(_isPotentialAddedMediaOutput).map((d) => d.id),
    );
    if (_pendingAdditions.isNotEmpty) {
      _additionConfirm = Timer(confirmationDelay, () {
        if (_disposed) return;
        unawaited(_refreshSnapshot(additions: _pendingAdditions.toSet()));
      });
    }
  }

  /// 从当前快照中剔除被移除的外部设备。
  ///
  /// 若仍有其他外部输出（双耳机/双蓝牙切换）：只刷新快照不发
  /// abandoned（避免多设备切换误暂停）；若全部移除：广播 abandoned。
  void _applyRemoval(Set<String> removedIds) {
    final remaining = _current.externalDeviceIds.difference(removedIds);
    debugPrint(
      '[KA Music][route] applyRemoval removed=${removedIds.join(',')} '
      'remaining=${remaining.length}',
    );
    final snapshot = AudioRouteSnapshot._devices(
      remaining,
      _current._scoIds,
      hasBluetoothOutput: remaining.isNotEmpty && _current.hasBluetoothOutput,
    );
    _current = snapshot;
    _changesController.add(
      AudioRouteChange(
        snapshot: snapshot,
        reason: remaining.isEmpty
            ? AudioRouteChangeReason.abandoned
            : AudioRouteChangeReason.snapshot,
        context: 'removed:${removedIds.join(',')}',
      ),
    );
  }

  void _emitAbandoned(String context) {
    final snapshot = _current.known
        ? AudioRouteSnapshot._devices(const {}, _current._scoIds)
        : const AudioRouteSnapshot.unknown();
    _current = snapshot;
    _changesController.add(
      AudioRouteChange(
        snapshot: snapshot,
        reason: AudioRouteChangeReason.abandoned,
        context: context,
      ),
    );
  }

  bool _isRemovedMediaOutput(AudioDevice device) =>
      isMediaOutput(device) ||
      (device.isOutput &&
          device.type == AudioDeviceType.unknown &&
          _current.externalDeviceIds.contains(device.id));

  bool _isPotentialAddedMediaOutput(AudioDevice device) =>
      isMediaOutput(device) ||
      (!kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          device.isOutput &&
          device.type == AudioDeviceType.unknown);

  Future<Set<AudioDevice>> _resolveDevices(AudioSession session) async {
    final devices = await session.getDevices();
    if (_disposed ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return devices;
    }
    final hasUnknownOutput = devices.any(
      (d) => d.isOutput && d.type == AudioDeviceType.unknown,
    );
    if (!hasUnknownOutput) return devices;

    Map<String, int> rawTypes;
    try {
      rawTypes = await _androidDeviceTypesProvider();
    } catch (error) {
      debugPrint('[KA Music][route] android raw device types failed: $error');
      return devices;
    }
    if (rawTypes.isEmpty) return devices;

    return {
      for (final device in devices)
        if (device.isOutput &&
            device.type == AudioDeviceType.unknown &&
            rawTypes[device.id] != null)
          AudioDevice(
            id: device.id,
            name: device.name,
            isInput: device.isInput,
            isOutput: device.isOutput,
            type:
                resolveAndroidAudioDeviceType(rawTypes[device.id]!) ??
                device.type,
          )
        else
          device,
    };
  }

  Future<AudioRouteSnapshot> _refreshSnapshot({Set<String>? additions}) async {
    final session = _session;
    if (session == null || _disposed) return _current;
    final serial = ++_querySerial;
    final before = _current;
    try {
      final devices = await _resolveDevices(session);
      if (_disposed || serial != _querySerial) return _current;
      // 媒体重连只确认已知或刚加入的设备。查询期间如有 SCO 事件，
      // 采用事件更新后的通话端点，仍使用查询结果判断媒体输出是否丢失。
      final reported = AudioRouteSnapshot.fromDevices(devices);
      final mediaIds = additions == null
          ? reported.externalDeviceIds
          : reported.externalDeviceIds.intersection({
              ..._current.externalDeviceIds,
              ...additions,
            });
      final snapshot = additions == null && identical(before, _current)
          ? reported
          : AudioRouteSnapshot._devices(
              mediaIds,
              _current._scoIds,
              hasBluetoothOutput:
                  mediaIds.isNotEmpty && reported.hasBluetoothOutput,
            );
      _current = snapshot;
      final ready =
          additions != null &&
          snapshot.externalDeviceIds.any(additions.contains);
      _changesController.add(
        AudioRouteChange(
          snapshot: snapshot,
          reason: ready
              ? AudioRouteChangeReason.ready
              : AudioRouteChangeReason.snapshot,
          context: ready ? 'addition-confirmed' : 'refresh',
        ),
      );
      return snapshot;
    } catch (error) {
      debugPrint('[KA Music][route] refresh failed: $error');
      return _current;
    } finally {
      if (additions != null && serial == _querySerial) {
        _pendingAdditions.clear();
      }
    }
  }

  /// 手动触发一次快照刷新（前台切换/播放前校验用）。
  Future<AudioRouteSnapshot> refresh() => _refreshSnapshot();

  void dispose() {
    _disposed = true;
    _removalDebounce?.cancel();
    _additionConfirm?.cancel();
    unawaited(_noisySub?.cancel());
    unawaited(_devicesChangedSub?.cancel());
    unawaited(_changesController.close());
  }
}
