import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/artist_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

class _StubDownloads extends Fake implements DownloadController {
  final downloadedHashes = <String>{};
  final downloadingHashes = <String>{};
  final downloadCalls = <(Song, AudioQuality)>[];

  @override
  bool isDownloaded(Song song) => downloadedHashes.contains(song.hash);

  @override
  DownloadEntry? entryFor(Song song) {
    if (downloadedHashes.contains(song.hash)) {
      return DownloadEntry(
        song: song,
        quality: AudioQuality.lossless,
        status: DownloadStatus.downloaded,
        filePath: '/tmp/${song.hash}.flac',
      );
    }
    if (downloadingHashes.contains(song.hash)) {
      return DownloadEntry(
        song: song,
        quality: AudioQuality.lossless,
        status: DownloadStatus.downloading,
        progress: 0.5,
      );
    }
    return null;
  }

  @override
  Future<void> download(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) async {
    downloadCalls.add((song, quality));
  }
}

class _Player extends Fake with ChangeNotifier implements PlayerController {
  _Player(this.downloadController);

  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  @override
  final _StubDownloads downloadController;
  @override
  AudioQuality get downloadQuality => AudioQuality.high;
  @override
  Song? get currentSong => null;
  @override
  bool get isPlaying => false;
}

Future<({_StubDownloads downloads})> _openArtistDetail(
  WidgetTester tester,
) async {
  SharedPreferences.setMockInitialValues({});
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final client = ApiClient(
    client: MockClient((request) async {
      switch (request.url.path) {
        case '/artist/detail':
          return jsonResponse({
            'status': 1,
            'data': {'author_id': '887', 'author_name': '周杰伦'},
          });
        case '/artist/audios':
          return jsonResponse({
            'status': 1,
            'data': [
              {
                'audio_id': '1',
                'hash': 'HASH_ARTIST_SONG_1',
                'audio_name': '稻香',
                'author_name': '周杰伦',
                'album_name': '魔杰座',
                'timelength': 223000,
              },
            ],
          });
        case '/artist/albums':
          return jsonResponse({'status': 1, 'data': []});
        default:
          return jsonResponse({'status': 1, 'data': []});
      }
    }),
  );
  addTearDown(client.close);
  final api = MusicApi(client);
  final auth = AuthController(api, CacheService(store: NoDiskStore()));
  addTearDown(auth.dispose);
  final downloads = _StubDownloads();
  final player = _Player(downloads);

  await tester.pumpWidget(
    MaterialApp(
      home: ArtistDetailPage(
        api: api,
        auth: auth,
        artist: const ArtistRef(id: '887', name: '周杰伦'),
        player: player,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (downloads: downloads);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('ArtistDetailPage 更多菜单与桌面右键菜单均提供下载操作并反映下载状态', (tester) async {
    final env = await _openArtistDetail(tester);
    expect(find.text('稻香'), findsOneWidget);

    // 1. 点击「更多」打开底部操作菜单并点击下载
    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    expect(find.text('下一首播放'), findsOneWidget);
    expect(find.text('添加到歌单'), findsOneWidget);
    expect(find.text('下载'), findsOneWidget);

    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(env.downloads.downloadCalls, hasLength(1));
    expect(env.downloads.downloadCalls.single.$1.hash, 'HASH_ARTIST_SONG_1');
    expect(env.downloads.downloadCalls.single.$2, AudioQuality.high);

    // 2. 桌面右键菜单在已下载状态显示「已下载」
    env.downloads.downloadedHashes.add('HASH_ARTIST_SONG_1');
    await tester.tap(
      find.text('稻香'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('下一首播放'), findsOneWidget);
    expect(find.text('添加到歌单'), findsOneWidget);
    expect(find.text('已下载'), findsOneWidget);
    Navigator.of(tester.element(find.text('已下载'))).pop();
    await tester.pumpAndSettle();

    // 3. 桌面右键菜单在下载中状态显示「下载中」且不可重复触发
    env.downloads.downloadedHashes.clear();
    env.downloads.downloadingHashes.add('HASH_ARTIST_SONG_1');
    await tester.tap(
      find.text('稻香'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('下载中'), findsOneWidget);
    await tester.tap(find.text('下载中'));
    await tester.pump();
    expect(env.downloads.downloadCalls, hasLength(1));
  });
}
