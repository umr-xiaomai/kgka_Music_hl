import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../controllers/local_music_controller.dart';
import '../ui/widgets/toast.dart';
import 'macos_system_service.dart';

typedef FolderRevealProcessRunner =
    Future<void> Function(String executable, List<String> arguments);

/// 跨平台打开文件所在目录辅助服务（macOS / Windows / Linux / Android）。
class FolderRevealService {
  FolderRevealService._();

  @visibleForTesting
  static TargetPlatform? debugPlatformOverride;

  @visibleForTesting
  static FolderRevealProcessRunner? debugProcessRunnerOverride;

  @visibleForTesting
  static Future<bool> Function(String path)? debugMacosRevealOverride;

  @visibleForTesting
  static Future<bool> Function(String path)? debugAndroidOpenOverride;

  static TargetPlatform? _effectivePlatform() {
    if (debugPlatformOverride != null) return debugPlatformOverride;
    if (kIsWeb) return null;
    if (Platform.isMacOS) return TargetPlatform.macOS;
    if (Platform.isWindows) return TargetPlatform.windows;
    if (Platform.isLinux) return TargetPlatform.linux;
    if (Platform.isAndroid) return TargetPlatform.android;
    return null;
  }

  /// 当前平台的「打开所在文件夹」文案。
  static String get revealLabel =>
      _effectivePlatform() == TargetPlatform.macOS ? '在访达中显示' : '打开所在文件夹';

  static Future<void> _runProcess(String executable, List<String> args) async {
    final override = debugProcessRunnerOverride;
    try {
      if (override != null) {
        await override(executable, args);
      } else {
        await Process.run(executable, args);
      }
    } on ProcessException {
      Toast.error('无法打开文件管理器');
    }
  }

  /// 在系统文件管理器中显示指定文件或其所在目录。
  static Future<void> revealFileInFolder(String filePath) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return;
    final platform = _effectivePlatform();
    final dir = File(trimmed).parent.path;

    switch (platform) {
      case TargetPlatform.windows:
        await _runProcess('explorer', [
          '/select,',
          trimmed.replaceAll('/', r'\'),
        ]);
      case TargetPlatform.macOS:
        final reveal =
            debugMacosRevealOverride ?? MacosSystemService.revealInFinder;
        final ok = await reveal(trimmed);
        if (!ok) {
          await _runProcess('open', ['-R', trimmed]);
        }
      case TargetPlatform.linux:
        await _runProcess('xdg-open', [dir]);
      case TargetPlatform.android:
        final openAndroid =
            debugAndroidOpenOverride ?? LocalMusicController.openAndroidFolder;
        if (!await openAndroid(dir)) {
          await Clipboard.setData(ClipboardData(text: dir));
          Toast.info('无法直接打开文件管理器，已复制目录路径');
        }
      default:
        break;
    }
  }
}
