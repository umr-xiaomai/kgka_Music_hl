import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CacheService extends DownloadService {
  _CacheService(this.root);

  final Directory root;

  @override
  Future<Directory> playCacheDir() async => root;

  @override
  Future<Directory> downloadDir() async => root;

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: const <Song>[], partial: false);
}

class _OfflineApi extends MusicApi {
  _OfflineApi() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: 'https://example.test/${song.id}', hash: song.hash);
}

const _quality = AudioQuality.standard;

Map<String, dynamic> _cacheRow(
  DownloadService service,
  Song song,
  String path, {
  String? cacheKey,
  int? size,
  DateTime? cachedAt,
}) => {
  'cacheKey': cacheKey ?? service.cacheKeyFor(song, _quality),
  'song': song.toCache(),
  'quality': _quality.apiValue,
  'filePath': path,
  'size': size ?? (File(path).existsSync() ? File(path).lengthSync() : 0),
  'cachedAt': (cachedAt ?? DateTime(2026, 12, 1)).toIso8601String(),
};

Future<File> _copyFixture(String path) =>
    File('test/fixtures/lyrics.mp3').copy(path);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('升级后旧索引、旧 v2 与 pending 键直接恢复为普通可管理缓存', () async {
    final root = await Directory.systemTemp.createTemp('ka_cache_migration_');
    addTearDown(() => root.delete(recursive: true));
    final legacyFile = await _copyFixture('${root.path}/legacy.mp3');
    final v2File = await _copyFixture('${root.path}/v2.mp3');
    final pendingFile = await _copyFixture('${root.path}/pending.mp3');
    const legacySong = Song(
      id: 'legacy',
      hash: 'legacy',
      title: '旧缓存',
      artist: '歌手',
    );
    const v2Song = Song(id: 'v2', hash: 'v2', title: '旧 v2', artist: '歌手');
    const pendingSong = Song(
      id: 'pending',
      hash: 'pending',
      title: '旧 pending',
      artist: '歌手',
    );
    final service = _CacheService(root);
    addTearDown(service.dispose);
    final prefsRows = {
      'ka_music_play_cache_index': jsonEncode([
        _cacheRow(service, legacySong, legacyFile.path),
        _cacheRow(
          service,
          pendingSong,
          pendingFile.path,
          cacheKey: 'pending:${pendingFile.path}',
        ),
      ]),
      'ka_music_play_cache_index_v2': jsonEncode([
        _cacheRow(service, v2Song, v2File.path),
      ]),
    };
    SharedPreferences.setMockInitialValues(prefsRows);
    final controller = DownloadController(service, _OfflineApi());
    addTearDown(controller.dispose);

    await controller.initialize();

    expect(controller.playCacheEntries, hasLength(3));
    expect(
      await controller.localPathFor(legacySong, _quality),
      legacyFile.path,
    );
    expect(await controller.localPathFor(v2Song, _quality), v2File.path);
    expect(
      await controller.localPathFor(pendingSong, _quality),
      pendingFile.path,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString('ka_music_play_cache_index_v2')!),
      isEmpty,
    );
    expect(
      jsonDecode(prefs.getString('ka_music_play_cache_index')!),
      hasLength(3),
    );

    await controller.deletePlayCache(legacySong, _quality);
    expect(await legacyFile.exists(), isFalse);
    expect(controller.playCacheEntries, hasLength(2));

    await controller.clearPlayCache();
    expect(await v2File.exists(), isFalse);
    expect(await pendingFile.exists(), isFalse);
    expect(controller.playCacheEntries, isEmpty);
  });

  test('升级后的普通缓存仍参与 LRU 淘汰并保留最新条目', () async {
    final root = await Directory.systemTemp.createTemp('ka_cache_lru_');
    addTearDown(() => root.delete(recursive: true));
    final oldFile = await _copyFixture('${root.path}/old.mp3');
    final newFile = await _copyFixture('${root.path}/new.mp3');
    const oldSong = Song(id: 'old', hash: 'old', title: '旧', artist: '歌手');
    const newSong = Song(id: 'new', hash: 'new', title: '新', artist: '歌手');
    final service = _CacheService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_play_cache_index': jsonEncode([
        _cacheRow(
          service,
          oldSong,
          oldFile.path,
          cachedAt: DateTime(2026, 11, 1),
        ),
        _cacheRow(
          service,
          newSong,
          newFile.path,
          cachedAt: DateTime(2026, 11, 2),
        ),
      ]),
    });
    final controller = DownloadController(service, _OfflineApi());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlayCacheLimit(await newFile.length() + 1);

    expect(await oldFile.exists(), isFalse);
    expect(await newFile.exists(), isTrue);
    expect(controller.playCacheEntries.single.song.hash, newSong.hash);
  });

  test('缓存清理只删除托管根目录内已记录直属普通文件', () async {
    final root = await Directory.systemTemp.createTemp('ka_cache_boundary_');
    final outside = await Directory.systemTemp.createTemp('ka_cache_outside_');
    addTearDown(() => root.delete(recursive: true));
    addTearDown(() => outside.delete(recursive: true));
    final nested = await Directory('${root.path}/nested').create();
    final nestedFile = await _copyFixture('${nested.path}/nested.mp3');
    final outsideFile = await _copyFixture('${outside.path}/outside.mp3');
    final linkTarget = await _copyFixture('${outside.path}/target.mp3');
    final link = Link('${root.path}/link.mp3');
    await link.create(linkTarget.path);
    final personal = await File('${root.path}/notes.txt').writeAsString('个人文件');
    final managed = await _copyFixture('${root.path}/managed.mp3');
    final missing = '${root.path}/gone.mp3';
    final service = _CacheService(root);
    addTearDown(service.dispose);
    const managedSong = Song(
      id: 'managed',
      hash: 'managed',
      title: '托管',
      artist: '歌手',
    );
    const outsideSong = Song(
      id: 'outside',
      hash: 'outside',
      title: '外部',
      artist: '歌手',
    );
    const linkSong = Song(id: 'link', hash: 'link', title: '链接', artist: '歌手');
    const missingSong = Song(
      id: 'missing',
      hash: 'missing',
      title: '缺失',
      artist: '歌手',
    );
    SharedPreferences.setMockInitialValues({
      'ka_music_play_cache_index': jsonEncode([
        _cacheRow(service, managedSong, managed.path),
        _cacheRow(service, outsideSong, outsideFile.path),
        _cacheRow(service, linkSong, link.path),
        _cacheRow(service, missingSong, missing),
      ]),
    });
    final controller = DownloadController(service, _OfflineApi());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(await service.deleteCacheFile(root.path), isFalse);
    expect(await service.deleteCacheFile(outsideFile.path), isFalse);
    expect(await service.deleteCacheFile(nested.path), isFalse);
    expect(await service.deleteCacheFile(link.path), isFalse);
    await controller.clearPlayCache();

    expect(await managed.exists(), isFalse);
    expect(await outsideFile.exists(), isTrue);
    expect(await link.exists(), isTrue);
    expect(await linkTarget.exists(), isTrue);
    expect(await nested.exists(), isTrue);
    expect(await nestedFile.exists(), isTrue);
    expect(await personal.readAsString(), '个人文件');
    expect(await Directory(root.path).exists(), isTrue);
    expect(controller.playCacheEntries, isEmpty);
  });

  test('文件已不存在时清理只撤下记录，不报告释放字节', () async {
    final root = await Directory.systemTemp.createTemp('ka_cache_missing_');
    addTearDown(() => root.delete(recursive: true));
    final path = '${root.path}/missing.mp3';
    const song = Song(
      id: 'missing',
      hash: 'missing',
      title: '缺失',
      artist: '歌手',
    );
    final service = _CacheService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_play_cache_index': jsonEncode([
        _cacheRow(service, song, path, size: 123),
      ]),
    });
    final controller = DownloadController(service, _OfflineApi());
    addTearDown(controller.dispose);
    await controller.initialize();

    final usage = await controller.refreshPlayCacheUsage();
    expect(usage.totalBytes, 0);
    expect(usage.complete, isTrue);
    await controller.clearPlayCache();
    expect(controller.playCacheEntries, isEmpty);
  });
}
