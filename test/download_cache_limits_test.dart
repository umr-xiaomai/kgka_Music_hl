import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BlockingCacheService extends DownloadService {
  _BlockingCacheService(this.root);

  final Directory root;
  final started = Completer<void>();
  final gate = Completer<void>();
  final cancelledKeys = <String>[];

  @override
  Future<Directory> playCacheDir() async => root;

  @override
  Future<Directory> downloadDir() async => root;

  @override
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) async {
    if (!started.isCompleted) started.complete();
    await gate.future;
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/cache.mp3');
    return file.path;
  }

  @override
  void cancelCache(String cacheKey) {
    cancelledKeys.add(cacheKey);
    if (!gate.isCompleted) gate.completeError(StateError('cancelled'));
  }
}

class _FlakyDeleteService extends DownloadService {
  _FlakyDeleteService(this.root, this.failPath);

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
    void Function(int bytes)? onDeleted,
  }) async {
    if (path == failPath) throw const FileSystemException('Permission denied');
    deleted.add(path);
    return super.deleteCacheFile(
      path,
      isProtected: isProtected,
      resolveCacheDirPath: resolveCacheDirPath,
      onDeleted: onDeleted,
    );
  }
}

class _Api extends MusicApi {
  _Api() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: 'https://example.test/${song.id}', hash: song.hash);
}

const _song = Song(
  id: 'lossless',
  hash: 'lossless',
  title: '无损曲',
  artist: '歌手',
);
const _quality = AudioQuality.lossless;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('容量上限设为零时取消正在进行的无损缓存任务', () async {
    final root = await Directory.systemTemp.createTemp('ka_limit_cancel_');
    addTearDown(() => root.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});
    final service = _BlockingCacheService(root);
    addTearDown(service.dispose);
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    final caching = controller.cacheForPlayback(_song, _quality, 'cache-url');
    await service.started.future;
    await controller.setPlayLosslessCacheLimit(0);
    await caching;

    expect(service.cancelledKeys, contains('lossless_flac'));
    expect(controller.playCacheEntries, isEmpty);
  });

  test('容量上限淘汰最旧缓存，保留未超限的新缓存', () async {
    final root = await Directory.systemTemp.createTemp('ka_limit_lru_');
    addTearDown(() => root.delete(recursive: true));
    final old = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/old.mp3');
    final fresh = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/fresh.mp3');
    const oldSong = Song(id: 'old', hash: 'old', title: '旧', artist: '歌手');
    const freshSong = Song(
      id: 'fresh',
      hash: 'fresh',
      title: '新',
      artist: '歌手',
    );
    final service = _FlakyDeleteService(root, 'never');
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_play_cache_index': jsonEncode([
        _row(service, oldSong, old.path, DateTime(2026, 1, 1)),
        _row(service, freshSong, fresh.path, DateTime(2026, 1, 2)),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlayLosslessCacheLimit(await fresh.length() + 1);

    expect(await old.exists(), isFalse);
    expect(await fresh.exists(), isTrue);
    expect(controller.playCacheEntries.single.song.hash, freshSong.hash);
  });

  test('LRU 单个文件删除异常不会阻断后续过期缓存清理', () async {
    final root = await Directory.systemTemp.createTemp('ka_limit_errors_');
    addTearDown(() => root.delete(recursive: true));
    final bad = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/bad.mp3');
    final good = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/good.mp3');
    final service = _FlakyDeleteService(root, bad.path);
    addTearDown(service.dispose);

    await service.prunePlayCache([
      (
        cacheKey: 'bad_standard',
        filePath: bad.path,
        cachedAt: DateTime(2026, 1, 1),
      ),
      (
        cacheKey: 'good_standard',
        filePath: good.path,
        cachedAt: DateTime(2026, 1, 2),
      ),
    ], maxBytes: (await good.length()) + 1);

    expect(service.deleted, [good.path]);
    expect(await bad.exists(), isTrue);
    expect(await good.exists(), isFalse);
  });
}

Map<String, dynamic> _row(
  DownloadService service,
  Song song,
  String path,
  DateTime cachedAt,
) => {
  'cacheKey': service.cacheKeyFor(song, _quality),
  'song': song.toCache(),
  'quality': _quality.apiValue,
  'filePath': path,
  'size': File(path).lengthSync(),
  'cachedAt': cachedAt.toIso8601String(),
};
