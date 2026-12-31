import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/tray_menu.dart';

/// 系统托盘（Windows 通知区域）的 Dart 侧通道封装。
///
/// 分工
/// ====
///
/// 原生侧（`windows/runner/tray.cpp`）只负责系统集成：挂图标、建菜单、
/// 弹菜单、把用户点击的 key 回传。菜单文案、可用性全部由
/// `TrayController` 按业务状态算好再下发，播放/收藏这类动作也在 Dart 侧执行。
///
/// 直接好处：原生侧没有任何业务状态，也就不存在「托盘菜单里的播放状态和
/// 界面不一致」这类需要同步两份状态的问题。
///
/// 平台边界
/// ========
///
/// 只有 Windows 有实现。其它平台 [isSupported] 为 false，所有方法都退化成
/// 空操作，调用方不需要到处写平台判断。
class TrayService {
  TrayService();

  static const MethodChannel _channel = MethodChannel('kgka_music_hl/tray');

  /// 当前平台是否支持系统托盘。
  static bool get isSupported {
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.windows;
  }

  /// 「启用系统托盘」总开关的持久化键。
  ///
  /// 默认**开启**：托盘是本应用在 Windows 上一直就有的能力，升级后不该
  /// 悄悄消失。想要清净的用户可以自己关掉。
  static const String trayEnabledKey = 'settings.tray_enabled';

  /// 读取「启用系统托盘」总开关。非 Windows 平台恒为 false。
  static Future<bool> isTrayEnabled() async {
    if (!isSupported) return false;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(trayEnabledKey) ?? true;
  }

  /// 持久化「启用系统托盘」总开关。
  ///
  /// 非 Windows 平台直接忽略：界面上这个开关本就打不开，
  /// 这里再兜一道，避免别的入口写进一个永远读不出意义的值。
  static Future<void> setTrayEnabled(bool enabled) async {
    if (!isSupported) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(trayEnabledKey, enabled);
  }

  /// 原生侧事件是否已接线。
  ///
  /// [MethodChannel.setMethodCallHandler] 返回 void，拿不到 StreamSubscription；
  /// 而重复注册会覆盖掉之前的 handler，所以用布尔标记避免重复注册。
  /// 注销时把 handler 置 null 即可。
  bool _handlerRegistered = false;

  /// 用户点了菜单项。
  void Function(TrayAction action)? onAction;

  /// 用户左键单击托盘图标。
  void Function()? onActivate;

  /// 托盘图标在运行中丢失且重建失败（例如资源管理器重启后重新挂图标失败）。
  /// 应用根据此撤掉隐藏策略并把窗口恢复可见。
  void Function()? onUnavailable;

  bool _initialized = false;

  /// 生命周期代次：每次 remove 自增。用于识别「install 在途时又调了 remove」，
  /// 防止迟到的 install 结果把 _initialized 重新置回 true（与原生图标不一致）。
  int _lifecycleEpoch = 0;

  bool get isInitialized => _initialized;

  /// 挂上托盘图标并开始接收事件。
  ///
  /// 返回是否成功；非 Windows 平台或原生模块缺失时返回 false，
  /// 调用方据此决定是否还要维护菜单内容。
  Future<bool> initialize() async {
    if (!isSupported) return false;
    if (_initialized) return true;

    if (!_handlerRegistered) {
      _channel.setMethodCallHandler(_handleCall);
      _handlerRegistered = true;
    }

    final epoch = _lifecycleEpoch;
    try {
      // 原生返回 bool：窗口句柄无效等情况下挂图标会失败，此时不该标记
      // 为已初始化，否则后续 setMenu 会往一个不存在的图标上下发内容。
      final installed = await _channel.invokeMethod<bool>('install');
      if (epoch != _lifecycleEpoch) {
        // 等待 install 期间已执行 remove（原生侧 channel 调用按序执行，图标
        // 已随 remove 摘掉），这里保持未初始化状态并确保 Dart handler 已注销。
        if (!_initialized && _handlerRegistered) {
          _channel.setMethodCallHandler(null);
          _handlerRegistered = false;
        }
        return false;
      }
      if (installed != true) {
        debugPrint('[KA Music][tray] install returned $installed');
        return false;
      }
      _initialized = true;
      return true;
    } on MissingPluginException {
      // 原生模块缺失（例如改了 Dart 但没重新构建 Windows runner）。
      // 托盘不可用，但应用其余功能必须照常——这里只记一条日志。
      debugPrint('[KA Music][tray] native tray unavailable');
      return false;
    } on PlatformException catch (error) {
      debugPrint('[KA Music][tray] install failed: $error');
      return false;
    }
  }

  Future<dynamic> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onActivate':
        onActivate?.call();
      case 'onUnavailable':
        // 图标已被系统清掉且重建失败：保留 _initialized 不动，由应用根决定
        // 回退策略；这里只负责把事件转给上层。
        onUnavailable?.call();
      case 'onMenuCommand':
        final key = call.arguments;
        if (key is! String) return null;
        final action = _actionForKey(key);
        if (action == null) {
          debugPrint('[KA Music][tray] unknown command: $key');
          return null;
        }
        onAction?.call(action);
      default:
        return null;
    }
    return null;
  }

  /// 把原生回传的 key 映射回动作。
  static TrayAction? _actionForKey(String key) {
    for (final action in TrayAction.values) {
      if (action.name == key) return action;
    }
    return null;
  }

  /// 下发菜单内容。列表顺序即显示顺序。
  Future<void> setMenu(List<TrayMenuItem> items) async {
    if (!isSupported || !_initialized) return;
    try {
      await _channel.invokeMethod<void>('setMenu', {
        'items': [
          for (final item in items)
            if (item.isSeparator)
              {'type': 'separator'}
            else
              {
                'key': item.action!.name,
                'label': item.label,
                'type': 'normal',
                'enabled': item.enabled,
              },
        ],
      });
    } on MissingPluginException {
      // 原生缺失：initialize 已经报过一次，这里静默。
    } on PlatformException catch (error) {
      debugPrint('[KA Music][tray] setMenu failed: $error');
    }
  }

  /// 设置鼠标悬停提示（通常是「歌名 / 歌手」）。
  Future<void> setToolTip(String tooltip) async {
    if (!isSupported || !_initialized) return;
    try {
      await _channel.invokeMethod<void>('setToolTip', {'tooltip': tooltip});
    } on MissingPluginException {
      // 同上。
    } on PlatformException catch (error) {
      debugPrint('[KA Music][tray] setToolTip failed: $error');
    }
  }

  /// 移除托盘图标并断开事件回调。退出前调用，否则任务栏会残留一个点不掉的图标。
  ///
  /// 即使此前 [initialize] 失败（[_initialized] 为 false）也照常下发原生
  /// `remove`：原生侧 `Remove()` 幂等且会置 `removed_ = true`，确保半截安装
  /// 状态在后续 Explorer 重启时也不会复活图标。再次使用需重新 [initialize]。
  Future<void> remove() async {
    if (!isSupported) return;
    _lifecycleEpoch++;
    onAction = null;
    onActivate = null;
    onUnavailable = null;
    if (_handlerRegistered) {
      _channel.setMethodCallHandler(null);
      _handlerRegistered = false;
    }
    _initialized = false;
    try {
      await _channel.invokeMethod<void>('remove');
    } on MissingPluginException {
      // 原生缺失：进程/窗口退出时也会清理，忽略。
    } on PlatformException {
      // 图标可能已随进程消失，忽略。
    }
  }
}
