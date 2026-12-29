import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// 把含非 ASCII 字符的本地路径映射成纯 ASCII 的等价路径。
///
/// ## 为什么需要
///
/// `just_audio_windows` 无法打开路径中含非 ASCII 字符的本地文件。原生
/// `loadSource()` 最终调用
/// `MediaSource::CreateFromUri(Uri(TO_WIDESTRING(...)))`，而 WinRT 的
/// `Uri` 在这里按系统 ANSI 代码页解释字符串：中文系统（CP936）下 UTF-8
/// 的「八」被拆成乱码字节，于是 WinRT 报
/// `Item error: 系统找不到指定的文件`（ERROR_FILE_NOT_FOUND）。
///
/// 实测（同一目录、同一份字节）：
/// - `Duskfall.mp3`              → 正常播放，duration=2:59.017
/// - `八方BAFANG-Duskfall.mp3`   → 立即失败，系统找不到指定的文件
///
/// 症状因此是：进度条停在 0:00~0:00、切到别的歌就正常、下载下来仍然放不出、
/// 而系统播放器（走 Unicode API）却能播。
///
/// ## 做法（两级，优先用不占空间的那一级）
///
/// **第一级：Windows 8.3 短路径。** 调用 `GetShortPathNameW` 把路径换成
/// 系统自带的纯 ASCII 短名（例如 `C:\Users\ZHANGS~1\...`）。它不占空间、
/// 没有副本、不需要清理，因此优先。
///
/// **第二级：ASCII 别名（硬链接 / 复制）。** 短路径不可用时（卷上禁用了
/// 8.3 名称，或短名仍含非 ASCII）才创建别名。
///
/// 不改用户的文件名：下载目录里已有大量中文名文件，改名会让它们全部失效。
///
/// ## 为什么别名放在临时目录仍然不够
///
/// 早期版本只在临时目录下建哈希文件名，但中文用户的临时目录本身常是
/// `C:\Users\张三\AppData\Local\Temp` —— 文件名是 ASCII 了，**父目录**仍不是，
/// 而失败发生在完整路径上。所以别名方案必须先确认目录本身全 ASCII，
/// 否则直接放弃（交给播放器按原样失败），不要静默换成一个同样打不开的路径。
class LocalPlaybackPath {
  LocalPlaybackPath._();

  static const String _aliasDirName = 'ka_music_play_alias';

  static const MethodChannel _channel = MethodChannel(
    'kgka_music_hl/short_path',
  );

  /// 该路径是否需要处理才能被 Windows 播放器打开。
  ///
  /// 只有 Windows 需要：Android/iOS 的播放器走 Java/ObjC 的 Unicode 接口，
  /// 中文文件名没有任何问题，多做处理反而浪费。
  static bool needsAlias(String path) {
    if (kIsWeb) return false;
    if (defaultTargetPlatform != TargetPlatform.windows) return false;
    if (path.isEmpty) return false;
    if (path.startsWith('http://') || path.startsWith('https://')) {
      return false;
    }
    return !_isAscii(path);
  }

  static bool _isAscii(String text) {
    for (final unit in text.codeUnits) {
      if (unit > 127) return false;
    }
    return true;
  }

  /// 返回可直接交给播放器的路径。
  ///
  /// 不需要处理时原样返回；两级方案都失败时也返回原路径 —— 让播放器按
  /// 原样失败，而不是静默换成一个不存在的文件。
  static Future<String> resolve(String path) async {
    if (!needsAlias(path)) return path;

    // 第一级：8.3 短路径，不占空间、无副本。
    try {
      final short = await _queryShortPath(path);
      if (short != null && short.isNotEmpty && _isAscii(short)) {
        return short;
      }
    } catch (error) {
      debugPrint('[KA Music][playback] short path query failed: $error');
    }

    // 第二级：ASCII 别名。
    try {
      final alias = await _ensureAlias(path);
      return alias ?? path;
    } catch (error) {
      debugPrint('[KA Music][playback] ascii alias failed for $path: $error');
      return path;
    }
  }

  /// 向原生层查询 8.3 短路径；不可用时返回 null。
  static Future<String?> _queryShortPath(String path) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return null;
    final reply = await _channel.invokeMapMethod<String, dynamic>(
      'getShortPath',
      <String, dynamic>{'path': path},
    );
    final short = reply?['path'] as String?;
    // 原生侧已判定「确实生成了短名且全 ASCII」，这里再校验一次。
    if (short == null || short.isEmpty) return null;
    return short;
  }

  static Future<String?> _ensureAlias(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;

    final dir = await _aliasDirectory();
    // 别名目录本身必须全 ASCII：父目录含中文时别名的完整路径仍然打不开，
    // 这时直接放弃，不要造一个同样失败的路径。
    if (dir == null || !_isAscii(dir.path)) {
      debugPrint('[KA Music][playback] alias dir is not ASCII, skipping alias');
      return null;
    }

    // 别名按「原路径 + 大小 + 修改时间」寻址：内容没变就复用，
    // 变了会得到新名字，不会读到旧的硬链接。
    final stat = await file.stat();
    final stamp = '$path|${stat.size}|${stat.modified.millisecondsSinceEpoch}';
    final digest = md5.convert(utf8.encode(stamp)).toString();
    final ext = _extensionOf(path);

    final target = File('${dir.path}${Platform.pathSeparator}$digest$ext');
    final targetStat = await target.stat();
    if (targetStat.type != FileSystemEntityType.notFound) {
      if (targetStat.type == FileSystemEntityType.file &&
          targetStat.size == stat.size) {
        return target.path;
      }
      try {
        await target.delete();
      } catch (_) {}
    }

    // 先尝试符号链接（Dart 无硬链接 API）：零额外空间，但 Windows 上通常
    // 需要管理员权限或开发者模式；源文件被删除/替换后链接会失效。
    try {
      await Link(target.path).create(path);
      final linkedStat = await target.stat();
      if (linkedStat.type == FileSystemEntityType.file &&
          linkedStat.size == stat.size) {
        return target.path;
      }
    } catch (_) {
      // 无权限或文件系统不支持符号链接，退化为复制。
    }

    try {
      await file.copy(target.path);
      return target.path;
    } catch (error) {
      debugPrint('[KA Music][playback] alias copy failed: $error');
      return null;
    }
  }

  static final RegExp _pathSepRegExp = RegExp(r'[\\/]');

  static String _extensionOf(String path) {
    final base = path.split(_pathSepRegExp).last;
    final dot = base.lastIndexOf('.');
    if (dot <= 0 || dot == base.length - 1) return '';
    final ext = base.substring(dot);
    // 只保留 ASCII 扩展名，避免把非 ASCII 带进别名路径。
    for (final unit in ext.codeUnits) {
      if (unit > 127) return '';
    }
    return ext;
  }

  /// 别名目录；临时目录本身含非 ASCII 时返回 null。
  static Future<Directory?> _aliasDirectory() async {
    try {
      final base = await getTemporaryDirectory();
      if (!_isAscii(base.path)) return null;
      final dir = Directory(
        '${base.path}${Platform.pathSeparator}$_aliasDirName',
      );
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    } catch (error) {
      debugPrint('[KA Music][playback] alias dir unavailable: $error');
      return null;
    }
  }

  /// 清理别名目录。启动时调用，避免长期累积。
  ///
  /// 直接清空是安全的：别名只是硬链接/副本，删掉不影响源文件，
  /// 下一次播放会重新建立。
  static Future<void> clearCache() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      final base = await getTemporaryDirectory();
      final dir = Directory(
        '${base.path}${Platform.pathSeparator}$_aliasDirName',
      );
      if (!await dir.exists()) return;
      await dir.delete(recursive: true);
    } catch (error) {
      debugPrint('[KA Music][playback] alias cache clear failed: $error');
    }
  }
}
