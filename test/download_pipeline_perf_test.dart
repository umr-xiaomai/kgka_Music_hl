import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_file_verifier.dart';
import 'package:kgka_music_hl/services/download_index.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_scheduler.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/kugou_quality.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _jsonOk(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

class _FakeSchedulerApi extends MusicApi {
  _FakeSchedulerApi({this.onDetail, this.onLyrics}) : super(ApiClient());

  final Future<Song?> Function(Song song)? onDetail;
  final Future<List<LyricLine>> Function(Song song)? onLyrics;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async =>
      PlayUrl(url: 'https://example.test/${song.hash}.mp3', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async {
    if (onDetail != null) return onDetail!(song);
    return song;
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async {
    if (onLyrics != null) return onLyrics!(song);
    return const [LyricLine(time: Duration(seconds: 1), text: '测试歌词')];
  }
}

class _CapturingDownloadService extends DownloadService {
  _CapturingDownloadService(this.dir, {this.onDownload});

  final Directory dir;
  final Future<void> Function()? onDownload;
  Uint8List? capturedCoverBytes;
  String? capturedLyricsText;
  Song? capturedSong;

  @override
  Future<Directory> downloadDir() async => dir;

  @override
  Future<Directory> playCacheDir() async => dir;

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    if (onDownload != null) await onDownload!();
    final file = File(
      '${dir.path}${Platform.pathSeparator}${song.hash}.part.mp3',
    );
    await File('test/fixtures/lyrics.mp3').copy(file.path);
    onProgress(100, 100);
    return file.path;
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
    capturedCoverBytes = coverBytes;
    capturedLyricsText = lyricsText;
    capturedSong = song;
    final src = sourcePath ?? filePath;
    if (src != filePath) {
      await File(src).copy(filePath);
    }
    return const DownloadMetadataResult(
      tagsWritten: true,
      lyricsEmbedded: true,
      sidecarWritten: false,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Bundle 2: Parallel download metadata pipeline', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('download_pipeline_');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test(
      'detail, lyrics, and cover download start BEFORE transfer completes and coverBytes is forwarded',
      () async {
        final transferGate = Completer<void>();
        final detailStarted = Completer<void>();
        final lyricsStarted = Completer<void>();
        final coverStarted = Completer<void>();
        final coverPayload = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2]);

        const song = Song(
          id: 'p1',
          hash: 'HASH_PIPE_1',
          title: '并行测试',
          artist: '歌手',
          coverUrl: 'https://img.test/cover.jpg',
        );

        final api = _FakeSchedulerApi(
          onDetail: (s) async {
            if (!detailStarted.isCompleted) detailStarted.complete();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            return Song(
              id: s.id,
              hash: s.hash,
              title: s.title,
              artist: s.artist,
              albumName: '丰富专辑',
              coverUrl: s.coverUrl,
            );
          },
          onLyrics: (s) async {
            if (!lyricsStarted.isCompleted) lyricsStarted.complete();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            return const [LyricLine(time: Duration(seconds: 2), text: '并行歌词')];
          },
        );

        final service = _CapturingDownloadService(
          tempDir,
          onDownload: () => transferGate.future,
        );
        final index = DownloadIndex();
        final files = DownloadFileVerifier(service, index);
        final scheduler = DownloadScheduler(
          service,
          api,
          index,
          files,
          onChanged: () {},
          fetchCover: (url) async {
            if (!coverStarted.isCompleted) coverStarted.complete();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            return coverPayload;
          },
        );

        final sw = Stopwatch()..start();
        final done = scheduler.download(song, AudioQuality.standard);

        // Wait until all 3 metadata tasks have started while transfer is still blocked!
        await Future.wait([
          detailStarted.future,
          lyricsStarted.future,
          coverStarted.future,
        ]).timeout(const Duration(seconds: 2));

        // Release transfer after metadata has already overlapped.
        await Future<void>.delayed(const Duration(milliseconds: 60));
        transferGate.complete();
        await done;
        sw.stop();

        expect(service.capturedCoverBytes, coverPayload);
        expect(service.capturedLyricsText, contains('并行歌词'));
        expect(service.capturedSong?.albumName, '丰富专辑');
        // Overlap check: 60ms transfer overlapped with 50ms detail/lyrics/cover -> << 210ms serial.
        expect(sw.elapsedMilliseconds, lessThan(220));
      },
    );

    test(
      'falls back to fetching cover after detail enriches missing coverUrl',
      () async {
        final coverPayload = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
        final fetchedUrls = <String>[];

        const song = Song(
          id: 'p2',
          hash: 'HASH_PIPE_2',
          title: '补全封面',
          artist: '歌手',
          coverUrl: '',
        );

        final api = _FakeSchedulerApi(
          onDetail: (s) async => Song(
            id: s.id,
            hash: s.hash,
            title: s.title,
            artist: s.artist,
            coverUrl: 'https://img.test/enriched.jpg',
          ),
        );
        final service = _CapturingDownloadService(tempDir);
        final index = DownloadIndex();
        final files = DownloadFileVerifier(service, index);
        final scheduler = DownloadScheduler(
          service,
          api,
          index,
          files,
          onChanged: () {},
          fetchCover: (url) async {
            fetchedUrls.add(url);
            return coverPayload;
          },
        );

        await scheduler.download(song, AudioQuality.standard);

        expect(fetchedUrls, ['https://img.test/enriched.jpg']);
        expect(service.capturedCoverBytes, coverPayload);
      },
    );
  });

  group('Bundle 2: Deduplicated /song/url probes & coalesced songDetail', () {
    test(
      'MusicApi.runWithSongUrlProbeCache and resolveKugou eliminate duplicate (hash, quality) probes',
      () async {
        final probeCounts = <String, int>{};

        final client = MockClient((request) async {
          if (request.url.path.endsWith('/song/url')) {
            final hash = request.url.queryParameters['hash'] ?? '';
            final quality = request.url.queryParameters['quality'] ?? '';
            final key = '$hash|$quality';
            probeCounts[key] = (probeCounts[key] ?? 0) + 1;
            if (quality == '128') {
              return _jsonOk({
                'status': 1,
                'url': ['https://cdn.test/$hash-128.mp3'],
                'hash': hash,
              });
            }
            return _jsonOk({'status': 1, 'url': const <String>[]});
          }
          if (request.url.path.endsWith('/privilege/lite')) {
            return _jsonOk({
              'status': 1,
              'data': [
                {
                  'hash': 'H_DUP',
                  'relate_goods': [
                    {'hash': 'H_DUP', 'quality': 'high'},
                    {'hash': 'H_DUP', 'quality': '128'},
                  ],
                },
              ],
            });
          }
          return _jsonOk({'status': 1, 'data': const <String, dynamic>{}});
        });

        final api = MusicApi(ApiClient(client: client));
        const song = Song(
          id: 'd1',
          hash: 'H_DUP',
          title: '去重测试',
          artist: '歌手',
          albumAudioId: '999',
        );

        // 1. Zone-scoped cache deduplicates repeated identical calls.
        await MusicApi.runWithSongUrlProbeCache(() async {
          final a = await api.songUrl(song, quality: AudioQuality.standard);
          final b = await api.songUrl(song, quality: AudioQuality.standard);
          expect(a.url, b.url);
        });
        expect(probeCounts['H_DUP|128'], 1);

        // 2. resolveKugou never repeats any (hash, quality) probe.
        probeCounts.clear();
        final (resolvedUrl, _) = await api.resolveKugou(
          song,
          AudioQuality.lossless,
          allowFallback: true,
        );
        expect(resolvedUrl.url, isNotEmpty);
        for (final entry in probeCounts.entries) {
          expect(
            entry.value,
            1,
            reason: 'Duplicate /song/url probe for ${entry.key}',
          );
        }
      },
    );

    test(
      'MusicApi.songDetail coalesces concurrent calls and runs /privilege/lite + /album/detail in parallel',
      () async {
        final privEntered = Completer<void>();
        final albumEntered = Completer<void>();
        final releaseBoth = Completer<void>();
        var privCalls = 0;
        var albumCalls = 0;

        final client = MockClient((request) async {
          if (request.url.path.endsWith('/privilege/lite')) {
            privCalls++;
            if (!privEntered.isCompleted) privEntered.complete();
            await releaseBoth.future;
            return _jsonOk({
              'status': 1,
              'data': [
                {
                  'hash': 'H_COAL',
                  'album_id': 'ALB_99',
                  'album_audio_id': 'AA_99',
                  'info': {'duration': 210000},
                },
              ],
            });
          }
          if (request.url.path.endsWith('/album/detail')) {
            albumCalls++;
            if (!albumEntered.isCompleted) albumEntered.complete();
            await releaseBoth.future;
            return _jsonOk({
              'status': 1,
              'data': [
                {
                  'album_name': '并行专辑',
                  'sizable_cover': 'https://img.test/{size}/alb.jpg',
                },
              ],
            });
          }
          return _jsonOk({'status': 1, 'data': const <String, dynamic>{}});
        });

        final api = MusicApi(ApiClient(client: client));
        const song = Song(
          id: 'c1',
          hash: 'H_COAL',
          title: '合并详情',
          artist: '歌手',
          albumId: 'ALB_99',
        );

        final f1 = api.songDetail(song);
        final f2 = api.songDetail(song);

        // Both /privilege/lite and /album/detail must be in-flight concurrently!
        await Future.wait([
          privEntered.future,
          albumEntered.future,
        ]).timeout(const Duration(seconds: 2));

        releaseBoth.complete();
        final results = await Future.wait([f1, f2]);

        expect(privCalls, 1);
        expect(albumCalls, 1);
        expect(results[0]?.albumName, '并行专辑');
        expect(results[1]?.albumName, '并行专辑');

        // After completion, in-flight map is cleaned up so a subsequent call runs fresh.
        final f3 = await api.songDetail(song);
        expect(f3?.albumName, '并行专辑');
        expect(privCalls, 2);
        expect(albumCalls, 2);
      },
    );
  });
}
