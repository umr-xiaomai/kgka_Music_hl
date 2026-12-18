import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/download_ownership.dart';
import 'package:kgka_music_hl/services/file_sha256.dart';

void main() {
  late Directory root;
  late File file;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('ka_digest_');
    file = File('${root.path}${Platform.pathSeparator}测试音频.mp3');
  });
  tearDown(() => root.delete(recursive: true));

  test('空文件、多块和非整块的摘要与旧下载索引兼容', () async {
    for (final size in [0, 3, 65535, 65536, 65537, 262144, 524291]) {
      final bytes = Uint8List(size);
      for (var i = 0; i < size; i++) {
        bytes[i] = i % 251;
      }
      await file.writeAsBytes(bytes);
      final expected = sha256.convert(bytes).toString();
      expect(await fileSha256(file.path), expected, reason: 'size=$size');
      final old = DownloadOwnership.fromCache({'audioSha256': expected})!;
      expect(
        await old.matchesAudio(file.path, const Duration(seconds: 2)),
        isTrue,
      );
    }
  });

  test('并行处理时不混用文件摘要，读失败不能生成删除凭据', () async {
    final other = File('${root.path}${Platform.pathSeparator}second.mp3');
    final a = Uint8List(300001)..last = 1;
    final b = Uint8List(300001)..last = 2;
    await file.writeAsBytes(a);
    await other.writeAsBytes(b);
    expect(await Future.wait([fileSha256(file.path), fileSha256(other.path)]), [
      sha256.convert(a).toString(),
      sha256.convert(b).toString(),
    ]);
    await file.delete();
    await expectLater(
      fileSha256(file.path),
      throwsA(isA<FileSystemException>()),
    );
  });
}
