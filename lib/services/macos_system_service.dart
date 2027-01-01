import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

typedef MacosMenuCommandHandler = void Function(String command);

/// macOS 桌面原生能力封装（`kgka_music_hl/macos_system`）。
///
/// 非 macOS 平台或测试环境安全降级为空操作，不抛未捕获异常。
class MacosSystemService {
  const MacosSystemService._();

  static const _channel = MethodChannel('kgka_music_hl/macos_system');
  static const _windowResizeFallbackDuration = Duration(milliseconds: 650);
  static MacosMenuCommandHandler? _menuCommandHandler;
  static bool _attached = false;
  static final _WindowResizingNotifier _windowResizing =
      _WindowResizingNotifier()..onAllListenersRemoved = _clearWindowResizing;
  static Timer? _windowResizeFallbackTimer;

  static bool get isMacOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// 当前主窗口是否处于 macOS 原生缩放（双击标题栏/缩放按钮）或实时拖拽调整尺寸期间。
  static ValueListenable<bool> get windowResizingNotifier => _windowResizing;

  /// 仅测试用：直接切换窗口缩放状态并清理兜底计时器。
  @visibleForTesting
  static void setWindowResizingForTest(bool resizing) {
    _windowResizeFallbackTimer?.cancel();
    _windowResizeFallbackTimer = null;
    if (_windowResizing.value != resizing) {
      _windowResizing.value = resizing;
    }
  }

  static void _ensureChannelAttached() {
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onMenuCommand') {
        final command = call.arguments as String?;
        if (command != null && command.isNotEmpty) {
          _menuCommandHandler?.call(command);
        }
      } else if (call.method == 'onWindowResizeStateChanged') {
        final resizing = call.arguments as bool?;
        if (resizing != null) {
          _windowResizeFallbackTimer?.cancel();
          _windowResizeFallbackTimer = null;
          if (_windowResizing.value != resizing) {
            _windowResizing.value = resizing;
          }
        }
      }
    });
  }

  static void _markWindowZoomStarted() {
    if (!_windowResizing.hasActiveListeners) return;
    if (!_windowResizing.value) {
      _windowResizing.value = true;
    }
    _windowResizeFallbackTimer?.cancel();
    _windowResizeFallbackTimer = Timer(
      _windowResizeFallbackDuration,
      _clearWindowResizing,
    );
  }

  static void _clearWindowResizing() {
    _windowResizeFallbackTimer?.cancel();
    _windowResizeFallbackTimer = null;
    if (_windowResizing.value) {
      _windowResizing.value = false;
    }
  }

  /// 注册来自 macOS 顶部主菜单（如 `Cmd+,`、`Cmd+F`、控制菜单）及状态栏菜单的指令回调。
  static void setMenuCommandHandler(MacosMenuCommandHandler? handler) {
    _menuCommandHandler = handler;
    if (!isMacOS) return;
    _ensureChannelAttached();
    if (handler != null) {
      unawaited(_channel.invokeMethod<void>('ready').catchError((_) {}));
    }
  }

  /// 在访达中打开并高亮目标文件；文件不存在时退回打开所在目录。
  static Future<bool> revealInFinder(String path) async {
    if (!isMacOS) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('revealInFinder', {
        'path': path,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 触发原生透明标题栏窗口拖拽。
  static Future<void> startWindowDrag() async {
    if (!isMacOS) return;
    try {
      await _channel.invokeMethod<void>('startWindowDrag');
    } on MissingPluginException {
      // ignore in tests / non-macOS hosts
    } on PlatformException {
      // ignore
    }
  }

  /// 双击透明标题栏切换窗口缩放（最大化/还原）。
  static Future<void> toggleWindowZoom() async {
    if (!isMacOS) return;
    _ensureChannelAttached();
    _markWindowZoomStarted();
    try {
      await _channel.invokeMethod<void>('toggleWindowZoom');
    } on MissingPluginException {
      _clearWindowResizing();
    } on PlatformException {
      _clearWindowResizing();
    }
  }

  /// 激活应用并将主窗口置前。
  static Future<void> showMainWindow() async {
    if (!isMacOS) return;
    try {
      await _channel.invokeMethod<void>('showMainWindow');
    } on MissingPluginException {
      // ignore in tests / non-macOS hosts
    } on PlatformException {
      // ignore
    }
  }

  /// 调用原生 `NSOpenPanel` 选择目录；用户取消返回 `null`。
  static Future<String?> pickDirectory({String? title}) async {
    if (!isMacOS) return null;
    try {
      final path = await _channel.invokeMethod<String>('pickDirectory', {
        if (title != null && title.isNotEmpty) 'title': title,
      });
      if (path == null || path.trim().isEmpty) return null;
      return path;
    } on MissingPluginException {
      return null;
    }
  }

  /// 调用原生 `NSSavePanel` 保存文件并将 [bytes] 原子落盘；用户取消返回 `null`。
  ///
  /// 写盘失败时会抛出 [PlatformException]，交由调用方向用户提示错误。
  static Future<String?> saveFile({
    required String fileName,
    required Uint8List bytes,
    String? title,
  }) async {
    if (!isMacOS) return null;
    final path = await _channel.invokeMethod<String>('saveFile', {
      'fileName': fileName,
      'bytes': bytes,
      if (title != null && title.isNotEmpty) 'title': title,
    });
    if (path == null || path.trim().isEmpty) return null;
    return path;
  }
}

class _WindowResizingNotifier extends ValueNotifier<bool> {
  _WindowResizingNotifier() : super(false);

  VoidCallback? onAllListenersRemoved;

  bool get hasActiveListeners => hasListeners;

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      onAllListenersRemoved?.call();
    }
  }
}
