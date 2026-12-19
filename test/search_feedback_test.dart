import 'dart:async';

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
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Downloads extends Fake implements DownloadController {
  final qualities = <AudioQuality>[];
  @override
  bool isDownloaded(Song song) => false;
  @override
  Future<void> download(Song song, AudioQuality quality) async {
    qualities.add(quality);
  }
}

class _Player extends Fake with ChangeNotifier implements PlayerController {
  _Player([this.downloadController]);
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );
  @override
  final _Downloads? downloadController;
  @override
  AudioQuality get audioQuality => AudioQuality.standard;
  @override
  AudioQuality get downloadQuality => AudioQuality.lossless;
  @override
  Song? get currentSong => null;
}

Future<void> _openSearch(
  WidgetTester tester,
  Future<http.Response> Function(Uri url) respond, {
  Size size = const Size(390, 844),
  _Downloads? downloads,
}) async {
  SharedPreferences.setMockInitialValues({});
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = ApiClient(
    client: MockClient(
      (r) async => r.url.path == '/search' || r.url.path == '/song/detail'
          ? respond(r.url)
          : http.Response('{}', 200),
    ),
  );
  addTearDown(client.close);
  final api = MusicApi(client);
  final auth = AuthController(api, CacheService());
  addTearDown(auth.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: SearchPage(
        api: api,
        auth: auth,
        player: _Player(downloads),
        initialKeyword: '小雨',
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('搜索专辑进入详情保留歌手，返回后保留专辑结果', (tester) async {
    await _openSearch(tester, (url) async => http.Response(
      '{"status":1,"data":{"albums":[{"albumid":"42","albumname":"Faded","singer":"Alan Walker"}]}}',
      200,
    ), size: const Size(1080, 720));
    await tester.tap(find.text('专辑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Faded'));
    await tester.pumpAndSettle();
    expect(find.text('来自 Alan Walker'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Faded'), findsOneWidget);
  });

  testWidgets('搜索的更多菜单只有一个下载入口，使用独立下载音质', (tester) async {
    final downloads = _Downloads();
    await _openSearch(
      tester,
      (_) async => http.Response(
        '{"status":1,"data":{"lists":[{"FileHash":"abc","OriSongName":"Rain"}]}}',
        200,
      ),
      downloads: downloads,
    );
    await tester.tap(find.byTooltip('更多').last);
    await tester.pumpAndSettle();
    expect(find.text('下载'), findsOneWidget);
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(downloads.qualities, [AudioQuality.lossless]);
  });

  testWidgets('拒绝搜索时显示重试，成功后才写历史并展示歌曲', (tester) async {
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (requests.length == 1) return http.Response('private', 403);
      return http.Response(
        '{"status":1,"data":{"lists":[{"FileHash":"abc","OriSongName":"Rain"}]}}',
        200,
      );
    });
    expect(find.text('换个关键词试试'), findsNothing);
    expect(find.text('搜索请求被拒绝'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(await SearchHistoryService().getHistory(), isEmpty);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(requests, [requests.first, requests.first]);
    expect(find.text('Rain'), findsWidgets);
    expect(await SearchHistoryService().getHistory(), ['小雨']);
  });

  testWidgets('切到专辑后忽略旧单曲响应，业务失败重试后显示专辑空态', (tester) async {
    final first = Completer<http.Response>();
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (url.queryParameters['type'] == 'song') return first.future;
      return requests.length == 2
          ? http.Response('{"status":0,"error_code":12,"data":[]}', 200)
          : http.Response('{"data":{"albums":[]}}', 200);
    }, size: const Size(844, 390));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.text('专辑'));
    await tester.pumpAndSettle();
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    expect(await SearchHistoryService().getHistory(), isEmpty);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    first.complete(http.Response('refused', 403));
    await tester.pumpAndSettle();
    expect(requests[2], requests[1]);
    expect(requests[2].queryParameters['type'], 'album');
    expect(find.text('没有找到「小雨」相关专辑'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('网易云详情失败时重试保持音源和关键词，零命中正常显示', (tester) async {
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (requests.length == 1) return http.Response('[]', 200);
      if (url.path == '/song/detail') {
        return http.Response('{"code":500,"songs":[]}', 200);
      }
      return http.Response(
        requests.length == 2
            ? '{"code":200,"result":{"songs":[{"id":7}]}}'
            : '{"code":200,"result":{"songCount":0}}',
        200,
      );
    });
    expect(find.text('没有找到「小雨」相关歌曲'), findsOneWidget);
    await tester.tap(find.text('网易云'));
    await tester.pumpAndSettle();
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(requests.last, requests[1]);
    expect(requests.last.host, isNot(requests.first.host));
    expect(find.text('没有找到「小雨」相关歌曲'), findsOneWidget);
  });

  testWidgets('连接失败与错误页均可重试，服务异常不写入历史', (tester) async {
    var offline = true;
    await _openSearch(tester, (_) async {
      if (offline) throw http.ClientException('offline');
      return http.Response('<html>no service</html>', 200);
    });
    await tester.pumpAndSettle();
    expect(find.text('无法连接，请检查网络'), findsOneWidget);
    offline = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(await SearchHistoryService().getHistory(), isEmpty);
  });

  testWidgets('请求超时提示网络问题，编辑关键词即撤销上次搜索', (tester) async {
    final stalled = Completer<http.Response>();
    await _openSearch(tester, (_) => stalled.future);
    await tester.pump(const Duration(seconds: 16));
    await tester.pump();
    expect(find.text('请求超时，请检查网络后重试'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '晴天');
    await tester.pump();
    expect(find.text('重试'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    stalled.complete(http.Response('[]', 200));
  });

  testWidgets('输入改动后即使改回原词，未重搜也不记录旧请求结果', (tester) async {
    final first = Completer<http.Response>();
    await _openSearch(tester, (_) => first.future);
    await tester.enterText(find.byType(TextField), '晴天');
    await tester.enterText(find.byType(TextField), '小雨');
    first.complete(http.Response('[]', 200));
    await tester.pump(const Duration(milliseconds: 350));
    expect(await SearchHistoryService().getHistory(), isEmpty);
  });
}
