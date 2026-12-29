import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';

enum LogLevel { debug, info, warning, error }

class LogStats {
  const LogStats({
    required this.fileCount,
    required this.totalBytes,
    required this.entryCount,
    this.earliestDate,
    this.latestDate,
  });

  final int fileCount;
  final int totalBytes;
  final int entryCount;
  final DateTime? earliestDate;
  final DateTime? latestDate;

  String get formattedSize {
    if (totalBytes < 1024) return '$totalBytes B';
    if (totalBytes < 1024 * 1024) {
      return '${(totalBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(totalBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class LogEntry {
  const LogEntry({
    required this.timestamp,
    required this.level,
    required this.message,
    this.tag,
  });

  final DateTime timestamp;
  final LogLevel level;
  final String message;
  final String? tag;

  String format() {
    final timeStr = _formatTimestamp(timestamp);
    final levelStr = level.name.toUpperCase().padRight(5);
    final tagStr = tag != null ? '[$tag] ' : '';
    return '[$timeStr] [$levelStr] $tagStr$message';
  }

  static String _formatTimestamp(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    final ms = dt.millisecond.toString().padLeft(3, '0');
    return '$y-$m-$d $h:$min:$s.$ms';
  }
}

/// 全局运行日志与诊断服务。
///
/// 自动截获应用内的 [debugPrint]、未捕获异常及框架错误，
/// 本地滚动持久化（按天分割，自动保留最近 7 天），
/// 并提供内存环形缓存、实时流、一键复制及文件导出功能。
class LogService {
  LogService._();

  static final LogService instance = LogService._();

  static const int maxMemoryEntries = 1000;
  static const int maxFileDays = 7;
  static const int maxSingleFileSize = 5 * 1024 * 1024; // 5MB
  static const String _redactedPlaceholder = '[REDACTED]';
  static const String _redactedPathSegment = '<redacted>';

  static const String _sensitiveKeyCore =
      r'[a-z0-9_-]*authorization|'
      r'[a-z0-9_-]*cookie|'
      r'[a-z0-9_-]*session[_-]?id|'
      r'[a-z0-9_-]*token|'
      r'[a-z0-9_-]*password|'
      r'[a-z0-9_-]*passwd|'
      r'(?:[a-z0-9_-]*[_-])?pwd|'
      r'[a-z0-9_-]*secret|'
      r'[a-z0-9_-]*api[_-]?key|'
      r't1|'
      r'phone|'
      r'mobile|'
      r'cellphone|'
      r'uid|'
      r'user[_-]?id|'
      r'dfid';
  static const String _jsonArrayElement =
      r"""(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null)""";

  static final RegExp _urlUserInfoPattern = RegExp(
    r'\b((?:https?|wss?)://)([^/\s@?#]+)@',
    caseSensitive: false,
  );
  static final RegExp _jsonDoubleQuotedSensitiveArrayPattern = RegExp(
    r'("(?:$_sensitiveKeyCore)"\s*:\s*)\[\s*(?:$_jsonArrayElement(?:\s*,\s*$_jsonArrayElement)*)\s*\]'
        .replaceAll(r'$_sensitiveKeyCore', _sensitiveKeyCore)
        .replaceAll(r'$_jsonArrayElement', _jsonArrayElement),
    caseSensitive: false,
  );
  static final RegExp _jsonSingleQuotedSensitiveArrayPattern = RegExp(
    r"""(?<![A-Za-z0-9_])('(?:$_sensitiveKeyCore)'\s*:\s*)\[\s*(?:$_jsonArrayElement(?:\s*,\s*$_jsonArrayElement)*)\s*\]"""
        .replaceAll(r'$_sensitiveKeyCore', _sensitiveKeyCore)
        .replaceAll(r'$_jsonArrayElement', _jsonArrayElement),
    caseSensitive: false,
  );
  static final RegExp _jsonDoubleQuotedSensitivePattern = RegExp(
    r'("(?:$_sensitiveKeyCore)"\s*:\s*)(?:"(?:\\.|[^"\\])*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|\[REDACTED\])'
        .replaceAll(r'$_sensitiveKeyCore', _sensitiveKeyCore),
    caseSensitive: false,
  );
  static final RegExp _jsonSingleQuotedSensitivePattern = RegExp(
    r"""(?<![A-Za-z0-9_])('(?:$_sensitiveKeyCore)'\s*:\s*)(?:'(?:\\.|[^'\\])*'|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|\[REDACTED\])"""
        .replaceAll(r'$_sensitiveKeyCore', _sensitiveKeyCore),
    caseSensitive: false,
  );
  static final RegExp _sensitiveHeaderPattern = RegExp(
    r"""(?<![A-Za-z0-9_'"-])((?:authorization|proxy-authorization|cookie|set-cookie)[\t ]*:[\t ]*)(?![\[{"'\t ])([^,}\]\r\n]+)""",
    caseSensitive: false,
  );
  static final RegExp _sensitiveColonKeyValuePattern = RegExp(
    r"""(?<![A-Za-z0-9_'"-])((?:$_sensitiveKeyCore)[\t ]*:[\t ]*)(?:\[REDACTED\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\[(?!REDACTED\])[^\]\r\n]*\]|[^\s,;{}\[\])'"\r\n]+)"""
        .replaceAll(r'$_sensitiveKeyCore', _sensitiveKeyCore),
    caseSensitive: false,
  );
  static final RegExp _sensitiveKeyValuePattern = RegExp(
    r"""(?<![A-Za-z0-9_-])((?:$_sensitiveKeyCore)\s*=\s*)(?:\[REDACTED\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s&;#,'"\)\]}]+)"""
        .replaceAll(r'$_sensitiveKeyCore', _sensitiveKeyCore),
    caseSensitive: false,
  );
  static final RegExp _standaloneBearerPattern = RegExp(
    r'\b(Bearer)\s+(?:\[REDACTED\]|[A-Za-z0-9._~+/=-]+)',
    caseSensitive: false,
  );
  static final RegExp _mobilePhonePattern = RegExp(
    r'(?<![A-Za-z0-9_])(?:\+?86[-\s]?)?1[3-9]\d{9}(?![A-Za-z0-9_])',
  );
  static final RegExp _windowsUserPathWithSepPattern = RegExp(
    r"""([A-Za-z]:\\{1,2}Users\\{1,2})([^\s\\:/\r\n"',;(){}\[\]=]+(?: [^\s\\:/\r\n"',;(){}\[\]=]+){0,2})(\\{1,2})""",
    caseSensitive: false,
  );
  static final RegExp _windowsForwardUserPathWithSepPattern = RegExp(
    r"""([A-Za-z]:/Users/)([^\s\\:/\r\n"',;(){}\[\]=]+(?: [^\s\\:/\r\n"',;(){}\[\]=]+){0,2})(/)""",
    caseSensitive: false,
  );
  static final RegExp _windowsUserPathTrailingPattern = RegExp(
    r"""([A-Za-z]:(?:\\{1,2}|/)Users(?:\\{1,2}|/))([^\s\\:/\r\n"',;)}\]]+)""",
    caseSensitive: false,
  );
  static final RegExp _posixUserPathPattern = RegExp(
    r"""(?<![A-Za-z0-9._-])(/(?:Users|home)/)([^\s/\\'",;)}\]]+)""",
  );

  @visibleForTesting
  static int debugRedactCountForTesting = 0;

  /// 对日志与诊断文本执行幂等脱敏。
  ///
  /// 覆盖 URL 认证信息、敏感 HTTP 头、JSON/键值凭据字段、独立 11 位中国大陆手机号
  /// 及本机用户目录名，同时保留曲名、歌词、13 位毫秒时间戳与普通长 ID。
  static String redact(String text) {
    assert(() {
      debugRedactCountForTesting++;
      return true;
    }());
    if (text.isEmpty) return text;
    var result = text;
    result = result.replaceAllMapped(
      _urlUserInfoPattern,
      (m) => '${m.group(1)}$_redactedPlaceholder@',
    );
    result = result.replaceAllMapped(
      _jsonDoubleQuotedSensitiveArrayPattern,
      (m) => '${m.group(1)}["$_redactedPlaceholder"]',
    );
    result = result.replaceAllMapped(
      _jsonSingleQuotedSensitiveArrayPattern,
      (m) => "${m.group(1)}['$_redactedPlaceholder']",
    );
    result = result.replaceAllMapped(
      _jsonDoubleQuotedSensitivePattern,
      (m) => '${m.group(1)}"$_redactedPlaceholder"',
    );
    result = result.replaceAllMapped(
      _jsonSingleQuotedSensitivePattern,
      (m) => "${m.group(1)}'$_redactedPlaceholder'",
    );
    result = result.replaceAllMapped(
      _sensitiveHeaderPattern,
      (m) => '${m.group(1)}$_redactedPlaceholder',
    );
    result = result.replaceAllMapped(
      _sensitiveColonKeyValuePattern,
      (m) => '${m.group(1)}$_redactedPlaceholder',
    );
    result = result.replaceAllMapped(
      _sensitiveKeyValuePattern,
      (m) => '${m.group(1)}$_redactedPlaceholder',
    );
    result = result.replaceAllMapped(
      _standaloneBearerPattern,
      (m) => '${m.group(1)} $_redactedPlaceholder',
    );
    result = result.replaceAll(_mobilePhonePattern, _redactedPlaceholder);
    result = result.replaceAllMapped(
      _windowsUserPathWithSepPattern,
      (m) => '${m.group(1)}$_redactedPathSegment${m.group(3)}',
    );
    result = result.replaceAllMapped(
      _windowsForwardUserPathWithSepPattern,
      (m) => '${m.group(1)}$_redactedPathSegment${m.group(3)}',
    );
    result = result.replaceAllMapped(
      _windowsUserPathTrailingPattern,
      (m) => '${m.group(1)}$_redactedPathSegment',
    );
    result = result.replaceAllMapped(
      _posixUserPathPattern,
      (m) => '${m.group(1)}$_redactedPathSegment',
    );
    return result;
  }

  final List<LogEntry> _recentEntries = [];
  final List<String> _pendingWriteBuffer = [];
  final StreamController<LogEntry> _streamController =
      StreamController<LogEntry>.broadcast();

  Directory? _logDir;
  File? _currentFile;
  int _currentFileBytes = 0;
  Timer? _flushTimer;
  bool _initialized = false;
  bool _hooksInstalled = false;
  bool _initializingDir = false;
  Future<void>? _activeFlush;

  Stream<LogEntry> get logStream => _streamController.stream;

  List<LogEntry> get recentEntries => List.unmodifiable(_recentEntries);

  Directory? get logDirectory => _logDir;

  /// 初始化日志系统，配置存储目录并接管全局输出与错误监听。
  Future<void> init({Directory? logDirectoryOverride}) async {
    if (logDirectoryOverride != null) {
      _logDir = logDirectoryOverride;
      _currentFile = null;
      _currentFileBytes = 0;
    }
    if (_initialized && logDirectoryOverride == null) return;
    _initialized = true;
    // 在首个 await 前同步挂载日志钩子，避免并发启动期遗漏 AudioService/ThemeController 输出。
    _hookGlobalPrintsAndErrors();
    _initializingDir = true;

    try {
      if (logDirectoryOverride != null) {
        _logDir = logDirectoryOverride;
      } else {
        Directory baseDir;
        try {
          baseDir = await getApplicationSupportDirectory();
        } catch (_) {
          baseDir = await getApplicationDocumentsDirectory();
        }
        _logDir = Directory('${baseDir.path}${Platform.pathSeparator}logs');
      }

      if (!await _logDir!.exists()) {
        await _logDir!.create(recursive: true);
      }

      await _setupCurrentFile();
      // 过期日志清理放到首帧后异步执行，不阻塞冷启动。
      unawaited(_cleanOldLogFilesAsync());
    } catch (e) {
      // 容灾：文件系统初始化失败时降级为仅内存模式
      _logDir = null;
      _pendingWriteBuffer.clear();
    } finally {
      _initializingDir = false;
    }

    if (_logDir != null && _pendingWriteBuffer.isNotEmpty) {
      _scheduleFlush();
    }
    record('=== KA Music Log Session Started (v${AppConfig.appVersion}) ===');
  }

  @visibleForTesting
  void resetHooksForTesting() {
    _hooksInstalled = false;
  }

  void _hookGlobalPrintsAndErrors() {
    if (_hooksInstalled) return;
    _hooksInstalled = true;
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      final safeMessage = message == null ? null : redact(message);
      originalDebugPrint(safeMessage, wrapWidth: wrapWidth);
      if (safeMessage != null && safeMessage.isNotEmpty) {
        _handleCapturedMessage(safeMessage, alreadyRedacted: true);
      }
    };

    final originalFlutterError = FlutterError.onError;
    FlutterError.onError = (details) {
      originalFlutterError?.call(details);
      final stack = details.stack != null ? '\n${details.stack}' : '';
      record(
        '[FlutterError] ${details.exceptionAsString()}$stack',
        level: LogLevel.error,
      );
    };

    PlatformDispatcher.instance.onError = (error, stack) {
      record('[UncaughtError] $error\n$stack', level: LogLevel.error);
      return false;
    };
  }

  void _handleCapturedMessage(String raw, {bool alreadyRedacted = false}) {
    LogLevel level = LogLevel.info;
    final lower = raw.toLowerCase();
    if (lower.contains('failed') ||
        lower.contains('error') ||
        lower.contains('exception')) {
      level = LogLevel.error;
    } else if (lower.contains('warning') || lower.contains('timeout')) {
      level = LogLevel.warning;
    }
    _recordInternal(raw, level: level, alreadyRedacted: alreadyRedacted);
  }

  /// 记录一条日志。
  void record(String message, {LogLevel level = LogLevel.info, String? tag}) {
    _recordInternal(message, level: level, tag: tag, alreadyRedacted: false);
  }

  void _recordInternal(
    String message, {
    LogLevel level = LogLevel.info,
    String? tag,
    required bool alreadyRedacted,
  }) {
    final safeMessage = alreadyRedacted ? message : redact(message);
    final safeTag = tag != null ? redact(tag) : null;
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: level,
      message: safeMessage,
      tag: safeTag,
    );

    // 内存环形缓存
    _recentEntries.add(entry);
    if (_recentEntries.length > maxMemoryEntries) {
      _recentEntries.removeRange(0, _recentEntries.length - maxMemoryEntries);
    }

    if (!_streamController.isClosed) {
      _streamController.add(entry);
    }

    // 磁盘缓冲（目录初始化阶段先暂存，就绪后自动刷盘）
    if (_logDir != null || _initializingDir) {
      _pendingWriteBuffer.add(entry.format());
      if (_logDir != null) {
        _scheduleFlush();
      }
    }
  }

  void _scheduleFlush() {
    if (_flushTimer?.isActive == true) return;
    _flushTimer = Timer(const Duration(milliseconds: 1000), () {
      unawaited(flush());
    });
  }

  /// 立即将缓冲区中的日志写入磁盘文件。
  ///
  /// 并发调用会等待当前写入完成并继续刷出期间新增的缓冲，避免导出/统计提前读到旧磁盘内容。
  Future<void> flush() async {
    if (_logDir == null) return;
    while (true) {
      final inFlight = _activeFlush;
      if (inFlight != null) {
        await inFlight;
        if (_pendingWriteBuffer.isEmpty) return;
        continue;
      }
      if (_pendingWriteBuffer.isEmpty) return;
      final future = _performFlush();
      _activeFlush = future;
      try {
        await future;
      } finally {
        if (identical(_activeFlush, future)) {
          _activeFlush = null;
        }
      }
      if (_pendingWriteBuffer.isEmpty) return;
    }
  }

  Future<void> _performFlush() async {
    _flushTimer?.cancel();
    _flushTimer = null;

    final linesToWrite = List<String>.of(_pendingWriteBuffer);
    _pendingWriteBuffer.clear();
    if (linesToWrite.isEmpty) return;

    try {
      await _setupCurrentFile();
      if (_currentFile != null) {
        final payload = '${linesToWrite.join('\n')}\n';
        final encoded = utf8.encode(payload);
        await _currentFile!.writeAsBytes(
          encoded,
          mode: FileMode.append,
          flush: false,
        );
        _currentFileBytes += encoded.length;
      }
    } catch (_) {
      // 写入失败不抛出，保证应用运行稳定
    }
  }

  static final RegExp _logFilePattern = RegExp(
    r'^app_(\d{8})(?:_(\d+))?\.log$',
  );
  static final RegExp _pathSepRegExp = RegExp(r'[/\\]');

  /// 按时间正序比较日志文件名：
  /// 同一天内，先滚动归档的 `app_YYYYMMDD_<ts>.log` 排在当前活跃文件 `app_YYYYMMDD.log` 之前。
  @visibleForTesting
  static int compareLogFileNames(String aPath, String bPath) {
    final aName = aPath.split(_pathSepRegExp).last;
    final bName = bPath.split(_pathSepRegExp).last;
    final aMatch = _logFilePattern.firstMatch(aName);
    final bMatch = _logFilePattern.firstMatch(bName);
    if (aMatch == null || bMatch == null) {
      return aName.compareTo(bName);
    }
    final dateCompare = aMatch.group(1)!.compareTo(bMatch.group(1)!);
    if (dateCompare != 0) return dateCompare;

    final aRoll = aMatch.group(2);
    final bRoll = bMatch.group(2);
    if (aRoll == null && bRoll == null) return 0;
    if (aRoll == null) return 1;
    if (bRoll == null) return -1;

    final aNum = int.tryParse(aRoll);
    final bNum = int.tryParse(bRoll);
    if (aNum != null && bNum != null) {
      final numCompare = aNum.compareTo(bNum);
      if (numCompare != 0) return numCompare;
    }
    return aRoll.compareTo(bRoll);
  }

  Future<void> _setupCurrentFile() async {
    if (_logDir == null) return;
    final now = DateTime.now();
    final dateStr =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
    final targetName = 'app_$dateStr.log';

    if (_currentFile == null || !_currentFile!.path.endsWith(targetName)) {
      _currentFile = File(
        '${_logDir!.path}${Platform.pathSeparator}$targetName',
      );
      if (!await _currentFile!.exists()) {
        await _currentFile!.create(recursive: true);
        final headerBytes = utf8.encode('${_buildSystemInfoHeader()}\n');
        await _currentFile!.writeAsBytes(headerBytes);
        _currentFileBytes = headerBytes.length;
      } else {
        _currentFileBytes = await _currentFile!.length();
      }
    }

    // 内存跟踪写入字节数，超过 5MB 时滚动，避免每秒 flush 同步 stat/lengthSync。
    if (_currentFileBytes > maxSingleFileSize) {
      try {
        if (await _currentFile!.exists()) {
          final rollPath =
              '${_logDir!.path}${Platform.pathSeparator}app_${dateStr}_${DateTime.now().millisecondsSinceEpoch}.log';
          await _currentFile!.rename(rollPath);
        }
        _currentFile = File(
          '${_logDir!.path}${Platform.pathSeparator}$targetName',
        );
        await _currentFile!.create(recursive: true);
        _currentFileBytes = 0;
      } catch (_) {}
    }
  }

  Future<void> _cleanOldLogFilesAsync() async {
    final dir = _logDir;
    if (dir == null) return;
    try {
      if (!await dir.exists()) return;
      final threshold = DateTime.now().subtract(
        const Duration(days: maxFileDays),
      );
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final stat = await entity.stat();
        if (stat.modified.isBefore(threshold)) {
          await entity.delete();
        }
      }
    } catch (_) {}
  }

  String _buildSystemInfoHeader({bool isFull = true}) {
    final buffer = StringBuffer();
    buffer.writeln('==================================================');
    buffer.writeln('KA Music Diagnostics Log${isFull ? ' (Full Logs)' : ''}');
    buffer.writeln('App Version : ${AppConfig.appVersion}');
    buffer.writeln('Base URL    : ${redact(AppConfig.effectiveBaseUrl)}');
    buffer.writeln(
      'OS Platform : ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    );
    buffer.writeln('Redacted: true');
    buffer.writeln('Created At  : ${DateTime.now().toIso8601String()}');
    buffer.writeln('==================================================');
    return redact(buffer.toString());
  }

  /// 获取本地日志统计信息（文件数量、总占用大小等）。
  Future<LogStats> getLogStats() async {
    await flush();
    int fileCount = 0;
    int totalBytes = 0;
    DateTime? earliest;
    DateTime? latest;

    final logDir = _logDir;
    if (logDir != null && await logDir.exists()) {
      try {
        final files = <File>[];
        await for (final entity in logDir.list()) {
          if (entity is File && entity.path.endsWith('.log')) {
            files.add(entity);
          }
        }
        fileCount = files.length;
        for (final file in files) {
          try {
            final stat = await file.stat();
            if (stat.type == FileSystemEntityType.notFound) continue;
            totalBytes += stat.size;
            if (earliest == null || stat.modified.isBefore(earliest)) {
              earliest = stat.modified;
            }
            if (latest == null || stat.modified.isAfter(latest)) {
              latest = stat.modified;
            }
          } catch (_) {}
        }
      } catch (_) {}
    }

    return LogStats(
      fileCount: fileCount,
      totalBytes: totalBytes,
      entryCount: _recentEntries.length,
      earliestDate: earliest,
      latestDate: latest,
    );
  }

  static Future<String> _redactLinesInIsolate(List<String> lines) {
    if (lines.isEmpty) return Future<String>.value('');
    return Isolate.run(() {
      final out = StringBuffer();
      for (final line in lines) {
        out.writeln(LogService.redact(line));
      }
      return out.toString();
    });
  }

  /// 生成适合排查问题的完整日志字符串。
  ///
  /// 当 [maxLines] 为 null 时导出全量日志（包含本地存储的所有历史日志文件全部内容，不设截断）；
  /// 当指定 [maxLines] 时，截取最近的 [maxLines] 行。
  Future<String> exportLogsText({int? maxLines}) async {
    await flush();
    final buffer = StringBuffer();
    buffer.writeln(_buildSystemInfoHeader(isFull: maxLines == null));
    buffer.writeln();

    final logDir = _logDir;
    if (logDir != null && await logDir.exists()) {
      try {
        final files = <File>[];
        await for (final entity in logDir.list()) {
          if (entity is File && entity.path.endsWith('.log')) {
            files.add(entity);
          }
        }
        files.sort((a, b) => compareLogFileNames(a.path, b.path));

        if (maxLines != null) {
          // 仅需末尾 maxLines 行时从最新文件倒序读取，凑满即停，避免载入全部历史日志。
          final chunks = <List<String>>[];
          var totalLines = 0;
          var truncated = false;
          var lastReadIndex = files.length;
          for (var i = files.length - 1; i >= 0; i--) {
            lastReadIndex = i;
            try {
              final lines = await files[i].readAsLines();
              if (lines.isEmpty) continue;
              chunks.add(lines);
              totalLines += lines.length;
              if (totalLines >= maxLines) {
                if (totalLines > maxLines) truncated = true;
                break;
              }
            } catch (_) {}
          }
          if (!truncated && totalLines == maxLines) {
            // 仅扫描尚未读取的更早文件（< lastReadIndex），避免在存在空文件时重复误判。
            for (var i = lastReadIndex - 1; i >= 0; i--) {
              try {
                if (await files[i].length() > 0) {
                  truncated = true;
                  break;
                }
              } catch (_) {}
            }
          }
          final collectedLines = <String>[];
          for (var i = chunks.length - 1; i >= 0; i--) {
            collectedLines.addAll(chunks[i]);
          }
          if (truncated && collectedLines.length > maxLines) {
            buffer.writeln(
              '... [Earlier logs truncated for export length: showing last $maxLines lines] ...',
            );
            final linesToExport = collectedLines.sublist(
              collectedLines.length - maxLines,
            );
            buffer.write(await _redactLinesInIsolate(linesToExport));
          } else {
            if (truncated) {
              buffer.writeln(
                '... [Earlier logs truncated for export length: showing last $maxLines lines] ...',
              );
            }
            buffer.write(await _redactLinesInIsolate(collectedLines));
          }
          return buffer.toString();
        }

        final collectedLines = <String>[];
        for (final file in files) {
          try {
            final lines = await file.readAsLines();
            collectedLines.addAll(lines);
          } catch (_) {}
        }

        buffer.write(await _redactLinesInIsolate(collectedLines));
        return buffer.toString();
      } catch (_) {}
    }

    // 若本地文件读取失败，回退到内存缓存
    final fallbackLines = _recentEntries
        .map((entry) => entry.format())
        .toList(growable: false);
    buffer.write(await _redactLinesInIsolate(fallbackLines));
    return buffer.toString();
  }

  /// 复制日志文本到系统剪贴板。
  ///
  /// [maxLines] 为 null 时复制全量日志。
  Future<bool> copyLogsToClipboard({int? maxLines = 2000}) async {
    try {
      final text = await exportLogsText(maxLines: maxLines);
      await Clipboard.setData(ClipboardData(text: text));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 生成标准日志导出文件名（UTF-8 `.txt`）。
  String buildExportFileName({bool fullLogs = true, bool isFiltered = false}) {
    final now = DateTime.now();
    final prefix = isFiltered
        ? 'ka_music_filtered_log'
        : (fullLogs ? 'ka_music_full_log' : 'ka_music_log');
    return '${prefix}_${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}.txt';
  }

  /// 导出日志到用户可见的文件中，返回导出的文件完整路径。
  ///
  /// [fullLogs] 为 true 时导出全量日志（包含全部历史持久化文件，不设行数截断上限）；
  /// [customContent] 允许直接导出自定义日志文本（例如当前搜索/过滤视图的结果）。
  /// Android 平台优先导出到系统公共 Download 目录（Download/KA Music/logs），
  /// 桌面端与其它平台优先导出到系统下载文件夹或应用文档目录。
  Future<String?> exportLogsToFile({
    String? customDestinationDir,
    bool fullLogs = true,
    String? customContent,
  }) async {
    final text = customContent != null
        ? await Isolate.run(() => LogService.redact(customContent))
        : await exportLogsText(maxLines: fullLogs ? null : 2000);
    final fileName = buildExportFileName(
      fullLogs: fullLogs,
      isFiltered: customContent != null,
    );

    Directory targetDir;
    if (customDestinationDir != null &&
        customDestinationDir.trim().isNotEmpty) {
      targetDir = Directory(customDestinationDir.trim());
    } else {
      targetDir = await _resolvePublicExportDirectory();
    }

    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final exportFile = File(
      '${targetDir.path}${Platform.pathSeparator}$fileName',
    );
    await exportFile.writeAsString(text, flush: true);
    return exportFile.path;
  }

  Future<Directory> _resolvePublicExportDirectory() async {
    if (Platform.isAndroid) {
      try {
        final publicDownload = Directory(
          '/storage/emulated/0/Download/KA Music/logs',
        );
        if (!await publicDownload.exists()) {
          await publicDownload.create(recursive: true);
        }
        // 分区存储下目录可能已存在但实际不可写，落盘前先做探针校验。
        final probe = File(
          '${publicDownload.path}${Platform.pathSeparator}.ka_write_probe_${DateTime.now().microsecondsSinceEpoch}',
        );
        await probe.writeAsString('', flush: true);
        await probe.delete();
        return publicDownload;
      } catch (_) {}
    }

    try {
      final downloadsDir = await getDownloadsDirectory();
      if (downloadsDir != null && await downloadsDir.exists()) {
        final subDir = Directory(
          '${downloadsDir.path}${Platform.pathSeparator}KA Music Logs',
        );
        if (!await subDir.exists()) {
          await subDir.create(recursive: true);
        }
        return subDir;
      }
    } catch (_) {}

    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final subDir = Directory(
        '${docsDir.path}${Platform.pathSeparator}KA Music Logs',
      );
      if (!await subDir.exists()) {
        await subDir.create(recursive: true);
      }
      return subDir;
    } catch (_) {
      return _logDir ?? Directory.systemTemp;
    }
  }

  /// 清空本地所有存储的日志和内存缓存。
  Future<void> clearLogs() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    _pendingWriteBuffer.clear();
    _recentEntries.clear();

    final inFlight = _activeFlush;
    if (inFlight != null) {
      await inFlight;
    }
    _pendingWriteBuffer.clear();

    final logDir = _logDir;
    if (logDir != null && await logDir.exists()) {
      try {
        await for (final entity in logDir.list()) {
          if (entity is! File) continue;
          try {
            await entity.delete();
          } on PathNotFoundException {
            // Already deleted concurrently.
          } catch (_) {}
        }
      } catch (_) {}
    }

    _currentFile = null;
    _currentFileBytes = 0;
    await _setupCurrentFile();
    record('=== Log cleared and new session started ===');
  }
}
