import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/download_models.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_file_verifier.dart';
import 'package:kgka_music_hl/services/download_index.dart';
import 'package:kgka_music_hl/services/download_metadata_writer.dart';
import 'package:kgka_music_hl/services/download_scheduler.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubApi extends MusicApi {
  _StubApi() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: 'https://example.test/${song.id}', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async => song;

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [
    LyricLine(time: Duration(seconds: 1), text: 'line'),
  ];
}

class _RaceDownloadService extends DownloadService {
  _RaceDownloadService(this.root);

  final Directory root;
  var _downloadCounter = 0;

  Future<int> Function(String path, Future<int> Function() superCall)?
  onFileSize;
  Future<bool> Function(
    String stagedPath,
    String targetPath,
    Future<bool> Function() superCall,
  )?
  onReplace;
  Future<DownloadMetadataResult> Function(
    String filePath,
    Future<DownloadMetadataResult> Function() superCall,
  )?
  onWriteMetadata;

  @override
  Future<Directory> downloadDir() async => root;

  @override
  Future<Directory> playCacheDir() async => root;

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    _downloadCounter++;
    final baseName = fileNameFor(song, quality);
    final dot = baseName.lastIndexOf('.');
    final stem = dot >= 0 ? baseName.substring(0, dot) : baseName;
    final ext = dot >= 0 ? baseName.substring(dot) : '.mp3';
    final name = _downloadCounter == 1
        ? '$stem$ext'
        : '$stem ($_downloadCounter)$ext';
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}${Platform.pathSeparator}$name');
    onProgress(1, 1);
    return file.path;
  }

  @override
  Future<int> fileSize(String path) {
    final hook = onFileSize;
    if (hook != null) {
      return hook(path, () => super.fileSize(path));
    }
    return super.fileSize(path);
  }

  @override
  Future<bool> replaceManagedDownloadFile({
    required String stagedPath,
    required String targetPath,
    FutureOr<bool> Function(String path)? isProtected,
  }) {
    final hook = onReplace;
    if (hook != null) {
      return hook(
        stagedPath,
        targetPath,
        () => super.replaceManagedDownloadFile(
          stagedPath: stagedPath,
          targetPath: targetPath,
          isProtected: isProtected,
        ),
      );
    }
    return super.replaceManagedDownloadFile(
      stagedPath: stagedPath,
      targetPath: targetPath,
      isProtected: isProtected,
    );
  }

  @override
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
    Uint8List? coverBytes,
  }) {
    final hook = onWriteMetadata;
    if (hook != null) {
      return hook(
        filePath,
        () => super.writeDownloadMetadata(
          filePath: filePath,
          sourcePath: sourcePath,
          song: song,
          lyricsText: lyricsText,
          saveLyricsFile: saveLyricsFile,
          coverBytes: coverBytes,
        ),
      );
    }
    return super.writeDownloadMetadata(
      filePath: filePath,
      sourcePath: sourcePath,
      song: song,
      lyricsText: lyricsText,
      saveLyricsFile: saveLyricsFile,
      coverBytes: coverBytes,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const song = Song(id: 's1', hash: 'hash_s1', title: '晴天', artist: '周杰伦');
  const quality = AudioQuality.standard;

  Future<
    ({
      Directory root,
      _RaceDownloadService service,
      DownloadIndex index,
      DownloadScheduler scheduler,
    })
  >
  createHarness({bool saveLyricsFile = false}) async {
    SharedPreferences.setMockInitialValues({
      if (saveLyricsFile) DownloadScheduler.saveLyricsFileKey: true,
    });
    final root = await Directory.systemTemp.createTemp('ka_scheduler_race_');
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });
    final service = _RaceDownloadService(root);
    addTearDown(service.dispose);
    final index = DownloadIndex();
    final files = DownloadFileVerifier(service);
    final scheduler = DownloadScheduler(
      service,
      _StubApi(),
      index,
      files,
      onChanged: () {},
      fetchCover: (_) async => null,
    );
    return (root: root, service: service, index: index, scheduler: scheduler);
  }

  test(
    'successful staged replacement removes staged path from pendingFiles',
    () async {
      final h = await createHarness(saveLyricsFile: true);
      final key = DownloadIndex.keyFor(song);

      await h.scheduler.download(song, quality);
      final originalPath = h.index.downloads[key]!.filePath!;
      expect(h.scheduler.pendingFiles, isEmpty);

      var replaceCalls = 0;
      h.service.onReplace = (staged, target, superCall) {
        replaceCalls++;
        return superCall();
      };

      await h.scheduler.download(song, quality, force: true);

      expect(replaceCalls, greaterThanOrEqualTo(1));
      expect(h.index.downloads[key]?.status, DownloadStatus.downloaded);
      expect(h.index.downloads[key]?.filePath, originalPath);
      expect(h.scheduler.pendingFiles, isEmpty);
    },
  );

  test(
    'failed transfer cleans up pendingFiles and deletes staged file',
    () async {
      final h = await createHarness();
      final key = DownloadIndex.keyFor(song);

      String? failedPath;
      h.service.onFileSize = (path, superCall) async {
        failedPath = path;
        expect(h.scheduler.pendingFiles, contains(path));
        return 0;
      };

      await h.scheduler.download(song, quality);

      expect(failedPath, isNotNull);
      expect(h.index.downloads[key]?.status, DownloadStatus.failed);
      expect(h.scheduler.pendingFiles, isEmpty);
      expect(await File(failedPath!).exists(), isFalse);
    },
  );

  test(
    'cancellation during fileSize never publishes completed state and cleans pendingFiles',
    () async {
      final h = await createHarness();
      final key = DownloadIndex.keyFor(song);

      final entered = Completer<void>();
      final release = Completer<void>();
      String? stagedPath;
      h.service.onFileSize = (path, superCall) async {
        stagedPath = path;
        entered.complete();
        await release.future;
        return superCall();
      };

      final pending = h.scheduler.download(song, quality);
      await entered.future;
      expect(h.scheduler.pendingFiles, contains(stagedPath));

      await h.scheduler.cancelDownload(song);
      release.complete();
      await pending;

      expect(h.index.downloads[key], isNull);
      expect(h.scheduler.pendingFiles, isEmpty);
      expect(await File(stagedPath!).exists(), isFalse);
    },
  );

  test(
    'cancellation during replaceManagedDownloadFile never overwrites completed state and cleans staged lrc and pendingFiles',
    () async {
      final h = await createHarness(saveLyricsFile: true);
      final key = DownloadIndex.keyFor(song);

      await h.scheduler.download(song, quality);
      final originalEntry = h.index.downloads[key]!;
      expect(originalEntry.status, DownloadStatus.downloaded);

      final enteredAudioReplace = Completer<void>();
      final releaseAudioReplace = Completer<void>();
      String? stagedAudioPath;
      h.service.onReplace = (staged, target, superCall) async {
        if (!staged.endsWith('.lrc')) {
          stagedAudioPath = staged;
          enteredAudioReplace.complete();
          await releaseAudioReplace.future;
        }
        return superCall();
      };

      final redownload = h.scheduler.download(song, quality, force: true);
      await enteredAudioReplace.future;
      expect(h.scheduler.pendingFiles, contains(stagedAudioPath));

      await h.scheduler.cancelDownload(song);
      releaseAudioReplace.complete();
      await redownload;

      // Restored original backup entry must not be overwritten by cancelled attempt.
      expect(identical(h.index.downloads[key], originalEntry), isTrue);
      expect(h.scheduler.pendingFiles, isEmpty);
      final stagedLrc = DownloadMetadataWriter.lyricsFilePath(stagedAudioPath!);
      expect(await File(stagedLrc).exists(), isFalse);
    },
  );

  test(
    'cancellation during lyrics replaceManagedDownloadFile never overwrites completed state and cleans pendingFiles',
    () async {
      final h = await createHarness(saveLyricsFile: true);
      final key = DownloadIndex.keyFor(song);

      await h.scheduler.download(song, quality);
      final originalEntry = h.index.downloads[key]!;

      final enteredLrcReplace = Completer<void>();
      final releaseLrcReplace = Completer<void>();
      h.service.onReplace = (staged, target, superCall) async {
        if (staged.endsWith('.lrc')) {
          enteredLrcReplace.complete();
          await releaseLrcReplace.future;
        }
        return superCall();
      };

      final redownload = h.scheduler.download(song, quality, force: true);
      await enteredLrcReplace.future;

      await h.scheduler.cancelDownload(song);
      releaseLrcReplace.complete();
      await redownload;

      expect(identical(h.index.downloads[key], originalEntry), isTrue);
      expect(h.scheduler.pendingFiles, isEmpty);
    },
  );
}
