import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CancelTrackingDownloadService extends DownloadService {
  _CancelTrackingDownloadService(this._dir);
  final Directory _dir;
  final cancelledKeys = <String>[];
  final cacheStarted = Completer<void>();
  final cacheBlocker = Completer<String>();

  @override
  Future<String?> getCustomDownloadDir() async => _dir.path;

  @override
  Future<Directory> playCacheDir() async => _dir;

  @override
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) {
    if (!cacheStarted.isCompleted) cacheStarted.complete();
    return cacheBlocker.future;
  }

  @override
  void cancelCache(String cacheKey) {
    cancelledKeys.add(cacheKey);
    if (!cacheBlocker.isCompleted) {
      cacheBlocker.completeError(Exception('cancelled'));
    }
  }
}

class _FlakyCacheDeleteService extends DownloadService {
  _FlakyCacheDeleteService(this.root, this.failPath);

  final Directory root;
  final String failPath;
  final deleted = <String>[];

  @override
  Future<Directory> playCacheDir() async => root;

  @override
  Future<bool> deleteCacheFile(
    String path, {
    FutureOr<bool> Function(String path)? isProtected,
    Future<String> Function()? resolveCacheDirPath,
  }) async {
    if (path == failPath) {
      throw const FileSystemException('Permission denied');
    }
    deleted.add(path);
    return super.deleteCacheFile(
      path,
      isProtected: isProtected,
      resolveCacheDirPath: resolveCacheDirPath,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test('setPlayLosslessCacheLimit(0) 取消正在进行的无损播放缓存任务', () async {
    final dir = await Directory.systemTemp.createTemp('ka_lossless_');
    addTearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    final service = _CancelTrackingDownloadService(dir);
    addTearDown(service.dispose);
    final client = ApiClient();
    addTearDown(client.close);
    final controller = DownloadController(service, MusicApi(client));
    addTearDown(controller.dispose);
    await controller.initialize();

    const song = Song(id: 'l1', title: '无损曲', artist: '歌手', hash: 'FLAC1');
    final caching = controller.cacheForPlayback(
      song,
      AudioQuality.lossless,
      'https://example.com/flac',
    );
    await service.cacheStarted.future;

    await controller.setPlayLosslessCacheLimit(0);
    await caching;

    expect(service.cancelledKeys, contains('flac1_flac'));
  });

  test('prunePlayCache 隔离单文件删除异常并继续清理其余过期缓存', () async {
    final tempDir = Directory.systemTemp.createTempSync('ka_lru_isolate_');
    final badFile = File('${tempDir.path}/a_bad.mp3')
      ..writeAsBytesSync(List<int>.filled(600, 1));
    final goodFile = File('${tempDir.path}/b_good.mp3')
      ..writeAsBytesSync(List<int>.filled(600, 2));
    final service = _FlakyCacheDeleteService(tempDir, badFile.path);
    try {
      await service.prunePlayCache([
        (
          cacheKey: 'a_high',
          filePath: badFile.path,
          cachedAt: DateTime(2026, 1, 1),
        ),
        (
          cacheKey: 'b_high',
          filePath: goodFile.path,
          cachedAt: DateTime(2026, 1, 2),
        ),
      ], maxBytes: 700);
      // 即使最旧的 badFile 抛异常，仍应继续删掉 goodFile 让总量降到阈值内。
      expect(service.deleted, [goodFile.path]);
      expect(goodFile.existsSync(), isFalse);
      expect(badFile.existsSync(), isTrue);
    } finally {
      service.dispose();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    }
  });
}
