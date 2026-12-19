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
  static MacosMenuCommandHandler? _menuCommandHandler;
  static bool _attached = false;

  static bool get isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// 注册来自 macOS 顶部主菜单（如 `Cmd+,`、`Cmd+F`、控制菜单）及状态栏菜单的指令回调。
  static void setMenuCommandHandler(MacosMenuCommandHandler? handler) {
    _menuCommandHandler = handler;
    if (!isMacOS) return;
    if (!_attached) {
      _attached = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onMenuCommand') {
          final command = call.arguments as String?;
          if (command != null && command.isNotEmpty) {
            _menuCommandHandler?.call(command);
          }
        }
      });
    }
    if (handler != null) {
      unawaited(
        _channel.invokeMethod<void>('ready').catchError((_) {}),
      );
    }
  }

  /// 在访达中打开并高亮目标文件；文件不存在时退回打开所在目录。
  static Future<bool> revealInFinder(String path) async {
    if (!isMacOS) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'revealInFinder',
        {'path': path},
      );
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
    try {
      await _channel.invokeMethod<void>('toggleWindowZoom');
    } on MissingPluginException {
      // ignore
    } on PlatformException {
      // ignore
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
      final path = await _channel.invokeMethod<String>(
        'pickDirectory',
        {if (title != null && title.isNotEmpty) 'title': title},
      );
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
    final path = await _channel.invokeMethod<String>(
      'saveFile',
      {
        'fileName': fileName,
        'bytes': bytes,
        if (title != null && title.isNotEmpty) 'title': title,
      },
    );
    if (path == null || path.trim().isEmpty) return null;
    return path;
  }
}
