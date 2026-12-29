import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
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

    test('排除自动目录的专辑后经父目录别名添加仍只显示独立副本', () async {
      final original = await audio('Downloads/KA Music/歌手/专辑/曲目.mp3');
      final copy = await audio('Downloads/KA Music/副本/专辑/曲目.mp3');
      final album = original.parent;
      LocalMusicController createLocal() => LocalMusicController(
        downloads: downloads,
        desktopDefaultRootsOverride: const [],
        coverCacheDirOverride: '${root.path}/covers',
      );
      var local = createLocal();
      addTearDown(() => local.dispose());
      await Future.wait([local.initialized, downloads.initialize()]);
      expect(
        local.songs.map((s) => s.id),
        unorderedEquals([original.path, copy.path]),
      );
      await local.setFolderExcluded(album.path, true);
      expect(local.songs.map((s) => s.id), [copy.path]);

      final alias = await Link('${root.path}/alias').create(album.parent.path);
      final aliasAlbum = '${alias.path}/专辑';
      void expectLibrary({required bool excluded}) {
        expect(local.isPartialScan, isFalse);
        expect(local.downloadScanIncomplete, isFalse);
        expect(local.customFolders, [aliasAlbum]);
        expect(local.isFolderExcludedDirectly(album.path), excluded);
        expect(
          local.availableFolders,
          unorderedEquals([
            (folder: album.path, count: 1),
            (folder: copy.parent.path, count: 1),
          ]),
        );
        expect(
          local.songs.map((s) => s.id),
          unorderedEquals([if (!excluded) original.path, copy.path]),
        );
      }

      expect(await local.addFolder(aliasAlbum), isTrue);
      expectLibrary(excluded: true);
      expect(await local.scanLocalMusic(), isTrue);
      expectLibrary(excluded: true);

      await prefs.reload();
      local.dispose();
      downloads.dispose();
      downloads = DownloadController(service, MusicApi(client));
      local = createLocal();
      await Future.wait([local.initialized, downloads.initialize()]);
      expectLibrary(excluded: true);

      await local.setFolderExcluded(album.path, false);
      expectLibrary(excluded: false);
      expect(local.excludedFolders, isEmpty);
      expect(original.existsSync(), isTrue);
      expect(copy.existsSync(), isTrue);
    });

    test('手选父目录别名并排除专辑后将真实父目录设为下载目录仍只显示独立副本', () async {
      final original = await audio('歌手/专辑/曲目.mp3');
      final copy = await audio('歌手/副本/专辑/曲目.mp3');
      final artist = original.parent.parent;
      final alias = await Link('${root.path}/alias').create(artist.path);
      final aliasAlbum = '${alias.path}/专辑';
      final aliasSong = '$aliasAlbum/曲目.mp3';
      LocalMusicController createLocal() => LocalMusicController(
        downloads: downloads,
        desktopDefaultRootsOverride: const [],
        coverCacheDirOverride: '${root.path}/covers',
      );
      var local = createLocal();
      addTearDown(() => local.dispose());
      await Future.wait([local.initialized, downloads.initialize()]);
      expect(await local.addFolder(aliasAlbum), isTrue);
      expect(local.songs.single.id, aliasSong);
      await local.setFolderExcluded(aliasAlbum, true);
      expect(local.songs, isEmpty);

      void expectLibrary({required bool excluded}) {
        expect(
          local.songs.map((s) => s.id),
          unorderedEquals([if (!excluded) aliasSong, copy.path]),
        );
        expect(local.customFolders, [aliasAlbum]);
        expect(local.isFolderExcludedDirectly(aliasAlbum), excluded);
        expect(
          local.availableFolders,
          unorderedEquals([
            (folder: aliasAlbum, count: 1),
            (folder: copy.parent.path, count: 1),
          ]),
        );
        expect(local.isPartialScan, isFalse);
        expect(local.downloadScanIncomplete, isFalse);
      }

      await downloads.setCustomDownloadDir(artist.path);
      expectLibrary(excluded: true);
      expect(await local.scanLocalMusic(), isTrue);
      expectLibrary(excluded: true);

      await prefs.reload();
      local.dispose();
      downloads.dispose();
      downloads = DownloadController(service, MusicApi(client));
      await downloads.initialize();
      local = createLocal();
      await local.initialized;
      expectLibrary(excluded: true);

      await local.setFolderExcluded(aliasAlbum, false);
      expectLibrary(excluded: false);
      expect(local.excludedFolders, isEmpty);
      expect(await local.scanLocalMusic(), isTrue);
      expectLibrary(excluded: false);
      expect(original.existsSync(), isTrue);
      expect(copy.existsSync(), isTrue);
    });

    test('手选别名排除专辑后新增文件，真实下载目录扫描仍遵守排除，取消后恢复', () async {
      final original = await audio('歌手/专辑/曲目.mp3');
      final copy = await audio('歌手/副本/专辑/新增.mp3');
      final artist = original.parent.parent;
      final alias = await Link('${root.path}/alias').create(artist.path);
      final aliasAlbum = '${alias.path}/专辑';
      final local = LocalMusicController(
        downloads: downloads,
        desktopDefaultRootsOverride: const [],
        coverCacheDirOverride: '${root.path}/covers',
      );
      addTearDown(local.dispose);
      await Future.wait([local.initialized, downloads.initialize()]);
      expect(await local.addFolder(aliasAlbum), isTrue);
      expect(local.songs.single.id, '$aliasAlbum/曲目.mp3');
      await local.setFolderExcluded(aliasAlbum, true);
      expect(local.songs, isEmpty);

      final nested = await audio('歌手/专辑/CD2/新歌.mp3');
      await downloads.setCustomDownloadDir(artist.path);
      expect(downloads.downloadedSongs.map((s) => s.id), contains(nested.path));
      expect(local.songs.map((s) => s.id), [copy.path]);
      expect(local.isFolderExcludedDirectly(nested.parent.path), isFalse);
      expect(local.excludedAncestorOf(nested.parent.path), aliasAlbum);

      final added = await audio('歌手/专辑/新增.mp3');
      await downloads.rescanDownloads();
      expect(downloads.downloadedSongs.map((s) => s.id), contains(added.path));
      expect(local.songs.map((s) => s.id), [copy.path]);
      expect(local.isFolderExcluded(added.parent.path), isTrue);
      await local.setFolderExcluded(aliasAlbum, false);
      expect(local.isFolderExcluded(added.parent.path), isFalse);
      expect(local.isFolderExcluded(nested.parent.path), isFalse);
      expect(
        await Future.wait(
          local.songs.map((s) => File(s.id).resolveSymbolicLinks()),
        ),
        unorderedEquals(
          await Future.wait([
            original.resolveSymbolicLinks(),
            added.resolveSymbolicLinks(),
            nested.resolveSymbolicLinks(),
            copy.resolveSymbolicLinks(),
          ]),
        ),
      );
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

    test('父目录别名与默认目录指向同一已下载文件，切回默认目录后仍只显示一次', () async {
      final original = await audio('Downloads/KA Music/专辑/歌曲.mp3');
      await prefs.setString(key, jsonEncode([await record(original)]));
      final alias = await Link(
        '${root.path}/alias',
      ).create(standard.parent.path);
      await service.setCustomDownloadDir('${alias.path}/KA Music');
      await downloads.initialize();
      expect(await downloads.localPathFor(track, quality), original.path);
      expect(downloads.downloadEntries.single.discovered, isFalse);
      await downloads.setCustomDownloadDir(null);
      expect(downloads.downloadEntries.single.filePath, original.path);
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

    test('改名后按本地路径发现，重启不误联原曲，独立副本与歌词均保留', () async {
      final original = await audio('Downloads/KA Music/original.mp3');
      await prefs.setString(key, jsonEncode([await record(original)]));
      final folder = await Directory('${standard.path}/专辑').create();
      final moved = await original.rename('${folder.path}/新文件名.mp3');
      final lyrics = await File(
        '${folder.path}/新文件名.lrc',
      ).writeAsString('user');
      await downloads.initialize();
      expect(await downloads.localPathFor(track, quality), isNull);
      final found = downloads.downloadEntries.single;
      expect(found.discovered, isTrue);
      expect(await downloads.localPathFor(found.song, quality), moved.path);

      final copy = await moved.copy('${standard.path}/副本.mp3');
      downloads.dispose();
      downloads = DownloadController(service, MusicApi(client));
      await downloads.initialize();
      expect(await downloads.localPathFor(track, quality), isNull);
      expect(
        downloads.downloadedSongs.map((song) => song.id),
        unorderedEquals([moved.path, copy.path]),
      );
      await downloads.clearAllDownloads();
      expect(moved.existsSync(), isTrue);
      expect(copy.existsSync(), isTrue);
      expect(lyrics.readAsStringSync(), 'user');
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
      final aliasDir = await Link(
        '${root.path}/alias_ka',
      ).create(standard.path);
      final coverDir = Directory('${root.path}/covers')
        ..createSync(recursive: true);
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

    test('下载目录与手选目录重叠时保留下载来源的线上元数据与多档 hash', () async {
      final songFile = await audio('Downloads/KA Music/晴天.mp3');
      final richTrack = Song(
        id: '100',
        hash: 'STD_HASH',
        highHash: 'HQ_HASH',
        losslessHash: 'SQ_HASH',
        title: '晴天',
        artist: '周杰伦',
        artists: const [ArtistRef(id: '3520', name: '周杰伦')],
        albumId: 'alb-1',
        albumAudioId: 'aud-1',
        albumName: '叶惠美',
        releaseDate: DateTime(2003, 7, 31),
      );
      await prefs.setString(
        key,
        jsonEncode([
          {
            'song': richTrack.toCache(),
            'filePath': songFile.path,
            'quality': quality.apiValue,
            'playbackStamp': await service.downloadStamp(songFile.path),
          },
        ]),
      );
      final local = LocalMusicController(
        downloads: downloads,
        desktopDefaultRootsOverride: const [],
        coverCacheDirOverride: '${root.path}/covers',
      );
      addTearDown(local.dispose);
      await Future.wait([local.initialized, downloads.initialize()]);
      await local.addFolder(standard.path);
      expect(local.songs, hasLength(1));
      final merged = local.songs.single;
      expect(merged.id, songFile.path);
      expect(merged.source, SongSource.local);
      expect(merged.hash, 'STD_HASH');
      expect(merged.highHash, 'HQ_HASH');
      expect(merged.losslessHash, 'SQ_HASH');
      expect(merged.albumId, 'alb-1');
      expect(merged.albumAudioId, 'aud-1');
      expect(merged.artists.single.id, '3520');
    });
  }, skip: !Platform.isMacOS);
}
