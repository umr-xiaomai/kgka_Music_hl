import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/downloaded_songs_page.dart';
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
  }) async {
    playedQueue = queue;
    playRequestSerial++;
    errorMessage = '读取失败';
  }
}

class _Auth extends Fake implements AuthController {}

class _Scanner extends DownloadService {
  bool partial = false;
  String stamp = '100';
  @override
  Future<int> fileSize(String path) async => 100;
  @override
  Future<String?> downloadStamp(String path) async => stamp;
  @override
  Future<DownloadScan> discover(Set<String> known) async => (
    songs: const [
      Song(
        id: '/old.mp3',
        hash: '/old.mp3',
        title: '旧歌',
        artist: '歌手',
        source: SongSource.local,
      ),
    ],
    partial: partial,
  );
}

class _RelinkController extends DownloadController {
  _RelinkController(super.service, super.api);
  int calls = 0;

  @override
  int get relinkableCount => 1;

  @override
  Future<int> relinkLegacyDownloads() async {
    calls++;
    return 1;
  }
}

void main() {
  testWidgets('恢复旧下载需要确认，取消和扫描结果变化均不修改关联', (tester) async {
    SharedPreferences.setMockInitialValues({});
    ThemeController();
    final api = MusicApi(ApiClient());
    final service = _Scanner();
    final downloads = _RelinkController(service, api);
    addTearDown(service.dispose);
    addTearDown(downloads.dispose);
    await downloads.initialize();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: DownloadedSongsPage(
          api: api,
          auth: _Auth(),
          player: _Player(),
          downloads: downloads,
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final action in ['取消', '变更', '确认']) {
      await tester.tap(find.text('恢复关联'));
      await tester.pumpAndSettle();
      expect(find.text('恢复下载关联？'), findsOneWidget);
      if (action == '变更') await downloads.rescanDownloads();
      await tester.tap(find.text(action == '取消' ? '取消' : '恢复关联').last);
      await tester.pumpAndSettle();
      expect(downloads.calls, action == '确认' ? 1 : 0);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('扫描结果可查看路径，不提供删除入口，扫描不完整时不报成功', (tester) async {
    SharedPreferences.setMockInitialValues({});
    ThemeController();
    final api = MusicApi(ApiClient());
    final service = _Scanner();
    addTearDown(service.dispose);
    final downloads = DownloadController(service, api);
    await downloads.initialize();
    final player = _Player();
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
    expect(find.text('旧歌'), findsOneWidget);
    expect(find.text('清空下载'), findsNothing);
    for (final target in [find.text('旧歌'),find.byIcon(Icons.play_circle_fill_rounded)]) {
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(player.playedQueue?.single.hash, '/old.mp3');
      expect(find.textContaining('播放失败，请检查文件'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await tester.pumpAndSettle();
    expect(find.text('查看文件路径'), findsOneWidget);
    expect(find.text('删除下载'), findsNothing);
    expect(find.text('删除本地文件'), findsNothing);
    expect(find.text('移除下载记录'), findsNothing);
    Toast.navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    service.partial = true;
    await tester.tap(find.byTooltip('重新扫描下载目录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('部分文件无法读取'), findsOneWidget);
    expect(find.textContaining('扫描完成'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.textContaining('扫描不完整'), findsOneWidget);
    service.partial = false;
    await tester.tap(find.text('重新扫描'));
    await tester.pumpAndSettle();
    expect(find.textContaining('扫描不完整'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });
  testWidgets('旧版下载可选择仅移除记录，操作后立即显示只读音乐', (tester) async {
    const track = Song(
      id: 'online',
      title: '线上记录',
      artist: '歌手',
      hash: 'online',
    );
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        {
          'song': track.toCache(),
          'filePath': '/old.mp3',
          'quality': AudioQuality.standard.apiValue,
        },
      ]),
    });
    ThemeController();
    final api = MusicApi(ApiClient());
    final service = _Scanner();
    addTearDown(service.dispose);
    final downloads = DownloadController(service, api);
    await downloads.initialize();
    final player = _Player();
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
    expect(find.text('线上记录'), findsOneWidget);
    await tester.tap(find.text('线上记录'));
    await tester.pumpAndSettle();
    expect(player.playedQueue?.single.hash, 'online');
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('目录中的音乐'), findsNothing);
    service.stamp = '200';
    await tester.tap(find.byTooltip('重新扫描下载目录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('部分文件已变更'), findsOneWidget);
    expect(find.text('目录中的音乐'), findsOneWidget);
    expect(find.text('线上记录'), findsNothing);
    service.stamp = '100';
    await tester.tap(find.byTooltip('重新扫描下载目录'));
    await tester.pumpAndSettle();
    expect(find.text('线上记录'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await tester.pumpAndSettle();
    expect(find.text('删除本地文件'), findsOneWidget);
    await tester.tap(find.text('移除下载记录'));
    await tester.pumpAndSettle();
    expect(find.text('目录中的音乐'), findsOneWidget);
    expect(find.text('旧歌'), findsOneWidget);
    expect(find.text('清空下载'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('有迷你播放器时滑到底，最后一首停在播放栏上方', (tester) async {
    final songs = List.generate(
      24,
      (i) => Song(id: '$i', hash: 'track$i', title: '歌曲$i', artist: '歌手'),
    );
    SharedPreferences.setMockInitialValues({
      'ka_music_downloads_index': jsonEncode([
        for (final song in songs)
          {
            'song': song.toCache(),
            'filePath': '/${song.id}.mp3',
            'quality': '320',
          },
      ]),
    });
    final theme = ThemeController();
    addTearDown(theme.dispose);
    final api = MusicApi(ApiClient());
    final service = _Scanner();
    addTearDown(service.dispose);
    final downloads = DownloadController(service, api);
    addTearDown(downloads.dispose);
    await downloads.initialize();
    final player = _Player()..currentSong = songs.first;
    addTearDown(player.dispose);
    tester.view.physicalSize = const Size(412, 840);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadedSongsPage(
          api: api,
          auth: _Auth(),
          player: player,
          downloads: downloads,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -3200));
    await tester.pumpAndSettle();
    // 扫描器在已下载分组后还返回一首「目录中的音乐」。
    final last = find.widgetWithText(ListTile, '旧歌');
    expect(last.hitTestable(), findsOneWidget);
    final bar = tester.getCenter(find.byIcon(Icons.skip_next_rounded)).dy;
    expect(bar - tester.getBottomLeft(last).dy, inInclusiveRange(30, 50));
  });

  testWidgets('已下载列表在 CustomScrollView 末尾保留底部安全区留白', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final theme = ThemeController();
    addTearDown(theme.dispose);
    final api = MusicApi(ApiClient());
    final service = _Scanner();
    addTearDown(service.dispose);
    final downloads = DownloadController(service, api);
    addTearDown(downloads.dispose);
    await downloads.initialize();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(400, 800),
            padding: EdgeInsets.only(bottom: 34),
          ),
          child: DownloadedSongsPage(
            api: api,
            auth: _Auth(),
            player: _Player(),
            downloads: downloads,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CustomScrollView), findsOneWidget);
    // Scaffold(extendBody: true) 会把 bottomNavigationBar 高度叠加进 MediaQuery.padding.bottom
    // （34 安全区 + 10 MiniPlayer 底部留白 = 44）。
    expect(
      find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.byWidgetPredicate(
          (w) => w is SizedBox && w.height == 44,
        ),
      ),
      findsOneWidget,
    );
  });
}
