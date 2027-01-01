import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('单首与批量隐藏叠加目录排除，重启后可单独或全部恢复且不改文件', () async {
    final root = await Directory.systemTemp.createTemp('ka_hidden_tracks_');
    addTearDown(() => root.delete(recursive: true));
    final music = await Directory('${root.path}/Music').create();
    final sub = await Directory('${music.path}/Sub').create();
    final audio = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${music.path}/A.mp3');
    final second = await audio.copy('${music.path}/B.mp3');
    final third = await audio.copy('${sub.path}/C.mp3');
    final lyrics = await File('${music.path}/A.lrc').writeAsString('歌词');
    final audioBytes = await audio.readAsBytes();
    const key = 'settings.local_music_hidden_track_paths';
    SharedPreferences.setMockInitialValues({
      'settings.local_music_custom_folders': [music.path],
    });
    final prefs = await SharedPreferences.getInstance();
    LocalMusicController open() => LocalMusicController(
      desktopDefaultRootsOverride: const [],
      coverCacheDirOverride: '${root.path}/covers',
    );
    var local = open();
    addTearDown(() => local.dispose());
    await local.initialized;
    expect(local.hiddenTrackPaths, isEmpty);
    expect(local.songs, hasLength(3));
    final a = local.songs.firstWhere((s) => s.id.endsWith('A.mp3'));
    final b = local.songs.firstWhere((s) => s.id.endsWith('B.mp3'));
    final c = local.songs.firstWhere((s) => s.id.endsWith('C.mp3'));
    final remote = Song(id: b.id, title: '线上', artist: '歌手', hash: 'online');
    expect(await local.hideTracks([a]), 1);
    expect(local.songs, unorderedEquals([b, c]));
    expect(local.hiddenSongs, [a]);
    expect(await local.hideTracks([a, remote]), 0);
    expect(() => local.hiddenTrackPaths.clear(), throwsUnsupportedError);
    expect(() => local.hiddenSongs.clear(), throwsUnsupportedError);
    expect(
      await Future.wait([
        local.hideTracks([a, b, b, c]),
        local.hideTracks([b]),
      ]),
      [2, 0],
    );
    expect(local.songs, isEmpty);
    expect(local.hiddenTrackCount, 3);
    await local.setFolderExcluded(sub.path, true);
    expect(await local.scanLocalMusic(), isTrue);
    expect(local.hiddenSongs.map((s) => s.id), unorderedEquals([a.id, b.id]));
    expect(local.hiddenTrackCount, 2);
    expect(local.hiddenTrackPaths, hasLength(3));
    expect(local.availableFolders, hasLength(2));

    local.dispose();
    await prefs.reload();
    expect(prefs.getStringList(key), hasLength(3));
    local = open();
    await local.initialized;
    expect(local.songs, isEmpty);
    expect(local.hiddenTrackCount, 2);
    expect(await local.unhideTrack(a.id), isTrue);
    expect(await local.unhideTrack(a.id), isFalse);
    expect(local.songs.single.id, a.id);
    expect(local.hiddenSongs.single.id, b.id);
    expect(await local.restoreAllHiddenTracks(), 2);
    expect(await local.restoreAllHiddenTracks(), 0);
    expect(local.hiddenSongs, isEmpty);
    expect(local.songs.map((s) => s.id), unorderedEquals([a.id, b.id]));
    await local.clearExcludedFolders();
    expect(local.songs, hasLength(3));
    await prefs.reload();
    expect(prefs.getStringList(key), isEmpty);
    for (final file in [audio, second, third]) {
      expect(await file.readAsBytes(), audioBytes);
    }
    expect(await lyrics.readAsString(), '歌词');
  }, skip: !Platform.isMacOS && !Platform.isWindows && !Platform.isLinux);

  test('macOS 合并下载按本地路径隐藏，别名和重启不重现，恢复不改下载索引', () async {
    final root = await Directory.systemTemp.createTemp('ka_hidden_downloads_');
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final folder = await Directory('${root.path}/tracks').create();
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${folder.path}/A.mp3');
    final alias = await Link('${root.path}/alias').create(folder.path);
    const song = Song(id: '1', title: '下载', artist: '歌手', hash: 'original');
    const indexKey = 'ka_music_downloads_index';
    final service = DownloadService();
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': folder.path,
      indexKey: jsonEncode([
        {
          'song': song.toCache(),
          'quality': AudioQuality.high.apiValue,
          'filePath': file.path,
          'playbackStamp': await service.downloadStamp(file.path),
        },
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final client = ApiClient();
    addTearDown(client.close);
    final downloads = DownloadController(service, MusicApi(client));
    addTearDown(downloads.dispose);
    await downloads.initialize();
    final index = prefs.getString(indexKey);
    expect(index, isNotNull);
    LocalMusicController open() => LocalMusicController(
      downloads: downloads,
      desktopDefaultRootsOverride: const [],
      coverCacheDirOverride: '${root.path}/covers',
    );
    var local = open();
    addTearDown(() => local.dispose());
    await local.initialized;
    expect(local.songs.single.source, SongSource.local);
    expect(local.songs.single.id, file.path);
    expect(await local.hideTracks(local.songs), 1);
    expect(await local.addFolder(alias.path), isTrue);
    expect(local.songs, isEmpty);
    expect(local.hiddenTrackCount, 1);
    expect(prefs.getString(indexKey), index);
    local.dispose();
    await prefs.reload();
    local = open();
    expect(local.songs, isEmpty);
    await local.initialized;
    expect(local.songs, isEmpty);
    expect(local.hiddenSongs.single.id, file.path);
    expect(await local.unhideTrack('${alias.path}/a.mp3'), isTrue);
    expect(local.songs.single.id, file.path);
    await prefs.reload();
    expect(prefs.getString(indexKey), index);
    expect(downloads.entryFor(song)?.filePath, file.path);
    expect(await file.exists(), isTrue);
  }, skip: !Platform.isMacOS);

  test('父目录别名不重复收录，排除后不从别名重现，真实副本保留', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('ka_alias_');
    addTearDown(() => root.delete(recursive: true));
    final album = await Directory(
      '${root.path}/Music/Album',
    ).create(recursive: true);
    final copy = await Directory('${root.path}/Copy').create();
    final audio = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${album.path}/a.mp3');
    await audio.copy('${copy.path}/a.mp3');
    final link = await Link('${root.path}/alias').create(album.parent.path);
    final controller = LocalMusicController(
      autoInit: false,
      coverCacheDirOverride: '${root.path}/covers',
    );
    addTearDown(controller.dispose);
    expect(await controller.addFolder(album.path), isTrue);
    expect(await controller.addFolder('${link.path}/Album'), isTrue);
    expect(await controller.addFolder(copy.path), isTrue);
    expect(controller.songs, hasLength(2));
    await controller.setFolderExcluded(album.path, true);
    expect(await controller.scanLocalMusic(), isTrue);
    expect(
      await FileSystemEntity.identical(
        controller.songs.single.id,
        '${copy.path}/a.mp3',
      ),
      isTrue,
    );
    await controller.clearExcludedFolders();
    expect(controller.songs, hasLength(2));
  }, skip: !Platform.isMacOS && !Platform.isWindows && !Platform.isLinux);

  test(
    'LocalMusicController scans desktop folders, filters excluded subdirs, and persists custom roots',
    () async {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) {
        return;
      }
      SharedPreferences.setMockInitialValues({});

      final rootDir = await Directory.systemTemp.createTemp(
        'ka_local_music_test_',
      );
      final subDir = Directory(
        '${rootDir.path}${Platform.pathSeparator}Recordings',
      );
      final extraDir = await Directory.systemTemp.createTemp(
        'ka_local_music_extra_',
      );
      final coverCacheDir = await Directory.systemTemp.createTemp(
        'ka_local_cover_',
      );
      addTearDown(() async {
        if (rootDir.existsSync()) await rootDir.delete(recursive: true);
        if (extraDir.existsSync()) await extraDir.delete(recursive: true);
        if (coverCacheDir.existsSync()) {
          await coverCacheDir.delete(recursive: true);
        }
      });

      await subDir.create(recursive: true);
      // 创建简单占位音频文件与隐藏文件（验证解析、文件名拆分、过滤隐藏文件）
      await File(
        '${rootDir.path}${Platform.pathSeparator}周杰伦 - 稻香.mp3',
      ).writeAsBytes([0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00]);
      await File(
        '${rootDir.path}${Platform.pathSeparator}._hidden.mp3',
      ).writeAsBytes([0xFF, 0xFB, 0x90, 0x64]);
      await File(
        '${subDir.path}${Platform.pathSeparator}语音备忘.m4a',
      ).writeAsBytes([0x00, 0x00, 0x00, 0x18]);
      await File(
        '${extraDir.path}${Platform.pathSeparator}林俊杰 - 江南.flac',
      ).writeAsBytes([0x66, 0x4C, 0x61, 0x43]);

      final controller = LocalMusicController(
        desktopDefaultRootsOverride: [rootDir.path],
        coverCacheDirOverride: coverCacheDir.path,
        autoInit: false,
      );
      addTearDown(controller.dispose);

      expect(controller.isDesktopMode, isTrue);
      expect(controller.isSupportedPlatform, isTrue);

      expect(await controller.addFolder(rootDir.path), isTrue);
      expect(controller.songs.length, 2);
      final daoXiang = controller.songs.firstWhere((s) => s.title == '稻香');
      expect(daoXiang.artist, '周杰伦');

      // 排除 Recordings 子目录
      await controller.setFolderExcluded(subDir.path, true);
      expect(controller.songs.length, 1);
      expect(controller.songs.single.title, '稻香');

      // 添加第二个目录
      expect(await controller.addFolder(extraDir.path), isTrue);
      expect(controller.songs.length, 2);
      expect(
        controller.songs.any((s) => s.title == '江南' && s.artist == '林俊杰'),
        isTrue,
      );

      // 移除第一个目录后仅保留第二个目录歌曲
      await controller.removeFolder(rootDir.path);
      expect(controller.songs.length, 1);
      expect(controller.songs.single.title, '江南');

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getStringList('settings.local_music_custom_folders'),
        contains(extraDir.absolute.path),
      );
    },
  );

  test(
    'disconnected music folder reports scan failure and unavailableFolders instead of silent success',
    () async {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) {
        return;
      }
      SharedPreferences.setMockInitialValues({});

      final dir = await Directory.systemTemp.createTemp('ka_local_missing_');
      final coverCacheDir = await Directory.systemTemp.createTemp(
        'ka_local_cover2_',
      );
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
        if (coverCacheDir.existsSync()) {
          await coverCacheDir.delete(recursive: true);
        }
      });

      await File(
        '${dir.path}${Platform.pathSeparator}歌手 - 曲目.mp3',
      ).writeAsBytes([0xFF, 0xFB, 0x90, 0x64]);

      final controller = LocalMusicController(
        coverCacheDirOverride: coverCacheDir.path,
        autoInit: false,
      );
      addTearDown(controller.dispose);

      expect(await controller.addFolder(dir.path), isTrue);
      expect(controller.songs.length, 1);
      expect(controller.isPartialScan, isFalse);

      // 模拟外接硬盘拔出/目录被移走
      await dir.delete(recursive: true);
      final ok = await controller.scanLocalMusic();
      expect(ok, isFalse);
      expect(controller.isPartialScan, isTrue);
      expect(controller.scanFailed, isTrue);
      expect(controller.unavailableFolders, contains(dir.absolute.path));
      expect(controller.songs, isEmpty);
    },
  );

  test(
    'adding a readable root succeeds while the full scan still reports an offline drive',
    () async {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) return;
      SharedPreferences.setMockInitialValues({});
      final base = await Directory.systemTemp.createTemp('ka_partial_');
      addTearDown(() => base.delete(recursive: true));
      final old = await Directory('${base.path}/old').create();
      final added = await Directory('${base.path}/new').create();
      final controller = LocalMusicController(
        autoInit: false,
        coverCacheDirOverride: '${base.path}/covers',
      );
      addTearDown(controller.dispose);
      expect(await controller.addFolder(old.path), isTrue);
      await old.delete();
      await File('${added.path}/歌手 - 新曲.wav').writeAsBytes([82, 73, 70, 70]);
      expect(await controller.addFolder(added.path), isTrue);
      expect(controller.songs.single.title, '新曲');
      expect(controller.unavailableFolders, [old.absolute.path]);
      expect(controller.isPartialScan, isTrue);
      expect(await controller.scanLocalMusic(), isFalse);
      expect(await controller.addFolder(old.path), isFalse);
    },
  );

  test(
    'adding a root fails when it becomes unreadable or the scan throws',
    () async {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) return;
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('ka_unreadable_');
      addTearDown(() => dir.delete(recursive: true));
      var shouldThrow = false;
      final controller = LocalMusicController(
        autoInit: false,
        desktopScannerOverride: (roots, _) async {
          if (shouldThrow) throw const FileSystemException('test scan failure');
          return DesktopLocalScanResult(
            songs: const [],
            unavailableFolders: roots,
          );
        },
      );
      addTearDown(controller.dispose);
      expect(await controller.addFolder(dir.path), isFalse);
      shouldThrow = true;
      expect(await controller.addFolder(dir.path), isFalse);
    },
  );

  test(
    'rapid consecutive removeFolder during active scan discards stale results and matches final folders',
    () async {
      if (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux) {
        return;
      }
      SharedPreferences.setMockInitialValues({});

      final dirA = await Directory.systemTemp.createTemp('ka_race_a_');
      final dirB = await Directory.systemTemp.createTemp('ka_race_b_');
      final dirC = await Directory.systemTemp.createTemp('ka_race_c_');
      addTearDown(() async {
        for (final d in [dirA, dirB, dirC]) {
          if (d.existsSync()) await d.delete(recursive: true);
        }
      });

      final firstScanGate = Completer<void>();
      var scanCount = 0;

      final controller = LocalMusicController(
        autoInit: false,
        desktopScannerOverride: (roots, _) async {
          scanCount++;
          if (scanCount == 4) {
            // 拦截主动全量扫描，模拟耗时磁盘扫描期间连续移除 B 和 C
            await firstScanGate.future;
          }
          return DesktopLocalScanResult(
            songs: [
              for (final r in roots)
                Song(
                  id: '$r/song.mp3',
                  title: r.split(Platform.pathSeparator).last,
                  artist: '测试',
                  hash: '$r/song.mp3',
                  source: SongSource.local,
                ),
            ],
          );
        },
      );
      addTearDown(controller.dispose);

      await controller.addFolder(dirA.path); // scan 1
      await controller.addFolder(dirB.path); // scan 2
      await controller.addFolder(dirC.path); // scan 3
      expect(controller.songs.length, 3);

      // 发起第 4 次耗时扫描（包含 A/B/C）
      final inflight = controller.scanLocalMusic();
      await Future<void>.delayed(Duration.zero);

      // 扫描途中连续移除 B 和 C
      final removeB = controller.removeFolder(dirB.path);
      final removeC = controller.removeFolder(dirC.path);

      // 放行已过期的第 4 次扫描
      firstScanGate.complete();
      await Future.wait([inflight, removeB, removeC]);

      // 最终列表必须严格匹配仅剩的 dirA（1 首歌，无残留）
      expect(controller.customFolders, [dirA.absolute.path]);
      expect(controller.songs.length, 1);
      expect(controller.songs.single.id, '${dirA.absolute.path}/song.mp3');
    },
  );

  test('桌面增量扫描命中 mtime+size 索引，跳过重复元数据读取，并识别 .ape 文件', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('ka_inc_scan_');
    final coverDir = await Directory.systemTemp.createTemp('ka_inc_cover_');
    addTearDown(() async {
      if (root.existsSync()) await root.delete(recursive: true);
      if (coverDir.existsSync()) await coverDir.delete(recursive: true);
    });

    final mp3 = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${root.path}/周杰伦 - 晴天.mp3');
    final ape = await File(
      '${root.path}/林俊杰 - 江南.ape',
    ).writeAsBytes([0x4D, 0x41, 0x43, 0x20, 0x00, 0x00]);

    final controller = LocalMusicController(
      autoInit: false,
      coverCacheDirOverride: coverDir.path,
    );
    addTearDown(controller.dispose);

    expect(await controller.addFolder(root.path), isTrue);
    expect(
      controller.songs.map((s) => s.id),
      unorderedEquals([mp3.path, ape.path]),
    );
    expect(controller.lastScanMetadataReads, 2);
    expect(controller.lastScanCacheHits, 0);

    // 二次扫描文件未改动时应全部命中增量索引，不再调用 readMetadata。
    expect(await controller.scanLocalMusic(), isTrue);
    expect(controller.lastScanMetadataReads, 0);
    expect(controller.lastScanCacheHits, 2);

    // 修改其中一个文件大小/mtime 后，仅重新读取该文件。
    await ape.writeAsBytes([0x4D, 0x41, 0x43, 0x20, 0x01, 0x02, 0x03, 0x04]);
    expect(await controller.scanLocalMusic(), isTrue);
    expect(controller.lastScanMetadataReads, 1);
    expect(controller.lastScanCacheHits, 1);
  }, skip: !Platform.isMacOS && !Platform.isWindows && !Platform.isLinux);

  test('桌面合并与下载目录冲突时保留下载来源元数据，同时维持本地 id 与 SongSource.local', () async {
    final root = await Directory.systemTemp.createTemp('ka_provenance_');
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final folder = await Directory('${root.path}/downloads').create();
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${folder.path}/provenance.mp3');

    final downloadedSong = Song(
      id: 'online-1',
      hash: 'ONLINE_STD_HASH',
      highHash: 'ONLINE_HQ_HASH',
      losslessHash: 'ONLINE_SQ_HASH',
      title: '晴天',
      artist: '周杰伦',
      artists: const [ArtistRef(id: '3520', name: '周杰伦')],
      albumId: 'album-42',
      albumAudioId: 'audio-99',
      albumName: '叶惠美',
      releaseDate: DateTime(2003, 7, 31),
      duration: const Duration(seconds: 269),
    );
    final service = DownloadService();
    addTearDown(service.dispose);
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': folder.path,
      'ka_music_downloads_index': jsonEncode([
        {
          'song': downloadedSong.toCache(),
          'quality': AudioQuality.high.apiValue,
          'filePath': file.path,
          'playbackStamp': await service.downloadStamp(file.path),
        },
      ]),
    });

    final client = ApiClient();
    addTearDown(client.close);
    final downloads = DownloadController(service, MusicApi(client));
    addTearDown(downloads.dispose);
    await downloads.initialize();

    final local = LocalMusicController(
      downloads: downloads,
      desktopDefaultRootsOverride: const [],
      coverCacheDirOverride: '${root.path}/covers',
    );
    addTearDown(local.dispose);
    await local.initialized;

    // 添加同一目录为自定义本地目录，触发 _mergeDesktopSongs 路径冲突合并。
    expect(await local.addFolder(folder.path), isTrue);
    expect(local.songs, hasLength(1));
    final merged = local.songs.single;
    expect(merged.id, file.path);
    expect(merged.source, SongSource.local);
    expect(merged.hash, 'ONLINE_STD_HASH');
    expect(merged.highHash, 'ONLINE_HQ_HASH');
    expect(merged.losslessHash, 'ONLINE_SQ_HASH');
    expect(merged.albumId, 'album-42');
    expect(merged.albumAudioId, 'audio-99');
    expect(merged.releaseDate, DateTime(2003, 7, 31));
    expect(merged.artists.map((a) => a.id), ['3520']);
  }, skip: !Platform.isMacOS && !Platform.isWindows && !Platform.isLinux);
}
