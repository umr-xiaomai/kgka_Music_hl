import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_ownership.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DelayedService extends DownloadService {
  final opened = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<DownloadScan> discover(Set<String> known) async {
    final scan = await super.discover(known);
    if (!opened.isCompleted) {
      opened.complete();
      await resume.future;
    }
    return scan;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const track = Song(
    id: '1',
    hash: 'original-full-hash',
    title: '测试',
    artist: '歌手',
  );
  const key = 'ka_music_downloads_index';
  const quality = AudioQuality.high;
  late Directory root;
  late Directory standard;
  late SharedPreferences prefs;
  late DownloadService service;
  late DownloadController downloads;
  late ApiClient client;
  Future<File> audio(String relative) async {
    final file = File.fromUri(root.uri.resolve(relative));
    await file.parent.create(recursive: true);
    return File('test/fixtures/lyrics.mp3').copy(file.path);
  }

  Future<Map<String, dynamic>> record(File f) async => {
    'song': track.toCache(),
    'filePath': f.path,
    'quality': quality.apiValue,
    'playbackStamp': await service.downloadStamp(f.path),
    'ownership': (await DownloadOwnership.capture(f.path, null)).toCache(),
  };
  setUp(() async {
    root = await Directory.systemTemp.createTemp('ka_download_roots_');
    standard = Directory('${root.path}/Downloads/KA Music');
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => switch (call.method) {
        'getDownloadsDirectory' => '${root.path}/Downloads',
        'getApplicationDocumentsDirectory' => '${root.path}/Documents',
        _ => null,
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    client = ApiClient();
    service = DownloadService();
    downloads = DownloadController(service, MusicApi(client));
  });
  tearDown(() async {
    downloads.dispose();
    service.dispose();
    client.close();
    await root.delete(recursive: true);
  });

  test('默认扫描仍只读取直属文件', () async {
    final top = await audio('top.mp3');
    await audio('nested/file.mp3');
    final scan = await scanDownloadFiles({root.path}, <String>{});
    expect(scan.songs.single.id, top.path);
  });

  group('macOS 下载目录', () {
    test('首次启动自动读取默认、文档和自定义目录，跳过隐藏、缓存、符号链接及重复路径', () async {
      final file = await audio('Downloads/KA Music/歌手/专辑/曲目.mp3');
      final legacy = await audio('Documents/KA Music/旧版.flac');
      await audio('Downloads/KA Music/.ka_pending_abc/song.mp3');
      await audio('Downloads/KA Music/.hidden.mp3');
      final outside = await audio('private/song.mp3');
      await Link('${standard.path}/loop').create(standard.path);
      await Link('${standard.path}/outside').create(outside.parent.path);
      await Link('${standard.path}/alias.mp3').create(outside.path);
      await downloads.initialize();
      expect(
        downloads.downloadedSongs.map((s) => s.id),
        unorderedEquals([file.path, legacy.path]),
      );
      await downloads.setCustomDownloadDir(file.parent.path);
      expect(downloads.downloadedSongs, hasLength(2));
      expect(downloads.partialScan, isFalse);
    });

    test('自动来源跟随目录切换和重启，保留手选目录、排除项，不重复收录', () async {
      final a = await audio('A/子目录/甲.mp3');
      final b = await audio('B/乙.mp3');
      final local = LocalMusicController(
        downloads: downloads,
        desktopDefaultRootsOverride: const [],
        coverCacheDirOverride: '${root.path}/covers',
      );
      await Future.wait([local.initialized, downloads.initialize()]);
      expect(standard.existsSync(), isFalse);
      expect(local.customFolders, isEmpty);
      await downloads.setCustomDownloadDir(a.parent.parent.path);
      expect(local.songs.single.id, a.path);
      expect(local.availableFolders.single.count, 1);
      await downloads.setCustomDownloadDir(b.parent.path);
      expect(local.songs.single.id, b.path);
      await local.addFolder(b.parent.path);
      expect(local.songs.single.id, b.path);
      await downloads.setCustomDownloadDir(a.parent.parent.path);
      expect(local.songs.map((s) => s.id), unorderedEquals([a.path, b.path]));
      await local.setFolderExcluded(a.parent.path, true);
      expect(local.songs.single.id, b.path);
      local.dispose();
      downloads.dispose();
      downloads = DownloadController(service, MusicApi(client));
      final restored = LocalMusicController(
        downloads: downloads,
        coverCacheDirOverride: '${root.path}/covers',
      );
      addTearDown(restored.dispose);
      await Future.wait([restored.initialized, downloads.initialize()]);
      expect(restored.customFolders, [b.parent.path]);
      expect(restored.songs.single.id, b.path);
      await restored.clearExcludedFolders();
      expect(restored.songs, hasLength(2));
      await downloads.setCustomDownloadDir(null);
      expect(restored.songs.single.id, b.path);
      final fresh = await audio('Downloads/KA Music/子目录/新歌.mp3');
      expect(await restored.scanLocalMusic(), isTrue);
      expect(
        restored.songs.map((s) => s.id),
        unorderedEquals([fresh.path, b.path]),
      );
      expect(a.existsSync(), isTrue);
    });

    test('启动旧扫描晚返回不会把已切换的下载目录加回本地音乐', () async {
      final a = await audio('A/甲.mp3');
      final b = await audio('B/乙.mp3');
      await service.setCustomDownloadDir(a.parent.path);
      downloads.dispose();
      service.dispose();
      final delayed = _DelayedService();
      service = delayed;
      downloads = DownloadController(service, MusicApi(client));
      final local = LocalMusicController(downloads: downloads, autoInit: false);
      addTearDown(local.dispose);
      final start = downloads.initialize();
      await delayed.opened.future;
      await downloads.setCustomDownloadDir(b.parent.path);
      delayed.resume.complete();
      await start;
      expect(local.songs.single.id, b.path);
      expect(downloads.downloadedSongs.single.id, b.path);
    });

    test('父目录有别名时同一文件只算一个候选，切回默认根目录后不重复发现', () async {
      final original = await audio('Downloads/KA Music/原名.mp3');
      await prefs.setString(key, jsonEncode([await record(original)]));
      final album = await Directory('${standard.path}/专辑').create();
      final moved = await original.rename('${album.path}/新名.mp3');
      final alias = await Link(
        '${root.path}/alias',
      ).create(standard.parent.path);
      await prefs.setString(
        'settings.custom_download_dir',
        '${alias.path}/KA Music',
      );
      await downloads.initialize();
      final recovered = await downloads.localPathFor(track, quality);
      expect(recovered, isNotNull);
      expect(await FileSystemEntity.identical(moved.path, recovered!), isTrue);
      expect(downloads.downloadEntries, hasLength(1));
      await downloads.setCustomDownloadDir(null);
      expect(downloads.downloadEntries, hasLength(1));
      expect(downloads.partialScan, isFalse);
    });

    test('移动后文件大小相同但内容不同，不能按名称或大小恢复', () async {
      final f = await audio('Downloads/KA Music/old.mp3');
      await prefs.setString(key, jsonEncode([await record(f)]));
      final moved = await f.rename('${standard.path}/new.mp3');
      final bytes = await moved.readAsBytes();
      bytes.last ^= 1;
      await moved.writeAsBytes(bytes);
      await downloads.initialize();
      expect(downloads.isDownloaded(track), isFalse);
      expect(downloads.downloadEntries.single.discovered, isTrue);
      await downloads.clearAllDownloads();
      expect(moved.existsSync(), isTrue);
    });
    test('唯一摘要匹配时自动找回改名歌曲，重启仍能离线命中，清空保留文件和歌词', () async {
      final original = await audio('Downloads/KA Music/original.mp3');
      await prefs.setString(key, jsonEncode([await record(original)]));
      final folder = await Directory('${standard.path}/专辑').create();
      final moved = await original.rename('${folder.path}/新文件名.mp3');
      final lyrics = await File(
        '${folder.path}/新文件名.lrc',
      ).writeAsString('user');
      await downloads.initialize();
      expect(await downloads.localPathFor(track, quality), moved.path);
      expect(downloads.downloadEntries, hasLength(1));
      expect(downloads.entryFor(track)!.ownership, isNull);
      expect(downloads.entryFor(track)!.playbackSha256, isNotNull);
      expect(downloads.partialScan, isFalse);
      downloads.dispose();
      downloads = DownloadController(service, MusicApi(client));
      await downloads.initialize();
      expect(await downloads.localPathFor(track, quality), moved.path);
      expect((await downloads.enqueueBatch([track], quality)).skipped, 1);
      expect(await downloads.clearAllDownloads(), 1);
      expect(moved.existsSync(), isTrue);
      expect(lyrics.readAsStringSync(), 'user');
      expect(downloads.downloadEntries.single.discovered, isTrue);
    });

    test('缺少摘要、同摘要多副本和同摘要多条原记录均不能自动关联', () async {
      final original = await audio('Downloads/KA Music/old.mp3');
      final row = await record(original);
      await original.delete();
      final moved = await audio('Downloads/KA Music/moved.mp3');
      final copy = await audio('Downloads/KA Music/copy.mp3');
      await prefs.setString(key, jsonEncode([row]));
      await downloads.initialize();
      expect(downloads.downloadEntries, hasLength(2));
      expect(downloads.isDownloaded(track), isFalse);
      await copy.delete();
      for (final rows in [
        [Map.of(row)..remove('ownership')],
        [
          row,
          {
            ...row,
            'filePath': '${standard.path}/other.mp3',
            'song': {...track.toCache(), 'hash': 'different'},
          },
        ],
      ]) {
        downloads.dispose();
        await prefs.setString(key, jsonEncode(rows));
        downloads = DownloadController(service, MusicApi(client));
        await downloads.initialize();
        expect(downloads.isDownloaded(track), isFalse);
        expect(downloads.downloadEntries.single.filePath, moved.path);
        expect(downloads.downloadEntries.single.discovered, isTrue);
      }
    });

    test('递归扫描忽略 known 中失效父目录的同名记录，合并去重符号链接别名并清理孤儿封面缓存', () async {
      final songFile = await audio('Downloads/KA Music/sub/same.mp3');
      final staleParentPath = '${root.path}/deleted_volume/same.mp3';
      final scan = await scanDownloadFiles(
        {standard.path},
        {staleParentPath},
        recursive: true,
      );
      expect(scan.partial, isFalse);
      expect(scan.songs.map((s) => s.id), [songFile.path]);

      // 通过符号链接别名同时以自定义目录和下载目录引入同一物理文件，合并后仅展示一份。
      final aliasDir = await Link('${root.path}/alias_ka').create(standard.path);
      final coverDir = Directory('${root.path}/covers')..createSync(recursive: true);
      final orphanCover = File('${coverDir.path}/cover_deadbeef.jpg')
        ..writeAsBytesSync([1, 2, 3]);
      final local = LocalMusicController(
        downloads: downloads,
        desktopDefaultRootsOverride: const [],
        coverCacheDirOverride: coverDir.path,
      );
      addTearDown(local.dispose);
      await Future.wait([local.initialized, downloads.initialize()]);
      await local.addFolder(aliasDir.path);
      expect(local.songs, hasLength(1));
      expect(orphanCover.existsSync(), isFalse);
    });
  }, skip: !Platform.isMacOS);
}
