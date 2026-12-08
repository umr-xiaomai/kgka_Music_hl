import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 基于文件的键值缓存存储。
///
/// ## 为什么不用 SharedPreferences
///
/// Windows 版 `shared_preferences` 的每次写入都会把**全部**首选项
/// `json.encode` 后 `writeAsStringSync` 同步落盘（见 shared_preferences_windows
/// 2.4.1 的 `_writePreferences`）。数据显示该文件曾增长到 2.9 MB，于是：
///
/// - 任意一次 `setString` 都要重新序列化整个文件；
/// - 切歌时保存队列快照会同步阻塞 UI 约 140 ms。
///
/// 实测（1664 首队列 + 2.9 MB 首选项）：
///   序列化队列快照 40 ms + json.encode 全量 85 ms + 同步写盘 22 ms。
///
/// 这种「全量重写单文件」的存储天然不适合放缓存与队列这类高频、体积大的数据。
///
/// ## 设计
///
/// - 一个缓存条目一个文件，互不影响：写 40 KB 的歌词不会碰 800 KB 的歌单缓存。
/// - 先写 `.tmp` 再 `rename`，保证单条写入原子，进程被杀不会留下半个文件。
/// - 文件名用 key 的哈希，避免中文/特殊字符与路径长度问题。
class FileCacheStore {
  FileCacheStore({Directory? directory}) : _overrideDirectory = directory;

  final Directory? _overrideDirectory;
  Directory? _directory;

  /// 缓存根目录名，放在应用支持目录下（不是临时目录：缓存要跨重启保留）。
  static const String _dirName = 'kv_cache';

  /// 文件存储是否可用。
  ///
  /// 拿不到目录时（例如纯 Dart 测试环境没有 path_provider 插件实现），
  /// 调用方应退回 SharedPreferences，而不是让缓存整体失效。
  bool get isUsable => _directory != null || _overrideDirectory != null;

  Future<Directory?> _tryDirectory() async {
    try {
      return await _ensureDirectory();
    } catch (error) {
      debugPrint('[KA Music][cache] cache dir unavailable: $error');
      return null;
    }
  }

  Future<Directory> _ensureDirectory() async {
    final cached = _directory;
    if (cached != null && cached.existsSync()) return cached;
    final base = _overrideDirectory ?? await getApplicationSupportDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}$_dirName');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    _directory = dir;
    return dir;
  }

  /// key → 文件名。用稳定的哈希，避免非法字符与超长路径。
  String _fileNameFor(String key) {
    // 简单稳定哈希（FNV-1a 变体），不引入额外依赖；冲突概率对本场景足够低。
    var hash = 0x811c9dc5;
    for (final unit in key.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    final hex = hash.toRadixString(16).padLeft(8, '0');
    return 'c_$hex.cache';
  }

  File _fileFor(Directory dir, String key) =>
      File('${dir.path}${Platform.pathSeparator}${_fileNameFor(key)}');

  /// 读取原始 JSON 字符串；不存在或损坏返回 null。
  Future<String?> readString(String key) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null) return null;
      final file = _fileFor(dir, key);
      if (!file.existsSync()) return null;
      final text = await file.readAsString();
      return text.isEmpty ? null : text;
    } catch (error) {
      debugPrint('[KA Music][cache] read failed for $key: $error');
      return null;
    }
  }

  /// 写入原始 JSON 字符串（原子：先写临时文件再改名）。
  ///
  /// Windows 上 `rename` 覆盖已存在的目标文件时，如果目标正被别的句柄打开
  /// （备份工具、杀毒扫描、或者我们自己另一个读取），会得到
  /// `PathAccessException: OS Error 32 另一个程序正在使用此文件`。
  /// 这类占用是瞬时的，所以先重试几次；仍失败才降级为直接覆盖写。
  Future<bool> writeString(String key, String value) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null) return false;
      final file = _fileFor(dir, key);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(value, flush: true);

      const maxAttempts = 5;
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        try {
          await tmp.rename(file.path);
          return true;
        } on FileSystemException catch (error) {
          // errno 32 / ERROR_SHARING_VIOLATION 与 ERROR_ACCESS_DENIED 都靠
          // 重试处理；其它错误（磁盘满、路径非法）重试也没意义。
          final transient = error.osError?.errorCode == 32 ||
              error.osError?.errorCode == 5;
          if (!transient || attempt == maxAttempts - 1) {
            rethrow;
          }
          // 递增退避：占用通常只持续几毫秒。
          await Future<void>.delayed(
            Duration(milliseconds: 10 * (attempt + 1)),
          );
        }
      }
      // 不可达：循环内要么 return，要么 rethrow。
      return false;
    } catch (error) {
      // rename 一直失败，说明目标被长期占用。退化为直接覆盖写：
      // 失去「原子」这一层保护，但比整次写入彻底失败要好——
      // 这些键（队列快照、播放进度）宁可短暂不原子，也不能不更新。
      try {
        final dir = await _tryDirectory();
        if (dir == null) return false;
        final file = _fileFor(dir, key);
        await file.writeAsString(value, flush: true);
        // 顺手清掉残留的临时文件，避免缓存目录里堆积。
        final tmp = File('${file.path}.tmp');
        if (tmp.existsSync()) {
          try {
            await tmp.delete();
          } catch (_) {}
        }
        return true;
      } catch (fallbackError) {
        debugPrint('[KA Music][cache] write failed for $key: $fallbackError');
        return false;
      }
    }
  }

  Future<void> remove(String key) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null) return;
      final file = _fileFor(dir, key);
      if (file.existsSync()) await file.delete();
    } catch (error) {
      debugPrint('[KA Music][cache] remove failed for $key: $error');
    }
  }

  Future<bool> containsKey(String key) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null) return false;
      return _fileFor(dir, key).existsSync();
    } catch (_) {
      return false;
    }
  }

  /// 删除全部缓存文件。
  Future<void> clear() async {
    try {
      final dir = await _tryDirectory();
      if (dir == null || !dir.existsSync()) return;
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (error) {
      debugPrint('[KA Music][cache] clear failed: $error');
    }
  }

  /// 缓存总字节数（按磁盘实际大小统计）。
  Future<int> totalBytes() async {
    try {
      final dir = await _tryDirectory();
      if (dir == null || !dir.existsSync()) return 0;
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 缓存条目数量。
  Future<int> count() async {
    try {
      final dir = await _tryDirectory();
      if (dir == null || !dir.existsSync()) return 0;
      var n = 0;
      await for (final entity in dir.list()) {
        if (entity is File && !entity.path.endsWith('.tmp')) n++;
      }
      return n;
    } catch (_) {
      return 0;
    }
  }
}
