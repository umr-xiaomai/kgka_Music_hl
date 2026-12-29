import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/download_models.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_index.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Api extends MusicApi {
  _Api() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: 'https://example.test/${song.id}', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async => song;

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];
}

class _SharedService extends DownloadService {
  _SharedService(this.root);

  final Directory root;
  final cacheStarted = Completer<void>();
  final cacheGate = Completer<void>();
  var cacheCalls = 0;
  var downloadCalls = 0;

  @override
  Future<Directory> downloadDir() async => root;

  @override
  Future<Directory> playCacheDir() async => root;

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: const <Song>[], partial: false);

  @override
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) async {
    cacheCalls++;
    if (!cacheStarted.isCompleted) cacheStarted.complete();
    await cacheGate.future;
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/late-cache-$cacheCalls.mp3');
    return file.path;
  }

  @override
  void cancelCache(String cacheKey) {
    if (!cacheGate.isCompleted) {
      cacheGate.completeError(StateError('cancelled'));
    }
  }

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    downloadCalls++;
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/shared.mp3');
    onProgress(1, 1);
    return file.path;
  }
}

const _quality = AudioQuality.standard;
const _song = Song(id: 'song', hash: 'song-hash', title: '歌曲', artist: '歌手');

Map<String, dynamic> _row(
  DownloadService service,
  Song song,
  String path, {
  DateTime? cachedAt,
}) => {
  'cacheKey': service.cacheKeyFor(song, _quality),
  'song': song.toCache(),
  'quality': _quality.apiValue,
  'filePath': path,
  'size': File(path).lengthSync(),
  'cachedAt': (cachedAt ?? DateTime(2026, 12, 1)).toIso8601String(),
};

Future<File> _fixture(String path) =>
    File('test/fixtures/lyrics.mp3').copy(path);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('已下载文件优先于同曲播放缓存，切换音质也直接命中下载', () async {
    final root = await Directory.systemTemp.createTemp('ka_conflict_priority_');
    addTearDown(() => root.delete(recursive: true));
    final download = await _fixture('${root.path}/download.mp3');
    final cached = await _fixture('${root.path}/cache.mp3');
    final service = _SharedService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        {
          'song': _song.toCache(),
          'quality': _quality.apiValue,
          'filePath': download.path,
        },
      ]),
      'ka_music_play_cache_index': jsonEncode([
        _row(service, _song, cached.path),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(
      await controller.localPathFor(_song, AudioQuality.lossless),
      download.path,
    );
    expect(controller.playCacheEntries, hasLength(1));
    expect(await cached.exists(), isTrue);
  });

  test('下载发布占用缓存同一路径后，缓存记录被移除且清空缓存不误删下载', () async {
    final root = await Directory.systemTemp.createTemp('ka_conflict_claim_');
    addTearDown(() => root.delete(recursive: true));
    final shared = await _fixture('${root.path}/shared.mp3');
    final service = _SharedService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_play_cache_index': jsonEncode([
        _row(service, _song, shared.path),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.download(_song, _quality);

    expect(service.downloadCalls, 1);
    expect(controller.playCacheEntries, isEmpty);
    expect(controller.isDownloaded(_song), isTrue);
    expect(await controller.localPathFor(_song, _quality), shared.path);
    await controller.clearPlayCache();
    expect(await shared.exists(), isTrue);
    expect(controller.isDownloaded(_song), isTrue);
  });

  test('下载索引与缓存索引冷启动指向同一文件时只保留下载占用', () async {
    final root = await Directory.systemTemp.createTemp('ka_conflict_restore_');
    addTearDown(() => root.delete(recursive: true));
    final shared = await _fixture('${root.path}/same.mp3');
    final service = _SharedService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        {
          'song': _song.toCache(),
          'quality': _quality.apiValue,
          'filePath': shared.path,
        },
      ]),
      'ka_music_play_cache_index_v2': jsonEncode([
        _row(service, _song, shared.path),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.playCacheEntries, isEmpty);
    await controller.clearPlayCache();
    expect(await shared.exists(), isTrue);
    expect(controller.isDownloaded(_song), isTrue);
  });

  test('缓存任务清空后迟到的文件不会重新登记，也不会覆盖新下载', () async {
    final root = await Directory.systemTemp.createTemp('ka_conflict_late_');
    addTearDown(() => root.delete(recursive: true));
    final service = _SharedService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({});
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    final caching = controller.cacheForPlayback(_song, _quality, 'cache-url');
    await service.cacheStarted.future;
    await controller.clearPlayCache();
    await caching;

    expect(service.cacheCalls, 1);
    expect(controller.playCacheEntries, isEmpty);
    expect(root.listSync(), isEmpty);
  });

  test('下载占用保护按路径别名生效，LRU 不删除同一原件', () async {
    final root = await Directory.systemTemp.createTemp('ka_conflict_alias_');
    addTearDown(() => root.delete(recursive: true));
    final file = await _fixture('${root.path}/same.mp3');
    final service = _SharedService(root);
    addTearDown(service.dispose);
    final alias = '${root.path}/./same.mp3';
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        {
          'song': _song.toCache(),
          'quality': _quality.apiValue,
          'filePath': file.path,
        },
      ]),
      'ka_music_play_cache_index': jsonEncode([
        _row(service, _song, alias, cachedAt: DateTime(2026, 11, 1)),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlayCacheLimit(0);

    expect(await file.exists(), isTrue);
    expect(controller.playCacheEntries, isEmpty);
    expect(controller.isDownloaded(_song), isTrue);
  });

  test('DownloadIndex.complete 按归一化路径键移除匹配的 discovered 与 playCache', () {
    final index = DownloadIndex();
    final normalizedPath = '/tmp/ka_complete_test/song.mp3';
    final unnormalizedPath = '/tmp/ka_complete_test/./song.mp3';
    final otherPath = '/tmp/ka_complete_test/other.mp3';

    index.discovered[unnormalizedPath] = DownloadEntry(
      song: _song,
      quality: _quality,
      status: DownloadStatus.downloaded,
      filePath: unnormalizedPath,
      discovered: true,
    );
    index.discovered[otherPath] = DownloadEntry(
      song: const Song(id: 'other', hash: 'other', title: '其他', artist: '歌手'),
      quality: _quality,
      status: DownloadStatus.downloaded,
      filePath: otherPath,
      discovered: true,
    );
    index.playCache['cache_match'] = PlayCacheEntry(
      cacheKey: 'cache_match',
      song: _song,
      quality: _quality,
      filePath: unnormalizedPath,
      size: 123,
      cachedAt: DateTime(2026, 12, 1),
    );
    index.playCache['cache_keep'] = PlayCacheEntry(
      cacheKey: 'cache_keep',
      song: const Song(id: 'other', hash: 'other', title: '其他', artist: '歌手'),
      quality: _quality,
      filePath: otherPath,
      size: 456,
      cachedAt: DateTime(2026, 12, 1),
    );

    index.complete(
      DownloadIndex.keyFor(_song),
      'stamp-1',
      DownloadEntry(
        song: _song,
        quality: _quality,
        status: DownloadStatus.downloaded,
        filePath: normalizedPath,
      ),
    );

    expect(index.discovered.containsKey(unnormalizedPath), isFalse);
    expect(index.discovered.containsKey(otherPath), isTrue);
    expect(index.playCache.containsKey('cache_match'), isFalse);
    expect(index.playCache.containsKey('cache_keep'), isTrue);
  });
}
