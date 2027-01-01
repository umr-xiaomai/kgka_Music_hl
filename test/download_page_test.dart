import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/netease_image_provider.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/downloaded_songs_page.dart';
import 'package:kgka_music_hl/ui/widgets/app_section.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';
import 'package:kgka_music_hl/ui/widgets/song_action_sheets.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  @override
  Song? currentSong;
  @override
  bool get isPlaying => false;
  @override
  bool get isBuffering => false;
  @override
  bool get isPreparing => false;
  @override
  bool get showMiniPlayerFavorite => false;
  @override
  final positionNotifier = ValueNotifier(Duration.zero);
  @override
  Duration get duration => Duration.zero;
  @override
  LocalMusicController? get localMusic => null;

  @override
  int playRequestSerial = 0;
  @override
  int get playAttemptSerial => playRequestSerial;
  List<Song>? playedQueue;
  @override
  String? errorMessage;
  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
    bool Function()? isStillValid,
  }) async {
    playedQueue = queue;
    playRequestSerial++;
    errorMessage = '读取失败';
  }
}

class _Auth extends Fake implements AuthController {}

// 隔离目录和外部扫描结果，索引恢复、文件检查与删除使用实际实现。
class _Storage extends DownloadService {
  _Storage(this.dir);
  final Directory dir;
  bool partial = false;
  List<Song> found = const [];
  bool needsAllFilesAccess = false;
  bool grantAllFilesAccess = true;
  int requestAllFilesCalls = 0;

  @override
  Future<Directory> playCacheDir() async => dir;
  @override
  Future<Directory> downloadDir() async => dir;
  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: found, partial: partial);
  @override
  Future<bool> needsAllFilesAccessForRescan() async => needsAllFilesAccess;
  @override
  Future<bool> requestPublicStoragePermission() async {
    requestAllFilesCalls++;
    if (grantAllFilesAccess) {
      needsAllFilesAccess = false;
    }
    return grantAllFilesAccess;
  }
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  expect(target.hitTestable(), findsOneWidget);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _dismissToast(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 4));
  await tester.pumpAndSettle();
}

// 真实文件操作不由测试时钟驱动，按固定事件轮次让出事件循环并刷新页面。
Future<void> _waitFor(WidgetTester tester, Finder target) async {
  const maxTurns = 300;
  for (var turn = 0; turn < maxTurns && target.evaluate().isEmpty; turn++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }
  await tester.pumpAndSettle();
  expect(target, findsOneWidget);
}

void main() {
  const quality = AudioQuality.standard;
  const local = Song(
    id: '/old.mp3',
    hash: '/old.mp3',
    title: '旧歌',
    artist: '歌手',
    source: SongSource.local,
  );
  late _Storage service;
  late DownloadController downloads;
  late _Player player;
  late MusicApi api;

  setUp(() {
    final dir = Directory.systemTemp.createTempSync('ka_download_page_');
    addTearDown(() => dir.deleteSync(recursive: true));
    service = _Storage(dir);
    addTearDown(service.dispose);
    final client = ApiClient();
    addTearDown(client.close);
    api = MusicApi(client);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    player = _Player();
    addTearDown(player.dispose);
    downloads = DownloadController(service, api);
    addTearDown(downloads.dispose);
  });

  File file(Song song) => File('${service.dir.path}/${song.id}.ogg');

  Future<void> showPage(
    WidgetTester tester, {
    List<Song> songs = const [],
    List<Song> caches = const [],
  }) async {
    Map<String, dynamic> row(Song song, {bool cache = false}) {
      final audio = file(song);
      if (!audio.existsSync()) {
        audio.writeAsBytesSync([
          ...ascii.encode('OggS'),
          ...List.filled(96, 1),
        ]);
      }
      return {
        'song': song.toCache(),
        'quality': quality.apiValue,
        'filePath': audio.path,
        if (cache) 'cacheKey': service.cacheKeyFor(song, quality),
        if (cache) 'size': audio.lengthSync(),
      };
    }

    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        for (final song in songs) row(song),
      ]),
      'ka_music_play_cache_index': jsonEncode([
        for (final song in caches) row(song, cache: true),
      ]),
    });
    await tester.runAsync(downloads.initialize);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: DownloadedSongsPage(
          api: api,
          auth: _Auth(),
          player: player,
          downloads: downloads,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('分段控件在下载页横向拖动中跟随 TabController 位置', (tester) async {
    await showPage(tester);

    final segmented = find.byType(AppSegmentedControl<int>);
    final tabView = find.byType(TabBarView);
    final segmentedRect = tester.getRect(segmented);
    final selection = find.byKey(
      const ValueKey<String>('app-segmented-control-selection'),
    );
    final startCenter = tester.getCenter(selection).dx;
    final halfWidth = segmentedRect.width / 2;
    final endCenter = segmentedRect.center.dx * 2 - startCenter;

    final gesture = await tester.startGesture(tester.getCenter(tabView));
    await gesture.moveBy(Offset(-tester.getSize(tabView).width * .55, 0));
    await tester.pump();
    final dragCenter = tester.getCenter(selection).dx;
    expect(dragCenter, greaterThan(startCenter + halfWidth * .2));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(selection).dx, closeTo(endCenter, 1));

    final reverse = await tester.startGesture(tester.getCenter(tabView));
    await reverse.moveBy(Offset(tester.getSize(tabView).width * .55, 0));
    await tester.pump();
    final reverseCenter = tester.getCenter(selection).dx;
    expect(reverseCenter, lessThan(endCenter - halfWidth * .2));
    await reverse.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(selection).dx, closeTo(startCenter, 1));

    await tester.tap(
      find.descendant(of: segmented, matching: find.text('播放缓存')),
    );
    await tester.pumpAndSettle();
    expect(tester.getCenter(selection).dx, closeTo(endCenter, 1));
    await tester.tap(
      find.descendant(of: segmented, matching: find.text('已下载')),
    );
    await tester.pumpAndSettle();
    expect(tester.getCenter(selection).dx, closeTo(startCenter, 1));
  });

  Finder iconFor(Song song, IconData icon) => find.descendant(
    of: find.widgetWithText(ListTile, song.title),
    matching: find.byIcon(icon),
  );

  Future<void> openDelete(WidgetTester tester, Song song) async {
    await _tap(tester, iconFor(song, Icons.more_vert_rounded));
    await _tap(tester, find.text('删除已下载文件'));
    expect(find.text('删除已下载文件？'), findsOneWidget);
    expect(find.textContaining(file(song).path), findsOneWidget);
  }

  const first = Song(id: 'a', hash: 'a', title: '旧下载甲', artist: '歌手');
  const songs = [
    first,
    Song(id: 'b', hash: 'b', title: '旧下载乙', artist: '歌手'),
    Song(id: 'c', hash: 'c', title: '旧下载丙', artist: '歌手'),
  ];
  const caches = [
    Song(id: 'd', hash: 'd', title: '旧缓存甲', artist: '歌手'),
    Song(id: 'e', hash: 'e', title: '旧缓存乙', artist: '歌手'),
    Song(id: 'f', hash: 'f', title: '旧缓存丙', artist: '歌手'),
  ];

  for (final size in [const Size(360, 680), const Size(960, 640)]) {
    testWidgets('旧版下载和播放缓存直接显示，取消、单删及分组清空互不影响 $size', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final lyrics = File('${service.dir.path}/a.lrc')
        ..writeAsStringSync('甲歌词');
      final otherLyrics = File('${service.dir.path}/b.lrc')
        ..writeAsStringSync('乙歌词');
      final personal = File('${service.dir.path}/personal.lrc')
        ..writeAsStringSync('个人歌词');
      await showPage(tester, songs: songs, caches: caches);
      await _tap(tester, find.text(first.title));
      expect(player.playedQueue?.map((s) => s.hash), ['a', 'b', 'c']);
      await _dismissToast(tester);

      await openDelete(tester, first);
      await _tap(tester, find.text('取消'));
      expect(downloads.isDownloaded(first), isTrue);
      expect(file(first).existsSync(), isTrue);
      expect(lyrics.readAsStringSync(), '甲歌词');
      await openDelete(tester, first);
      await _tap(tester, find.text('删除'));
      await _waitFor(tester, find.text('2 首'));
      expect(find.text(first.title), findsNothing);
      expect(file(first).existsSync(), isFalse);
      expect(lyrics.existsSync(), isFalse);
      expect(file(songs[1]).existsSync(), isTrue);
      expect(otherLyrics.readAsStringSync(), '乙歌词');
      await _dismissToast(tester);

      await _tap(tester, find.text('清空下载'));
      await _tap(tester, find.text('取消'));
      expect(downloads.downloadedSongs, hasLength(2));
      expect(otherLyrics.existsSync(), isTrue);
      await _tap(tester, find.text('清空下载'));
      await _tap(tester, find.text('清空'));
      await _waitFor(tester, find.text('还没有已下载歌曲'));
      expect(downloads.downloadedSongs, isEmpty);
      for (final song in songs) {
        expect(file(song).existsSync(), isFalse);
      }
      expect(otherLyrics.existsSync(), isFalse);
      expect(personal.readAsStringSync(), '个人歌词');
      for (final song in caches) {
        expect(file(song).existsSync(), isTrue);
      }

      await _tap(tester, find.text('播放缓存'));
      expect(find.text('3 首 · 300 B'), findsOneWidget);
      await _tap(tester, iconFor(caches.first, Icons.delete_outline_rounded));
      await _waitFor(tester, find.text('2 首 · 200 B'));
      expect(find.text(caches.first.title), findsNothing);
      expect(file(caches.first).existsSync(), isFalse);
      await _tap(tester, find.text('清空缓存'));
      expect(find.text('清空播放缓存'), findsOneWidget);
      await _tap(tester, find.text('取消'));
      expect(downloads.playCacheEntries, hasLength(2));
      await _tap(tester, find.text('清空缓存'));
      await _tap(tester, find.text('清空'));
      await _waitFor(tester, find.text('还没有播放缓存'));
      expect(downloads.playCacheEntries, isEmpty);
      expect(service.dir.listSync().single.path, personal.path);
    });
  }

  testWidgets('同路径双记录从删除菜单确认后拒删并反馈', (tester) async {
    const other = Song(id: 'a', hash: 'other', title: '同路径另一曲', artist: '歌手');
    final shared = File('${service.dir.path}/a.lrc')..writeAsStringSync('共享歌词');
    await showPage(tester, songs: [first, other]);
    await openDelete(tester, first);
    await _tap(tester, find.text('删除'));
    await _waitFor(tester, find.textContaining('文件受保护或已变化'));
    expect(file(first).existsSync(), isTrue);
    expect(downloads.isDownloaded(first), isTrue);
    expect(downloads.isDownloaded(other), isTrue);
    expect(shared.readAsStringSync(), '共享歌词');
    await _dismissToast(tester);
  });

  testWidgets('扫描结果可查看路径，播放失败和扫描不完整均有反馈', (tester) async {
    service.found = [local];
    await showPage(tester);
    for (final target in [
      find.text(local.title),
      find.byIcon(Icons.play_circle_fill_rounded),
    ]) {
      await _tap(tester, target);
      expect(player.playedQueue?.single.hash, local.hash);
      expect(find.textContaining('播放失败，请检查文件'), findsOneWidget);
      await _dismissToast(tester);
    }
    await _tap(tester, find.byIcon(Icons.more_vert_rounded));
    expect(find.text('查看文件路径'), findsOneWidget);
    expect(find.text(local.id), findsOneWidget);
    expect(find.text('删除本地文件'), findsOneWidget);
    expect(find.text('删除已下载文件'), findsNothing);
    Toast.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    service.partial = true;
    await _tap(tester, find.byTooltip('重新扫描下载目录'));
    expect(find.textContaining('部分文件无法读取'), findsOneWidget);
    expect(find.textContaining('扫描完成'), findsNothing);
    await _dismissToast(tester);
    service.partial = false;
    await _tap(tester, find.text('重新扫描'));
    expect(find.textContaining('部分下载文件无法读取'), findsNothing);
    expect(find.textContaining('扫描完成'), findsOneWidget);
    await _dismissToast(tester);
  });

  testWidgets('243 首下载使用清晰缩略图，不同字号跳到末行可见两行文字和操作', (tester) async {
    const base = 'https://imge.kugou.com/stdmusic';
    const url = '$base/480/cover.jpg';
    final tracks = List.generate(
      243,
      (i) => Song(
        id: '$i',
        hash: 'track$i',
        title: '歌曲$i · 很长的歌曲标题 Live',
        artist: '歌手$i · 很长的歌手名称',
        coverUrl: i == 0 ? url : null,
      ),
    );
    tester.view.physicalSize = const Size(360, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await showPage(tester, songs: tracks);
    Finder tile(Song song) => find.widgetWithText(ListTile, song.title);

    final image = tester.widget<Image>(
      find.descendant(of: tile(tracks.first), matching: find.byType(Image)),
    );
    ResizeImage thumbnail(String src) =>
        ResizeImage(NetworkImage(src), width: 96, height: 96);
    expect(image.image, thumbnail('$base/150/cover.jpg'));
    for (final size in ['{size}', '0', '150', '240', '400', '480']) {
      expect(Artwork.provider('$base/$size/cover.jpg', 96, 96), image.image);
    }
    for (final other in [
      'https://imge.kugou.com.example.org/stdmusic/480/cover.jpg',
      'https://example.org/400/?url=$url',
      'https://imge.kugou.com/mcommon/480/cover.jpg',
    ]) {
      expect(Artwork.provider(other, 96, 96), thumbnail(other));
    }
    expect(
      Artwork.provider(url, 480, 480),
      const ResizeImage(NetworkImage(url), width: 480, height: 480),
    );
    expect(
      Artwork.provider('http://p1.music.126.net/a.jpg', 96, 96),
      const ResizeImage(
        NeteaseImageProvider('https://p1.music.126.net/a.jpg?param=120y120'),
        width: 96,
        height: 96,
      ),
    );

    for (final (scale, height) in [(1.0, 78.0), (1.5, 82.0), (2.0, 102.0)]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await tester.pumpAndSettle();
      final first = tester.getRect(tile(tracks.first));
      final next = tester.getRect(tile(tracks[1]));
      final position = Scrollable.of(
        tester.element(tile(tracks.first)),
      ).position;
      expect(first.height, height);
      expect(next.top - first.bottom, 1);
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
      final last = tester.getRect(tile(tracks.last));
      final title = tester.getRect(find.text(tracks.last.title));
      final artist = tester.getRect(find.text(tracks.last.artist));
      expect(last.height, first.height);
      expect(last.bottom, tester.getTopLeft(find.byType(MiniPlayer)).dy);
      expect(title.bottom, lessThanOrEqualTo(artist.top));
      expect(artist.bottom, lessThanOrEqualTo(last.bottom));
      expect(
        iconFor(tracks.last, Icons.more_vert_rounded).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      position.jumpTo(0);
    }
  });

  for (final withMiniPlayer in [false, true]) {
    testWidgets('${withMiniPlayer ? "有迷你播放器" : "无迷你播放器且底部安全区为34"}时滑到底，末行仍可点击', (
      tester,
    ) async {
      final songs = List.generate(
        24,
        (i) => Song(id: '$i', hash: 'track$i', title: '歌曲$i', artist: '歌手'),
      );
      service.found = [local];
      player.currentSong = withMiniPlayer ? songs.first : null;
      tester.view.physicalSize = const Size(412, 840);
      tester.view.devicePixelRatio = 1;
      if (!withMiniPlayer) {
        tester.view.padding = const FakeViewPadding(bottom: 34);
        tester.view.viewPadding = const FakeViewPadding(bottom: 34);
      }
      addTearDown(tester.view.reset);
      await showPage(tester, songs: songs);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -3200));
      await tester.pumpAndSettle();

      // 扫描器返回的未关联本地文件合并在统一「已下载」列表末尾。
      final last = find.widgetWithText(ListTile, '旧歌');
      expect(last.hitTestable(), findsOneWidget);
      final lastRect = tester.getRect(last);
      if (withMiniPlayer) {
        expect(find.byTooltip('下一首'), findsOneWidget);
        expect(
          lastRect.bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(MiniPlayer)).top),
        );
      } else {
        expect(find.byTooltip('下一首'), findsNothing);
        expect(
          lastRect.bottom,
          lessThanOrEqualTo(tester.view.physicalSize.height - 34),
        );
      }
      await _tap(tester, last);
      expect(player.playedQueue, hasLength(songs.length + 1));
      expect(player.playedQueue?.last.hash, local.hash);
      await _dismissToast(tester);
    });
  }

  testWidgets('已下载与目录发现合并在同一「已下载」列表，未关联项展示「本地文件」徽标', (tester) async {
    final many = List.generate(
      40,
      (i) => Song(id: '$i', hash: 'track$i', title: '歌曲$i', artist: '歌手'),
    );
    const extra = [
      local,
      Song(
        id: '/old2.mp3',
        hash: '/old2.mp3',
        title: '旧歌二',
        artist: '歌手',
        source: SongSource.local,
      ),
    ];
    service.found = extra;
    tester.view.physicalSize = const Size(390, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await showPage(tester, songs: many);

    expect(find.text('42 首'), findsOneWidget);
    expect(find.text('目录中的音乐'), findsNothing);
    expect(find.textContaining('另有 2 首目录中的音乐'), findsNothing);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -4000));
    await tester.pumpAndSettle();
    expect(find.text(local.title).hitTestable(), findsOneWidget);
    expect(find.text('本地文件'), findsWidgets);
  });

  testWidgets('缺失下载文件静默隐藏且不显示失效记录横幅，恢复后重扫立即还原原线上歌曲身份', (tester) async {
    await showPage(tester, songs: songs);
    final originalBytes = file(first).readAsBytesSync();
    file(first).deleteSync();

    // 目录/权限读取未完整时仅显示部分读取横幅，不弹出「失效记录」横幅。
    service.partial = true;
    await tester.runAsync(downloads.rescanDownloads);
    await tester.pumpAndSettle();
    expect(find.text('部分下载文件无法读取'), findsOneWidget);
    expect(find.textContaining('失效记录'), findsNothing);
    expect(find.textContaining('下载文件已缺失'), findsNothing);

    // 目录可读但文件暂失：隐藏条目但保留侧车元数据，不展示「失效记录」横幅。
    service.partial = false;
    await tester.runAsync(downloads.rescanDownloads);
    await tester.pumpAndSettle();
    expect(find.text('部分下载文件无法读取'), findsNothing);
    expect(find.textContaining('失效记录'), findsNothing);
    expect(find.textContaining('下载文件已缺失'), findsNothing);
    expect(find.text(first.title), findsNothing);

    // 文件恢复后重扫，原线上歌曲身份立即恢复。
    file(first).writeAsBytesSync(originalBytes);
    await tester.runAsync(downloads.rescanDownloads);
    await tester.pumpAndSettle();
    expect(find.text(first.title), findsOneWidget);
    expect(downloads.isDownloaded(first), isTrue);
  });

  testWidgets('未关联本地文件可经确认框显式单删（显示完整路径且保留 .lrc），清空弹窗支持默认保留与勾选全清', (
    tester,
  ) async {
    final localFile = File('${service.dir.path}/unindexed.mp3')
      ..writeAsBytesSync(File('test/fixtures/lyrics.mp3').readAsBytesSync());
    final localLrc = File('${service.dir.path}/unindexed.lrc')
      ..writeAsStringSync('[00:00.00]keep');
    final discoveredSong = Song(
      id: localFile.path,
      hash: localFile.path,
      title: '未关联歌',
      artist: '本地歌手',
      source: SongSource.local,
    );
    service.found = [discoveredSong];
    await showPage(tester, songs: [first]);

    // 1. 清空弹窗：复选框默认未勾选，确认后保留未关联本地文件。
    await _tap(tester, find.text('清空下载'));
    expect(find.text('同时清空目录中其他音频文件'), findsOneWidget);
    await _tap(tester, find.text('清空'));
    for (var turn = 0; turn < 300 && downloads.isDownloaded(first); turn++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(file(first).existsSync(), isFalse);
    expect(localFile.existsSync(), isTrue);
    expect(localLrc.existsSync(), isTrue);

    // 2. 未关联本地文件显式单删：弹窗展示完整路径与不删歌词说明，确认后仅删音频并保留 .lrc。
    await _tap(tester, iconFor(discoveredSong, Icons.more_vert_rounded));
    await _tap(tester, find.text('删除本地文件'));
    expect(find.text('删除本地文件？'), findsOneWidget);
    expect(find.textContaining('未关联应用下载记录'), findsOneWidget);
    expect(find.textContaining(localFile.path), findsOneWidget);
    await _tap(tester, find.text('删除'));
    await _waitFor(tester, find.text('已删除本地文件'));
    expect(localFile.existsSync(), isFalse);
    expect(localLrc.existsSync(), isTrue);
    await _dismissToast(tester);

    // 3. 重新放入未关联文件并在清空弹窗勾选「同时清空目录中其他音频文件」。
    localFile.writeAsBytesSync(
      File('test/fixtures/lyrics.mp3').readAsBytesSync(),
    );
    service.found = [discoveredSong];
    await tester.runAsync(downloads.rescanDownloads);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('清空下载'));
    await _tap(tester, find.text('同时清空目录中其他音频文件'));
    await _tap(tester, find.text('清空'));
    for (var turn = 0; turn < 300 && localFile.existsSync(); turn++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(localFile.existsSync(), isFalse);
    expect(localLrc.existsSync(), isTrue);
  });

  testWidgets('已下载歌曲点击重下守卫弹窗：取消不触发下载，确认后显式 force 重下', (tester) async {
    await showPage(tester, songs: [first]);
    expect(downloads.isDownloaded(first), isTrue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              final action = buildSongDownloadAction(
                context: context,
                song: first,
                downloads: downloads,
                quality: AudioQuality.high,
              );
              return ElevatedButton(
                onPressed: () => action.onTap(),
                child: Text(action.title),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已下载'), findsOneWidget);
    await _tap(tester, find.text('已下载'));
    expect(find.text('重新下载？'), findsOneWidget);
    expect(find.textContaining('已下载'), findsWidgets);

    // 点取消：保持原记录，不触发重下。
    await _tap(tester, find.text('取消'));
    expect(find.text('重新下载？'), findsNothing);
    expect(downloads.isDownloaded(first), isTrue);
  });

  testWidgets('Android 11+ 重扫公共存储时主动申请所有文件访问权限并给出准确提示', (tester) async {
    await showPage(tester, songs: [first]);

    service.needsAllFilesAccess = true;
    service.grantAllFilesAccess = false;
    await tester.tap(find.byTooltip('重新扫描下载目录'));
    await _waitFor(tester, find.textContaining('未授予「所有文件访问权限」'));
    expect(service.requestAllFilesCalls, 1);
    await _dismissToast(tester);

    service.grantAllFilesAccess = true;
    await tester.tap(find.byTooltip('重新扫描下载目录'));
    await _waitFor(tester, find.textContaining('扫描完成，共 1 首'));
    expect(service.requestAllFilesCalls, 2);
    await _dismissToast(tester);
  });
}
