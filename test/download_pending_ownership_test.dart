import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _coverPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8l8AAAAASUVORK5CYII=',
);

class _ControlledApi extends MusicApi {
  _ControlledApi({this.coverUrl}) : super(ApiClient());

  final String? coverUrl;
  final Map<String, Completer<void>> detailStarted = {};
  final Map<String, Completer<void>> detailGates = {};
  final Map<String, Completer<void>> lyricsStarted = {};
  final Map<String, Completer<void>> lyricsGates = {};
  final Set<String> activeDetailHashes = {};
  int activeMetadata = 0;
  int peakMetadata = 0;
  Completer<void>? threeMetadataActive;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async =>
      PlayUrl(url: 'http://127.0.0.1/mock/${song.hash}', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async {
    activeDetailHashes.add(song.hash);
    activeMetadata++;
    if (activeMetadata > peakMetadata) peakMetadata = activeMetadata;
    if (activeMetadata == 3 &&
        threeMetadataActive != null &&
        !threeMetadataActive!.isCompleted) {
      threeMetadataActive!.complete();
    }
    final started = detailStarted[song.hash];
    if (started != null && !started.isCompleted) started.complete();
    try {
      final gate = detailGates[song.hash];
      if (gate != null) await gate.future;
      return Song(
        id: song.id,
        title: song.title,
        artist: song.artist,
        hash: song.hash,
        albumName: '隔离校验专辑',
        albumId: 'album',
        coverUrl: coverUrl,
      );
    } finally {
      activeMetadata--;
    }
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async {
    final started = lyricsStarted[song.hash];
    if (started != null && !started.isCompleted) started.complete();
    final gate = lyricsGates[song.hash];
    if (gate != null) await gate.future;
    return const [LyricLine(time: Duration(seconds: 2), text: '受管测试歌词')];
  }
}

class _HookedDownloadService extends DownloadService {
  _HookedDownloadService(
    this.directory, {
    this.fixture = 'test/fixtures/lyrics.mp3',
  });

  final Directory directory;
  final String fixture;
  final Map<String, String> downloadedPaths = {};
  final Map<String, Completer<String>> downloadDone = {};
  final Map<String, Completer<void>> finalizeStarted = {};
  final Map<String, Completer<void>> finalizeGates = {};
  Future<String?> Function(String path, Future<String?> Function() real)?
  onStamp;
  int deleteFileCalls = 0;
  int writeMetadataCalls = 0;

  @override
  Future<Directory> downloadDir() async => directory;

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    final ext = fixture.split('.').last;
    final file = await File(
      fixture,
    ).copy('${directory.path}${Platform.pathSeparator}${song.hash}.$ext');
    onProgress(1, 1);
    downloadedPaths[song.hash] = file.path;
    final done = downloadDone[song.hash];
    if (done != null && !done.isCompleted) done.complete(file.path);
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
    writeMetadataCalls++;
    final started = finalizeStarted[song.hash];
    if (started != null && !started.isCompleted) started.complete();
    final gate = finalizeGates[song.hash];
    if (gate != null) await gate.future;
    return super.writeDownloadMetadata(
      filePath: filePath,
      sourcePath: sourcePath,
      song: song,
      lyricsText: lyricsText,
      saveLyricsFile: saveLyricsFile,
    );
  }

  @override
  Future<String?> downloadStamp(String path) async {
    if (onStamp != null) {
      return onStamp!(path, () => super.downloadStamp(path));
    }
    return super.downloadStamp(path);
  }

  @override
  Future<void> deleteFile(String path) async {
    deleteFileCalls++;
    return super.deleteFile(path);
  }
}

class _HttpDownloadService extends DownloadService {
  _HttpDownloadService(this.directory);

  final Directory directory;
  Future<String?> Function(String path, Future<String?> Function() real)?
  onStamp;
  int deleteFileCalls = 0;

  @override
  Future<Directory> downloadDir() async => directory;

  @override
  Future<String?> downloadStamp(String path) async {
    if (onStamp != null) {
      return onStamp!(path, () => super.downloadStamp(path));
    }
    return super.downloadStamp(path);
  }

  @override
  Future<void> deleteFile(String path) async {
    deleteFileCalls++;
    return super.deleteFile(path);
  }
}

class _HttpApi extends MusicApi {
  _HttpApi(this.audioUrl) : super(ApiClient());

  final String audioUrl;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: audioUrl, hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async => Song(
    id: song.id,
    title: song.title,
    artist: song.artist,
    hash: song.hash,
    albumName: '重试专辑',
    albumId: 'album',
  );

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [
    LyricLine(time: Duration(seconds: 1), text: '重试歌词'),
  ];
}

class _SymlinkReturningDownloadService extends DownloadService {
  _SymlinkReturningDownloadService(this.directory, this.linkPath);

  final Directory directory;
  final String linkPath;
  int deleteFileCalls = 0;

  @override
  Future<Directory> downloadDir() async => directory;

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    onProgress(1, 1);
    return linkPath;
  }

  @override
  Future<void> deleteFile(String path) async {
    deleteFileCalls++;
    return super.deleteFile(path);
  }
}

Future<List<int>> _replaceSameSizeAndMtime(File target) async {
  final time = await target.lastModified();
  final original = await target.readAsBytes();
  final replacement = List<int>.from(original);
  replacement[replacement.length - 1] ^= 0x5a;
  await target.writeAsBytes(replacement, flush: true);
  await target.setLastModified(time);
  return replacement;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const song = Song(id: 's1', hash: 'pending_song', title: '测试曲', artist: '歌手');

  late Directory root;
  late Directory dir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ka_pending_ownership_');
    dir = await Directory('${root.path}${Platform.pathSeparator}downloads').create();
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': dir.path,
    });
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  group('R02 待发布阶段取消保护', () {
    test('等待标签并发槽期间被同长度同时间替换，取消保留替换文件与外部歌词且不破坏三路上限', () async {
      final api = _ControlledApi()..threeMetadataActive = Completer<void>();
      final service = _HookedDownloadService(dir);
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setSaveLyricsFile(true);

      final songs = [
        for (var i = 0; i < 4; i++)
          Song(id: 'slot_$i', hash: 'slot_$i', title: '歌曲$i', artist: '歌手'),
      ];
      final releaseAll = Completer<void>();
      for (final item in songs) {
        api.detailGates[item.hash] = releaseAll;
        service.downloadDone[item.hash] = Completer<String>();
      }

      final batch = await controller.enqueueBatch(songs, AudioQuality.standard);
      expect(batch.enqueued, 4);
      await api.threeMetadataActive!.future;
      await Future.wait(service.downloadDone.values.map((c) => c.future));

      final waiting = songs.singleWhere(
        (item) => !api.activeDetailHashes.contains(item.hash),
      );
      final waitingFile = File(service.downloadedPaths[waiting.hash]!);
      final replacement = await _replaceSameSizeAndMtime(waitingFile);
      final externalLrc = await File(
        DownloadMetadataWriter.lyricsFilePath(waitingFile.path),
      ).writeAsString('外部自备歌词');

      await controller.cancelDownload(waiting);
      // 等待槽位取消后立即释放且不等待其余三首；释放其余三首后正常完成。
      final done = Completer<void>();
      controller.addListener(() {
        if (!done.isCompleted && controller.downloadedSongs.length == 3) {
          done.complete();
        }
      });
      releaseAll.complete();
      await done.future;

      expect(api.peakMetadata, 3);
      expect(service.deleteFileCalls, 0);
      expect(controller.entryFor(waiting), isNull);
      expect(await waitingFile.readAsBytes(), replacement);
      expect(await externalLrc.readAsString(), '外部自备歌词');
      expect(
        dir
            .listSync()
            .where((e) => e.uri.pathSegments.last.startsWith('.'))
            .toList(),
        isEmpty,
      );
    });

    for (final stage in ['songDetail', 'lyrics', 'writeMetadata']) {
      test('在 $stage 阶段被外部替换后取消，逐字节保留替换文件及外部歌词', () async {
        final api = _ControlledApi();
        final service = _HookedDownloadService(dir);
        addTearDown(service.dispose);
        final controller = DownloadController(service, api);
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.setSaveLyricsFile(true);

        final started = Completer<void>();
        final gate = Completer<void>();
        if (stage == 'songDetail') {
          api.detailStarted[song.hash] = started;
          api.detailGates[song.hash] = gate;
        } else if (stage == 'lyrics') {
          api.lyricsStarted[song.hash] = started;
          api.lyricsGates[song.hash] = gate;
        } else {
          service.finalizeStarted[song.hash] = started;
          service.finalizeGates[song.hash] = gate;
        }

        final job = controller.download(song, AudioQuality.standard);
        await started.future;

        final target = File(service.downloadedPaths[song.hash]!);
        final replacement = await _replaceSameSizeAndMtime(target);
        final externalLrc = await File(
          DownloadMetadataWriter.lyricsFilePath(target.path),
        ).writeAsString('用户歌词-$stage');

        await controller.cancelDownload(song);
        gate.complete();
        await job;

        expect(service.deleteFileCalls, 0);
        expect(controller.entryFor(song), isNull);
        expect(await target.readAsBytes(), replacement);
        expect(await externalLrc.readAsString(), '用户歌词-$stage');
      });
    }

    test('无外部替换时在 songDetail 阶段取消会彻底清掉属于任务的文件', () async {
      final api = _ControlledApi();
      final service = _HookedDownloadService(dir);
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();

      final started = Completer<void>();
      final gate = Completer<void>();
      api.detailStarted[song.hash] = started;
      api.detailGates[song.hash] = gate;

      final job = controller.download(song, AudioQuality.standard);
      await started.future;
      await controller.cancelDownload(song);
      gate.complete();
      await job;

      expect(controller.downloadEntries, isEmpty);
      expect(dir.listSync(), isEmpty);
    });

    for (final mode in ['cancel', 'statError', 'externalReplaceThenCancel']) {
      test('rename 落盘后在后续 stat 阶段触发 $mode，归属已推进且清理或保留均正确', () async {
        final audioBytes = await File('test/fixtures/lyrics.mp3').readAsBytes();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final previousOverrides = HttpOverrides.current;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        HttpOverrides.global = null;
        server.listen((req) async {
          req.response.contentLength = audioBytes.length;
          req.response.add(audioBytes);
          await req.response.close();
        });

        final service = _HttpDownloadService(dir);
        addTearDown(service.dispose);
        final controller = DownloadController(
          service,
          _HttpApi('http://127.0.0.1:${server.port}/track.mp3'),
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        final expectedTargetPath =
            '${dir.path}${Platform.pathSeparator}${service.fileNameFor(song, AudioQuality.standard)}';
        var triggered = false;
        List<int>? externalBytes;

        await IOOverrides.runZoned(
          () async {
            await controller.download(song, AudioQuality.standard);
          },
          stat: (path) async {
            final real = FileStat.statSync(path);
            if (!triggered &&
                path == expectedTargetPath &&
                real.type == FileSystemEntityType.file &&
                real.size > audioBytes.length) {
              triggered = true;
              if (mode == 'cancel') {
                await controller.cancelDownload(song);
              } else if (mode == 'statError') {
                throw FileSystemException(
                  'simulated post-rename stat failure',
                  path,
                );
              } else {
                externalBytes = await _replaceSameSizeAndMtime(File(path));
                await controller.cancelDownload(song);
              }
            }
            return real;
          },
        );

        expect(triggered, isTrue);
        if (mode == 'statError') {
          expect(controller.entryFor(song)?.status, DownloadStatus.failed);
          expect(dir.listSync(), isEmpty);
        } else if (mode == 'cancel') {
          expect(controller.entryFor(song), isNull);
          expect(dir.listSync(), isEmpty);
        } else {
          expect(controller.entryFor(song), isNull);
          final target = File(expectedTargetPath);
          expect(await target.readAsBytes(), externalBytes);
          expect(
            dir
                .listSync()
                .where((e) => e.uri.pathSegments.last.startsWith('.'))
                .toList(),
            isEmpty,
          );
        }
      });
    }
  });

  group('R03 待发布阶段外部替换不改写、不认领、不误删', () {
    test('等待标签并发槽期间被外部替换后正常结束，不改写替换文件且不认领发布', () async {
      final api = _ControlledApi()..threeMetadataActive = Completer<void>();
      final service = _HookedDownloadService(dir);
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setSaveLyricsFile(true);

      final songs = [
        for (var i = 0; i < 4; i++)
          Song(
            id: 'r03_slot_$i',
            hash: 'r03_slot_$i',
            title: '曲$i',
            artist: '歌手',
          ),
      ];
      final releaseAll = Completer<void>();
      for (final item in songs) {
        api.detailGates[item.hash] = releaseAll;
        service.downloadDone[item.hash] = Completer<String>();
      }

      await controller.enqueueBatch(songs, AudioQuality.standard);
      await api.threeMetadataActive!.future;
      await Future.wait(service.downloadDone.values.map((c) => c.future));

      final waiting = songs.singleWhere(
        (item) => !api.activeDetailHashes.contains(item.hash),
      );
      final waitingFile = File(service.downloadedPaths[waiting.hash]!);
      final replacement = await _replaceSameSizeAndMtime(waitingFile);
      final externalLrc = await File(
        DownloadMetadataWriter.lyricsFilePath(waitingFile.path),
      ).writeAsString('等待槽外部歌词');

      final settled = Completer<void>();
      controller.addListener(() {
        if (!settled.isCompleted &&
            controller.downloadedSongs.length == 3 &&
            controller.entryFor(waiting)?.status == DownloadStatus.failed) {
          settled.complete();
        }
      });
      releaseAll.complete();
      await settled.future;

      expect(api.peakMetadata, 3);
      expect(controller.isDownloaded(waiting), isFalse);
      expect(await waitingFile.readAsBytes(), replacement);
      expect(await externalLrc.readAsString(), '等待槽外部歌词');
      await controller.clearAllDownloads();
      expect(await waitingFile.readAsBytes(), replacement);
      expect(await externalLrc.readAsString(), '等待槽外部歌词');
    });
    for (final stage in [
      'songDetail',
      'lyrics',
      'writeMetadata',
      'downloadStamp',
    ]) {
      test('在 $stage 阶段被外部替换后正常结束，不写标签、不认领，单删与清空均保留原字节', () async {
        final api = _ControlledApi();
        final service = _HookedDownloadService(dir);
        addTearDown(service.dispose);
        final controller = DownloadController(service, api);
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.setSaveLyricsFile(true);

        final started = Completer<void>();
        final gate = Completer<void>();
        if (stage == 'songDetail') {
          api.detailStarted[song.hash] = started;
          api.detailGates[song.hash] = gate;
        } else if (stage == 'lyrics') {
          api.lyricsStarted[song.hash] = started;
          api.lyricsGates[song.hash] = gate;
        } else if (stage == 'writeMetadata') {
          service.finalizeStarted[song.hash] = started;
          service.finalizeGates[song.hash] = gate;
        } else {
          service.onStamp = (path, real) async {
            if (!started.isCompleted) started.complete();
            await gate.future;
            return real();
          };
        }

        final job = controller.download(song, AudioQuality.standard);
        await started.future;

        final target = File(service.downloadedPaths[song.hash]!);
        final replacement = await _replaceSameSizeAndMtime(target);
        final lrcFile = File(
          DownloadMetadataWriter.lyricsFilePath(target.path),
        );
        if (stage != 'downloadStamp') {
          await lrcFile.writeAsString('外部歌词-$stage');
        }

        gate.complete();
        await job;

        expect(controller.isDownloaded(song), isFalse);
        expect(controller.entryFor(song)?.status, DownloadStatus.failed);
        expect(await target.readAsBytes(), replacement);
        if (stage != 'downloadStamp') {
          expect(await lrcFile.readAsString(), '外部歌词-$stage');
        } else {
          // downloadStamp 阶段前由任务独占写入的未改动 LRC 应随失败回收，避免残留。
          expect(await lrcFile.exists(), isFalse);
        }

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('ka_music_downloads_index'), isNull);

        await controller.rescanDownloads();
        expect(controller.downloadEntries.any((e) => e.discovered), isTrue);
        await controller.deleteDownload(song);
        await controller.clearAllDownloads();
        expect(await target.readAsBytes(), replacement);
        expect(
          dir
              .listSync()
              .where((e) => e.uri.pathSegments.last.startsWith('.'))
              .toList(),
          isEmpty,
        );
      });
    }

    test('标签写入获取封面异步间隙被外部替换，不覆盖替换文件且不遗留临时文件', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final previousOverrides = HttpOverrides.current;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      HttpOverrides.global = null;

      final coverRequested = Completer<void>();
      final releaseCover = Completer<void>();
      server.listen((req) async {
        if (!coverRequested.isCompleted) coverRequested.complete();
        await releaseCover.future;
        req.response.statusCode = 200;
        req.response.add(_coverPng);
        await req.response.close();
      });

      final api = _ControlledApi(
        coverUrl: 'http://127.0.0.1:${server.port}/cover.png',
      );
      final service = _HookedDownloadService(dir);
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setSaveLyricsFile(true);

      final job = controller.download(song, AudioQuality.standard);
      await coverRequested.future;

      final target = File(service.downloadedPaths[song.hash]!);
      final replacement = await File('test/fixtures/lyrics.flac').readAsBytes();
      await target.writeAsBytes(replacement, flush: true);

      releaseCover.complete();
      await job;

      expect(controller.isDownloaded(song), isFalse);
      expect(controller.entryFor(song)?.status, DownloadStatus.failed);
      expect(await target.readAsBytes(), replacement);
      expect(
        await File(DownloadMetadataWriter.lyricsFilePath(target.path)).exists(),
        isFalse,
      );
      expect(
        dir
            .listSync()
            .where((e) => e.uri.pathSegments.last.startsWith('.'))
            .toList(),
        isEmpty,
      );
    });

    test('待发布路径被替换为指向用户文件的符号链接时，不写入、不认领、不删除目标', () async {
      final externalAudio = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${root.path}${Platform.pathSeparator}user_owned.mp3');
      final originalExternalBytes = await externalAudio.readAsBytes();

      final api = _ControlledApi();
      final service = _HookedDownloadService(dir);
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();

      final started = Completer<void>();
      final gate = Completer<void>();
      api.detailStarted[song.hash] = started;
      api.detailGates[song.hash] = gate;

      final job = controller.download(song, AudioQuality.standard);
      await started.future;

      final target = File(service.downloadedPaths[song.hash]!);
      await target.delete();
      await Link(target.path).create(externalAudio.path);

      gate.complete();
      await job;

      expect(controller.isDownloaded(song), isFalse);
      expect(controller.entryFor(song)?.status, DownloadStatus.failed);
      expect(
        await FileSystemEntity.type(target.path, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(await externalAudio.readAsBytes(), originalExternalBytes);
    });
  });

  group('R09 标签后失败回收与重试无重复', () {
    for (final mode in ['throw', 'null']) {
      test(
        'downloadStamp 在标签后${mode == "throw" ? "抛错" : "返回空"}，清理受管文件与 LRC，重试后仅留一份文件',
        () async {
          final audioBytes = await File(
            'test/fixtures/lyrics.mp3',
          ).readAsBytes();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          final previousOverrides = HttpOverrides.current;
          addTearDown(() => HttpOverrides.global = previousOverrides);
          HttpOverrides.global = null;
          server.listen((req) async {
            req.response.contentLength = audioBytes.length;
            req.response.add(audioBytes);
            await req.response.close();
          });

          final service = _HttpDownloadService(dir);
          addTearDown(service.dispose);
          var stampCalls = 0;
          service.onStamp = (path, real) async {
            stampCalls++;
            if (stampCalls == 1) {
              if (mode == 'throw') {
                throw const FileSystemException('simulated stamp failure');
              }
              return null;
            }
            return real();
          };

          final controller = DownloadController(
            service,
            _HttpApi('http://127.0.0.1:${server.port}/track.mp3'),
          );
          addTearDown(controller.dispose);
          await controller.initialize();
          await controller.setSaveLyricsFile(true);

          await controller.download(song, AudioQuality.standard);
          expect(controller.isDownloaded(song), isFalse);
          expect(controller.entryFor(song)?.status, DownloadStatus.failed);
          expect(dir.listSync(), isEmpty);

          await controller.download(song, AudioQuality.standard);
          expect(controller.isDownloaded(song), isTrue);
          final entry = controller.entryFor(song)!;
          final files = dir.listSync().whereType<File>().toList();
          final audioFiles = files
              .where((f) => f.path.endsWith('.mp3'))
              .toList();
          final lrcFiles = files.where((f) => f.path.endsWith('.lrc')).toList();
          expect(audioFiles, hasLength(1));
          expect(lrcFiles, hasLength(1));
          expect(audioFiles.single.path, entry.filePath);
          expect(readMetadata(audioFiles.single).album, '重试专辑');
          expect(await lrcFiles.single.readAsString(), '[00:01.00]重试歌词\n');
        },
      );
    }

    test('downloadStamp 失败前用户已有外部歌词或改动受管歌词时，清理受管音频但保留歌词', () async {
      final api = _ControlledApi();
      final service = _HookedDownloadService(dir);
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.setSaveLyricsFile(true);

      service.onStamp = (path, real) async {
        final lrc = File(DownloadMetadataWriter.lyricsFilePath(path));
        expect(await lrc.exists(), isTrue);
        await lrc.writeAsString('用户后来改写的歌词');
        throw const FileSystemException('stamp failed after lrc edit');
      };

      await controller.download(song, AudioQuality.standard);
      expect(controller.entryFor(song)?.status, DownloadStatus.failed);
      final audio = File(service.downloadedPaths[song.hash]!);
      final lrc = File(DownloadMetadataWriter.lyricsFilePath(audio.path));
      expect(await audio.exists(), isFalse);
      expect(await lrc.readAsString(), '用户后来改写的歌词');
    });

    test('传输返回无法证明归属的符号链接路径时，失败与取消均宁可保留而不调用 deleteFile', () async {
      final externalAudio = await File(
        'test/fixtures/lyrics.mp3',
      ).copy('${root.path}${Platform.pathSeparator}unprovable_target.mp3');
      final originalBytes = await externalAudio.readAsBytes();
      final linkPath = '${dir.path}${Platform.pathSeparator}unprovable.mp3';
      await Link(linkPath).create(externalAudio.path);

      final service = _SymlinkReturningDownloadService(dir, linkPath);
      addTearDown(service.dispose);
      final controller = DownloadController(service, _ControlledApi());
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.download(song, AudioQuality.standard);
      expect(controller.entryFor(song)?.status, DownloadStatus.failed);
      expect(service.deleteFileCalls, 0);
      expect(
        await FileSystemEntity.type(linkPath, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(await externalAudio.readAsBytes(), originalBytes);
    });

    test('不支持内嵌标签的音频完成时仍生成完整 SHA-256 归属，替换时拒绝认领并保留原字节', () async {
      final rawUnsupported = utf8.encode('unsupported audio stream payload');
      final unsupportedFixture = File('${root.path}${Platform.pathSeparator}sample.m4a');
      await unsupportedFixture.writeAsBytes(rawUnsupported, flush: true);

      final api = _ControlledApi();
      final service = _HookedDownloadService(
        dir,
        fixture: unsupportedFixture.path,
      );
      addTearDown(service.dispose);
      final controller = DownloadController(service, api);
      addTearDown(controller.dispose);
      await controller.initialize();

      const okTrack = Song(
        id: 'm4a_ok',
        hash: 'm4a_ok',
        title: '无标签格式',
        artist: '歌手',
      );
      await controller.download(okTrack, AudioQuality.standard);
      final entry = controller.entryFor(okTrack)!;
      expect(entry.status, DownloadStatus.downloaded);
      expect(entry.ownership?.audio, isNotNull);
      expect(await File(entry.filePath!).readAsBytes(), rawUnsupported);
      await controller.deleteDownload(okTrack);
      expect(await File(entry.filePath!).exists(), isFalse);

      const swappedTrack = Song(
        id: 'm4a_swap',
        hash: 'm4a_swap',
        title: '被替换格式',
        artist: '歌手',
      );
      final started = Completer<void>();
      final gate = Completer<void>();
      service.finalizeStarted[swappedTrack.hash] = started;
      service.finalizeGates[swappedTrack.hash] = gate;

      final job = controller.download(swappedTrack, AudioQuality.standard);
      await started.future;
      final target = File(service.downloadedPaths[swappedTrack.hash]!);
      final replacement = await _replaceSameSizeAndMtime(target);
      gate.complete();
      await job;

      expect(controller.isDownloaded(swappedTrack), isFalse);
      expect(controller.entryFor(swappedTrack)?.status, DownloadStatus.failed);
      expect(await target.readAsBytes(), replacement);
      expect(
        dir
            .listSync()
            .where((e) => e.uri.pathSegments.last.startsWith('.'))
            .toList(),
        isEmpty,
      );
    });

    test('正常 MP3 与 FLAC 下载保留标签与受管歌词，同时保留外部已有歌词', () async {
      for (final fixture in [
        'test/fixtures/lyrics.mp3',
        'test/fixtures/lyrics.flac',
      ]) {
        final subDir = await Directory(
          '${root.path}${Platform.pathSeparator}normal_${fixture.endsWith(".flac") ? "flac" : "mp3"}',
        ).create();
        SharedPreferences.setMockInitialValues({
          'settings.custom_download_dir': subDir.path,
        });
        final api = _ControlledApi();
        final service = _HookedDownloadService(subDir, fixture: fixture);
        addTearDown(service.dispose);
        final controller = DownloadController(service, api);
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.setSaveLyricsFile(true);

        final ext = fixture.split('.').last;
        final track = Song(
          id: 'ok_$ext',
          hash: 'ok_$ext',
          title: '正常歌曲',
          artist: '歌手',
        );
        await controller.download(track, AudioQuality.standard);

        final entry = controller.entryFor(track)!;
        expect(entry.status, DownloadStatus.downloaded);
        final audioFile = File(entry.filePath!);
        final tags = readMetadata(audioFile);
        expect(tags.album, '隔离校验专辑');
        expect(tags.lyrics, '[00:02.00]受管测试歌词\n');
        final lrcFile = File(
          DownloadMetadataWriter.lyricsFilePath(audioFile.path),
        );
        expect(await lrcFile.readAsString(), '[00:02.00]受管测试歌词\n');
        expect(
          subDir
              .listSync()
              .where((e) => e.uri.pathSegments.last.startsWith('.'))
              .toList(),
          isEmpty,
        );

        await controller.deleteDownload(track);
        expect(await audioFile.exists(), isFalse);
        expect(await lrcFile.exists(), isFalse);
      }
    });
  });
}
