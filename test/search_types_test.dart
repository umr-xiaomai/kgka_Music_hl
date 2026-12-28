import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/search_history_service.dart';
import 'package:kgka_music_hl/ui/pages/artist_detail_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';

class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  @override
  DownloadController? get downloadController => null;
  @override
  AudioQuality get audioQuality => AudioQuality.standard;
  @override
  AudioQuality get downloadQuality => AudioQuality.lossless;
  @override
  Song? get currentSong => null;
}

const _songEnvelope = {
  'status': 1,
  'data': {
    'lists': [
      {'FileHash': 'abc', 'OriSongName': 'Rain', 'SingerName': '某人'},
    ],
  },
};

Future<void> _openSearch(
  WidgetTester tester,
  Future<http.Response> Function(Uri url) respond, {
  Size size = const Size(1080, 720),
}) async {
  SharedPreferences.setMockInitialValues({});
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = ApiClient(client: MockClient((r) async => respond(r.url)));
  addTearDown(client.close);
  final api = MusicApi(client);
  final auth = AuthController(api, CacheService());
  addTearDown(auth.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: SearchPage(
        api: api,
        auth: auth,
        player: _Player(),
        initialKeyword: '小雨',
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('歌手标签请求 /search/author 并展示统计，点击进入歌手详情', (tester) async {
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (url.path == '/search/author') {
        return jsonResponse({
          'status': 1,
          'data': [
            {
              'AuthorId': '887',
              'AuthorName': '周杰伦',
              'AudioCount': 1904,
              'AlbumCount': 49,
            },
          ],
        });
      }
      if (url.path == '/search') return jsonResponse(_songEnvelope);
      return jsonResponse({});
    });
    expect(find.text('Rain'), findsOneWidget);

    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();

    final artistRequest = requests.lastWhere((u) => u.path == '/search/author');
    expect(artistRequest.queryParameters['keywords'], '小雨');
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('1904 首歌曲 · 49 张专辑'), findsOneWidget);
    // 切到歌手后不残留单曲结果
    expect(find.text('Rain'), findsNothing);

    await tester.tap(find.text('周杰伦'));
    await tester.pumpAndSettle();
    expect(find.byType(ArtistDetailPage), findsOneWidget);
  });

  testWidgets('歌单标签请求 /search/special 并展示元信息，点击进入歌单详情', (tester) async {
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (url.path == '/search/special') {
        return jsonResponse({
          'status': 1,
          'data': [
            {
              'specialid': '1234',
              'gid': 'g1234',
              'specialname': '深夜书房',
              'nickname': '阿凯',
              'song_count': 42,
              'total_play_count': 23456,
            },
          ],
        });
      }
      if (url.path == '/search') return jsonResponse(_songEnvelope);
      return jsonResponse({});
    });

    await tester.tap(find.text('歌单'));
    await tester.pumpAndSettle();

    final playlistRequest = requests.lastWhere(
      (u) => u.path == '/search/special',
    );
    expect(playlistRequest.queryParameters['keywords'], '小雨');
    expect(find.text('深夜书房'), findsOneWidget);
    expect(find.text('阿凯 · 42 首歌曲 · 2.3 万次播放'), findsOneWidget);
    // 歌手与歌单互不残留
    expect(find.text('Rain'), findsNothing);

    await tester.tap(find.text('深夜书房'));
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistDetailPage), findsOneWidget);
  });

  testWidgets('歌手与歌单零命中显示各自空态，不是错误态', (tester) async {
    await _openSearch(tester, (url) async {
      switch (url.path) {
        case '/search/author':
          return jsonResponse({'status': 1, 'data': []});
        case '/search/special':
          return jsonResponse({'status': 1, 'data': []});
        case '/search':
          return jsonResponse({
            'status': 1,
            'data': {'lists': []},
          });
      }
      return jsonResponse({});
    });

    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();
    expect(find.text('没有找到「小雨」相关歌手'), findsOneWidget);
    expect(find.text('重试'), findsNothing);

    await tester.tap(find.text('歌单'));
    await tester.pumpAndSettle();
    expect(find.text('没有找到「小雨」相关歌单'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('歌手与歌单收到失败对象时显示可重试错误态，不当作零命中', (tester) async {
    var rejected = true;
    await _openSearch(tester, (url) async {
      if (url.path == '/search/author' || url.path == '/search/special') {
        return jsonResponse(
          rejected
              ? {
                  'status': 0,
                  'error_code': 20028,
                  'data': {'lists': []},
                }
              : {
                  'status': 1,
                  'data': [
                    {'AuthorId': '5', 'AuthorName': '许嵩'},
                  ],
                },
        );
      }
      if (url.path == '/search') return jsonResponse(_songEnvelope);
      return jsonResponse({});
    });

    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('没有找到「小雨」相关歌手'), findsNothing);

    rejected = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('许嵩'), findsOneWidget);
    expect(find.text('搜索服务暂时不可用'), findsNothing);

    rejected = true;
    await tester.tap(find.text('歌单'));
    await tester.pumpAndSettle();
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    expect(find.text('没有找到「小雨」相关歌单'), findsNothing);
    // 失败的服务响应不写入搜索历史（历史仅来自首次成功的单曲搜索）
    expect(await SearchHistoryService().getHistory(), ['小雨']);
  });

  testWidgets('360 窄屏下四个类型标签完整可见，歌手/歌单仅酷狗源', (tester) async {
    await _openSearch(tester, (url) async {
      switch (url.path) {
        case '/search/author':
          return jsonResponse({
            'status': 1,
            'data': [
              {'AuthorId': '887', 'AuthorName': '周杰伦'},
            ],
          });
        case '/search/special':
          return jsonResponse({
            'status': 1,
            'data': [
              {'gid': 'g1', 'specialname': '深夜书房'},
            ],
          });
        case '/search':
          return jsonResponse(_songEnvelope);
      }
      return jsonResponse({});
    }, size: const Size(360, 780));

    for (final label in const ['单曲', '歌手', '专辑', '歌单']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('酷狗'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 歌手/歌单只有酷狗源，不显示平台切换
    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('酷狗'), findsNothing);
    expect(find.text('网易云'), findsNothing);

    await tester.tap(find.text('歌单'));
    await tester.pumpAndSettle();
    expect(find.text('深夜书房'), findsOneWidget);
    expect(find.text('酷狗'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
