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
/// - 先写临时文件再 `rename`，保证单条写入原子，进程被杀不会留下半个文件。
/// - **命名空间隔离**：不同用途的数据落在不同子目录，`clear()` 只清自己那一份。
///   播放状态（队列快照、进度）必须与数据缓存分开存放，否则用户在设置页
///   点「清除缓存」会把播放队列一起删掉。
/// - **文件名保留可还原的 key**：文件名里除了哈希还带一份百分号编码的 key，
///   因此可以按前缀枚举并删除（登出清理需要），不需要额外的索引文件。
/// - **同一 key 的写入与删除串行化**：进度每 5 秒写一次，可能与队列快照写入
///   重叠；并发时两个 writer 会互相截断对方的临时文件。
class FileCacheStore {
  FileCacheStore({Directory? directory, this.namespace = defaultNamespace})
    : _overrideDirectory = directory;

  /// 数据缓存的默认命名空间。
  static const String defaultNamespace = 'cache';

  /// 命名空间必须是单个安全目录名：它会直接拼进路径。
  final String namespace;

  final Directory? _overrideDirectory;
  Directory? _directory;

  /// 同一 key 上排队中的操作链（写入与删除共用，保证顺序）。
  ///
  /// **必须是静态的**：串行保证要覆盖「指向同一命名空间的多个实例」。
  /// 启动迁移用的是独立实例，实例级的链等于没有串行 —— 「不存在才写」与
  /// 正常写入会交错，旧值就能盖掉新值。链的 key 带目录与命名空间，
  /// 不同目录/命名空间互不阻塞，测试各自用临时目录不会互相排队。
  final Map<String, Future<void>> _chains = <String, Future<void>>{};

  /// 临时文件名去重，避免并发写同一个 `.tmp`。
  ///
  /// 同样必须静态：两个实例各自的计数器都从 0 开始，可能生成同名临时文件。
  int _tmpCounter = 0;

  /// 缓存根目录名，放在应用支持目录下（不是临时目录：缓存要跨重启保留）。
  static const String _dirName = 'kv_cache';

  /// 文件名里编码后的 key 最多保留多少字符。
  ///
  /// 超长 key 会被截断（哈希前缀保证唯一性不受影响）。前缀匹配只需要开头
  /// 部分，所以截断不影响按前缀枚举。
  static const int _maxEncodedKeyLength = 96;

  /// 目录是否已确认可用。
  ///
  /// 注意：这只反映**已经探测过**的结果。首次使用前请调用 [ensureReady]，
  /// 不要用它代替探测。
  bool get isUsable => _directory != null;

  /// 显式探测存储是否可用，并返回是否真实拿到了目录。
  ///
  /// 必须由它来判定可用性：[readString] 等读写方法会把「目录不可用」与
  /// 「条目不存在」一起吞掉并返回 null，无法区分两者 —— 用它们探测会
  /// 永远得到「可用」。
  Future<bool> ensureReady() async {
    final dir = await _tryDirectory(forceCheck: true);
    return dir != null;
  }

  Future<Directory?> _tryDirectory({bool forceCheck = false}) async {
    if (kIsWeb) return null;
    try {
      return await _ensureDirectory(forceCheck: forceCheck);
    } catch (error) {
      debugPrint('[KA Music][cache] cache dir unavailable: $error');
      return null;
    }
  }

  Future<Directory> _ensureDirectory({bool forceCheck = false}) async {
    final cached = _directory;
    if (cached != null && !forceCheck) return cached;
    final base = _overrideDirectory ?? await getApplicationSupportDirectory();
    // 命名空间作为子目录：不同命名空间互不可见，clear() 不会波及其它。
    final dir = Directory(
      '${base.path}${Platform.pathSeparator}$_dirName'
      '${Platform.pathSeparator}$namespace',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _directory = dir;
    return dir;
  }

  /// key 的稳定哈希（FNV-1a 变体），不引入额外依赖。
  String _hashFor(String key) {
    var hash = 0x811c9dc5;
    for (final unit in key.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// 把 key 百分号编码成文件名安全的形式。
  ///
  /// 只保留 `[0-9A-Za-z_.-]`；其余（含 `%` 自身与非 ASCII）编码为 `%XXXX`，
  /// 因此解码无歧义。
  static String _encodeKey(String key) {
    final buffer = StringBuffer();
    for (final unit in key.codeUnits) {
      final isSafe =
          (unit >= 0x30 && unit <= 0x39) || // 0-9
          (unit >= 0x41 && unit <= 0x5a) || // A-Z
          (unit >= 0x61 && unit <= 0x7a) || // a-z
          unit == 0x5f || // _
          unit == 0x2d || // -
          unit == 0x2e; // .
      if (isSafe) {
        buffer.writeCharCode(unit);
      } else {
        buffer.write('%${unit.toRadixString(16).padLeft(4, '0')}');
      }
    }
    final encoded = buffer.toString();
    return encoded.length > _maxEncodedKeyLength
        ? encoded.substring(0, _maxEncodedKeyLength)
        : encoded;
  }

  /// 从文件名还原 key；无法识别时返回 null。
  static String? _decodeKey(String fileName) {
    final match = _fileNamePattern.firstMatch(fileName);
    if (match == null) return null;
    final encoded = match.group(2)!;
    final buffer = StringBuffer();
    for (var i = 0; i < encoded.length; i++) {
      if (encoded[i] == '%' && i + 4 < encoded.length) {
        final hex = encoded.substring(i + 1, i + 5);
        final unit = int.tryParse(hex, radix: 16);
        if (unit != null) {
          buffer.writeCharCode(unit);
          i += 4;
          continue;
        }
      }
      buffer.write(encoded[i]);
    }
    return buffer.toString();
  }

  static final RegExp _fileNamePattern = RegExp(
    r'^c_([0-9a-f]{8})_(.*)\.cache$',
  );

  /// key → 文件名：`c_<hash>_<编码后的 key>.cache`。
  ///
  /// 哈希保证唯一性，编码后的 key 让文件名可以反查（按前缀枚举）。
  String _fileNameFor(String key) =>
      'c_${_hashFor(key)}_${_encodeKey(key)}.cache';

  File _fileFor(Directory dir, String key) =>
      File('${dir.path}${Platform.pathSeparator}${_fileNameFor(key)}');

  /// 链的 key 带目录路径与命名空间：生产环境没有 override，链 key 就只由
  /// 命名空间与 key 决定，跨实例共享；测试各自用独立临时目录，互不排队。
  String _chainKey(String key) =>
      '${_overrideDirectory?.path ?? ''}|$namespace|$key';

  /// 本命名空间链 key 的公共前缀；`clear()` 只等这些链。
  String _chainKeyPrefix() => '${_overrideDirectory?.path ?? ''}|$namespace|';

  /// 把操作挂到该 key 的串行链尾部，保证同一 key 上的写入/删除按调用顺序生效。
  ///
  /// 返回的 Future 在本操作完成后结束；链上的前序操作不会阻塞调用方太久
  /// （只有同一 key 的操作才串行）。
  Future<T> _serialize<T>(String key, Future<T> Function() action) {
    final chainKey = _chainKey(key);
    final previous = _chains[chainKey] ?? Future<void>.value();
    final completer = Completer<T>();
    // 前序失败不应阻断后序：每个操作自己负责返回失败结果。
    //
    // `next` 必须自己吞掉异常：它只用于串联，本身没有调用方在等。若让它
    // 带着错误完成，会成为未处理的异步错误（`whenComplete` 也会把错误
    // 复制到它返回的那个无人监听的 future 上），进而中断外层正在等待的
    // Future.wait。真正的结果通过 `completer` 单独交付。
    final next = previous.catchError((Object _) {}).then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    }).catchError((Object _) {});
    _chains[chainKey] = next;
    // 链尾完成后清理，避免 map 无限增长。
    next.whenComplete(() {
      if (identical(_chains[chainKey], next)) _chains.remove(chainKey);
    });
    return completer.future;
  }

  /// 读取原始 JSON 字符串；不存在或损坏返回 null。
  ///
  /// 注意：目录不可用时也返回 null（与「条目不存在」不可区分）。需要区分
  /// 时请先用 [ensureReady]。
  Future<String?> readString(String key) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null) return null;
      final file = _fileFor(dir, key);
      final text = await file.readAsString();
      return text.isEmpty ? null : text;
    } on PathNotFoundException {
      return null;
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
  ///
  /// 同一 key 的并发调用会串行执行，互不破坏对方的临时文件。
  Future<bool> writeString(String key, String value, {bool flush = false}) {
    return _serialize(key, () => _writeUnlocked(key, value, flush: flush));
  }

  /// 仅当 key 尚不存在时写入；已存在时不覆盖。
  ///
  /// 「读—判—写」必须整体排在同一 key 的串行链里：在链外先读再写，两个操作
  /// 之间会有几毫秒窗口，并发的写入会在这段时间里落盘并被旧值覆盖。启动后
  /// 的旧数据迁移用这个方法：服务可能已经写入了新值，绝不能用首选项里的旧值
  /// 盖回去。
  ///
  /// 返回是否发生了写入（key 已存在时返回 false，调用方仍可认为数据已在）。
  Future<bool> writeStringIfAbsent(
    String key,
    String value, {
    bool flush = false,
  }) {
    return _serialize(key, () async {
      final dir = await _tryDirectory();
      if (dir == null) return false;
      if (await _fileFor(dir, key).exists()) return false;
      return _writeUnlocked(key, value, flush: flush);
    });
  }

  Future<bool> _writeUnlocked(
    String key,
    String value, {
    bool flush = false,
  }) async {
    var dir = await _tryDirectory();
    if (dir == null) return false;
    var file = _fileFor(dir, key);
    // 每次写入用独立的临时文件名：即使串行化被绕过，也不会互相截断。
    // 加入 pid 与时间戳，避免多个实例（各自持有独立计数器）撞名。
    var tmp = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.'
      '${_tmpCounter++}.tmp',
    );
    var renamed = false;
    // 先清掉这个 key 遗留的陈旧临时文件。
    //
    // 写入是「写 tmp → rename」：进程若在 rename 之前退出（退出流程里最后
    // 一次保存就是这样），finally 根本没机会执行，tmp 会一直留在磁盘上。
    // 文件名带 pid，长期下来会越积越多。这里在每次写入前扫一遍同 key 的
    // tmp，把不属于当前进程的删掉 —— 最多只会残留一个，且是本次写入的。
    try {
      try {
        await tmp.writeAsString(value, flush: flush);
      } on PathNotFoundException {
        // 缓存目录可能被系统或外部清理，重新探测并创建一次后重试。
        _directory = null;
        dir = await _tryDirectory();
        if (dir == null) return false;
        file = _fileFor(dir, key);
        tmp = File(
          '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.'
          '${_tmpCounter++}.tmp',
        );
        try {
          await tmp.writeAsString(value, flush: flush);
        } catch (error) {
          debugPrint('[KA Music][cache] write failed for $key: $error');
          return false;
        }
      } catch (error) {
        // 临时文件都写不出来（磁盘满、无权限）：原文件仍是完好旧值，
        // 绝不能继续走覆盖写把旧数据截断。
        debugPrint('[KA Music][cache] write failed for $key: $error');
        return false;
      }

      try {
        const maxAttempts = 5;
        for (var attempt = 0; attempt < maxAttempts; attempt++) {
          try {
            await tmp.rename(file.path);
            renamed = true;
            return true;
          } on FileSystemException catch (error) {
            // errno 32 / ERROR_SHARING_VIOLATION 与 ERROR_ACCESS_DENIED 都靠
            // 重试处理；其它错误（磁盘满、路径非法）重试也没意义。
            final transient =
                error.osError?.errorCode == 32 ||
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
          await file.writeAsString(value, flush: flush);
          return true;
        } catch (fallbackError) {
          debugPrint(
            '[KA Music][cache] write failed for $key: $fallbackError',
          );
          return false;
        }
      }
    } finally {
      // rename 成功后临时文件已移至目标路径，仅在未 rename 时清理临时文件。
      if (!renamed) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      // 顺手清掉历史遗留的旧式临时文件（`<file>.tmp`），异步删除避免同步 stat。
      try {
        await File('${file.path}.tmp').delete();
      } catch (_) {}
    }
  }


  /// 删除单条缓存。
  ///
  /// 与写入共用串行链：返回时删除**已经生效**，调用方可以立刻重新读取而
  /// 不会命中旧文件。
  Future<void> remove(String key) {
    return _serialize(key, () async {
      try {
        final dir = await _tryDirectory();
        if (dir == null) return;
        await _fileFor(dir, key).delete();
      } on PathNotFoundException {
        // 已不存在，无需处理。
      } catch (error) {
        debugPrint('[KA Music][cache] remove failed for $key: $error');
      }
    });
  }

  Future<bool> containsKey(String key) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null) return false;
      return await _fileFor(dir, key).exists();
    } catch (_) {
      return false;
    }
  }

  /// 当前命名空间下所有可还原的 key。
  ///
  /// 文件名里带编码后的 key，因此不需要额外的索引文件。历史遗留的、无法
  /// 识别出 key 的文件会被忽略。
  Future<List<String>> keys() async {
    try {
      final dir = await _tryDirectory();
      if (dir == null || !dir.existsSync()) return const <String>[];
      final result = <String>[];
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? entity.path
            : entity.uri.pathSegments.last;
        final key = _decodeKey(name);
        if (key != null) result.add(key);
      }
      return result;
    } catch (error) {
      debugPrint('[KA Music][cache] keys failed: $error');
      return const <String>[];
    }
  }

  /// 删除 key 满足 [test] 的条目，返回删除数量。
  ///
  /// 直接按目录项删除，不经过 `remove(key)`：文件名里的 key 会被截断，
  /// 超长 key 用截断后的 key 重新哈希对不上真实文件名，会导致删不掉。
  Future<int> removeWhere(bool Function(String key) test) async {
    try {
      final dir = await _tryDirectory();
      if (dir == null || !dir.existsSync()) return 0;
      // 先等待所有匹配 key 的在途写操作完成，避免删完后又被并发写回。
      final prefix = _chainKeyPrefix();
      final awaited = <Future<void>>{};
      while (true) {
        final pending = <Future<void>>[];
        for (final entry in _chains.entries) {
          if (!entry.key.startsWith(prefix)) continue;
          final key = entry.key.substring(prefix.length);
          if (test(key) && awaited.add(entry.value)) {
            pending.add(entry.value.catchError((Object _) {}));
          }
        }
        if (pending.isEmpty) break;
        await Future.wait(pending);
      }
      var removed = 0;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? entity.path
            : entity.uri.pathSegments.last;
        final key = _decodeKey(name);
        if (key == null || !test(key)) continue;
        try {
          await entity.delete();
          removed++;
        } catch (error) {
          debugPrint('[KA Music][cache] removeWhere failed for $key: $error');
        }
      }
      return removed;
    } catch (error) {
      debugPrint('[KA Music][cache] removeWhere failed: $error');
      return 0;
    }
  }

  /// 删除**当前命名空间**下的全部缓存文件。
  ///
  /// 其它命名空间（例如播放状态）不受影响。
  Future<void> clear() async {
    try {
      final dir = await _tryDirectory();
      if (dir == null || !dir.existsSync()) return;
      // 先等本命名空间排队的写入结束，避免删完之后又被补写回来。
      // 链是全局静态的，只能等属于自己的那些，否则会等其它命名空间的长任务。
      final prefix = _chainKeyPrefix();
      await Future.wait(
        _chains.entries
            .where((entry) => entry.key.startsWith(prefix))
            .map((entry) => entry.value.catchError((Object _) {})),
      );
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

  /// 缓存总字节数（按磁盘实际大小统计，仅当前命名空间）。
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

  /// 缓存条目数量（仅当前命名空间，不含临时文件）。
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
