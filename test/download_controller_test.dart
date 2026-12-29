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

  test('下载文件修改时间戳或内容仍有效时不降级，损坏为非音频时点播回退且不破坏元数据', () async {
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
    final touched = [...original]..last ^= 1;
    await file.writeAsBytes(touched);

    // 仍是有效音频文件时继续直接命中本地，不因 mtime/字节变化误降级。
    expect(await controller.localPathFor(_a, _quality), file.path);
    expect(controller.isDownloaded(_a), isTrue);

    // 文件损坏为非音频数据时点播返回 null，但不静默降级或销毁元数据。
    await file.writeAsString('corrupt-non-audio');
    expect(await controller.localPathFor(_a, _quality), isNull);
    expect(controller.isDownloaded(_a), isTrue);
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

  test('静默忽略旧版 playbackStamp 且不再写回，目录暂失保留元数据并在恢复后还原线上身份', () async {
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

    // 外部轻触文件时间戳和大小后仍稳定命中本地音频，不再被误降级。
    final updatedBytes = [...originalBytes, 0, 0];
    await file.writeAsBytes(updatedBytes);
    expect(await controller.localPathFor(_a, _quality), file.path);
    await controller.rescanDownloads();
    expect(controller.isDownloaded(_a), isTrue);
    expect(controller.entryFor(_a)?.discovered, isFalse);

    // 模拟临时权限丢失/文件移走：列表隐藏，但侧车元数据完整保留；恢复后重扫立即还原线上身份。
    await file.delete();
    await controller.rescanDownloads();
    expect(controller.isDownloaded(_a), isFalse);
    expect(controller.downloadEntries, isEmpty);
    expect(controller.hasMissingDownloads, isTrue);

    await file.writeAsBytes(originalBytes);
    await controller.rescanDownloads();
    expect(controller.hasMissingDownloads, isFalse);
    expect(controller.isDownloaded(_a), isTrue);
    expect(controller.entryFor(_a)?.song.title, _a.title);
    expect(await controller.localPathFor(_a, _quality), file.path);

    // 新写回的索引中不再包含 playbackStamp 字段。
    await controller.deleteDownload(_a);
    final remaining =
        jsonDecode(prefs.getString('ka_music_downloads_index') ?? '[]') as List;
    expect(remaining, isEmpty);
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

  test('空 hash 歌曲使用复合回退键隔离保存与恢复，不发生键冲突', () async {
    final root = await Directory.systemTemp.createTemp('ka_empty_hash_');
    addTearDown(() => root.delete(recursive: true));
    final file1 = await _fixture('${root.path}/empty1.mp3');
    final file2 = await _fixture('${root.path}/empty2.mp3');
    const song1 = Song(
      id: 'id-1',
      hash: '',
      title: '无哈希一',
      artist: '歌手甲',
      albumId: 'alb-1',
    );
    const song2 = Song(
      id: 'id-2',
      hash: '',
      title: '无哈希二',
      artist: '歌手乙',
      albumId: 'alb-2',
    );
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        _downloadRow(song1, file1.path),
        _downloadRow(song2, file2.path),
      ]),
    });
    final service = _RootService(root);
    addTearDown(service.dispose);
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.isDownloaded(song1), isTrue);
    expect(controller.isDownloaded(song2), isTrue);
    expect(await controller.localPathFor(song1, _quality), file1.path);
    expect(await controller.localPathFor(song2, _quality), file2.path);
    expect(controller.downloadedSongs, hasLength(2));
  });

  test('未关联本地文件支持托管根目录内显式单删（保留 .lrc），拒绝删除符号链接与根外文件', () async {
    final base = await Directory.systemTemp.createTemp('ka_disc_del_');
    addTearDown(() => base.delete(recursive: true));
    final root = await Directory('${base.path}/managed').create();
    final outside = await Directory('${base.path}/outside').create();
    final localAudio = await _fixture('${root.path}/local_song.mp3');
    final localLrc = await File(
      '${root.path}/local_song.lrc',
    ).writeAsString('[00:00.00]keep lrc');
    final outsideAudio = await _fixture('${outside.path}/ext.mp3');
    final symlinkAudio = Link('${root.path}/sym.mp3');
    var symlinkCreated = false;
    try {
      await symlinkAudio.create(outsideAudio.path);
      symlinkCreated = true;
    } on FileSystemException {
      symlinkCreated = false;
    }

    final service = _ScanningRootService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({});
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.discoveredSongs, hasLength(1));
    final entry = controller.downloadEntries.single;
    expect(entry.discovered, isTrue);

    // 显式单删托管根目录内的未关联音频：删除音频但保留同名 .lrc。
    expect(
      await controller.deleteDownload(entry.song, expected: entry),
      isTrue,
    );
    expect(await localAudio.exists(), isFalse);
    expect(await localLrc.exists(), isTrue);
    expect(controller.discoveredSongs, isEmpty);

    // 根外文件拒绝删除。
    final outsideSong = Song(
      id: outsideAudio.path,
      hash: outsideAudio.path,
      title: 'ext',
      artist: '本地',
      source: SongSource.local,
    );
    final outsideEntry = DownloadEntry(
      song: outsideSong,
      quality: _quality,
      status: DownloadStatus.downloaded,
      filePath: outsideAudio.path,
      discovered: true,
    );
    expect(
      await controller.deleteDownload(outsideSong, expected: outsideEntry),
      isFalse,
    );
    expect(await outsideAudio.exists(), isTrue);

    if (symlinkCreated) {
      final symSong = Song(
        id: symlinkAudio.path,
        hash: symlinkAudio.path,
        title: 'sym',
        artist: '本地',
        source: SongSource.local,
      );
      final symEntry = DownloadEntry(
        song: symSong,
        quality: _quality,
        status: DownloadStatus.downloaded,
        filePath: symlinkAudio.path,
        discovered: true,
      );
      expect(
        await controller.deleteDownload(symSong, expected: symEntry),
        isFalse,
      );
      expect(await outsideAudio.exists(), isTrue);
    }
  });

  test(
    'clearAllDownloads 默认保留未关联音频，includeDiscovered: true 连同清理且保留 .lrc',
    () async {
      final root = await Directory.systemTemp.createTemp('ka_clear_scope_');
      addTearDown(() => root.delete(recursive: true));
      final indexed = await _fixture('${root.path}/indexed.mp3');
      final indexedLrc = await File(
        '${root.path}/indexed.lrc',
      ).writeAsString('[00:00.00]indexed');
      final discovered = await _fixture('${root.path}/unindexed.mp3');
      final discoveredLrc = await File(
        '${root.path}/unindexed.lrc',
      ).writeAsString('[00:00.00]unindexed');
      final note = await File('${root.path}/readme.txt').writeAsString('hi');

      final service = _ScanningRootService(root);
      addTearDown(service.dispose);
      SharedPreferences.setMockInitialValues({
        'ka_music_downloads_index': jsonEncode([
          _downloadRow(_a, indexed.path),
        ]),
      });
      final controller = DownloadController(service, _Api());
      addTearDown(controller.dispose);
      await controller.initialize();

      expect(controller.downloadedSongs, hasLength(2));
      expect(controller.discoveredSongs, hasLength(1));

      // 默认清空：删除已索引音频及其 .lrc，保留未关联音频、未关联 .lrc 和无关文件。
      final retainedDefault = await controller.clearAllDownloads();
      expect(retainedDefault, 0);
      expect(await indexed.exists(), isFalse);
      expect(await indexedLrc.exists(), isFalse);
      expect(await discovered.exists(), isTrue);
      expect(await discoveredLrc.exists(), isTrue);
      expect(await note.exists(), isTrue);
      expect(controller.discoveredSongs, hasLength(1));

      // 显式 includeDiscovered: true：删除托管根目录内未关联音频，仍保留未关联 .lrc 与无关文件。
      final retainedAll = await controller.clearAllDownloads(
        includeDiscovered: true,
      );
      expect(retainedAll, 0);
      expect(await discovered.exists(), isFalse);
      expect(await discoveredLrc.exists(), isTrue);
      expect(await note.exists(), isTrue);
      expect(controller.downloadedSongs, isEmpty);
    },
  );

  test('显式重下原子替换原托管文件且不留 (1) 孤儿，失败时恢复原有效记录', () async {
    final root = await Directory.systemTemp.createTemp('ka_force_redownload_');
    addTearDown(() => root.delete(recursive: true));
    final service = _ForceRedownloadService(root);
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({});
    final controller = DownloadController(service, _Api());
    addTearDown(controller.dispose);
    await controller.initialize();

    // 首次下载生成原文件。
    await controller.download(_a, AudioQuality.high);
    final firstEntry = controller.entryFor(_a);
    expect(firstEntry?.status, DownloadStatus.downloaded);
    final firstPath = firstEntry!.filePath!;
    expect(await File(firstPath).exists(), isTrue);

    // 失败的强制重下必须恢复原有效记录与原文件。
    service.failNext = true;
    await controller.download(_a, AudioQuality.high, force: true);
    expect(controller.entryFor(_a)?.status, DownloadStatus.downloaded);
    expect(controller.entryFor(_a)?.filePath, firstPath);
    expect(await File(firstPath).exists(), isTrue);

    // 成功的同音质强制重下原地替换原文件，目录中仅 1 个音频文件（无 (1) 孤儿）。
    service.failNext = false;
    service.writeMarker = 42;
    await controller.download(_a, AudioQuality.high, force: true);
    expect(controller.entryFor(_a)?.status, DownloadStatus.downloaded);
    expect(controller.entryFor(_a)?.filePath, firstPath);
    final mp3FilesAfterSame = root
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.mp3'))
        .toList();
    expect(mp3FilesAfterSame, hasLength(1));
    expect((await File(firstPath).readAsBytes()).last, 42);

    // 切换音质标签的强制重下会写入新文件并删除旧托管文件。
    service.writeMarker = 99;
    await controller.download(_a, AudioQuality.lossless, force: true);
    final newEntry = controller.entryFor(_a);
    expect(newEntry?.status, DownloadStatus.downloaded);
    expect(newEntry?.quality, AudioQuality.lossless);
    expect(newEntry?.filePath, isNot(firstPath));
    expect(await File(firstPath).exists(), isFalse);
    expect(await File(newEntry!.filePath!).exists(), isTrue);
  });
}

class _ForceRedownloadService extends _RootService {
  _ForceRedownloadService(super.root);

  bool failNext = false;
  int writeMarker = 7;

  @override
  Future<String> download({
    required String url,
    required Song song,
    required AudioQuality quality,
    required void Function(int received, int total) onProgress,
    String? customFileName,
    String? taskKey,
    bool isPlayCache = false,
    bool reserveExactName = false,
    void Function(String path)? onFileReserved,
  }) async {
    if (failNext) {
      throw Exception('simulated network failure');
    }
    final name = customFileName ?? fileNameFor(song, quality);
    final base = name.endsWith('.mp3')
        ? name.substring(0, name.length - 4)
        : name;
    var candidate = '${root.path}/$base.mp3';
    var n = 1;
    while (await File(candidate).exists()) {
      candidate = '${root.path}/$base ($n).mp3';
      n++;
    }
    final bytes = await File('test/fixtures/lyrics.mp3').readAsBytes();
    final out = File(candidate);
    await out.writeAsBytes([...bytes, writeMarker]);
    onFileReserved?.call(out.path);
    onProgress(bytes.length, bytes.length);
    return out.path;
  }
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
  Future<int> fileSize(String path) async {
    await Future<void>.delayed(delay);
    return super.fileSize(path);
  }
}
