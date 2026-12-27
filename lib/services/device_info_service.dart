import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 设备类型检测服务。
///
/// 通过 MethodChannel 调用原生层判断是否为 Android Automotive 车机。
/// 非 Android 平台恒返回 false。
class DeviceInfoService {
  const DeviceInfoService();

  static const MethodChannel _channel = MethodChannel('kgka_music_hl/device');

  static bool get isSupportedPlatform {
    return !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  }

  static int? _cachedAndroidSdkInt;

  /// 是否为 Android Automotive 车机。
  Future<bool> isAutomotive() async {
    if (!isSupportedPlatform) return false;
    try {
      return await _channel.invokeMethod<bool>('isAutomotive') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 获取 Android 系统 `Build.VERSION.SDK_INT`（非 Android 或不可用时返回 null）。
  Future<int?> androidSdkInt() async {
    if (!isSupportedPlatform) return null;
    if (_cachedAndroidSdkInt != null) return _cachedAndroidSdkInt;
    try {
      final sdk = await _channel.invokeMethod<int>('sdkInt');
      if (sdk != null && sdk > 0) {
        _cachedAndroidSdkInt = sdk;
      }
      return sdk;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 获取当前 Android 音频输出设备的原始 `AudioDeviceInfo.type` 映射（`id -> type`）。
  ///
  /// 用于识别 `audio_session` 尚未覆盖的 Android 12/13+ 蓝牙 LE Audio 输出类型。
  Future<Map<String, int>> audioOutputDeviceTypes() async {
    if (!isSupportedPlatform) return const {};
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'getAudioOutputDeviceTypes',
      );
      if (raw == null || raw.isEmpty) return const {};
      final result = <String, int>{};
      for (final entry in raw.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key != null && value is int) {
          result[key.toString()] = value;
        }
      }
      return result;
    } on PlatformException {
      return const {};
    } on MissingPluginException {
      return const {};
    }
  }

  @visibleForTesting
  static void resetCacheForTest() {
    _cachedAndroidSdkInt = null;
  }

}
