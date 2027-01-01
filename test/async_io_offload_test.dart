import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/log_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('four core services contain zero synchronous dart:io (*Sync) calls', () {
    const files = <String>[
      'lib/services/download_service.dart',
      'lib/services/local_playback_path.dart',
      'lib/services/file_cache_store.dart',
      'lib/services/log_service.dart',
    ];
    final syncCallPattern = RegExp(r'\b\w+Sync\s*\(');
    for (final path in files) {
      final content = File(path).readAsStringSync();
      final matches = syncCallPattern
          .allMatches(content)
          .map((m) => m.group(0))
          .toList();
      expect(matches, isEmpty, reason: 'Found sync call(s) in $path: $matches');
    }
  });

  test('debugPrint hook performs one redaction pass instead of two', () async {
    final tempDir = await Directory.systemTemp.createTemp('ka_log_redact_');
    addTearDown(() async {
      await LogService.instance.flush();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final previousDebugPrint = debugPrint;
    final captured = <String?>[];
    debugPrint = (String? message, {int? wrapWidth}) {
      captured.add(message);
    };
    addTearDown(() {
      debugPrint = previousDebugPrint;
      LogService.instance.resetHooksForTesting();
    });

    LogService.instance.resetHooksForTesting();
    await LogService.instance.init(logDirectoryOverride: tempDir);

    LogService.debugRedactCountForTesting = 0;
    debugPrint(
      'GET https://example.test/play?token=secret123&phone=13800125678',
    );

    expect(LogService.debugRedactCountForTesting, 1);
    expect(captured.last, contains('[REDACTED]'));
    expect(captured.last, isNot(contains('secret123')));
    expect(captured.last, isNot(contains('13800125678')));
  });

  test(
    'exportLogsText and exportLogsToFile preserve redaction across Isolate.run',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('ka_log_isolate_');
      final exportDir = await Directory.systemTemp.createTemp('ka_log_out_');
      addTearDown(() async {
        await LogService.instance.flush();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
        if (await exportDir.exists()) await exportDir.delete(recursive: true);
      });

      await LogService.instance.init(logDirectoryOverride: tempDir);
      final rawFile = File('${tempDir.path}/app_20260101.log');
      final rawLines = List.generate(
        200,
        (i) =>
            'line $i /Users/alice$i/Music/song.mp3\nAuthorization: Bearer rawToken$i',
      );
      await rawFile.writeAsString('${rawLines.join('\n')}\n');

      final exported = await LogService.instance.exportLogsText();
      expect(exported, isNot(contains('rawToken')));
      expect(exported, isNot(contains('alice0')));
      expect(exported, contains('/Users/<redacted>/Music/song.mp3'));
      expect(exported, contains('Authorization: [REDACTED]'));

      final customPath = await LogService.instance.exportLogsToFile(
        customDestinationDir: exportDir.path,
        customContent: 'cookie=rawCookieValue /home/bob/audio.flac',
      );
      expect(customPath, isNotNull);
      final written = await File(customPath!).readAsString();
      expect(written, isNot(contains('rawCookieValue')));
      expect(written, isNot(contains('/home/bob/')));
      expect(written, contains('cookie=[REDACTED]'));
      expect(written, contains('/home/<redacted>/audio.flac'));
    },
  );
}
