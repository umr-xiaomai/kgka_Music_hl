import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDownloadService extends DownloadService {
  _FakeDownloadService(this.fileSizes);

  final Map<String, int> fileSizes;

  @override
  Future<String?> downloadStamp(String path) async =>
      fileSizes[path]?.toString();

  @override
  Future<int> fileSize(String path) async => fileSizes[path] ?? 0;
}

class _BlockingDownloadService extends DownloadService {
  @override
  Future<String?> downloadStamp(String path) => Completer<String?>().future;

  @override
  Future<int> fileSize(String path) => Completer<int>().future;
}

class _DownloadApi extends MusicApi {
  _DownloadApi() : super(ApiClient());
  bool metadataFails = false;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: 'https://example.com/audio', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async {
    if (metadataFails) throw const SocketException('offline metadata');
    return Song(
      id: song.id,
      title: song.title,
      artist: song.artist,
      hash: song.hash,
      albumName: '正确的中文专辑',
      albumId: 'album',
    );
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async {
    if (metadataFails) throw const SocketException('offline lyrics');
    return const [LyricLine(time: Duration(milliseconds: 1230), text: '中文歌词')];
  }
}

class _GatedApi extends _DownloadApi {
  final urls = Completer<void>();
  final metadata = Completer<void>();
  final fourResolving = Completer<void>();
  final threeTagging = Completer<void>();
  final taggingSongs = <Song>{};
  int resolving = 0;
  int tagging = 0;
  int peakResolving = 0;
  int peakTagging = 0;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    resolving++;
    if (resolving > peakResolving) peakResolving = resolving;
    if (resolving == 4 && !fourResolving.isCompleted) fourResolving.complete();
    await urls.future;
    resolving--;
    return super.songUrl(song, quality: quality, hashOnly: hashOnly);
  }

  @override
  Future<Song?> songDetail(Song song) async {
    taggingSongs.add(song);
    tagging++;
    if (tagging > peakTagging) peakTagging = tagging;
    if (tagging == 3 && !threeTagging.isCompleted) threeTagging.complete();
    await metadata.future;
    tagging--;
    return super.songDetail(song);
  }
}

class _CompletingDownloadService extends DownloadService {
  _CompletingDownloadService(this.directory);
  final Directory directory;
  Completer<void>? finalizeGate;
  final finalizing = Completer<void>();
  int transferCount = 0;
  int finalizeCount = 0;
  int stampReads = 0;

  @override
  Future<String?> downloadStamp(String path) {
    stampReads++;
    return super.downloadStamp(path);
  }

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    transferCount++;
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${directory.path}${Platform.pathSeparator}${song.hash}.mp3');
    onProgress(1, 1);
    return file.path;
  }

  @override
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
  }) async {
    finalizeCount++;
    if (!finalizing.isCompleted) finalizing.complete();
    await finalizeGate?.future;
    return super.writeDownloadMetadata(
      filePath: filePath,
      sourcePath: sourcePath,
      song: song,
      lyricsText: lyricsText,
      saveLyricsFile: saveLyricsFile,
    );
  }
}

class _CacheService extends DownloadService {
  _CacheService(this.directory);
  final Directory directory;
  @override
  Future<Directory> playCacheDir() async => directory;
}

class _PendingCache extends _CacheService {
  _PendingCache(super.directory);
  final started = Completer<void>();
  final finish = Completer<void>();
  int calls = 0;

  @override
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) async {
    calls++;
    if (!started.isCompleted) started.complete();
    await finish.future;
    final saved = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${directory.path}${Platform.pathSeparator}$calls.mp3');
    return saved.path;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('批量入队不等写标签，解析最多四路、标签最多三路，取消等待项不发布', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('ka_schedule_');
    addTearDown(() => dir.delete(recursive: true));
    final service = _CompletingDownloadService(dir);
    addTearDown(service.dispose);
    final api = _GatedApi();
    final controller = DownloadController(service, api);
    await controller.initialize();
    final songs = List.generate(
      7,
      (i) => Song(id: '$i', hash: 'h$i', title: '歌曲$i', artist: '歌手'),
    );
    final result = controller.enqueueBatch(songs, AudioQuality.standard);
    await api.fourResolving.future;
    api.urls.complete();
    expect((await result).enqueued, songs.length);
    await api.threeTagging.future;
    expect(controller.downloadedSongs, isEmpty);
    final cancelled = songs.firstWhere((s) => !api.taggingSongs.contains(s));
    await controller.cancelDownload(cancelled);
    final done = Completer<void>();
    controller.addListener(() {
      if (!done.isCompleted &&
          controller.downloadedSongs.length == songs.length - 1) {
        done.complete();
      }
    });
    api.metadata.complete();
    await done.future;
    expect(api.peakResolving, 4);
    expect(api.peakTagging, 3);
    expect(controller.entryFor(cancelled), isNull);
    expect(service.finalizeCount, songs.length - 1);
    expect(
      controller.downloadedSongs.map((s) => s.id),
      orderedEquals(songs.where((s) => s != cancelled).map((s) => s.id)),
    );
  });

  test(
    'cancel during tagging cannot publish over or collide with a retry',
    () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp(
        'download_retry_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final service = _CompletingDownloadService(directory)
        ..finalizeGate = Completer<void>();
      final controller = DownloadController(service, _DownloadApi());
      const song = Song(id: 'retry', hash: 'retry', title: '歌曲', artist: '歌手');
      final first = controller.download(song, AudioQuality.standard);
      await service.finalizing.future;
      await controller.cancelDownload(song);
      final retry = controller.download(song, AudioQuality.lossless);
      await Future<void>.delayed(Duration.zero);
      expect(service.transferCount, 1);
      expect(controller.entryFor(song)!.quality, AudioQuality.lossless);
      expect(controller.entryFor(song)!.status, DownloadStatus.downloading);
      service.finalizeGate!.complete();
      await first;
      await retry;
      expect(service.transferCount, 2);
      expect(service.finalizeCount, 2);
      expect(controller.entryFor(song)!.quality, AudioQuality.lossless);
      expect(controller.entryFor(song)!.status, DownloadStatus.downloaded);
      expect(
        readMetadata(File(controller.entryFor(song)!.filePath!)).album,
        '正确的中文专辑',
      );
    },
  );

  test(
    'download awaits Unicode tags and lyrics before indexing completion',
    () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp(
        'download_controller_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final service = _CompletingDownloadService(directory)
        ..finalizeGate = Completer<void>();
      final controller = DownloadController(service, _DownloadApi());
      const song = Song(id: '1', hash: 'single', title: '歌曲', artist: '歌手');
      await controller.setSaveLyricsFile(true);
      final download = controller.download(song, AudioQuality.standard);
      await service.finalizing.future;
      expect(controller.entryFor(song)!.status, DownloadStatus.downloading);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'ka_music_downloads_index',
        ),
        isNull,
      );
      service.finalizeGate!.complete();
      await download;
      final entry = controller.entryFor(song)!;
      expect(entry.status, DownloadStatus.downloaded);
      expect(entry.song.albumName, '正确的中文专辑');
      final tags = readMetadata(File(entry.filePath!));
      expect(tags.album, '正确的中文专辑');
      expect(tags.lyrics, '[00:01.23]中文歌词\n');
      expect(
        await File('${directory.path}${Platform.pathSeparator}single.lrc').readAsString(),
        tags.lyrics,
      );
      final restored = DownloadController(
        _FakeDownloadService({entry.filePath!: 1}),
        _DownloadApi(),
      );
      await restored.initialize();
      expect(restored.saveLyricsFile, isTrue);
      expect(restored.entryFor(song)!.song.albumName, '正确的中文专辑');
    },
  );

  test(
    'batch uses the same metadata and lyric finalization as single downloads',
    () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp(
        'download_batch_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final service = _CompletingDownloadService(directory);
      final controller = DownloadController(service, _DownloadApi());
      const song = Song(id: '2', hash: 'batch', title: '歌曲', artist: '歌手');
      final done = Completer<void>();
      controller.addListener(() {
        if (controller.isDownloaded(song) && !done.isCompleted) done.complete();
      });
      expect(
        (await controller.enqueueBatch([song], AudioQuality.standard)).enqueued,
        1,
      );
      await done.future;
      final tags = readMetadata(File(controller.entryFor(song)!.filePath!));
      expect(tags.album, '正确的中文专辑');
      expect(tags.lyrics, contains('中文歌词'));
    },
  );

  test(
    'metadata and lyric lookup failures preserve a successful audio download',
    () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp(
        'download_offline_metadata_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final controller = DownloadController(
        _CompletingDownloadService(directory),
        _DownloadApi()..metadataFails = true,
      );
      const song = Song(
        id: '3',
        hash: 'offline',
        title: '歌曲',
        artist: '歌手',
        albumName: '原始专辑',
      );
      await controller.download(song, AudioQuality.standard);
      expect(controller.isDownloaded(song), isTrue);
      expect(
        readMetadata(File(controller.entryFor(song)!.filePath!)).album,
        '原始专辑',
      );
    },
  );

  test(
    'downloaded file wins regardless of current quality and hash casing',
    () async {
      const downloadedSong = Song(
        id: '1',
        title: '已下载歌曲',
        artist: '歌手',
        hash: 'ABC123',
      );
      const playlistSong = Song(
        id: '1',
        title: '已下载歌曲',
        artist: '歌手',
        hash: 'abc123',
      );
      const path = '/downloads/song.flac';
      SharedPreferences.setMockInitialValues({
        'ka_music_downloads_index': jsonEncode([
          {
            'song': downloadedSong.toCache(),
            'quality': AudioQuality.lossless.apiValue,
            'filePath': path,
            'downloadedAt': '2026-10-26T12:00:00.000',
          },
        ]),
      });

      final controller = DownloadController(
        _FakeDownloadService({path: 1024}),
        MusicApi(ApiClient()),
      );

      expect(
        await controller.localPathFor(playlistSong, AudioQuality.standard),
        path,
      );
      expect(controller.isDownloaded(playlistSong), isTrue);
    },
  );

  test(
    'stalled local file lookup falls back instead of blocking playback',
    () async {
      const song = Song(
        id: '2',
        title: '旧下载歌曲',
        artist: '歌手',
        hash: 'stale-path',
      );
      SharedPreferences.setMockInitialValues({
        'ka_music_downloads_index': jsonEncode([
          {
            'song': song.toCache(),
            'quality': AudioQuality.standard.apiValue,
            'filePath': '/downloads/stalled.mp3',
            'downloadedAt': '2026-10-26T12:00:00.000',
          },
        ]),
      });

      final controller = DownloadController(
        _BlockingDownloadService(),
        MusicApi(ApiClient()),
      );

      final stopwatch = Stopwatch()..start();
      expect(
        await controller.localPathFor(song, AudioQuality.standard),
        isNull,
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(controller.isDownloaded(song), isTrue);
    },
  );

  group('下载任务的生命周期', () {
    const a = Song(id: 'a', title: '第一首', artist: '歌手', hash: 'a');
    const b = Song(id: 'b', title: '第二首', artist: '歌手', hash: 'b');
    late Directory dir;
    late _CompletingDownloadService service;
    late DownloadController controller;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('ka_jobs_');
      SharedPreferences.setMockInitialValues({});
      service = _CompletingDownloadService(dir);
      controller = DownloadController(service, _DownloadApi());
      await controller.initialize();
    });
    tearDown(() async {
      service.dispose();
      await dir.delete(recursive: true);
    });
    test('标签写入期间取消不会留下无索引的音乐或歌词', () async {
      await controller.setSaveLyricsFile(true);
      service.finalizeGate = Completer<void>();
      final job = controller.download(a, AudioQuality.standard);
      await service.finalizing.future;
      await controller.cancelDownload(a);
      service.finalizeGate!.complete();
      await job;
      expect(controller.downloadEntries, isEmpty);
      expect(dir.listSync(), isEmpty);
    });
    test('清空缓存只删除缓存索引内文件，保留同目录下载、外部歌词和其他文件', () async {
      final cache = _CacheService(dir);
      addTearDown(cache.dispose);
      final managed = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${dir.path}${Platform.pathSeparator}a.mp3');
      final cached = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${dir.path}${Platform.pathSeparator}b.mp3');
      final ownLyrics = await File('${dir.path}${Platform.pathSeparator}b.lrc').writeAsString('个人歌词');
      final extra = await File('${dir.path}${Platform.pathSeparator}notes.txt').writeAsString('笔记');
      const quality = AudioQuality.standard;
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': dir.path,
        'ka_music_downloads_index': jsonEncode([
          {
            'song': a.toCache(),
            'filePath': managed.path,
            'quality': quality.apiValue,
          },
        ]),
        'ka_music_play_cache_index': jsonEncode([
          // 旧配置曾让两个目录重合，两个索引可能指向同一路径。
          {
            'song': a.toCache(),
            'cacheKey': cache.cacheKeyFor(a, quality),
            'filePath': managed.path,
            'quality': quality.apiValue,
            'size': await managed.length(),
          },
          {
            'song': b.toCache(),
            'cacheKey': cache.cacheKeyFor(b, quality),
            'filePath': cached.path,
            'quality': quality.apiValue,
            'size': await cached.length(),
          },
        ]),
      });
      final c = DownloadController(cache, _DownloadApi());
      await c.initialize();
      expect(c.playCacheEntries, hasLength(1));
      expect(await c.getPlayCacheDirSize(), await cached.length());
      expect(c.downloadedSongs, hasLength(1));
      await c.clearAllDownloads();
      final restarted = DownloadController(cache, _DownloadApi());
      await restarted.initialize();
      expect(restarted.playCacheEntries, hasLength(1));
      expect(restarted.downloadEntries.single.discovered, isTrue);
      await restarted.clearPlayCache();
      expect(await managed.exists(), isTrue);
      expect(await cached.exists(), isFalse);
      expect(await ownLyrics.readAsString(), '个人歌词');
      expect(await extra.readAsString(), '笔记');
      expect(restarted.playCacheEntries, isEmpty);
      expect(await restarted.getPlayCacheDirSize(), 0);
    });
    test('新下载重启后仍能移除原文件，只清理由应用写入且未被改动的歌词', () async {
      await controller.setSaveLyricsFile(true);
      await controller.download(a, AudioQuality.standard);
      await controller.download(b, AudioQuality.standard);
      final first = File('${dir.path}${Platform.pathSeparator}a.lrc');
      final second = File('${dir.path}${Platform.pathSeparator}b.lrc');
      expect(await first.exists(), isTrue);
      expect(await second.exists(), isTrue);
      await second.writeAsString('后来修改');
      final restored = DownloadController(service, _DownloadApi());
      await restored.initialize();
      await restored.clearAllDownloads();
      expect(await first.exists(), isFalse);
      expect(await File('${dir.path}${Platform.pathSeparator}a.mp3').exists(), isFalse);
      expect(await File('${dir.path}${Platform.pathSeparator}b.mp3').exists(), isFalse);
      expect(await second.readAsString(), '后来修改');
    });
    test('新下载未写入独立歌词时不删除用户后来添加的歌词', () async {
      await controller.download(a, AudioQuality.standard);
      final user = await File('${dir.path}${Platform.pathSeparator}a.lrc').writeAsString('用户歌词');
      await controller.deleteDownload(a);
      expect(await user.readAsString(), '用户歌词');
      expect(await File('${dir.path}${Platform.pathSeparator}a.mp3').exists(), isFalse);
    });
    test('点播和批量去重在 Windows 复核内容，其他平台复用未变文件状态', () async {
      const quality = AudioQuality.standard;
      await controller.download(a, quality);
      final path = controller.entryFor(a)!.filePath!;
      service.stampReads = 0;
      expect(await controller.localPathFor(a, quality), path);
      expect((await controller.enqueueBatch([a], quality)).skipped, 1);
      final readsPerCheck = Platform.isWindows ? 2 : 1;
      expect(service.stampReads, 2 * readsPerCheck);
      await File(path).setLastModified(DateTime(2020));
      expect(await controller.localPathFor(a, quality), path);
      expect(service.stampReads, 2 * readsPerCheck + 2);
      expect((await controller.enqueueBatch([a], quality)).skipped, 1);
      expect(service.stampReads, 3 * readsPerCheck + 2);
      expect(service.transferCount, 1);
    });
    test('同长度同修改时间换歌后，播放与重扫均不能重绑，原件恢复后可用', () async {
      await controller.setCustomDownloadDir(dir.path);
      await controller.download(a, AudioQuality.standard);
      final audio = File(controller.entryFor(a)!.filePath!);
      final time = await audio.lastModified();
      final original = await audio.readAsBytes();
      expect(
        await controller.localPathFor(a, AudioQuality.lossless),
        audio.path,
      );
      final replacement = [...original];
      replacement[replacement.length - 1] ^= 1;
      await audio.writeAsBytes(replacement);
      await audio.setLastModified(time);
      expect(await controller.localPathFor(a, AudioQuality.standard), isNull);
      expect(controller.isDownloaded(a), isFalse);
      await controller.rescanDownloads();
      expect(controller.downloadEntries.single.discovered, isTrue);
      expect(await audio.readAsBytes(), replacement);
      final restarted = DownloadController(service, _DownloadApi());
      await restarted.initialize();
      expect(await restarted.localPathFor(a, AudioQuality.standard), isNull);
      await audio.writeAsBytes(original);
      await restarted.rescanDownloads();
      expect(
        await restarted.localPathFor(a, AudioQuality.standard),
        audio.path,
      );
      expect(restarted.downloadEntries.single.discovered, isFalse);
    });

    test('同长度替换的音频不能靠路径或大小获得删除权', () async {
      await controller.setCustomDownloadDir(dir.path);
      await controller.download(a, AudioQuality.standard);
      final audio = File('${dir.path}${Platform.pathSeparator}a.mp3');
      final time = await audio.lastModified();
      final replacement = await audio.readAsBytes();
      replacement[replacement.length - 1] ^= 1;
      await audio.writeAsBytes(replacement);
      await audio.setLastModified(time);
      await controller.deleteDownload(a);
      expect(await audio.readAsBytes(), replacement);
      expect(controller.isDownloaded(a), isFalse);
      expect(controller.downloadEntries.single.discovered, isTrue);
    });
    test('清空已完成歌曲时保留进行中任务及进度', () async {
      await controller.download(a, AudioQuality.standard);
      service.finalizeGate = Completer<void>();
      final job = controller.download(b, AudioQuality.standard);
      await controller.clearAllDownloads();
      final during = controller.entryFor(b)?.status;
      service.finalizeGate!.complete();
      await job;
      expect(during, DownloadStatus.downloading);
      expect(controller.isDownloaded(a), isFalse);
      expect(controller.isDownloaded(b), isTrue);
    });
    test('缓存任务重复触发只传一次，清空后晚到的文件不能重新出现', () async {
      final cache = _PendingCache(dir);
      addTearDown(cache.dispose);
      final c = DownloadController(cache, _DownloadApi());
      await c.initialize();
      final job = c.cacheForPlayback(a, AudioQuality.standard, 'url');
      await cache.started.future;
      final duplicate = c.cacheForPlayback(a, AudioQuality.standard, 'url');
      await c.clearPlayCache();
      cache.finish.complete();
      await Future.wait([job, duplicate]);
      expect(cache.calls, 1);
      expect(c.playCacheEntries, isEmpty);
      expect(dir.listSync(), isEmpty);
    });
    test('无损索引指向 MP3 时可重新缓存真 FLAC，重启后离线命中', () async {
      final previous = HttpOverrides.current;
      addTearDown(() => HttpOverrides.global = previous);
      HttpOverrides.global = null;
      final store = _CacheService(dir);
      addTearDown(store.dispose);
      final old = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${dir.path}/old.mp3');
      const quality = AudioQuality.lossless;
      SharedPreferences.setMockInitialValues({
        'ka_music_play_cache_index': jsonEncode([
          {
            'song': a.toCache(),
            'quality': quality.apiValue,
            'cacheKey': store.cacheKeyFor(a, quality),
            'filePath': old.path,
            'size': old.lengthSync(),
          },
        ]),
      });
      final bytes = await File('test/fixtures/lyrics.flac').readAsBytes();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        request.response.add(bytes);
        request.response.close();
      });
      final c = DownloadController(store, _DownloadApi());
      addTearDown(c.dispose);
      await c.initialize();
      expect(await c.localPathFor(a, quality), isNull);
      await c.cacheForPlayback(a, quality, 'http://127.0.0.1:${server.port}/a');
      final restored = DownloadController(store, _DownloadApi());
      addTearDown(restored.dispose);
      await restored.initialize();
      final path = await restored.localPathFor(a, quality);
      expect(path, isNotNull);
      expect(await File(path!).readAsBytes(), bytes);
    });

    test('无限制仍能缓存，冷启动首次查询可用', () async {
      final store = _CacheService(dir);
      addTearDown(store.dispose);
      final bytes = await File('test/fixtures/lyrics.mp3').readAsBytes();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final previous = HttpOverrides.current;
      addTearDown(() => HttpOverrides.global = previous);
      HttpOverrides.global = null;
      server.listen((r) {
        r.response.add(bytes);
        r.response.close();
      });
      final c = DownloadController(store, _DownloadApi());
      await c.initialize();
      await c.setPlayCacheLimit(-1);
      await c.cacheForPlayback(
        a,
        AudioQuality.standard,
        'http://127.0.0.1:${server.port}/a',
      );
      expect(c.playCacheEntries, hasLength(1));
      final restored = DownloadController(store, _DownloadApi());
      expect(
        await restored.localPathFor(a, AudioQuality.standard),
        c.playCacheEntries.single.filePath,
      );
      await restored.initialize();
    });
  });
}
