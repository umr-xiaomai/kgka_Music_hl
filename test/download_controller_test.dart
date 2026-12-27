import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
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

class _RootService extends DownloadService {
  _RootService(this.root);

  final Directory root;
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
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/cache-${song.hash}.mp3');
    return file.path;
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
    ).copy('${root.path}/${song.hash}.mp3');
    onProgress(1, 1);
    return file.path;
  }
}

class _GatedService extends _RootService {
  _GatedService(super.root);
  final finalizing = Completer<void>();
  Completer<void>? enteredGate;
  Completer<void>? gate;

  @override
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
  }) async {
    if (!finalizing.isCompleted) finalizing.complete();
    if (enteredGate != null && !enteredGate!.isCompleted) {
      enteredGate!.complete();
    }
    await gate?.future;
    return super.writeDownloadMetadata(
      filePath: filePath,
      sourcePath: sourcePath,
      song: song,
      lyricsText: lyricsText,
      saveLyricsFile: saveLyricsFile,
    );
  }
}

const _quality = AudioQuality.standard;
const _a = Song(id: 'a', hash: 'a', title: '第一首', artist: '歌手');
const _b = Song(id: 'b', hash: 'b', title: '第二首', artist: '歌手');

Future<File> _fixture(String path) =>
    File('test/fixtures/lyrics.mp3').copy(path);

Map<String, dynamic> _downloadRow(Song song, String path) => {
  'song': song.toCache(),
  'quality': _quality.apiValue,
  'filePath': path,
};

Map<String, dynamic> _cacheRow(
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('已下载文件优先于缓存，当前音质变化与 hash 大小写不影响命中', () async {
    final root = await Directory.systemTemp.createTemp(
      'ka_controller_priority_',
    );
    addTearDown(() => root.delete(recursive: true));
    final file = await _fixture('${root.path}/download.mp3');
    const indexed = Song(id: 'a', hash: 'ABC123', title: '已下载', artist: '歌手');
    const query = Song(id: 'a', hash: 'abc123', title: '已下载', artist: '歌手');
    final service = _RootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        {
          'song': indexed.toCache(),
          'quality': _quality.apiValue,
          'filePath': file.path,
        },
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(
      await controller.localPathFor(query, AudioQuality.standard),
      file.path,
    );
    expect(controller.isDownloaded(query), isTrue);
  });

  test('手动下载无损降级为 MP3 后，初始化和重扫均可播放且不报扫描异常', () async {
    final root = await Directory.systemTemp.createTemp('ka_fallback_');
    addTearDown(() => root.delete(recursive: true));
    final file = await _fixture('${root.path}/歌手 - 歌名 [无损].mp3');
    const song = Song(id: 'a', hash: 'a', title: '歌名', artist: '歌手');
    final service = _RootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        {
          'song': song.toCache(),
          'quality': AudioQuality.lossless.apiValue,
          'filePath': file.path,
          'playbackStamp': await service.downloadStamp(file.path),
        },
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);

    Future<void> expectPlayable() async {
      expect(controller.partialScan, isFalse);
      expect(controller.isDownloaded(song), isTrue);
      expect(controller.entryFor(song)?.quality, AudioQuality.lossless);
      expect(await controller.localPathFor(song, _quality), file.path);
    }

    await controller.initialize();
    await expectPlayable();
    await controller.rescanDownloads();
    await expectPlayable();
  });

  test('标签写入期间清空已完成下载不会取消进行中任务', () async {
    final root = await Directory.systemTemp.createTemp('ka_controller_clear_');
    addTearDown(() => root.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});
    final service = _GatedService(root);
    addTearDown(service.dispose);
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.download(_a, _quality);
    service.enteredGate = Completer<void>();
    service.gate = Completer<void>();
    final pending = controller.download(_b, _quality);
    await service.enteredGate!.future;

    expect(await controller.clearAllDownloads(), 0);
    expect(controller.entryFor(_b)?.status, DownloadStatus.downloading);
    service.gate!.complete();
    await pending;
    expect(controller.isDownloaded(_a), isFalse);
    expect(controller.isDownloaded(_b), isTrue);
  });

  test('清空老下载只删除托管音频，保留个人歌词与无关文件', () async {
    final root = await Directory.systemTemp.createTemp('ka_controller_delete_');
    addTearDown(() => root.delete(recursive: true));
    final audio = await _fixture('${root.path}/a.mp3');
    final lyric = await File('${root.path}/a.lrc').writeAsString('个人歌词');
    final note = await File('${root.path}/notes.txt').writeAsString('笔记');
    final service = _RootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([_downloadRow(_a, audio.path)]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(await controller.deleteDownload(_a), isTrue);
    expect(await audio.exists(), isFalse);
    expect(await lyric.exists(), isFalse);
    expect(await note.readAsString(), '笔记');
    expect(controller.isDownloaded(_a), isFalse);
  });

  test('300 个下载与 300 个缓存可恢复并完成重复点播查询', () async {
    final root = await Directory.systemTemp.createTemp('ka_controller_600_');
    addTearDown(() => root.delete(recursive: true));
    final downloads = <Map<String, dynamic>>[];
    final caches = <Map<String, dynamic>>[];
    final songs = <Song>[];
    final service = _RootService(root);
    addTearDown(service.dispose);
    for (var i = 0; i < 300; i++) {
      final downloadSong = Song(
        id: 'download-$i',
        hash: 'download-hash-$i',
        title: '下载$i',
        artist: '歌手',
      );
      final downloadFile = await _fixture('${root.path}/download-$i.mp3');
      downloads.add(_downloadRow(downloadSong, downloadFile.path));
      final cacheSong = Song(
        id: 'cache-$i',
        hash: 'cache-hash-$i',
        title: '缓存$i',
        artist: '歌手',
      );
      songs.add(cacheSong);
      final cacheFile = await _fixture('${root.path}/cache-$i.mp3');
      caches.add(
        _cacheRow(
          service,
          cacheSong,
          cacheFile.path,
          cachedAt: DateTime(2026, 12, 1).add(Duration(seconds: i)),
        ),
      );
    }
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode(downloads),
      'ka_music_play_cache_index': jsonEncode(caches),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    final watch = Stopwatch()..start();
    await controller.initialize();
    for (final song in songs.take(5)) {
      expect(await controller.localPathFor(song, _quality), isNotNull);
    }
    await controller.clearPlayCache();
    watch.stop();

    expect(controller.downloadEntries, hasLength(300));
    expect(controller.playCacheEntries, isEmpty);
    expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
  });

  test('缓存触发重复请求时只执行一次，清空后迟到文件不会重新登记', () async {
    final root = await Directory.systemTemp.createTemp('ka_controller_cache_');
    addTearDown(() => root.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});
    final service = _RootService(root);
    addTearDown(service.dispose);
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlayCacheLimit(-1);
    await controller.cacheForPlayback(_a, _quality, 'cache-url');
    await controller.cacheForPlayback(_a, _quality, 'cache-url');

    expect(service.downloadCalls, 0);
    expect(controller.playCacheEntries, hasLength(1));
    await controller.clearPlayCache();
    expect(controller.playCacheEntries, isEmpty);
  });

  test('下载文件的实际音频被同长度替换后不能继续播放或删除', () async {
    final root = await Directory.systemTemp.createTemp(
      'ka_controller_replace_',
    );
    addTearDown(() => root.delete(recursive: true));
    final file = await _fixture('${root.path}/a.mp3');
    final original = await file.readAsBytes();
    final service = _RootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([_downloadRow(_a, file.path)]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();
    final replacement = [...original]..last ^= 1;
    await file.writeAsBytes(replacement);

    expect(await controller.localPathFor(_a, _quality), isNull);
    await controller.deleteDownload(_a);
    expect(await file.readAsBytes(), replacement);
  });
}
