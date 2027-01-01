import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/services/log_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  test(
    'LogEntry formats correctly with timestamp, level, tag, and message',
    () {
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
    },
  );

  test('LogService records entries into memory and notifies stream', () async {
    final entriesFromStream = <LogEntry>[];
    final sub = LogService.instance.logStream.listen(entriesFromStream.add);

    LogService.instance.record(
      'Hello log test',
      level: LogLevel.info,
      tag: 'Test',
    );
    LogService.instance.record('An error occurred', level: LogLevel.error);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(
      LogService.instance.recentEntries.any(
        (e) => e.message == 'Hello log test',
      ),
      isTrue,
    );
    expect(
      LogService.instance.recentEntries.any(
        (e) => e.message == 'An error occurred',
      ),
      isTrue,
    );
    expect(entriesFromStream.any((e) => e.message == 'Hello log test'), isTrue);
  });

  test('LogService returns valid LogStats', () async {
    LogService.instance.record('Stats testing entry');
    await LogService.instance.flush();
    final stats = await LogService.instance.getLogStats();

    expect(stats.fileCount, greaterThanOrEqualTo(1));
    expect(stats.formattedSize, isNotEmpty);
    expect(stats.entryCount, greaterThanOrEqualTo(1));
  });

  const song = '《晴天》故事的小黄花 1713800123456 id=991380012345678';
  const sensitiveLog = '''
GET https://example.test/song?ToKeN=rawQuery%2Bkey==&quality=high
Authorization: Bearer rawBearer
authorization: Basic rawBasic==
Cookie: sid=rawSession; other=rawCookie
Set-Cookie: auth=rawSetCookie; Path=/; HttpOnly
X-Kg-Session-Id: rawSessionId
t1: rawT1
{"cookie":"rawJsonCookie","userId":987654321,"password":"rawPass\\"word,rawTail"}
{"token":"rawToken","phone":"rawPhone","mobile":543210,"uid":6554321,"dfid":"rawDevice","authorization":"Bearer rawAuth","secret":"rawSecret"}
联系 13800125678 /Users/alice/Music/ /home/tester/Music/
C:\\Users\\Test User\\Music\\
$song''';

  void expectSafeLog(String text) {
    expect(text, contains(song));
    expect(text, contains('&quality=high'));
    expect(text, contains('[REDACTED]'));
    expect(text, contains('/Users/<redacted>/Music/'));
    expect(text, contains('/home/<redacted>/Music/'));
    expect(text, contains(r'C:\Users\<redacted>\Music\'));
    expect(text, isNot(contains('13800125678')));
    expect(text, isNot(contains('987654321')));
    expect(text, isNot(contains('543210')));
    expect(text, isNot(contains('6554321')));
    expect(text, isNot(contains('raw')));
  }

  test('LogService.redact 具备幂等性且不误伤常规 API 路径', () {
    final once = LogService.redact(sensitiveLog);
    final twice = LogService.redact(once);
    expectSafeLog(once);
    expect(twice, equals(once));
    expect(LogService.redact(''), isEmpty);
    expect(
      LogService.redact(
        'GET https://music.api.hoilai.cn/home/recommend?id=991380012345678',
      ),
      equals(
        'GET https://music.api.hoilai.cn/home/recommend?id=991380012345678',
      ),
    );
    expect(
      LogService.redact('[2026-10-26 12:00:00.000] [INFO ] [token=rawTag]'),
      equals('[2026-10-26 12:00:00.000] [INFO ] [token=[REDACTED]]'),
    );
    expect(
      LogService.redact('[2026-10-26 12:00:00.000] [INFO ] [token=[REDACTED]]'),
      equals('[2026-10-26 12:00:00.000] [INFO ] [token=[REDACTED]]'),
    );
  });

  test('LogService 在进入内存、实时流和磁盘前脱敏消息与标签', () async {
    final logs = LogService.instance;
    final streamed = logs.logStream.first;
    logs.record(sensitiveLog, tag: 'token=rawTag');
    await logs.flush();

    final disk = tempDir.listSync().whereType<File>().single;
    expectSafeLog(await disk.readAsString());
    expectSafeLog(logs.recentEntries.last.format());
    expectSafeLog((await streamed).format());
  });

  test('LogService 导出文件不泄露凭据，保留曲名、歌词、毫秒时间戳和长 ID', () async {
    final logs = LogService.instance;
    logs.record(sensitiveLog);
    final path = await logs.exportLogsToFile(
      customDestinationDir: tempDir.path,
    );
    expectSafeLog(await File(path!).readAsString());
  });

  test('LogService 全量和截尾导出均脱敏升级前落盘的明文日志', () async {
    final logs = LogService.instance;
    await logs.flush();
    final active = tempDir.listSync().whereType<File>().single;
    final rolled = File(active.path.replaceFirst('.log', '_1.log'));
    await rolled.writeAsString('older\nlegacy?token=rawLegacy&song=晴天\n');

    final path = await logs.exportLogsToFile(
      customDestinationDir: tempDir.path,
    );
    final full = await File(path!).readAsString();
    final tail = await logs.exportLogsText(
      maxLines: (await active.readAsLines()).length + 1,
    );
    for (final text in [full, tail]) {
      expect(text, isNot(contains('rawLegacy')));
      expect(text, contains('legacy?token=[REDACTED]&song=晴天'));
    }
    expect(tail, contains('Earlier logs truncated'));
    expect(await rolled.readAsString(), contains('rawLegacy'));
  });

  test('LogService 自定义筛选文本导出也会脱敏', () async {
    final path = await LogService.instance.exportLogsToFile(
      customDestinationDir: tempDir.path,
      customContent: 'filtered TOKEN=rawFiltered',
    );
    expect(await File(path!).readAsString(), 'filtered TOKEN=[REDACTED]');
  });

  test('LogService 写盘和导出的诊断头包含版本、平台、脱敏声明和安全的有效地址', () async {
    SharedPreferences.setMockInitialValues({});
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl(
      'https://example.test/api?token=rawBase&region=cn',
    );
    expect(
      LogService.redact(
        'https://rawUser:rawPassword@example.test/api?token=rawBase&region=cn',
      ),
      equals('https://[REDACTED]@example.test/api?token=[REDACTED]&region=cn'),
    );
    final logs = LogService.instance;
    await logs.clearLogs();
    final exported = await logs.exportLogsText(maxLines: 1);
    final disk = tempDir.listSync().whereType<File>().single;
    for (final text in [exported, await disk.readAsString()]) {
      expect(text, isNot(contains('raw')));
      expect(text, contains('App Version : ${AppConfig.appVersion}'));
      expect(text, contains('OS Platform : ${Platform.operatingSystem}'));
      expect(text, contains('Redacted: true'));
      expect(text, contains('example.test/api?token=[REDACTED]&region=cn'));
    }
  });

  test('LogService exports full log to file in specified directory', () async {
    final exportDir = await Directory.systemTemp.createTemp(
      'ka_log_export_test_',
    );
    try {
      LogService.instance.record(
        'File export log entry',
        level: LogLevel.warning,
      );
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
    final exportDir = await Directory.systemTemp.createTemp(
      'ka_log_export_filter_',
    );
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
      expect(
        content,
        equals('[2026-10-26 12:00:00.000] [ERROR] Only filtered error'),
      );
    } finally {
      if (exportDir.existsSync()) {
        exportDir.deleteSync(recursive: true);
      }
    }
  });

  test('LogService clearLogs empties memory and files', () async {
    final logs = LogService.instance;
    const old = 'To be cleared';
    const reset = 'Log cleared and new session started';
    logs.record(old);
    await logs.flush();
    expect(logs.recentEntries.last.message, old);
    final active = tempDir.listSync().whereType<File>().single;
    expect(await active.readAsString(), contains(old));
    final rolled = await active.copy(
      active.path.replaceFirst('.log', '_1.log'),
    );
    expect(await rolled.exists(), isTrue);

    await logs.clearLogs();
    await logs.flush();
    expect(logs.recentEntries.single.message, contains(reset));
    expect(await rolled.exists(), isFalse);
    final current = tempDir.listSync().whereType<File>().single;
    final content = await current.readAsString();
    expect(content, isNot(contains(old)));
    expect(content, contains(reset));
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

  test('LogService.redact 脱敏 Dart Map.toString、JSON 数组和带前缀敏感键且幂等', () {
    const mapText =
        '{token: rawTok, password: rawPwd, session_id: rawSess, uid: 12345, '
        'user_id: 67890, dfid: rawDfid, phone: 13800138000, '
        'user_password: rawUserPwd, kg_cookie: rawKgCookie, '
        'access_token: rawAccess, client_secret: rawSecret, '
        'x_api_key: rawApiKey, status: 200, song: 晴天}';
    final redactedMap = LogService.redact(mapText);
    expect(
      redactedMap,
      equals(
        '{token: [REDACTED], password: [REDACTED], session_id: [REDACTED], '
        'uid: [REDACTED], user_id: [REDACTED], dfid: [REDACTED], '
        'phone: [REDACTED], user_password: [REDACTED], kg_cookie: [REDACTED], '
        'access_token: [REDACTED], client_secret: [REDACTED], '
        'x_api_key: [REDACTED], status: 200, song: 晴天}',
      ),
    );
    expect(LogService.redact(redactedMap), equals(redactedMap));

    expect(
      LogService.redact('token: rawBareToken ok=1'),
      equals('token: [REDACTED] ok=1'),
    );
    expect(
      LogService.redact('LoginSession(userId: 9988, token: rawSessionTok)'),
      equals('LoginSession(userId: [REDACTED], token: [REDACTED])'),
    );

    const jsonArrayText =
        '{"set-cookie": ["auth=rawSecret", "sid=rawSid; Path=/"], '
        '"kg_cookie": ["k=rawCookieVal"], "user_password": "rawJsonPwd", '
        '"status": 200}';
    final redactedJsonArray = LogService.redact(jsonArrayText);
    expect(
      redactedJsonArray,
      equals(
        '{"set-cookie": ["[REDACTED]"], "kg_cookie": ["[REDACTED]"], '
        '"user_password": "[REDACTED]", "status": 200}',
      ),
    );
    expect(LogService.redact(redactedJsonArray), equals(redactedJsonArray));

    const singleQuotedArray = "{'set-cookie': ['auth=rawSingle'], 'ok': true}";
    final redactedSingle = LogService.redact(singleQuotedArray);
    expect(
      redactedSingle,
      equals("{'set-cookie': ['[REDACTED]'], 'ok': true}"),
    );
    expect(LogService.redact(redactedSingle), equals(redactedSingle));

    const dartMapList = '{set-cookie: [auth=rawMapCookie, sid=raw2], ok: true}';
    final redactedMapList = LogService.redact(dartMapList);
    expect(redactedMapList, equals('{set-cookie: [REDACTED], ok: true}'));
    expect(LogService.redact(redactedMapList), equals(redactedMapList));
  });

  test('LogService.redact 对 t1 与 Windows 路径不跨字段或跨句过度吞噬', () {
    expect(
      LogService.redact('t1: 120ms, t2: 340ms'),
      equals('t1: [REDACTED], t2: 340ms'),
    );
    expect(
      LogService.redact('perf t1: 120ms t2: 340ms'),
      equals('perf t1: [REDACTED] t2: 340ms'),
    );
    expect(
      LogService.redact('{Authorization: Bearer rawTok, host: api.test}'),
      equals('{Authorization: [REDACTED], host: api.test}'),
    );
    expect(
      LogService.redact(r'C:\Users\Alice failed to open \tmp\a.txt'),
      equals(r'C:\Users\<redacted> failed to open \tmp\a.txt'),
    );
    expect(
      LogService.redact('Opened C:/Users/Alice then read /tmp/test'),
      equals('Opened C:/Users/<redacted> then read /tmp/test'),
    );
    expect(
      LogService.redact(r'C:\Users\Test User\Music\song.mp3'),
      equals(r'C:\Users\<redacted>\Music\song.mp3'),
    );
    expect(
      LogService.redact('C:/Users/Test User/Music/song.mp3'),
      equals('C:/Users/<redacted>/Music/song.mp3'),
    );
  });

  test('LogService debugPrint 钩子先脱敏再输出到底层回调', () async {
    final prevDebugPrint = debugPrint;
    final prevFlutterError = FlutterError.onError;
    final prevPlatformError = PlatformDispatcher.instance.onError;
    addTearDown(() {
      debugPrint = prevDebugPrint;
      FlutterError.onError = prevFlutterError;
      PlatformDispatcher.instance.onError = prevPlatformError;
    });

    final forwarded = <String?>[];
    LogService.instance.resetHooksForTesting();
    debugPrint = (String? message, {int? wrapWidth}) {
      forwarded.add(message);
    };

    await LogService.instance.init(logDirectoryOverride: tempDir);
    debugPrint(
      'GET https://rawUser:rawPass@api.test/u?token=rawTok '
      '{password: rawPwd} /Users/alice/Music/',
    );
    debugPrint(null);

    expect(forwarded, hasLength(2));
    final first = forwarded.first!;
    expect(first, isNot(contains('raw')));
    expect(first, isNot(contains('alice')));
    expect(first, contains('https://[REDACTED]@api.test/u?token=[REDACTED]'));
    expect(first, contains('{password: [REDACTED]}'));
    expect(first, contains('/Users/<redacted>/Music/'));
    expect(forwarded.last, isNull);

    final recorded = LogService.instance.recentEntries.last.message;
    expect(recorded, equals(first));
  });
}
