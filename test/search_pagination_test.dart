import 'dart:async';
import 'dart:convert';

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

Map<String, dynamic> _kugouSongsPage(int page, int count) => {
  'status': 1,
  'data': {
    'lists': [
      for (var i = 0; i < count; i++)
        {
          'FileHash': 'kg_p${page}_$i',
          'OriSongName': '酷狗歌曲 P$page-$i',
          'SingerName': '歌手$i',
        },
    ],
  },
};

Map<String, dynamic> _kugouAlbumsPage(int page, int count) => {
  'status': 1,
  'data': {
    'lists': [
      for (var i = 0; i < count; i++)
        {
          'albumid': 'alb_p${page}_$i',
          'albumname': '专辑 P$page-$i',
          'singer': '歌手$i',
        },
    ],
  },
};

Map<String, dynamic> _kugouArtistsPage(int page, int count) => {
  'status': 1,
  'data': [
    for (var i = 0; i < count; i++)
      {
        'AuthorId': 'art_p${page}_$i',
        'AuthorName': '歌手 P$page-$i',
        'AudioCount': 100 + i,
      },
  ],
};

Map<String, dynamic> _kugouPlaylistsPage(int page, int count) => {
  'status': 1,
  'data': [
    for (var i = 0; i < count; i++)
      {
        'specialid': 'pl_p${page}_$i',
        'gid': 'gid_p${page}_$i',
        'specialname': '歌单 P$page-$i',
        'nickname': '创建者$i',
      },
  ],
};

http.Response _neteaseSearchPage(int offset, int count) => http.Response(
  jsonEncode({
    'code': 200,
    'result': {
      'songs': [
        for (var i = 0; i < count; i++) {'id': 1000 + offset + i},
      ],
    },
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

http.Response _neteaseDetailsFor(List<String> ids) => http.Response(
  jsonEncode({
    'code': 200,
    'songs': [
      for (final rawId in ids)
        {
          'id': int.parse(rawId),
          'name': '网易云歌曲 $rawId',
          'ar': [
            {'name': '网易歌手'},
          ],
          'al': {'name': '专辑', 'picUrl': ''},
          'dt': 180000,
        },
    ],
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Future<void> _openSearch(
  WidgetTester tester,
  Future<http.Response> Function(Uri url) respond, {
  String initialKeyword = '小雨',
}) async {
  SharedPreferences.setMockInitialValues({});
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = const Size(420, 720);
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
        initialKeyword: initialKeyword,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _scrollToBottom(WidgetTester tester) async {
  final listView = find.byType(ListView).first;
  for (var i = 0; i < 12; i++) {
    await tester.drag(listView, const Offset(0, -600));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('单曲（酷狗 + 网易云）分页加载、切换源保持各自独立分页状态', (tester) async {
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (url.path == '/search' && url.queryParameters['type'] == 'song') {
        final page = int.parse(url.queryParameters['page'] ?? '1');
        if (page == 1) return jsonResponse(_kugouSongsPage(1, 30));
        if (page == 2) return jsonResponse(_kugouSongsPage(2, 5));
        return jsonResponse(_kugouSongsPage(page, 0));
      }
      if (url.path == '/search' && url.queryParameters['type'] == '1') {
        final offset = int.parse(url.queryParameters['offset'] ?? '0');
        if (offset == 0) return _neteaseSearchPage(0, 30);
        if (offset == 30) return _neteaseSearchPage(30, 4);
        return _neteaseSearchPage(offset, 0);
      }
      if (url.path == '/song/detail') {
        final ids = (url.queryParameters['ids'] ?? '').split(',');
        return _neteaseDetailsFor(ids);
      }
      return jsonResponse({});
    });

    expect(find.text('酷狗歌曲 P1-0'), findsOneWidget);
    await _scrollToBottom(tester);
    expect(find.text('酷狗歌曲 P2-4'), findsOneWidget);
    expect(find.text('已加载全部'), findsOneWidget);
    final kgPages = requests
        .where(
          (u) => u.path == '/search' && u.queryParameters['type'] == 'song',
        )
        .map((u) => u.queryParameters['page'])
        .toList();
    expect(kgPages, ['1', '2']);

    // 切换到网易云：独立从 offset=0 开始分页
    await tester.tap(find.text('网易云'));
    await tester.pumpAndSettle();
    expect(find.text('网易云歌曲 1000'), findsOneWidget);

    await _scrollToBottom(tester);
    expect(find.text('网易云歌曲 1033'), findsOneWidget);
    expect(find.text('已加载全部'), findsOneWidget);
    final neOffsets = requests
        .where((u) => u.path == '/search' && u.queryParameters['type'] == '1')
        .map((u) => u.queryParameters['offset'])
        .toList();
    expect(neOffsets, ['0', '30']);

    // 切回酷狗：直接恢复已加载的第 2 页状态，无需重新请求第 1 页
    final beforeSwitchBack = requests.length;
    await tester.tap(find.text('酷狗'));
    await tester.pumpAndSettle();
    expect(requests.length, beforeSwitchBack);
    expect(find.text('酷狗歌曲 P1-0'), findsOneWidget);
  });

  testWidgets('歌手、专辑、歌单三个标签均支持滚动加载更多与到底提示', (tester) async {
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (url.path == '/search' && url.queryParameters['type'] == 'song') {
        return jsonResponse(_kugouSongsPage(1, 2));
      }
      if (url.path == '/search/author') {
        final page = int.parse(url.queryParameters['page'] ?? '1');
        if (page == 1) return jsonResponse(_kugouArtistsPage(1, 20));
        if (page == 2) return jsonResponse(_kugouArtistsPage(2, 5));
        return jsonResponse(_kugouArtistsPage(page, 0));
      }
      if (url.path == '/search' && url.queryParameters['type'] == 'album') {
        final page = int.parse(url.queryParameters['page'] ?? '1');
        if (page == 1) return jsonResponse(_kugouAlbumsPage(1, 30));
        if (page == 2) return jsonResponse(_kugouAlbumsPage(2, 3));
        return jsonResponse(_kugouAlbumsPage(page, 0));
      }
      if (url.path == '/search/special') {
        final page = int.parse(url.queryParameters['page'] ?? '1');
        if (page == 1) return jsonResponse(_kugouPlaylistsPage(1, 20));
        if (page == 2) return jsonResponse(_kugouPlaylistsPage(2, 4));
        return jsonResponse(_kugouPlaylistsPage(page, 0));
      }
      return jsonResponse({});
    });

    // 歌手分页
    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();
    expect(find.text('歌手 P1-0'), findsOneWidget);
    await _scrollToBottom(tester);
    expect(find.text('歌手 P2-4'), findsOneWidget);
    // 再滚一次命中空第 3 页 -> 显示已加载全部
    await _scrollToBottom(tester);
    expect(find.text('已加载全部'), findsOneWidget);
    expect(
      requests
          .where((u) => u.path == '/search/author')
          .map((u) => u.queryParameters['page'])
          .toList(),
      ['1', '2', '3'],
    );

    // 专辑分页
    await tester.tap(find.text('专辑'));
    await tester.pumpAndSettle();
    expect(find.text('专辑 P1-0'), findsOneWidget);
    await _scrollToBottom(tester);
    expect(find.text('专辑 P2-2'), findsOneWidget);
    expect(find.text('已加载全部'), findsOneWidget);
    expect(
      requests
          .where(
            (u) => u.path == '/search' && u.queryParameters['type'] == 'album',
          )
          .map((u) => u.queryParameters['page'])
          .toList(),
      ['1', '2'],
    );

    // 歌单分页
    await tester.tap(find.text('歌单'));
    await tester.pumpAndSettle();
    expect(find.text('歌单 P1-0'), findsOneWidget);
    await _scrollToBottom(tester);
    expect(find.text('歌单 P2-3'), findsOneWidget);
    await _scrollToBottom(tester);
    expect(find.text('已加载全部'), findsOneWidget);
    expect(
      requests
          .where((u) => u.path == '/search/special')
          .map((u) => u.queryParameters['page'])
          .toList(),
      ['1', '2', '3'],
    );
  });

  testWidgets('加载更多失败保留已加载结果，点击重试可恢复后续页', (tester) async {
    var failPage2 = true;
    await _openSearch(tester, (url) async {
      if (url.path == '/search' && url.queryParameters['type'] == 'song') {
        final page = int.parse(url.queryParameters['page'] ?? '1');
        if (page == 1) return jsonResponse(_kugouSongsPage(1, 30));
        if (page == 2) {
          if (failPage2) {
            return http.Response('error', 500);
          }
          return jsonResponse(_kugouSongsPage(2, 3));
        }
      }
      return jsonResponse({});
    });

    await _scrollToBottom(tester);
    expect(find.text('加载失败，点击重试'), findsOneWidget);
    // 已加载的第 1 页末尾仍可见
    expect(find.text('酷狗歌曲 P1-29'), findsOneWidget);

    failPage2 = false;
    await tester.tap(find.text('加载失败，点击重试'));
    await tester.pumpAndSettle();
    await _scrollToBottom(tester);
    expect(find.text('加载失败，点击重试'), findsNothing);
    expect(find.text('酷狗歌曲 P2-2'), findsOneWidget);
    expect(find.text('已加载全部'), findsOneWidget);
  });

  testWidgets('翻页请求在途时切换 Tab，迟到响应被丢弃且切回后不卡在加载态', (tester) async {
    final page2Completer = Completer<http.Response>();
    var page2Requests = 0;

    await _openSearch(tester, (url) async {
      if (url.path == '/search' && url.queryParameters['type'] == 'song') {
        final page = int.parse(url.queryParameters['page'] ?? '1');
        if (page == 1) return jsonResponse(_kugouSongsPage(1, 30));
        if (page == 2) {
          page2Requests++;
          if (page2Requests == 1) {
            return page2Completer.future;
          }
          return jsonResponse(_kugouSongsPage(2, 2));
        }
      }
      if (url.path == '/search/author') {
        return jsonResponse(_kugouArtistsPage(1, 3));
      }
      return jsonResponse({});
    });

    // 滚动触发第 2 页加载（挂起中）
    final listView = find.byType(ListView).first;
    for (var i = 0; i < 10; i++) {
      await tester.drag(listView, const Offset(0, -600));
      await tester.pump();
    }
    expect(page2Requests, 1);

    // 切到歌手 Tab
    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();
    expect(find.text('歌手 P1-0'), findsOneWidget);

    // 迟到的单曲第 2 页此时返回 -> 不应污染歌手 Tab
    page2Completer.complete(jsonResponse(_kugouSongsPage(2, 2)));
    await tester.pumpAndSettle();
    expect(find.text('歌手 P1-0'), findsOneWidget);
    expect(find.text('酷狗歌曲 P2-0'), findsNothing);

    // 切回单曲 Tab -> 不卡在 loading，重新滚到底部可正常加载第 2 页
    await tester.tap(find.text('单曲'));
    await tester.pumpAndSettle();
    expect(find.text('酷狗歌曲 P1-0'), findsOneWidget);
    await _scrollToBottom(tester);
    expect(page2Requests, 2);
    expect(find.text('酷狗歌曲 P2-1'), findsOneWidget);
  });
}
