import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Windows 主窗口的显示/隐藏与「关闭窗口」行为。
///
/// 为什么需要原生支持
/// ==================
///
/// 「关闭窗口但保持播放」不能用 Flutter 层的技巧实现：
///
/// * `SystemNavigator.pop()` 在 Windows 上根本没有实现（引擎的 platform
///   handler 只处理 System.exitApplication / 剪贴板 / 系统音效，
///   SystemNavigator.pop 会走到 NotImplemented），所以它既不能用来退出，
///   也不能用来「假装关闭」。
/// * 隐藏窗口必须真的把窗口隐藏掉，否则用户看得见——这只能走 Win32。
///
/// 因此通过 `kgka_music_hl/window` 通道下发。原生侧只做三件事：隐藏、
/// 显示并聚焦、查询可见性。没有更多。
class WindowService {
  WindowService();

  static const MethodChannel _channel = MethodChannel('kgka_music_hl/window');

  /// 「关闭窗口时最小化到托盘」设置的持久化键。
  ///
  /// 复用 SharedPreferences 的既有前缀风格（`settings.`），和播放器里那些
  /// 开关保持一致，便于一起排查。
  static const String closeToTrayKey = 'settings.close_to_tray';

  /// 当前平台是否支持「关闭窗口 → 隐藏到托盘」。
  static bool get isSupported {
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.windows;
  }

  /// 原生侧请求处理关闭动作（来自窗口的关闭按钮）。
  ///
  /// 约定：处理完（落盘等）后调用 [close] 才会真正退出；若不想退出则调用
  /// [hide]。原生侧有 3 秒兜底，超时未收到 [close] 会强制拆窗口。
  void Function()? onCloseRequested;

  /// 把「关闭时是否隐藏」同步给原生侧。
  ///
  /// 必须同步，而不是每次关闭时由 Dart 回话决定：关闭动作要立刻响应
  /// （隐藏时窗口不能先闪一下），而跨引擎的一次往返必然慢一帧。
  Future<void> setClosePolicy({required bool hideOnClose}) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('setClosePolicy', {
        'hideOnClose': hideOnClose,
      });
    } on MissingPluginException {
      // 原生模块缺失：关闭按钮会走系统默认行为（直接关窗），可接受。
    } on PlatformException catch (error) {
      debugPrint('[KA Music][window] setClosePolicy failed: $error');
    }
  }

  /// 注册原生侧的事件处理。
  Future<bool> initialize() async {
    if (!isSupported) return false;
    if (!_handlerRegistered) {
      _channel.setMethodCallHandler(_handleCall);
      _handlerRegistered = true;
    }
    return true;
  }

  bool _handlerRegistered = false;

  /// 注销静态通道上的回调。
  ///
  /// `_channel` 是 static 的，handler 也是静态注册的；不摘掉的话，页面销毁
  /// 后原生侧仍会把 onCloseRequested 送进已释放的 State（访问已 dispose 的
  /// 控制器）。应用退出或 State 卸载时必须调用。
  void dispose() {
    onCloseRequested = null;
    if (_handlerRegistered) {
      _channel.setMethodCallHandler(null);
      _handlerRegistered = false;
    }
  }


  Future<dynamic> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onCloseRequested':
        onCloseRequested?.call();
      default:
        return null;
    }
    return null;
  }

  /// 隐藏主窗口。
  ///
  /// 隐藏后框架会收到 `AppLifecycleState.hidden`，帧调度停止，
  /// GPU 占用归零（前提是 runner 转发了 WM_SHOWWINDOW，见
  /// `windows/runner/flutter_window.cpp`）。
  Future<void> hide() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('hide');
    } on MissingPluginException {
      // 原生模块缺失：让窗口留在原地，比把应用变成「看不见又关不掉」好。
      debugPrint('[KA Music][window] native window module unavailable');
    } on PlatformException catch (error) {
      debugPrint('[KA Music][window] hide failed: $error');
    }
  }

  /// 显示主窗口并切到前台。
  Future<void> show() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('show');
    } on MissingPluginException {
      // 同上。
    } on PlatformException catch (error) {
      debugPrint('[KA Music][window] show failed: $error');
    }
  }

  /// 销毁主窗口，从而结束消息循环并退出进程。
  ///
  /// 用于托盘的「退出」：必须无条件退出，且不能被 [WindowService.isSupported]
  /// 之外的任何设置再拦一次。
  ///
  /// 为什么不用 `ServicesBinding.exitApplication(AppExitType.required)`：
  /// 实测从托盘菜单回调里调用它会让进程以 0xC000041D 崩溃
  /// （flutter_windows.dll 内部致命用户回调异常）。而走「销毁窗口 →
  /// WM_DESTROY → PostQuitMessage」这条标准路径，退出码是干净的 0。
  Future<void> close() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('close');
    } on MissingPluginException {
      // 原生模块缺失：退无可退，只能让用户自己关。
      debugPrint('[KA Music][window] native window module unavailable');
    } on PlatformException catch (error) {
      debugPrint('[KA Music][window] close failed: $error');
    }
  }

  /// 主窗口当前是否可见。
  ///
  /// 查询失败时返回 true（「当作可见」）：调用方用它决定是否需要恢复窗口，
  /// 误判成「已可见」只是少做一次多余的显示，误判成「已隐藏」却会让用户
  /// 面对一个看不见的窗口。
  Future<bool> isVisible() async {
    if (!isSupported) return true;
    try {
      final result = await _channel.invokeMethod<bool>('isVisible');
      return result ?? true;
    } on MissingPluginException {
      return true;
    } on PlatformException {
      return true;
    }
  }

  /// 读取「关闭窗口时最小化到托盘」设置。默认关闭（关闭窗口即退出）。
  static Future<bool> isCloseToTrayEnabled() async {
    if (!isSupported) return false;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(closeToTrayKey) ?? false;
  }

  /// 持久化「关闭窗口时最小化到托盘」设置。
  static Future<void> setCloseToTrayEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(closeToTrayKey, enabled);
  }

  /// 当前进程是否运行在 Windows 桌面（而非 Android 等）。
  ///
  /// 用 dart:io 而不是 defaultTargetPlatform：这里要判断的是宿主平台的事实，
  /// 与 widget 层的平台覆盖无关。
  static bool get isDesktopHost => !kIsWeb && Platform.isWindows;
}
