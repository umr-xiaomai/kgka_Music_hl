import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/id3_tag_writer.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _OfflineApi extends MusicApi {
  _OfflineApi() : super(ApiClient());
  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => throw const SocketException('offline');
}

class _RejectIndexWrites extends InMemorySharedPreferencesStore {
  _RejectIndexWrites(super.data) : super.withData();

  @override
  Future<bool> setValue(String type, String key, Object value) =>
      key == 'flutter.ka_music_downloads_index'
          ? Future.value(false)
          : super.setValue(type, key, value);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const key = 'ka_music_downloads_index';
  const track = Song(
    id: '1',
    title: '歌曲',
    artist: '歌手',
    hash: '0123456789abcdef0123456789abcdef',
  );
  const other = Song(
    id: '2',
    title: '歌曲',
    artist: '歌手',
    hash: '222222222222222222222289abcdef',
  );
  const quality = AudioQuality.standard;
  late Directory root;
  late Directory dir;
  late SharedPreferences prefs;
  late DownloadService service;
  late DownloadController controller;
  Future<File> seed(String name) =>
      File('test/fixtures/lyrics.mp3').copy('${dir.path}${Platform.pathSeparator}$name');
  Map<String, dynamic> row(Song song, File file) => {
    'song': song.toCache(),
    'filePath': file.path,
    'quality': quality.apiValue,
  };
  setUp(() async {
    root = await Directory.systemTemp.createTemp('ka_library_');
    dir = await Directory('${root.path}${Platform.pathSeparator}KA Music').create();
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': dir.path,
    });
    prefs = await SharedPreferences.getInstance();
    service = DownloadService();
    controller = DownloadController(service, _OfflineApi());
  });
  tearDown(() async {
    service.dispose();
    await root.delete(recursive: true);
  });
  test('启动扫描保留下载目录内同前缀的用户备份', () async {
    final backup = await Directory('${dir.path}/.ka_pending_backup').create();
    final recording = await File('${backup.path}/original.txt').writeAsString('personal');
    await controller.initialize();
    expect(await recording.readAsString(), 'personal');
  });

  test('空索引恢复旧文件，可离线播放，重复扫描不重复，清空不删旧歌', () async {
    final old = await seed('歌手-歌曲.mp3');
    await seed(service.fileNameFor(track, quality));
    await seed('bad.mp3.part');
    await File('${dir.path}${Platform.pathSeparator}error.mp3').writeAsString('not music');
    await File('${dir.path}${Platform.pathSeparator}old.lrc').writeAsString('lyrics');
    await controller.initialize();
    expect(controller.downloadedSongs, hasLength(2));
    await controller.setCustomDownloadDir(dir.path);
    expect(controller.downloadedSongs, hasLength(2));
    final song = controller.downloadedSongs.firstWhere((s) => s.id == old.path);
    expect(song.source, SongSource.local);
    expect(await controller.localPathFor(song, quality), old.path);
    expect(controller.isDownloaded(other), isFalse);
    await controller.deleteDownload(song);
    await controller.clearAllDownloads();
    expect(old.existsSync(), isTrue);
    expect(controller.downloadedSongs, hasLength(2));
  });
  test('旧索引首次观察后同路径换歌，重启不能恢复错误绑定，重新下载不跳过', () async {
    final file = await seed('legacy.mp3');
    await prefs.setString(key, jsonEncode([row(track, file)]));
    await controller.initialize();
    expect(await controller.localPathFor(track, quality), file.path);
    await File('test/fixtures/lyrics.flac').copy(file.path);
    await controller.rescanDownloads();
    expect(controller.isDownloaded(track), isFalse);
    expect(controller.downloadEntries.single.discovered, isTrue);
    expect(jsonDecode(prefs.getString(key)!).single['ownership'], isNull);
    final next = DownloadController(service, _OfflineApi());
    await next.initialize();
    expect(await next.localPathFor(track, quality), isNull);
    expect(next.downloadEntries.single.discovered, isTrue);
    expect((await next.enqueueBatch([track], quality)).failed, 1);
    expect(await file.exists(), isTrue);
  });

  test('单独确认旧下载的完整路径后只删除这首音频，取消保留记录和文件', () async {
    final file = await seed('legacy.mp3');
    final lrc = await File('${dir.path}/legacy.lrc').writeAsString('个人歌词');
    await prefs.setString(key, jsonEncode([row(track, file)]));
    await controller.initialize();
    final entry = controller.entryFor(track)!;
    expect(entry.ownership, isNull);
    for (final accept in [false, true]) {
      final deleted = await controller.deleteSelectedFile(
        entry,
        confirm: (path) async {
          expect(path, file.path);
          return accept;
        },
      );
      expect(deleted, accept);
      expect(controller.isDownloaded(track), !accept);
      expect(await file.exists(), !accept);
      expect(jsonDecode(prefs.getString(key)!), hasLength(accept ? 0 : 1));
      expect(await lrc.readAsString(), '个人歌词');
    }
  });

  test('确认期间旧下载被同长度文件替换，拒绝删除并保留记录', () async {
    final file = await seed('legacy.mp3');
    await prefs.setString(key, jsonEncode([row(track, file)]));
    await controller.initialize();
    final replacement = await file.readAsBytes();
    replacement.last ^= 1;
    await expectLater(
      controller.deleteSelectedFile(
        controller.entryFor(track)!,
        confirm: (path) async {
          await file.writeAsBytes(replacement);
          return true;
        },
      ),
      throwsStateError,
    );
    expect(await file.readAsBytes(), replacement);
    expect(controller.isDownloaded(track), isTrue);
  });

  test('确认期间已移除原记录，不能再删除转为目录音乐的文件', () async {
    final file = await seed('legacy.mp3');
    await prefs.setString(key, jsonEncode([row(track, file)]));
    await controller.initialize();
    final entry = controller.entryFor(track)!;
    await expectLater(
      controller.deleteSelectedFile(
        entry,
        confirm: (_) async {
          await controller.removeDownloadRecord(entry);
          return true;
        },
      ),
      throwsStateError,
    );
    expect(controller.downloadEntries.single.discovered, isTrue);
    expect(await file.exists(), isTrue);
  });

  for (final clear in [false, true]) {
    test('旧索引${clear ? "清空" : "单删"}只移除记录，重扫和重启后保留音频与自有歌词', () async {
      final audio = await seed('legacy.mp3');
      final lrc = await File('${dir.path}${Platform.pathSeparator}legacy.lrc').writeAsString('我的歌词');
      await prefs.setString(key, jsonEncode([row(track, audio)]));
      await controller.initialize();
      expect(controller.isDownloaded(track), isTrue);
      final replaced = await File('test/fixtures/lyrics.flac').copy(audio.path);
      final bytes = await replaced.readAsBytes();
      if (clear) {
        await controller.clearAllDownloads();
      } else {
        await controller.deleteDownload(track);
      }
      expect(await audio.readAsBytes(), bytes);
      expect(await lrc.readAsString(), '我的歌词');
      expect(jsonDecode(prefs.getString(key)!), isEmpty);
      expect(controller.isDownloaded(track), isFalse);
      expect(controller.downloadEntries.single.discovered, isTrue);
      final restarted = DownloadController(service, _OfflineApi());
      await restarted.initialize();
      expect(restarted.downloadEntries.single.discovered, isTrue);
      expect(restarted.downloadedSongs.single.id, audio.path);
      await restarted.clearAllDownloads();
      expect(await audio.readAsBytes(), bytes);
    });
  }
  test('索引损坏只跳过异常项，切换路径不漏算旧文件', () async {
    final a = await seed('a.mp3'), b = await seed('b.mp3');
    await prefs.setString(
      key,
      jsonEncode([
        row(track, a),
        {'song': null},
        row(other, b),
      ]),
    );
    await controller.initialize();
    expect(controller.isDownloaded(other), isTrue);
    expect(controller.downloadedSongs, hasLength(2));
    final next = await Directory('${root.path}${Platform.pathSeparator}next').create();
    await controller.setCustomDownloadDir(next.path);
    expect(
      await controller.getDownloadDirSize(),
      await a.length() + await b.length(),
    );
    await controller.deleteDownload(track);
    expect(jsonDecode(prefs.getString(key)!), hasLength(1));
    expect(b.existsSync(), isTrue);
  });
  test('目录暂不可用后恢复原始歌曲身份，文件移走后批量下载不误跳过', () async {
    final a = await seed('a.mp3');
    await prefs.setString(key, jsonEncode([row(track, a)]));
    final away = await dir.rename('${root.path}${Platform.pathSeparator}away');
    await controller.initialize();
    expect(await controller.localPathFor(track, quality), isNull);
    expect(jsonDecode(prefs.getString(key)!), hasLength(1));
    await away.rename(dir.path);
    await controller.setCustomDownloadDir(dir.path);
    expect(await controller.localPathFor(track, quality), a.path);
    await a.rename('${dir.path}${Platform.pathSeparator}renamed.mp3');
    final result = await controller.enqueueBatch([track], quality);
    expect(result.skipped, 0);
    expect(result.failed, 1);
    await controller.setCustomDownloadDir(dir.path);
    expect(controller.downloadedSongs.single.source, SongSource.local);
  });
  test('原路径恢复后覆盖失败的重试，重新以原始身份离线播放', () async {
    final song = await seed('return.mp3');
    await prefs.setString(key, jsonEncode([row(track, song)]));
    final away = await dir.rename('${root.path}${Platform.pathSeparator}away');
    await controller.initialize();
    await controller.download(track, quality);
    expect(controller.entryFor(track)?.status, DownloadStatus.failed);
    await away.rename(dir.path);
    await controller.rescanDownloads();
    expect(await controller.localPathFor(track, quality), song.path);
    expect(controller.downloadEntries, hasLength(1));
    expect(controller.partialScan, isFalse);
  });
  test('未挂载的自定义目录不能提示扫描成功，目录恢复后清除警告', () async {
    final away = await dir.rename('${root.path}${Platform.pathSeparator}away');
    await controller.initialize();
    expect(controller.partialScan, isTrue);
    await away.rename(dir.path);
    final file = await seed('back.mp3');
    await controller.rescanDownloads();
    expect(controller.partialScan, isFalse);
    expect(controller.downloadedSongs.single.id, file.path);
    await file.rename('${dir.path}${Platform.pathSeparator}moved.mp3');
    await controller.rescanDownloads();
    expect(controller.downloadedSongs.single.id, '${dir.path}${Platform.pathSeparator}moved.mp3');
  });
  Future<File> legacyWithChangedTime({
    String? name,
    Song tagged = track,
    int field = 2,
    AudioQuality savedQuality = quality,
  }) async {
    final file = await seed(name ?? service.fileNameFor(track, quality));
    expect(
      await Id3TagWriter.injectMetadata(
        filePath: file.path,
        song: tagged,
        fetchCover: false,
      ),
      isTrue,
    );
    final old = (await service.downloadStamp(file.path))!.split(':');
    old[field] = (int.parse(old[field]) - 1).toString();
    await prefs.setString(
      key,
      jsonEncode([
        {
          ...row(track, file),
          'quality': savedQuality.apiValue,
          'playbackStamp': old.join(':'),
        },
      ]),
    );
    return file;
  }

  test('重试下载失败后重新关联，平台拒绝写入时保留原索引、文件和重试入口', () async {
    final file = await legacyWithChangedTime();
    await controller.initialize();
    await controller.download(track, quality);
    final failed = controller.entryFor(track);
    expect(failed?.status, DownloadStatus.failed);
    final saved = prefs.getString(key)!;
    final store = SharedPreferencesStorePlatform.instance;
    addTearDown(() => SharedPreferencesStorePlatform.instance = store);
    SharedPreferencesStorePlatform.instance = _RejectIndexWrites({
      for (final k in prefs.getKeys()) 'flutter.$k': prefs.get(k)!,
    });
    await expectLater(controller.relinkLegacyDownloads(), throwsStateError);
    expect(controller.entryFor(track), same(failed));
    expect(controller.relinkableCount, 1);
    expect(prefs.getString(key), saved);
    expect(await file.exists(), isTrue);
    SharedPreferencesStorePlatform.instance = store;
    expect(await controller.relinkLegacyDownloads(), 1);
    expect(await controller.localPathFor(track, quality), file.path);
  });

  test('仅状态时间变化，确认后恢复离线点播及批量去重，清空保留文件', () async {
    final file = await legacyWithChangedTime();
    await controller.initialize();
    expect(controller.isDownloaded(track), isFalse);
    expect(controller.relinkableCount, 1);
    expect(await controller.relinkLegacyDownloads(), 1);
    expect(controller.isDownloaded(track), isTrue);
    expect(await controller.localPathFor(track, quality), file.path);
    expect((await controller.enqueueBatch([track], quality)).skipped, 1);
    final saved = jsonDecode(prefs.getString(key)!).single;
    expect(saved['ownership'], isNull);
    expect(saved['playbackSha256'], hasLength(64));
    final next = DownloadController(service, _OfflineApi());
    await next.initialize();
    expect(next.downloadEntries.single.discovered, isFalse);
    expect(await next.localPathFor(track, quality), file.path);
    expect(await next.clearAllDownloads(), 1);
    expect(await file.exists(), isTrue);
  });

  test('改名副本编号及实际音频扩展名不影响恢复，恢复后换歌不能再次认领', () async {
    final name = service
        .fileNameFor(track, AudioQuality.lossless)
        .replaceFirst('.flac', ' (1).mp3');
    final file = await legacyWithChangedTime(
      name: name,
      savedQuality: AudioQuality.lossless,
    );
    await controller.initialize();
    expect(await controller.relinkLegacyDownloads(), 1);
    final bytes = await file.readAsBytes();
    final modified = await file.lastModified();
    bytes[bytes.length - 1] ^= 1;
    await file.writeAsBytes(bytes);
    await file.setLastModified(modified);
    expect(await controller.localPathFor(track, quality), isNull);
    await controller.rescanDownloads();
    expect(controller.relinkableCount, 0);
    expect(controller.downloadEntries.single.discovered, isTrue);
    expect(await file.exists(), isTrue);
  });

  test('状态时间相同条件下，标签冲突不能恢复', () async {
    await legacyWithChangedTime(
      tagged: const Song(id: '1', hash: 'other', title: '别的歌曲', artist: '歌手'),
    );
    await controller.initialize();
    expect(controller.relinkableCount, 0);
    expect(controller.downloadEntries.single.discovered, isTrue);
  });

  test('即使标签吻合，文件名短标识不匹配也不恢复', () async {
    await legacyWithChangedTime(name: '歌手-歌曲[标准]-abc123.mp3');
    await controller.initialize();
    expect(controller.relinkableCount, 0);
  });

  for (final field in [0, 1]) {
    test('旧记录的文件状态字段 $field 不匹配，禁止放宽关联', () async {
      await legacyWithChangedTime(field: field);
      await controller.initialize();
      expect(controller.relinkableCount, 0);
      expect(await controller.relinkLegacyDownloads(), 0);
    });
  }

  test('确认前文件被换掉，不能把新文件登记成原曲', () async {
    final file = await legacyWithChangedTime();
    await controller.initialize();
    expect(controller.relinkableCount, 1);
    await File('test/fixtures/lyrics.flac').copy(file.path);
    expect(await controller.relinkLegacyDownloads(), 0);
    expect(controller.downloadEntries.single.discovered, isTrue);
    expect(jsonDecode(prefs.getString(key)!).single['playbackSha256'], isNull);
  });
}
