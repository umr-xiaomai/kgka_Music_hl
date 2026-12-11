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

  /// 当前 Android 系统的 SDK_INT（API 级别）。
  ///
  /// 非 Android 平台或调用失败时返回 null。
  Future<int?> sdkInt() async {
    if (!isSupportedPlatform) return null;
    try {
      return await _channel.invokeMethod<int>('sdkInt');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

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

}
