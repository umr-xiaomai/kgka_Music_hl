import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
    Uint8List? coverBytes,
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
      coverBytes: coverBytes,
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

  test('批量删除保护共享音频与跨格式共享 .lrc 直到最后一条记录移除', () async {
    final root = await Directory.systemTemp.createTemp('ka_controller_shared_');
    addTearDown(() => root.delete(recursive: true));
    final sharedAudio = await _fixture('${root.path}/shared.mp3');
    final mp3Audio = await _fixture('${root.path}/pair.mp3');
    final flacAudio = await _fixture('${root.path}/pair.flac');
    final sharedLrc = File('${root.path}/pair.lrc');
    await sharedLrc.writeAsString('[00:00.00]lyric');

    const songShared1 = Song(
      id: 's1',
      hash: 'shared-1',
      title: '共享1',
      artist: '歌手',
    );
    const songShared2 = Song(
      id: 's2',
      hash: 'shared-2',
      title: '共享2',
      artist: '歌手',
    );
    const songMp3 = Song(
      id: 'p1',
      hash: 'pair-mp3',
      title: '双格式MP3',
      artist: '歌手',
    );
    const songFlac = Song(
      id: 'p2',
      hash: 'pair-flac',
      title: '双格式FLAC',
      artist: '歌手',
    );

    final service = _RootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        _downloadRow(songShared1, sharedAudio.path),
        _downloadRow(songShared2, sharedAudio.path),
        _downloadRow(songMp3, mp3Audio.path),
        _downloadRow(songFlac, flacAudio.path),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    // Deleting one of two entries sharing the same audio keeps the file on disk.
    expect(await controller.deleteDownload(songShared1), isFalse);
    expect(await sharedAudio.exists(), isTrue);

    // Deleting the .mp3 entry keeps pair.lrc because pair.flac still references it.
    expect(await controller.deleteDownload(songMp3), isTrue);
    expect(await mp3Audio.exists(), isFalse);
    expect(await sharedLrc.exists(), isTrue);

    // Deleting the remaining .flac entry removes both pair.flac and pair.lrc.
    expect(await controller.deleteDownload(songFlac), isTrue);
    expect(await flacAudio.exists(), isFalse);
    expect(await sharedLrc.exists(), isFalse);
  });

  test('批量清空对符号链接目录别名仍保护共享音频与歌词', () async {
    final base = await Directory.systemTemp.createTemp('ka_controller_sym_');
    addTearDown(() => base.delete(recursive: true));
    final realDir = await Directory('${base.path}/real').create();
    final linkDir = Link('${base.path}/alias');
    try {
      await linkDir.create(realDir.path);
    } on FileSystemException {
      return;
    }

    final audio = await _fixture('${realDir.path}/track.mp3');
    final aliasAudioPath = '${linkDir.path}/track.mp3';
    const songA = Song(id: 'a', hash: 'sym-a', title: '曲A', artist: '歌手');
    const songB = Song(id: 'b', hash: 'sym-b', title: '曲B', artist: '歌手');

    final service = _RootService(realDir);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        _downloadRow(songA, audio.path),
        _downloadRow(songB, aliasAudioPath),
      ]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(await controller.deleteDownload(songA), isFalse);
    expect(await audio.exists(), isTrue);
  });

  test('downloadStamp 不含 ctime 并兼容旧 3 段索引，外部替换后暂停线上关联且不误删', () async {
    final root = await Directory.systemTemp.createTemp('ka_stamp_refresh_');
    addTearDown(() => root.delete(recursive: true));
    final file = await _fixture('${root.path}/a.mp3');
    final fixedMtime = DateTime.utc(2026, 6, 1, 12);
    await file.setLastModified(fixedMtime);
    final originalBytes = await file.readAsBytes();
    final service = _ScanningRootService(root);
    addTearDown(service.dispose);

    final stamp = await service.downloadStamp(file.path);
    expect(stamp, isNotNull);
    expect(stamp!.split(':'), hasLength(2));

    // 模拟旧版 3 段式 stamp（含变化的 ctime），初始化重扫后平滑写回 2 段式。
    final legacyStamp = '$stamp:999999999';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([
        {..._downloadRow(_a, file.path), 'playbackStamp': legacyStamp},
      ]),
    );

    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.partialScan, isFalse);
    expect(controller.hasMissingDownloads, isFalse);
    expect(controller.isDownloaded(_a), isTrue);
    expect(controller.entryFor(_a)?.discovered, isFalse);
    expect(await controller.localPathFor(_a, _quality), file.path);

    final savedAfterInit =
        jsonDecode(prefs.getString('ka_music_downloads_index') ?? '[]') as List;
    expect(
      (savedAfterInit.single as Map<String, dynamic>)['playbackStamp'],
      stamp,
    );

    // 外部替换或修改文件后，点播与重扫均暂停线上关联并转只读发现，单删或清空不得误删该文件。
    final updatedBytes = [...originalBytes, 0, 0];
    await file.writeAsBytes(updatedBytes);
    expect(await controller.localPathFor(_a, _quality), isNull);
    expect(controller.hasMissingDownloads, isTrue);
    expect(controller.partialScan, isFalse);

    await controller.rescanDownloads();
    expect(controller.partialScan, isFalse);
    expect(controller.hasMissingDownloads, isTrue);
    expect(controller.hasReplacedDownloads, isTrue);
    expect(controller.isDownloaded(_a), isFalse);
    expect(controller.downloadEntries.single.discovered, isTrue);
    expect(await controller.deleteDownload(_a), isFalse);
    expect(await controller.clearAllDownloads(), 0);
    expect(await file.readAsBytes(), updatedBytes);

    // 恢复原文件与修改时间后重扫，可恢复原线上关联。
    await file.writeAsBytes(originalBytes);
    await file.setLastModified(fixedMtime);
    await controller.rescanDownloads();
    expect(controller.hasMissingDownloads, isFalse);
    expect(controller.isDownloaded(_a), isTrue);
    expect(await controller.localPathFor(_a, _quality), file.path);
  });

  test('外部删除的下载文件单独计为缺失而非读取异常，清空下载保留暂不可用记录，独立清理仅移除索引', () async {
    final root = await Directory.systemTemp.createTemp('ka_missing_prune_');
    addTearDown(() => root.delete(recursive: true));
    final keep = await _fixture('${root.path}/keep.mp3');
    final gone = await _fixture('${root.path}/gone.mp3');
    final unrelated = await File(
      '${root.path}/note.txt',
    ).writeAsString('keep-me');
    final service = _RootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        _downloadRow(_a, keep.path),
        _downloadRow(_b, gone.path),
      ]),
    });
    await gone.delete();

    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.partialScan, isFalse);
    expect(controller.hasMissingDownloads, isTrue);
    expect(controller.missingDownloadCount, 1);
    expect(controller.isDownloaded(_a), isTrue);
    expect(controller.isDownloaded(_b), isFalse);

    // 按 ADR 0001，清空下载只处理已完成记录，保留暂不可用记录供恢复重查或单独清理。
    expect(await controller.clearAllDownloads(), 0);
    expect(await keep.exists(), isFalse);
    expect(controller.isDownloaded(_a), isFalse);
    expect(controller.hasMissingDownloads, isTrue);
    expect(controller.missingDownloadCount, 1);

    final removed = await controller.pruneUnavailableDownloads();
    expect(removed, 1);
    expect(controller.hasMissingDownloads, isFalse);
    expect(controller.missingDownloadCount, 0);
    expect(await unrelated.readAsString(), 'keep-me');

    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString('ka_music_downloads_index') ?? '[]'),
      isEmpty,
    );
  });

  test('点播校验维持 400ms 超时，批量重扫使用更长超时避免慢存储误报部分扫描', () async {
    final root = await Directory.systemTemp.createTemp('ka_slow_rescan_');
    addTearDown(() => root.delete(recursive: true));
    final file = await _fixture('${root.path}/slow.mp3');
    final service = _SlowStampService(
      root,
      delay: const Duration(milliseconds: 550),
    );
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([_downloadRow(_a, file.path)]),
    });
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.partialScan, isFalse);
    expect(controller.hasMissingDownloads, isFalse);
    expect(controller.isDownloaded(_a), isTrue);

    // 点播查询 400ms 超时应快速返回 null 回退网络，且不把文件标为缺失。
    expect(await controller.localPathFor(_a, _quality), isNull);
    expect(controller.isDownloaded(_a), isTrue);
    expect(controller.hasMissingDownloads, isFalse);
  });

  test('Android 11+ 公共存储目录重扫权限检测与申请逻辑准确区分版本与目录', () async {
    expect(
      DownloadService.isAndroidPublicStoragePath(
        '/storage/emulated/0/Download/KA Music',
      ),
      isTrue,
    );
    expect(DownloadService.isAndroidPublicStoragePath('/sdcard/Music'), isTrue);
    expect(
      DownloadService.isAndroidPublicStoragePath(
        '/storage/emulated/0/Android/data/com.example.app/files',
      ),
      isFalse,
    );

    SharedPreferences.setMockInitialValues({});
    var requestCalls = 0;
    var granted = false;

    final android13 = DownloadService(
      androidSdkIntProvider: () async => 33,
      isAndroidOverride: true,
      hasManageExternalStorageOverride: () async => granted,
      requestManageExternalStorageOverride: () async {
        requestCalls++;
        granted = true;
        return true;
      },
    );
    addTearDown(android13.dispose);
    expect(await android13.needsAllFilesAccessForRescan(), isTrue);
    expect(await android13.requestPublicStoragePermission(), isTrue);
    expect(requestCalls, 1);
    expect(await android13.needsAllFilesAccessForRescan(), isFalse);

    final android10 = DownloadService(
      androidSdkIntProvider: () async => 29,
      isAndroidOverride: true,
      hasManageExternalStorageOverride: () async => false,
    );
    addTearDown(android10.dispose);
    expect(await android10.needsAllFilesAccessForRescan(), isFalse);

    final desktop = DownloadService(
      androidSdkIntProvider: () async => 33,
      isAndroidOverride: false,
      hasManageExternalStorageOverride: () async => false,
    );
    addTearDown(desktop.dispose);
    expect(await desktop.needsAllFilesAccessForRescan(), isFalse);
  });
}

class _ScanningRootService extends _RootService {
  _ScanningRootService(super.root);

  @override
  Future<DownloadScan> discover(Set<String> known) =>
      scanDownloadFiles({root.path}, known);
}

class _SlowStampService extends _RootService {
  _SlowStampService(super.root, {required this.delay});

  final Duration delay;

  @override
  Future<String?> downloadStamp(String path) async {
    await Future<void>.delayed(delay);
    return super.downloadStamp(path);
  }
}
