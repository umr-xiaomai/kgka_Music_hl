import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_index.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestApi extends MusicApi {
  _TestApi(this.port) : super(ApiClient());

  final int port;
  Completer<void>? songDetailEntered;
  Completer<void>? songDetailGate;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async =>
      PlayUrl(url: 'http://127.0.0.1:$port/${song.id}', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async {
    final entered = songDetailEntered;
    if (entered != null && !entered.isCompleted) {
      entered.complete();
    }
    await songDetailGate?.future;
    return song;
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];
}

/// 真实 DownloadService 子类：允许将下载目录与播放缓存目录指向同一隔离临时目录，
/// 并支持按需在标签写入或 fileSize 处挂起门控以复现精确并发时序。
class _SharedDirDownloadService extends DownloadService {
  _SharedDirDownloadService({
    required this.downloadRoot,
    required this.cacheRoot,
  });

  final Directory downloadRoot;
  final Directory cacheRoot;

  Completer<void>? finalizeGate;
  Completer<void>? finalizing;

  final Map<String, Completer<void>> fileSizeGates = {};
  final Map<String, Completer<void>> fileSizeEntered = {};
  final Map<String, int> fileSizeForcedResult = {};

  /// 若非空，用于按调用序号控制 cacheForPlayback 返回路径（测试同路径保护边界）。
  Future<String> Function(Song song, AudioQuality quality, String url)?
  cacheOverride;

  @override
  Future<Directory> downloadDir() async => downloadRoot;

  @override
  Future<Directory> playCacheDir() async => cacheRoot;

  @override
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) {
    final override = cacheOverride;
    if (override != null) return override(song, quality, url);
    return super.cacheForPlayback(song: song, quality: quality, url: url);
  }

  @override
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
  }) async {
    if (finalizing != null && !finalizing!.isCompleted) {
      finalizing!.complete();
    }
    await finalizeGate?.future;
    return super.writeDownloadMetadata(
      filePath: filePath,
      sourcePath: sourcePath,
      song: song,
      lyricsText: lyricsText,
      saveLyricsFile: saveLyricsFile,
    );
  }

  @override
  Future<int> fileSize(String path) async {
    final entered = fileSizeEntered.remove(path);
    if (entered != null && !entered.isCompleted) {
      entered.complete();
    }
    final gate = fileSizeGates.remove(path);
    if (gate != null) {
      await gate.future;
    }
    final forced = fileSizeForcedResult.remove(path);
    if (forced != null) return forced;
    return super.fileSize(path);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const songA = Song(
    id: 'song_a',
    hash: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    title: '歌曲A',
    artist: '歌手',
  );
  const songB = Song(
    id: 'song_b',
    hash: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    title: '歌曲B',
    artist: '歌手',
  );
  const quality = AudioQuality.standard;

  late List<int> audioBytes;
  late HttpServer server;
  late HttpOverrides? previousHttpOverrides;

  setUpAll(() async {
    audioBytes = await File('test/fixtures/lyrics.mp3').readAsBytes();
  });

  setUp(() async {
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response.contentLength = audioBytes.length;
      req.response.add(audioBytes);
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    HttpOverrides.global = previousHttpOverrides;
  });

  group('R01 下载与播放缓存目录重合保护', () {
    test('查询文件大小期间缓存已被删除，即使返回旧大小也不再交付路径', () async {
      final sharedDir = await Directory.systemTemp.createTemp('ka_r01_lookup_');
      addTearDown(() => sharedDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });
      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );

      final path = controller.playCacheEntries.single.filePath;
      final entered = Completer<void>();
      final release = Completer<void>();
      service.fileSizeEntered[path] = entered;
      service.fileSizeGates[path] = release;
      service.fileSizeForcedResult[path] = audioBytes.length;

      final lookup = controller.localPathFor(songA, quality);
      await entered.future;
      await controller.deletePlayCache(songA, quality);
      release.complete();
      expect(await lookup, isNull);
    });

    test('系统移除缓存文件后用户下载复用同路径，运行中与冷启动清空缓存均不误删下载', () async {
      final sharedDir = await Directory.systemTemp.createTemp('ka_r01_main_');
      addTearDown(() => sharedDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      // 1. 先写入播放缓存并确认落盘与索引。
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      expect(controller.playCacheEntries, hasLength(1));
      final cachedPath = controller.playCacheEntries.single.filePath;
      expect(await File(cachedPath).exists(), isTrue);

      // 2. 模拟系统清理移除了缓存文件，但缓存索引仍在内存和持久化中。
      await File(cachedPath).delete();
      expect(await File(cachedPath).exists(), isFalse);
      expect(controller.playCacheEntries, hasLength(1));

      // 3. 同一首歌相同音质执行用户手动下载，复用同一路径。
      await controller.download(songA, quality);
      final downloadedPath = controller.entryFor(songA)?.filePath;
      expect(downloadedPath, cachedPath);
      expect(controller.isDownloaded(songA), isTrue);
      expect(await File(cachedPath).exists(), isTrue);
      // 下载完成后冲突缓存索引应已立即从内存和持久化剔除。
      expect(controller.playCacheEntries, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(
        jsonDecode(prefs.getString('ka_music_play_cache_index') ?? '[]'),
        isEmpty,
      );

      // 4. 运行中清空缓存，用户下载文件与状态必须保持完好。
      await controller.clearPlayCache();
      expect(await File(cachedPath).exists(), isTrue);
      expect(controller.isDownloaded(songA), isTrue);
      expect(await controller.localPathFor(songA, quality), cachedPath);

      // 5. 冷启动重建控制器后清空缓存，文件与已下载状态仍保持完好。
      final restarted = DownloadController(service, _TestApi(server.port));
      await restarted.initialize();
      expect(restarted.playCacheEntries, isEmpty);
      expect(restarted.isDownloaded(songA), isTrue);
      await restarted.clearPlayCache();
      expect(await File(cachedPath).exists(), isTrue);
      expect(await restarted.localPathFor(songA, quality), cachedPath);
    });

    for (final op in ['deletePlayCache', 'clearPlayCache', 'lruPrune']) {
      test('活跃下载尚未完成期间复用旧缓存路径，$op 不得误删活跃下载文件', () async {
        final sharedDir = await Directory.systemTemp.createTemp('ka_r01_act_');
        addTearDown(() => sharedDir.delete(recursive: true));
        SharedPreferences.setMockInitialValues({
          'settings.custom_download_dir': sharedDir.path,
        });

        final service = _SharedDirDownloadService(
          downloadRoot: sharedDir,
          cacheRoot: sharedDir,
        );
        addTearDown(service.dispose);
        final controller = DownloadController(service, _TestApi(server.port));
        await controller.initialize();

        // 先缓存 A 与 B（B 用于验证普通缓存仍正常被清理）。
        await controller.cacheForPlayback(
          songA,
          quality,
          'http://127.0.0.1:${server.port}/song_a',
        );
        await controller.cacheForPlayback(
          songB,
          quality,
          'http://127.0.0.1:${server.port}/song_b',
        );
        final pathA = controller.playCacheEntries
            .firstWhere((e) => e.song.hash == songA.hash)
            .filePath;
        final pathB = controller.playCacheEntries
            .firstWhere((e) => e.song.hash == songB.hash)
            .filePath;

        // 系统删掉 A 的缓存文件，但缓存索引保留。
        await File(pathA).delete();

        // 发起 A 的手动下载并卡在标签写入阶段（此时 A 已落盘到 pathA 且在 pendingFiles 中）。
        service.finalizing = Completer<void>();
        service.finalizeGate = Completer<void>();
        final downloadJob = controller.download(songA, quality);
        await service.finalizing!.future;
        expect(await File(pathA).exists(), isTrue);
        expect(controller.entryFor(songA)?.status, DownloadStatus.downloading);

        // 在活跃下载期间触发各种缓存清理操作。
        switch (op) {
          case 'deletePlayCache':
            await controller.deletePlayCache(songA, quality);
            expect(await File(pathB).exists(), isTrue);
          case 'clearPlayCache':
            await controller.clearPlayCache();
            expect(await File(pathB).exists(), isFalse);
          case 'lruPrune':
            // 设限为 1 字节触发 LRU 淘汰所有普通缓存，同时保护活跃下载 pathA。
            await controller.setPlayCacheLimit(1);
            expect(await File(pathB).exists(), isFalse);
        }

        // pathA 必须完好，放行下载后正常完成且可离线播放。
        expect(await File(pathA).exists(), isTrue);
        service.finalizeGate!.complete();
        await downloadJob;
        expect(controller.isDownloaded(songA), isTrue);
        expect(controller.entryFor(songA)?.filePath, pathA);
        expect(await File(pathA).exists(), isTrue);
        expect(await controller.localPathFor(songA, quality), pathA);
      });
    }

    test('迟到缓存释放遇到活跃下载或已完成下载复用同路径时不得误删下载文件', () async {
      final sharedDir = await Directory.systemTemp.createTemp('ka_r01_late_');
      addTearDown(() => sharedDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      final targetPath =
          '${sharedDir.path}${Platform.pathSeparator}${service.fileNameFor(songA, quality)}';
      final entered = Completer<void>();
      final releaseFileSize = Completer<void>();
      service.fileSizeEntered[targetPath] = entered;
      service.fileSizeGates[targetPath] = releaseFileSize;

      // 1. 发起播放缓存 A，落盘到 targetPath 后停在 await fileSize。
      final staleCache = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await entered.future;
      expect(await File(targetPath).exists(), isTrue);

      // 2. 切歌取消该缓存任务（使 revision 过期），随后系统删掉该缓存文件。
      await controller.cancelActivePlayCache();
      await File(targetPath).delete();

      // 3. 用户手动下载 A 并复用 targetPath，先停在活跃下载阶段。
      service.finalizing = Completer<void>();
      service.finalizeGate = Completer<void>();
      final downloadJob = controller.download(songA, quality);
      await service.finalizing!.future;
      expect(await File(targetPath).exists(), isTrue);

      // 4. 放行迟到缓存任务，它在过期释放分支绝不能删除活跃下载文件。
      releaseFileSize.complete();
      await staleCache;
      expect(await File(targetPath).exists(), isTrue);
      expect(controller.playCacheEntries, isEmpty);

      // 5. 放行下载完成，确认下载完整可用。
      service.finalizeGate!.complete();
      await downloadJob;
      expect(controller.isDownloaded(songA), isTrue);
      expect(await File(targetPath).exists(), isTrue);
      expect(await controller.localPathFor(songA, quality), targetPath);
    });

    test('暂不可用下载受单删、清空、LRU 与迟到缓存释放保护，恢复原件后可继续播放', () async {
      final root = await Directory.systemTemp.createTemp('ka_r01_unavail_');
      addTearDown(() => root.delete(recursive: true));
      final sharedDir = await Directory('${root.path}${Platform.pathSeparator}shared').create();
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      // 1. 先完成一首用户下载。
      await controller.download(songA, quality);
      final downloadPath = controller.entryFor(songA)!.filePath!;
      final backupBytes = await File(downloadPath).readAsBytes();

      // 2. 模拟文件暂时被移除，重扫将其标记为暂不可用（移入 _unavailable）。
      await File(downloadPath).delete();
      await controller.rescanDownloads();
      expect(controller.isDownloaded(songA), isFalse);
      expect(controller.partialScan, isTrue);

      // 3. 原文件被恢复到磁盘（尚未触发 rescanDownloads），此时仍处于 _unavailable 状态。
      await File(downloadPath).writeAsBytes(backupBytes);

      // 4. 在此状态下如果存在非过期或过期缓存任务落盘/指向同一路径，均不得登记为缓存也不得删除原件。
      service.cacheOverride = (_, _, _) async => downloadPath;
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      expect(await File(downloadPath).exists(), isTrue);
      expect(controller.playCacheEntries, isEmpty);

      final entered = Completer<void>();
      final releaseFileSize = Completer<void>();
      service.fileSizeEntered[downloadPath] = entered;
      service.fileSizeGates[downloadPath] = releaseFileSize;
      final lateCache = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await entered.future;
      await controller.cancelActivePlayCache();
      releaseFileSize.complete();
      await lateCache;
      service.cacheOverride = null;
      expect(await File(downloadPath).exists(), isTrue);
      expect(controller.playCacheEntries, isEmpty);

      // 运行中不重启直接重扫，验证暂不可用下载原件可完整恢复。
      await controller.rescanDownloads();
      expect(controller.isDownloaded(songA), isTrue);
      expect(await controller.localPathFor(songA, quality), downloadPath);

      // 5. 冷启动含别名路径（dir/./file）同时指向该暂不可用下载的冲突缓存索引，
      //    单删、清空与 LRU 均不得删除原件。
      final aliasPath =
          '${sharedDir.path}${Platform.pathSeparator}.${Platform.pathSeparator}'
          '${downloadPath.split(Platform.pathSeparator).last}';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'ka_music_play_cache_index',
        jsonEncode([
          {
            'cacheKey': service.cacheKeyFor(songA, quality),
            'song': songA.toCache(),
            'quality': quality.apiValue,
            'filePath': aliasPath,
            'size': backupBytes.length,
            'cachedAt': DateTime.now().toIso8601String(),
          },
        ]),
      );

      final restarted = DownloadController(service, _TestApi(server.port));
      await restarted.initialize();
      expect(restarted.playCacheEntries, isEmpty);
      await restarted.deletePlayCache(songA, quality);
      await restarted.setPlayCacheLimit(0);
      await restarted.clearPlayCache();
      expect(await File(downloadPath).exists(), isTrue);
      expect(await restarted.localPathFor(songA, quality), downloadPath);
      expect(restarted.isDownloaded(songA), isTrue);
    });

    test('冷启动时符号链接目录重合的下载与缓存索引冲突会被持久剔除', () async {
      final root = await Directory.systemTemp.createTemp('ka_r01_link_');
      addTearDown(() => root.delete(recursive: true));
      final realDir = await Directory('${root.path}${Platform.pathSeparator}real').create();
      final linkDir = await Link('${root.path}${Platform.pathSeparator}link').create(realDir.path);

      final file = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${realDir.path}${Platform.pathSeparator}shared.mp3');
      final viaLinkPath = '${linkDir.path}${Platform.pathSeparator}shared.mp3';

      final service = _SharedDirDownloadService(
        downloadRoot: realDir,
        cacheRoot: Directory(linkDir.path),
      );
      addTearDown(service.dispose);

      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': realDir.path,
        'ka_music_downloads_index': jsonEncode([
          {
            'song': songA.toCache(),
            'quality': quality.apiValue,
            'filePath': file.path,
          },
        ]),
        'ka_music_play_cache_index': jsonEncode([
          {
            'cacheKey': service.cacheKeyFor(songA, quality),
            'song': songA.toCache(),
            'quality': quality.apiValue,
            'filePath': viaLinkPath,
            'size': await file.length(),
            'cachedAt': DateTime.now().toIso8601String(),
          },
        ]),
      });

      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();
      expect(controller.playCacheEntries, isEmpty);
      expect(controller.isDownloaded(songA), isTrue);
      // 目录别名冲突只按目录解析符号链接（源目录与链接目录各至多一次）。
      expect(
        controller.debugCacheProtectionStats.canonicalDirChecks,
        lessThanOrEqualTo(2),
      );

      // 即使移除旧下载记录（无 ownership 保留文件）再重启并清空缓存，文件仍不会被误删。
      await controller.clearAllDownloads();
      final restarted = DownloadController(service, _TestApi(server.port));
      await restarted.initialize();
      await restarted.clearPlayCache();
      expect(await file.exists(), isTrue);
    });

    test('DownloadIndex 对暂不可用下载及进行中路径提供保护并剔除冲突缓存', () async {
      final root = await Directory.systemTemp.createTemp('ka_r01_idx_');
      addTearDown(() => root.delete(recursive: true));
      final realDir = await Directory('${root.path}${Platform.pathSeparator}real').create();
      final linkDir = await Link('${root.path}${Platform.pathSeparator}link').create(realDir.path);
      final target = File('${realDir.path}${Platform.pathSeparator}a.mp3');
      await target.writeAsBytes(audioBytes);

      final index = DownloadIndex();
      final keyA = DownloadIndex.keyFor(songA);
      final entryA = DownloadEntry(
        song: songA,
        quality: quality,
        status: DownloadStatus.downloaded,
        filePath: target.path,
      );
      index.downloads[keyA] = entryA;
      index.markUnavailable(keyA, entryA);
      index.playCache['${songA.hash}_${quality.apiValue}'] = PlayCacheEntry(
        cacheKey: '${songA.hash}_${quality.apiValue}',
        song: songA,
        quality: quality,
        filePath: '${linkDir.path}${Platform.pathSeparator}a.mp3',
        size: audioBytes.length,
        cachedAt: DateTime.now(),
      );

      expect(
        await index.isProtectedDownloadPath('${linkDir.path}${Platform.pathSeparator}a.mp3', const []),
        isTrue,
      );
      expect(
        await index.isProtectedDownloadPath('${realDir.path}${Platform.pathSeparator}pending.mp3', [
          '${linkDir.path}${Platform.pathSeparator}pending.mp3',
        ]),
        isTrue,
      );
      expect(await index.pruneConflictingPlayCache(), isTrue);
      expect(index.playCache, isEmpty);
    });

    test('下载落盘后等待 songDetail 时目标被同长度覆盖导致失败，清空缓存与重启均不得误删或错播替换文件', () async {
      final sharedDir = await Directory.systemTemp.createTemp('ka_r01_fail_');
      addTearDown(() => sharedDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final api = _TestApi(server.port);
      final controller = DownloadController(service, api);
      await controller.initialize();

      // 1. 先缓存 A，再外部删除缓存实体但保留缓存索引。
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      final targetPath = controller.playCacheEntries.single.filePath;
      await File(targetPath).delete();
      expect(controller.playCacheEntries, hasLength(1));

      // 2. 发起手动下载 A，在落盘后停在 songDetail 阶段。
      api.songDetailEntered = Completer<void>();
      api.songDetailGate = Completer<void>();
      final downloadJob = controller.download(songA, quality);
      await api.songDetailEntered!.future;
      expect(await File(targetPath).exists(), isTrue);
      // 落盘占用路径时旧缓存索引就必须已永久撤销并持久化。
      expect(controller.playCacheEntries, isEmpty);

      // 3. 用户用另一个同长度内容覆盖目标文件，随后放行 songDetail，手动下载因内容被换失败。
      final original = await File(targetPath).readAsBytes();
      final replacement = List<int>.from(original);
      replacement[replacement.length - 1] ^= 0xff;
      await File(targetPath).writeAsBytes(replacement, flush: true);

      api.songDetailGate!.complete();
      await downloadJob;
      expect(controller.entryFor(songA)?.status, DownloadStatus.failed);
      expect(await File(targetPath).readAsBytes(), replacement);

      // 4. 运行中清空缓存不得误删替换文件。
      await controller.clearPlayCache();
      expect(await File(targetPath).exists(), isTrue);
      expect(await File(targetPath).readAsBytes(), replacement);

      // 5. 冷启动后不得依旧缓存索引错播或误删替换文件。
      final restarted = DownloadController(service, _TestApi(server.port));
      await restarted.initialize();
      expect(restarted.playCacheEntries, isEmpty);
      expect(await restarted.localPathFor(songA, quality), isNull);
      await restarted.clearPlayCache();
      expect(await File(targetPath).exists(), isTrue);
      expect(await File(targetPath).readAsBytes(), replacement);
    });

    test('撤销旧缓存通知瞬间外部同长度覆写文件，取消下载并清空缓存后不得误认领或误删替换文件', () async {
      final sharedDir = await Directory.systemTemp.createTemp(
        'ka_r01_handoff_',
      );
      addTearDown(() => sharedDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final api = _TestApi(server.port);
      final controller = DownloadController(service, api);
      await controller.initialize();

      // 1. 先缓存 A，再外部删掉缓存实体但保留旧缓存索引。
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      final targetPath = controller.playCacheEntries.single.filePath;
      await File(targetPath).delete();
      expect(controller.playCacheEntries, hasLength(1));

      // 2. 监听旧缓存条目刚消失且目标 mp3 为刚下载的完整音频时，同步覆写最后字节。
      var replaced = false;
      List<int>? replacement;
      void listener() {
        if (replaced || controller.playCacheEntries.isNotEmpty) return;
        final file = File(targetPath);
        if (!file.existsSync()) return;
        final bytes = file.readAsBytesSync();
        if (bytes.length != audioBytes.length) return;
        for (var i = 0; i < bytes.length; i++) {
          if (bytes[i] != audioBytes[i]) return;
        }
        final overwritten = List<int>.from(bytes);
        overwritten[overwritten.length - 1] ^= 1;
        file.writeAsBytesSync(overwritten, flush: true);
        replacement = overwritten;
        replaced = true;
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));

      // 3. 发起下载，挂起在 songDetail 阶段时取消下载，再放行结束。
      api.songDetailEntered = Completer<void>();
      api.songDetailGate = Completer<void>();
      final downloadJob = controller.download(songA, quality);
      await api.songDetailEntered!.future;

      expect(replaced, isTrue);
      expect(await File(targetPath).readAsBytes(), replacement);

      await controller.cancelDownload(songA);
      api.songDetailGate!.complete();
      await downloadJob;

      // 4. 取消回收与清空缓存均不得误删被替换的文件，冷启动后也不得错播或误删。
      expect(await File(targetPath).exists(), isTrue);
      expect(await File(targetPath).readAsBytes(), replacement);
      await controller.clearPlayCache();
      expect(await File(targetPath).exists(), isTrue);
      expect(await File(targetPath).readAsBytes(), replacement);

      final restarted = DownloadController(service, _TestApi(server.port));
      await restarted.initialize();
      expect(restarted.playCacheEntries, isEmpty);
      expect(await restarted.localPathFor(songA, quality), isNull);
      await restarted.clearPlayCache();
      expect(await File(targetPath).exists(), isTrue);
      expect(await File(targetPath).readAsBytes(), replacement);
    });

    test('LRU 调 fileSize 时挂起，期间外部删缓存并完成下载后再返回旧 size，不得删除下载', () async {
      final sharedDir = await Directory.systemTemp.createTemp('ka_r01_lru_');
      addTearDown(() => sharedDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
      });

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      // 1. 先缓存 A 到 sharedDir。
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      final targetPath = controller.playCacheEntries.single.filePath;
      final oldSize = await File(targetPath).length();
      expect(oldSize, greaterThan(0));

      // 2. 触发 LRU 清理，并在 prunePlayCache 调用 fileSize(targetPath) 时挂起。
      final entered = Completer<void>();
      final release = Completer<void>();
      service.fileSizeEntered[targetPath] = entered;
      service.fileSizeGates[targetPath] = release;
      service.fileSizeForcedResult[targetPath] = oldSize;
      final pruneJob = controller.setPlayCacheLimit(1);
      await entered.future;

      // 3. 挂起期间外部删除缓存文件，并完成对同路径的手动下载。
      await File(targetPath).delete();
      await controller.download(songA, quality);
      expect(controller.isDownloaded(songA), isTrue);
      expect(controller.entryFor(songA)?.filePath, targetPath);
      expect(await File(targetPath).exists(), isTrue);

      // 4. 放行 fileSize 返回旧 size，LRU 清理绝不得误删刚刚完成的下载。
      release.complete();
      await pruneJob;
      expect(await File(targetPath).exists(), isTrue);
      expect(controller.isDownloaded(songA), isTrue);
      expect(await controller.localPathFor(songA, quality), targetPath);
      expect(controller.playCacheEntries, isEmpty);
    });

    test('300 下载 + 300 缓存真实文件下初始化、5次点播查询与清空缓存无明显性能退化', () async {
      final root = await Directory.systemTemp.createTemp('ka_r01_perf_');
      addTearDown(() => root.delete(recursive: true));
      final dlDir = await Directory('${root.path}${Platform.pathSeparator}dl').create();
      final cacheDir = await Directory('${root.path}${Platform.pathSeparator}cache').create();

      final downloadsJson = <Map<String, dynamic>>[];
      final cacheJson = <Map<String, dynamic>>[];
      final cacheSongs = <Song>[];
      final downloadFiles = <File>[];
      final cacheFiles = <File>[];

      for (var i = 0; i < 300; i++) {
        final dlSong = Song(
          id: 'dl_$i',
          hash: 'dl_hash_${i.toString().padLeft(4, '0')}',
          title: '下载曲$i',
          artist: '歌手',
        );
        final dlFile = File('${dlDir.path}${Platform.pathSeparator}dl_$i.mp3');
        await dlFile.writeAsBytes(audioBytes);
        downloadFiles.add(dlFile);
        downloadsJson.add({
          'song': dlSong.toCache(),
          'quality': quality.apiValue,
          'filePath': dlFile.path,
          'downloadedAt': '2026-10-26T12:00:00.000',
        });

        final cacheSong = Song(
          id: 'c_$i',
          hash: 'cache_hash_${i.toString().padLeft(4, '0')}',
          title: '缓存曲$i',
          artist: '歌手',
        );
        cacheSongs.add(cacheSong);
        final cacheFile = File('${cacheDir.path}${Platform.pathSeparator}cache_$i.mp3');
        await cacheFile.writeAsBytes(audioBytes);
        cacheFiles.add(cacheFile);
        cacheJson.add({
          'cacheKey': '${cacheSong.hash}_${quality.apiValue}',
          'song': cacheSong.toCache(),
          'quality': quality.apiValue,
          'filePath': cacheFile.path,
          'size': audioBytes.length,
          'cachedAt': DateTime(
            2026,
            10,
            26,
            12,
            0,
            0,
          ).add(Duration(seconds: i)).toIso8601String(),
        });
      }

      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': dlDir.path,
        'ka_music_downloads_index': jsonEncode(downloadsJson),
        'ka_music_play_cache_index': jsonEncode(cacheJson),
      });

      final service = _SharedDirDownloadService(
        downloadRoot: dlDir,
        cacheRoot: cacheDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));

      final initWatch = Stopwatch()..start();
      await controller.initialize();
      initWatch.stop();

      final playWatch = Stopwatch()..start();
      for (var i = 0; i < 5; i++) {
        expect(
          await controller.localPathFor(cacheSongs[i], quality),
          cacheFiles[i].path,
        );
      }
      playWatch.stop();

      final clearWatch = Stopwatch()..start();
      await controller.clearPlayCache();
      clearWatch.stop();

      // 验证结果正确性：300 缓存全清，300 下载全保留。
      expect(controller.playCacheEntries, isEmpty);
      expect(cacheFiles.every((f) => !f.existsSync()), isTrue);
      expect(downloadFiles.every((f) => f.existsSync()), isTrue);

      // 结构性与操作计数回归断言（避免绝对墙钟阈值受 CI 抢占波动）：
      // 无文件名冲突时受保护索引只构建一次、不扫描下载全表、不触发目录符号链接磁盘解析。
      final stats = controller.debugCacheProtectionStats;
      expect(stats.indexBuilds, 1);
      expect(stats.pathComparisons, 0);
      expect(stats.canonicalDirChecks, 0);

      // 新增下载后变更序号刷新，后续缓存检查仅再重建一次受保护索引并立即可见新下载路径。
      await controller.download(songA, quality);
      final newPath = controller.entryFor(songA)!.filePath!;
      await controller.cacheForPlayback(
        songB,
        quality,
        'http://127.0.0.1:${server.port}/song_b',
      );
      expect(await File(newPath).exists(), isTrue);
      expect(controller.debugCacheProtectionStats.indexBuilds, 2);
      expect(controller.debugCacheProtectionStats.canonicalDirChecks, 0);

      // 输出真实 300+300 文件实测耗时供人工对照基线。
      // ignore: avoid_print
      print(
        '[perf 300+300] init=${initWatch.elapsedMilliseconds}ms, '
        'play5=${playWatch.elapsedMilliseconds}ms, '
        'clear=${clearWatch.elapsedMilliseconds}ms',
      );
    });
  });

  group('R10 过期播放缓存文件及时安全回收', () {
    test('第一次缓存 A 停在 fileSize，切 B 再切回 A 另存新路径后，第一次返回及时清理原文件且不影响新任务', () async {
      final cacheDir = await Directory.systemTemp.createTemp('ka_r10_done_');
      addTearDown(() => cacheDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({});

      final service = _SharedDirDownloadService(
        downloadRoot: cacheDir,
        cacheRoot: cacheDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      final firstPath =
          '${cacheDir.path}${Platform.pathSeparator}${service.fileNameFor(songA, quality)}';
      final firstEntered = Completer<void>();
      final firstRelease = Completer<void>();
      service.fileSizeEntered[firstPath] = firstEntered;
      service.fileSizeGates[firstPath] = firstRelease;

      // 1. 第一次缓存 A 落盘到 firstPath 后停在 await fileSize。
      final firstA = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await firstEntered.future;
      expect(await File(firstPath).exists(), isTrue);

      // 2. 切到 B（使第一次 A 过期），再切回 A 触发第二次缓存 A。
      final cacheB = controller.cacheForPlayback(
        songB,
        quality,
        'http://127.0.0.1:${server.port}/song_b',
      );
      final secondA = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await Future.wait([cacheB, secondA]);

      // 3. 第二次 A 应已另存到新路径 secondPath，并写入 playCache。
      final entryA = controller.playCacheEntries.firstWhere(
        (e) => e.song.hash == songA.hash,
      );
      final secondPath = entryA.filePath;
      expect(secondPath, isNot(firstPath));
      expect(await File(secondPath).exists(), isTrue);

      // 4. 放行第一次 A：过期原文件 firstPath 必须被及时清理，且不影响 secondPath。
      firstRelease.complete();
      await firstA;

      expect(await File(firstPath).exists(), isFalse);
      expect(await File(secondPath).exists(), isTrue);
      expect(await controller.localPathFor(songA, quality), secondPath);
      final remainingA = cacheDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path == firstPath || f.path == secondPath)
          .map((f) => f.path)
          .toList();
      expect(remainingA, [secondPath]);
    });

    test('第二次缓存 A 仍在活跃（停在 fileSize）时，第一次 A 返回也能清理旧文件且不干扰第二次 A', () async {
      final cacheDir = await Directory.systemTemp.createTemp('ka_r10_active_');
      addTearDown(() => cacheDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({});

      final service = _SharedDirDownloadService(
        downloadRoot: cacheDir,
        cacheRoot: cacheDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      final firstPath =
          '${cacheDir.path}${Platform.pathSeparator}${service.fileNameFor(songA, quality)}';
      final stem = firstPath.substring(0, firstPath.lastIndexOf('.'));
      final secondPath = '$stem (1).mp3';

      final firstEntered = Completer<void>();
      final firstRelease = Completer<void>();
      service.fileSizeEntered[firstPath] = firstEntered;
      service.fileSizeGates[firstPath] = firstRelease;

      final secondEntered = Completer<void>();
      final secondRelease = Completer<void>();
      service.fileSizeEntered[secondPath] = secondEntered;
      service.fileSizeGates[secondPath] = secondRelease;

      // 1. 第一次缓存 A 停在 fileSize(firstPath)。
      final firstA = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await firstEntered.future;

      // 2. 切 B 后立刻切回 A，第二次 A 落盘到 secondPath 并停在 fileSize(secondPath)。
      final cacheB = controller.cacheForPlayback(
        songB,
        quality,
        'http://127.0.0.1:${server.port}/song_b',
      );
      final secondA = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await secondEntered.future;
      expect(await File(firstPath).exists(), isTrue);
      expect(await File(secondPath).exists(), isTrue);

      // 3. 在第二次 A 仍活跃（_activePlayCacheKey == keyA）时放行第一次 A。
      firstRelease.complete();
      await firstA;
      // 第一次 A 的旧文件应立即被清理，第二次 A 的新文件完好。
      expect(await File(firstPath).exists(), isFalse);
      expect(await File(secondPath).exists(), isTrue);

      // 4. 放行第二次 A 完成注册，验证索引与文件完全一致。
      secondRelease.complete();
      await Future.wait([cacheB, secondA]);
      final entryA = controller.playCacheEntries.firstWhere(
        (e) => e.song.hash == songA.hash,
      );
      expect(entryA.filePath, secondPath);
      expect(await File(secondPath).exists(), isTrue);
      expect(await File(firstPath).exists(), isFalse);
    });

    test('新任务复用同一路径时，旧缓存任务返回不得误删新任务文件', () async {
      final cacheDir = await Directory.systemTemp.createTemp('ka_r10_same_');
      addTearDown(() => cacheDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({});

      final service = _SharedDirDownloadService(
        downloadRoot: cacheDir,
        cacheRoot: cacheDir,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, _TestApi(server.port));
      await controller.initialize();

      final sharedPath = '${cacheDir.path}${Platform.pathSeparator}same.mp3';
      service.cacheOverride = (_, _, _) async {
        await File('test/fixtures/lyrics.mp3').copy(sharedPath);
        return sharedPath;
      };

      final firstEntered = Completer<void>();
      final firstRelease = Completer<void>();
      service.fileSizeEntered[sharedPath] = firstEntered;
      service.fileSizeGates[sharedPath] = firstRelease;

      final firstA = controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      await firstEntered.future;

      await controller.cancelActivePlayCache();
      // 第二次 A 复用了相同路径并已完成入索引。
      await controller.cacheForPlayback(
        songA,
        quality,
        'http://127.0.0.1:${server.port}/song_a',
      );
      expect(controller.playCacheEntries.single.filePath, sharedPath);

      // 第一次 A 返回时发现 sharedPath 已被索引持有，不得误删。
      firstRelease.complete();
      await firstA;
      expect(await File(sharedPath).exists(), isTrue);
      expect(controller.playCacheEntries.single.filePath, sharedPath);
    });

    test('大小写不同 hash 共用小写缓存键，跨入口取消生效且大小写差异路径受保护不被清缓存误删', () async {
      final sharedDir = await Directory.systemTemp.createTemp('ka_s1_case_');
      addTearDown(() => sharedDir.delete(recursive: true));
      const upperSong = Song(
        id: 'song_case',
        hash: '1234567890ABCDEF1234567890ABCDEF',
        title: '大小写测试',
        artist: '歌手',
      );
      const lowerSong = Song(
        id: 'song_case',
        hash: '1234567890abcdef1234567890abcdef',
        title: '大小写测试',
        artist: '歌手',
      );

      final service = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(service.dispose);
      expect(
        service.cacheKeyFor(upperSong, quality),
        service.cacheKeyFor(lowerSong, quality),
      );

      // 下载落盘为大写 hash 文件名，旧缓存索引记录为小写 hash 路径且带大写 cacheKey。
      final downloadFile = File(
        '${sharedDir.path}${Platform.pathSeparator}${service.fileNameFor(upperSong, quality)}',
      );
      await File('test/fixtures/lyrics.mp3').copy(downloadFile.path);
      final stamp = await service.downloadStamp(downloadFile.path);
      final lowerCaseCachePath =
          '${sharedDir.path}${Platform.pathSeparator}${service.fileNameFor(lowerSong, quality)}';
      expect(downloadFile.path, isNot(lowerCaseCachePath));

      SharedPreferences.setMockInitialValues({
        'settings.custom_download_dir': sharedDir.path,
        'ka_music_downloads_index': jsonEncode([
          {
            'song': upperSong.toCache(),
            'quality': quality.apiValue,
            'filePath': downloadFile.path,
            'playbackStamp': stamp,
            'downloadedAt': DateTime.now().toIso8601String(),
          },
        ]),
        'ka_music_play_cache_index': jsonEncode([
          {
            'cacheKey': '${upperSong.hash}_${quality.apiValue}',
            'song': lowerSong.toCache(),
            'quality': quality.apiValue,
            'filePath': lowerCaseCachePath,
            'size': audioBytes.length,
            'cachedAt': DateTime.now().toIso8601String(),
          },
        ]),
      });

      final controller = DownloadController(service, _TestApi(server.port));
      addTearDown(controller.dispose);
      await controller.initialize();

      if (Platform.isMacOS || Platform.isWindows || Platform.isAndroid) {
        // 大小写不敏感平台启动时自动剔除冲突缓存项，执行清缓存绝不能误删下载文件。
        expect(controller.playCacheEntries, isEmpty);
        await controller.clearPlayCache();
        expect(await downloadFile.exists(), isTrue);
        final entry = controller.entryFor(upperSong);
        expect(entry?.filePath, downloadFile.path);
        final verifyIndex = DownloadIndex();
        verifyIndex.downloads[DownloadIndex.keyFor(upperSong)] = entry!;
        expect(
          await verifyIndex.isProtectedDownloadPath(
            lowerCaseCachePath,
            const [],
          ),
          isTrue,
        );
        await service.deleteCacheFile(
          lowerCaseCachePath,
          isProtected: (p) => verifyIndex.isProtectedDownloadPath(p, const []),
        );
        expect(await downloadFile.exists(), isTrue);
      }

      // 大写 hash 发起的下载，用小写 hash 取消必须能真正终止底层任务。
      final slowServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slowServer.close(force: true));
      final requestArrived = Completer<void>();
      final holdResponse = Completer<void>();
      slowServer.listen((req) async {
        if (!requestArrived.isCompleted) requestArrived.complete();
        req.response.contentLength = audioBytes.length * 4;
        req.response.add(audioBytes.sublist(0, 128));
        await req.response.flush();
        await holdResponse.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        try {
          await req.response.close();
        } catch (_) {}
      });
      final cancelService = _SharedDirDownloadService(
        downloadRoot: sharedDir,
        cacheRoot: sharedDir,
      );
      addTearDown(cancelService.dispose);
      final cancelController = DownloadController(
        cancelService,
        _TestApi(slowServer.port),
      );
      addTearDown(cancelController.dispose);
      await cancelController.initialize();
      const cancelUpper = Song(
        id: 'cancel_case',
        hash: 'FEDCBA0987654321FEDCBA0987654321',
        title: '跨入口取消',
        artist: '歌手',
      );
      const cancelLower = Song(
        id: 'cancel_case',
        hash: 'fedcba0987654321fedcba0987654321',
        title: '跨入口取消',
        artist: '歌手',
      );
      final downloadFuture = cancelController.download(cancelUpper, quality);
      await requestArrived.future;
      await cancelController.cancelDownload(cancelLower);
      await downloadFuture;
      if (!holdResponse.isCompleted) holdResponse.complete();
      expect(cancelController.entryFor(cancelUpper), isNull);
    });
  });
}
