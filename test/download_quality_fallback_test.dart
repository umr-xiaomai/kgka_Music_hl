import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _QualityApi extends MusicApi {
  _QualityApi() : super(ApiClient());

  final List<AudioQuality> requested = [];
  final Map<AudioQuality, Object> responses = {};
  Completer<void>? gate;
  Completer<void>? entered;
  Completer<Song?>? detail;
  final detailStarted = Completer<void>();
  int detailCalls = 0;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    requested.add(quality);
    if (entered != null && !entered!.isCompleted) entered!.complete();
    if (gate != null) await gate!.future;
    final response = responses[quality];
    if (response is Exception) throw response;
    if (response is PlayUrl) return response;
    return PlayUrl(url: response is String ? response : '', hash: song.hash);
  }

  @override
  Future<Song?> songDetail(Song song) async {
    detailCalls++;
    if (!detailStarted.isCompleted) detailStarted.complete();
    return detail == null ? song : await detail!.future;
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];
}

class _FixtureService extends DownloadService {
  _FixtureService(this.dir);

  final Directory dir;
  final List<AudioQuality> transferred = [];
  int transferCount = 0;

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    transferCount++;
    transferred.add(quality);
    final target = File(
      '${dir.path}${Platform.pathSeparator}'
      '${song.hash}-${quality.apiValue}.mp3',
    );
    await File('test/fixtures/lyrics.mp3').copy(target.path);
    onProgress(1, 1);
    return target.path;
  }

  @override
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
    Uint8List? coverBytes,
  }) async {
    final source = sourcePath ?? filePath;
    if (source != filePath) {
      await File(source).copy(filePath);
    }
    return const DownloadMetadataResult(
      tagsWritten: false,
      lyricsEmbedded: false,
      sidecarWritten: false,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const song = Song(
    id: 'q1',
    title: '音质测试',
    artist: '歌手',
    hash: 'abcdef1234567890',
  );

  late Directory dir;
  late _FixtureService service;
  late _QualityApi api;
  late DownloadController controller;

  Future<void> setUpController() async {
    dir = await Directory.systemTemp.createTemp('ka_quality_');
    service = _FixtureService(dir);
    api = _QualityApi();
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': dir.path,
    });
    controller = DownloadController(service, api);
    await controller.initialize();
  }

  Future<void> waitDownloaded() async {
    for (var i = 0; i < 100; i++) {
      if (controller.entryFor(song)?.status == DownloadStatus.downloaded) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  tearDown(() async {
    controller.dispose();
    service.dispose();
    await dir.delete(recursive: true);
  });

  test('单曲下载无损无地址时逐级降级并用实际档位入库', () async {
    await setUpController();
    api.responses[AudioQuality.lossless] = '';
    api.responses[AudioQuality.high] = Exception('high unavailable');
    api.responses[AudioQuality.standard] = 'https://example.invalid/a.mp3';
    await controller.download(song, AudioQuality.lossless);
    expect(api.requested, [
      AudioQuality.lossless,
      AudioQuality.high,
      AudioQuality.standard,
    ]);
    expect(service.transferred, [AudioQuality.standard]);
    final entry = controller.entryFor(song)!;
    expect(entry.status, DownloadStatus.downloaded);
    expect(entry.quality, AudioQuality.standard);
    expect(entry.filePath, endsWith('-128.mp3'));
  });

  for (final kbps in [null, 128, 192, 256000]) {
    test('无损只返回有损替代且高品无地址时，按有损档位下载 ($kbps)', () async {
      await setUpController();
      api.responses[AudioQuality.lossless] = PlayUrl(
        url: 'https://example.invalid/alternate.mp3',
        hash: song.hash,
        actualFormat: 'mp3',
        actualBr: kbps,
      );
      api.responses[AudioQuality.high] = '';
      await controller.download(song, AudioQuality.lossless);
      final tier = (kbps ?? 0) > 128
          ? AudioQuality.high
          : AudioQuality.standard;
      expect(service.transferred, [tier]);
      expect(controller.entryFor(song)?.quality, tier);
      expect(controller.entryFor(song)?.status, DownloadStatus.downloaded);
    });
  }

  test('批量下载全部档位失败记为失败且不传输', () async {
    await setUpController();
    api.responses[AudioQuality.lossless] = '';
    api.responses[AudioQuality.high] = '';
    api.responses[AudioQuality.standard] = '';
    final result = await controller.enqueueBatch([song], AudioQuality.lossless);
    expect(result.enqueued, 0);
    expect(result.failed, 1);
    expect(service.transferCount, 0);
    expect(controller.entryFor(song)?.status, DownloadStatus.failed);
  });

  test('批量下载同样走降级链并按实际成功档位传输', () async {
    await setUpController();
    api.responses[AudioQuality.lossless] = '';
    api.responses[AudioQuality.high] = 'https://example.invalid/b.mp3';
    final result = await controller.enqueueBatch([song], AudioQuality.lossless);
    expect(result.enqueued, 1);
    expect(result.failed, 0);
    await waitDownloaded();
    expect(service.transferred, [AudioQuality.high]);
    expect(controller.entryFor(song)?.quality, AudioQuality.high);
    expect(controller.entryFor(song)?.status, DownloadStatus.downloaded);
  });

  test('解析地址期间取消不会复活旧任务', () async {
    await setUpController();
    api.gate = Completer<void>();
    api.entered = Completer<void>();
    api.responses[AudioQuality.standard] = 'https://example.invalid/c.mp3';
    final running = controller.download(song, AudioQuality.standard);
    await api.entered!.future;
    await controller.cancelDownload(song);
    api.gate!.complete();
    await running;
    expect(controller.entryFor(song), isNull);
    expect(service.transferCount, 0);
  });

  test('无损只返回 128K 码率且补查失败，仍请求 320K 并按高品入库', () async {
    await setUpController();
    api.responses[AudioQuality.lossless] = PlayUrl(
      hash: song.hash,
      url: 'https://example.invalid/audio',
      actualBr: 128000,
    );
    api.responses[AudioQuality.high] = 'https://example.invalid/high.mp3';
    api.detail = Completer<Song?>();
    final batch = controller.enqueueBatch([song], AudioQuality.lossless);
    await api.detailStarted.future;
    api.detail!.completeError(const SocketException('详情不可用'));
    expect((await batch).enqueued, 1);
    await waitDownloaded();
    expect(api.requested, [AudioQuality.lossless, AudioQuality.high]);
    expect(api.detailCalls, 1);
    expect(service.transferred, [AudioQuality.high]);
    expect(controller.entryFor(song)?.filePath, endsWith('-320.mp3'));
  });

  test('无损返回无码率的 MP3 且高品无地址，继续取标准音质', () async {
    await setUpController();
    api.responses[AudioQuality.lossless] = PlayUrl.fromJson({
      'url': ['https://example.invalid/unknown.mp3'],
    });
    api.responses[AudioQuality.standard] = 'https://example.invalid/128.mp3';
    await controller.download(song, AudioQuality.lossless);
    expect(api.requested, [
      AudioQuality.lossless,
      AudioQuality.high,
      AudioQuality.standard,
    ]);
    expect(service.transferred, [AudioQuality.standard]);
  });

  test('补查高品资源时取消，不再取链或传输', () async {
    await setUpController();
    api.detail = Completer<Song?>();
    api.responses[AudioQuality.high] = 'https://example.invalid/high.mp3';
    final batch = controller.enqueueBatch([song], AudioQuality.lossless);
    await api.detailStarted.future;
    await controller.cancelDownload(song);
    api.detail!.complete(song.copyWith(highHash: 'hq'));
    expect((await batch).cancelled, 1);
    expect(api.requested, [AudioQuality.lossless]);
    expect(service.transferred, isEmpty);
    expect(controller.entryFor(song), isNull);
  });
}
