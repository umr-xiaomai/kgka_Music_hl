import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/log_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('ka_log_test_');
    await LogService.instance.init(logDirectoryOverride: tempDir);
  });

  tearDown(() async {
    try {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  test('LogEntry formats correctly with timestamp, level, tag, and message', () {
    final entry = LogEntry(
      timestamp: DateTime(2026, 10, 26, 12, 34, 56, 789),
      level: LogLevel.info,
      message: 'Test message',
      tag: 'Player',
    );

    final formatted = entry.format();
    expect(formatted, contains('[2026-10-26 12:34:56.789]'));
    expect(formatted, contains('[INFO ]'));
    expect(formatted, contains('[Player]'));
    expect(formatted, contains('Test message'));
  });

  test('LogService records entries into memory and notifies stream', () async {
    final entriesFromStream = <LogEntry>[];
    final sub = LogService.instance.logStream.listen(entriesFromStream.add);

    LogService.instance.record('Hello log test', level: LogLevel.info, tag: 'Test');
    LogService.instance.record('An error occurred', level: LogLevel.error);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(LogService.instance.recentEntries.any((e) => e.message == 'Hello log test'), isTrue);
    expect(LogService.instance.recentEntries.any((e) => e.message == 'An error occurred'), isTrue);
    expect(entriesFromStream.any((e) => e.message == 'Hello log test'), isTrue);
  });

  test('LogService exports log text with system info header and full content', () async {
    LogService.instance.record('Log before export', level: LogLevel.info);
    final text = await LogService.instance.exportLogsText();

    expect(text, contains('KA Music Diagnostics Log (Full Logs)'));
    expect(text, contains('Log before export'));
  });

  test('LogService returns valid LogStats', () async {
    LogService.instance.record('Stats testing entry');
    await LogService.instance.flush();
    final stats = await LogService.instance.getLogStats();

    expect(stats.fileCount, greaterThanOrEqualTo(1));
    expect(stats.formattedSize, isNotEmpty);
    expect(stats.entryCount, greaterThanOrEqualTo(1));
  });

  test('LogService exports full log to file in specified directory', () async {
    final exportDir = await Directory.systemTemp.createTemp('ka_log_export_test_');
    try {
      LogService.instance.record('File export log entry', level: LogLevel.warning);
      final filePath = await LogService.instance.exportLogsToFile(
        customDestinationDir: exportDir.path,
        fullLogs: true,
      );

      expect(filePath, isNotNull);
      expect(filePath, contains('ka_music_full_log'));
      final file = File(filePath!);
      expect(file.existsSync(), isTrue);

      final content = await file.readAsString();
      expect(content, contains('File export log entry'));
      expect(content, contains('KA Music Diagnostics Log (Full Logs)'));
    } finally {
      if (exportDir.existsSync()) {
        exportDir.deleteSync(recursive: true);
      }
    }
  });

  test('LogService exports custom filtered content to file', () async {
    final exportDir = await Directory.systemTemp.createTemp('ka_log_export_filter_');
    try {
      final filePath = await LogService.instance.exportLogsToFile(
        customDestinationDir: exportDir.path,
        customContent: '[2026-10-26 12:00:00.000] [ERROR] Only filtered error',
      );

      expect(filePath, isNotNull);
      expect(filePath, contains('ka_music_filtered_log'));
      final file = File(filePath!);
      expect(file.existsSync(), isTrue);

      final content = await file.readAsString();
      expect(content, equals('[2026-10-26 12:00:00.000] [ERROR] Only filtered error'));
    } finally {
      if (exportDir.existsSync()) {
        exportDir.deleteSync(recursive: true);
      }
    }
  });

  test('LogService clearLogs empties memory and files', () async {
    LogService.instance.record('To be cleared');
    expect(LogService.instance.recentEntries.isNotEmpty, isTrue);

    await LogService.instance.clearLogs();
    // After clear, only the reset session message exists in recentEntries
    expect(LogService.instance.recentEntries.length, equals(1));
    expect(LogService.instance.recentEntries.first.message, contains('Log cleared and new session started'));
  });

  test('LogService 滚动日志文件按时间正序导出且并发 flush 不提前漏刷', () async {
    expect(
      LogService.compareLogFileNames(
        '/logs/app_20260410_1000.log',
        '/logs/app_20260410.log',
      ),
      lessThan(0),
    );
    expect(
      LogService.compareLogFileNames(
        '/logs/app_20260410_1000.log',
        '/logs/app_20260410_2000.log',
      ),
      lessThan(0),
    );

    await LogService.instance.clearLogs();

    // 构造同日归档旧文件与当前活跃文件
    final now = DateTime.now();
    final dateStr =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
    await File(
      '${tempDir.path}/app_${dateStr}_1000.log',
    ).writeAsString('OLD_ROLLED_LINE\n');

    LogService.instance.record('FIRST_CONCURRENT');
    final f1 = LogService.instance.flush();
    LogService.instance.record('SECOND_CONCURRENT');
    final f2 = LogService.instance.flush();
    await Future.wait([f1, f2]);

    final exported = await LogService.instance.exportLogsText();
    final oldIdx = exported.indexOf('OLD_ROLLED_LINE');
    final firstIdx = exported.indexOf('FIRST_CONCURRENT');
    final secondIdx = exported.indexOf('SECOND_CONCURRENT');
    expect(oldIdx, greaterThan(-1));
    expect(firstIdx, greaterThan(oldIdx));
    expect(secondIdx, greaterThan(firstIdx));

    // maxLines 截取尾部应保留当前活跃文件最新行而非旧滚动文件
    final tail = await LogService.instance.exportLogsText(maxLines: 2);
    expect(tail, contains('SECOND_CONCURRENT'));
    expect(tail, isNot(contains('OLD_ROLLED_LINE')));
  });

  test('LogService.exportLogsText 遇到旧空日志文件不误报截断横幅', () async {
    await LogService.instance.flush();
    for (final entity in tempDir.listSync()) {
      if (entity is File) entity.deleteSync();
    }

    final oldEmpty = File('${tempDir.path}/app_20250101.log');
    final newer = File('${tempDir.path}/app_20250102.log');
    await oldEmpty.writeAsString('');
    await newer.writeAsString('line1\nline2\nline3\n');

    final exact = await LogService.instance.exportLogsText(maxLines: 3);
    expect(exact, contains('line1'));
    expect(exact, contains('line3'));
    expect(exact, isNot(contains('Earlier logs truncated')));

    await oldEmpty.writeAsString('older_line\n');
    final truncated = await LogService.instance.exportLogsText(maxLines: 3);
    expect(truncated, contains('Earlier logs truncated'));
    expect(truncated, isNot(contains('older_line')));
  });
}
