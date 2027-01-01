import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/app_events.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/download_index.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/search_history_service.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

class _Downloads extends Fake implements DownloadController {
  final qualities = <AudioQuality>[];
  @override
  bool isDownloaded(Song song) => false;
  @override
  Future<void> download(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) async {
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
  @override
  bool get isPlaying => false;
  @override
  bool get autoPlayOnStartupEnabled => false;
  @override
  bool get isPersonalFmActive => false;
  @override
  bool get isLoadingPersonalFm => false;
  @override
  Future<void> get settingsRestored async {}
  @override
  final positionNotifier = ValueNotifier(Duration.zero);
  @override
  Duration get duration => Duration.zero;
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

Future<void> _openSearchWithTransport(
  WidgetTester tester,
  Future<http.Response> Function(http.Request request) respond, {
  List<String> history = const [],
  String initialKeyword = '小雨',
  Size size = const Size(390, 844),
}) async {
  SharedPreferences.setMockInitialValues({
    'search_history': jsonEncode(history),
  });
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = ApiClient(
    client: MockClient((request) async {
      if (request.url.path == '/search' || request.url.path == '/song/detail') {
        return respond(request);
      }
      return http.Response('{}', 200);
    }),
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
        player: _Player(),
        initialKeyword: initialKeyword,
      ),
    ),
  );
  await tester.pump();
}

http.Response _neteaseSearchResponse(List<int> ids) => http.Response(
  jsonEncode({
    'code': 200,
    'result': {
      'songs': [
        for (final id in ids) {'id': id},
      ],
    },
  }),
  200,
);

http.Response _neteaseDetailResponse(List<int> ids) => http.Response(
  jsonEncode({
    'code': 200,
    'songs': [
      for (final (index, id) in ids.indexed)
        {'id': id, 'name': 'song-$id-$index'},
    ],
  }),
  200,
);

http.Response _kugouSearchResponse() => http.Response(
  '{"status":1,"data":{"lists":[{"FileHash":"kg","OriSongName":"old"}]}}',
  200,
);

http.Response _kugouRows(List<Object?> rows) => http.Response(
  jsonEncode({
    'status': 1,
    'data': {'total': rows.length, 'lists': rows},
  }),
  200,
);

void _expectKugouSearch(http.Request request, String keyword) {
  expect(request.method, 'GET');
  expect(request.url.host, AppConfig.apiUri('/search').host);
  expect(request.url.path, '/search');
  expect(request.url.queryParameters, {
    'keywords': keyword,
    'page': '1',
    'pagesize': '30',
    'type': 'song',
  });
}

Future<List<String>> _storedHistory() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  return SearchHistoryService().getHistory();
}

// 只隔离目录扫描和文件传输，取链、入队与索引仍由真实下载控制器处理。
class _SearchTransfers extends DownloadService {
  final started = <(Song, AudioQuality, String)>[];
  final pending = Completer<String>();

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: <Song>[], partial: false);

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) {
    started.add((song, quality, url));
    return pending.future;
  }
}

Future<void> _withNeteaseSearch(
  WidgetTester tester,
  Future<void> Function(PlaybackRig, List<Uri>, _SearchTransfers) verify,
) async {
  SharedPreferences.setMockInitialValues({
    'settings.audio_quality': AudioQuality.standard.apiValue,
  });
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final urls = <Uri>[];
  final client = ApiClient(
    client: MockClient((request) async {
      final uri = request.url;
      if (uri.path == '/song/url') urls.add(uri);
      if (uri.host != AppConfig.neteaseApi.host) return jsonResponse({});
      if (uri.path == '/search') return _neteaseSearchResponse([9, 7]);
      if (uri.path == '/song/detail') return _neteaseDetailResponse([7, 9]);
      if (uri.path != '/song/url') return jsonResponse({});
      final id = int.parse(uri.queryParameters['id']!);
      return jsonResponse({
        'code': 200,
        'data': [
          {
            'code': 200,
            'id': id,
            'url': 'http://m7.music.126.net/$id.mp3',
            if (id == 9) 'freeTrialInfo': {'start': 0, 'end': 30},
          },
        ],
      });
    }),
  );
  addTearDown(client.close);
  const login = LoginSession(token: 'test-only', userId: '42');
  final api = MusicApi(client)..setSession(login);
  final auth = AuthController(api, CacheService(store: NoDiskStore()))
    ..session = login
    ..isRestoring = false;
  addTearDown(auth.dispose);
  final transfers = _SearchTransfers();
  addTearDown(transfers.dispose);
  final downloads = DownloadController(transfers, api);
  addTearDown(downloads.dispose);
  final rig = PlaybackRig(api);
  rig.player.downloadController = downloads;
  try {
    await rig.player.settingsRestored;
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(api: api, auth: auth, player: rig.player),
      ),
    );
    await tester.enterText(find.byType(TextField), '小雨');
    await tester.pump();
    await tester.tap(find.text('网易云'));
    await tester.tap(find.text('搜索'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('song-9-1')).dy,
      lessThan(tester.getTopLeft(find.text('song-7-0')).dy),
    );
    expect(urls, isEmpty);
    await verify(rig, urls, transfers);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await rig.dispose();
  }
}

void main() {
  testWidgets('搜索专辑进入详情保留歌手，返回后保留专辑结果', (tester) async {
    await _openSearch(
      tester,
      (url) async => http.Response(
        '{"status":1,"data":{"albums":[{"albumid":"42","albumname":"Faded","singer":"Alan Walker"}]}}',
        200,
      ),
      size: const Size(1080, 720),
    );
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

  testWidgets('酷狗单曲唯一行缺少 hash 时保留历史，原条件重试成功后去重置顶并可重建读取', (tester) async {
    const history = ['旧词', '小雨', '更旧词'];
    const rain = {'MixSongID': 7, 'OriSongName': 'Rain'};
    final requests = <http.Request>[];
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      return _kugouRows([
        if (requests.length == 1) rain else {...rain, 'FileHash': 'kg-7'},
      ]);
    }, history: history);
    await tester.pumpAndSettle();
    _expectKugouSearch(requests.single, '小雨');
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('没有找到「小雨」相关歌曲'), findsNothing);
    expect(find.text('换个关键词试试'), findsNothing);
    expect(find.text('Rain'), findsNothing);
    expect(await _storedHistory(), history);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(requests, hasLength(2));
    _expectKugouSearch(requests.last, '小雨');
    expect(find.text('Rain'), findsOneWidget);
    expect(find.text('搜索服务暂时不可用'), findsNothing);
    expect(find.text('重试'), findsNothing);
    const restored = ['小雨', '旧词', '更旧词'];
    expect(await _storedHistory(), restored);

    final page = tester.widget<SearchPage>(find.byType(SearchPage));
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(
          key: UniqueKey(),
          api: page.api,
          auth: page.auth,
          player: page.player,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final chips = tester.widgetList<InputChip>(find.byType(InputChip));
    expect(chips.map((chip) => (chip.label as Text).data), restored);
    expect(requests, hasLength(2));
  });

  testWidgets('酷狗单曲部分有效时跳过坏行，按原顺序显示有效曲和重复项', (tester) async {
    final requests = <http.Request>[];
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      return _kugouRows([
        {'FileHash': 'a', 'OriSongName': 'Zulu'},
        {'OriSongName': 'broken'},
        {'hash_320': 'b', 'OriSongName': 'Alpha'},
        null,
        {'hash': 'a', 'OriSongName': 'Zulu'},
      ]);
    });
    await tester.pumpAndSettle();
    _expectKugouSearch(requests.single, '小雨');
    expect(find.text('broken'), findsNothing);
    expect(find.text('重试'), findsNothing);
    expect(find.byTooltip('更多'), findsNWidgets(3));
    final repeated = find.text('Zulu');
    expect(repeated, findsNWidgets(2));
    final middle = tester.getTopLeft(find.text('Alpha')).dy;
    expect(tester.getTopLeft(repeated.first).dy, lessThan(middle));
    expect(tester.getTopLeft(repeated.last).dy, greaterThan(middle));
    expect(await _storedHistory(), ['小雨']);
  });

  testWidgets('酷狗单曲真实空列表显示无结果，不提供重试且记录成功历史', (tester) async {
    final requests = <http.Request>[];
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      return _kugouRows([]);
    }, history: ['旧词']);
    await tester.pumpAndSettle();
    _expectKugouSearch(requests.single, '小雨');
    expect(find.text('没有找到「小雨」相关歌曲'), findsOneWidget);
    expect(find.text('换个关键词试试'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(find.text('搜索服务暂时不可用'), findsNothing);
    expect(await _storedHistory(), ['小雨', '旧词']);
  });

  testWidgets('酷狗单曲连续切词，迟到的成功和解析失败均不覆盖当前歌曲或历史', (tester) async {
    final rain = Completer<http.Response>();
    final shower = Completer<http.Response>();
    final requests = <http.Request>[];
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      if (requests.length == 1) return rain.future;
      if (requests.length == 2) return shower.future;
      return _kugouRows([
        {'FileHash': 'sun', 'OriSongName': 'Sunny'},
      ]);
    }, history: ['旧词']);
    for (final keyword in ['阵雨', '晴天']) {
      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), keyword);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
    }
    await tester.pumpAndSettle();

    Future<void> expectSunny() async {
      expect(requests, hasLength(3));
      _expectKugouSearch(requests[0], '小雨');
      _expectKugouSearch(requests[1], '阵雨');
      _expectKugouSearch(requests[2], '晴天');
      expect(find.text('Sunny'), findsOneWidget);
      expect(find.text('old'), findsNothing);
      expect(find.text('重试'), findsNothing);
      expect(await _storedHistory(), ['晴天', '旧词']);
    }

    await expectSunny();
    rain.complete(_kugouSearchResponse());
    await tester.pumpAndSettle();
    await expectSunny();
    shower.complete(_kugouRows([null]));
    await tester.pumpAndSettle();
    await expectSunny();
  });

  for (final replace in [false, true]) {
    final scenario = replace ? '深链替换搜索页' : '点击返回';
    testWidgets('$scenario转场中旧请求迟到成功不写历史、不更新旧页面', (tester) async {
      const history = ['旧词', '小雨', '更旧词'];
      SharedPreferences.setMockInitialValues({
        'search_history': jsonEncode(history),
      });
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => AppEvents.pendingSearch.value = null);
      final rain = Completer<http.Response>();
      final requests = <http.Request>[];
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path != '/search') return http.Response('{}', 200);
          requests.add(request);
          if (requests.length == 1) return rain.future;
          return _kugouRows([
            {'FileHash': 'sun', 'OriSongName': 'Sunny'},
          ]);
        }),
      );
      addTearDown(client.close);
      const login = LoginSession(token: 'test-only', userId: '7');
      final api = MusicApi(client)..setSession(login);
      final cache = CacheService(store: NoDiskStore());
      final auth = AuthController(api, cache)
        ..session = login
        ..isRestoring = false;
      final theme = ThemeController();
      final localMusic = LocalMusicController(autoInit: false);
      final player = _Player();
      addTearDown(auth.dispose);
      addTearDown(theme.dispose);
      addTearDown(localMusic.dispose);
      addTearDown(player.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: AppShell(
            api: api,
            auth: auth,
            player: player,
            cache: cache,
            downloads: _Downloads(),
            theme: theme,
            localMusic: localMusic,
          ),
        ),
      );

      Future<void> openSearch(String keyword) => DeepLinkService.handleLink(
        'kgka://search?keyword=$keyword',
        player: player,
        api: api,
        onOpenSearch: AppEvents.requestSearch,
      );

      await openSearch('小雨');
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      _expectKugouSearch(requests.single, '小雨');
      final oldPage = tester.element(find.byType(SearchPage));
      final oldRoute = ModalRoute.of(oldPage)!;
      expect(oldRoute.isCurrent, isTrue);
      if (replace) {
        await openSearch('晴天');
      } else {
        await tester.tap(find.byType(BackButton));
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(oldPage.mounted, isTrue);
      expect(oldRoute.isActive, isFalse);
      final expected = [if (replace) '晴天', ...history];
      expect(await _storedHistory(), expected);
      rain.complete(_kugouSearchResponse());
      await tester.pump();
      await tester.pump();
      expect(oldPage.mounted, isTrue);
      expect(await _storedHistory(), expected);
      expect(find.text('old', skipOffstage: false), findsNothing);
      expect(
        find.descendant(
          of: find.byWidget(oldPage.widget),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(oldPage.mounted, isFalse);
      expect(requests, hasLength(replace ? 2 : 1));
      if (replace) {
        _expectKugouSearch(requests.last, '晴天');
        expect(find.text('Sunny'), findsOneWidget);
      } else {
        expect(find.byType(SearchPage), findsNothing);
      }
      expect(await _storedHistory(), expected);
    });
  }

  for (final lateSuccess in [true, false]) {
    final scenario = lateSuccess
        ? '迟到的酷狗成功不能清除网易云错误或写历史'
        : '迟到的酷狗解析失败不能覆盖网易云结果';
    testWidgets('酷狗单曲同词切源，$scenario', (tester) async {
      final kugou = Completer<http.Response>();
      final requests = <http.Request>[];
      await _openSearchWithTransport(tester, (request) async {
        requests.add(request);
        if (request.url.host != AppConfig.neteaseApi.host) return kugou.future;
        if (request.url.path == '/search') return _neteaseSearchResponse([7]);
        return _neteaseDetailResponse([lateSuccess ? 88 : 7]);
      }, history: ['旧词']);
      _expectKugouSearch(requests.single, '小雨');
      await tester.tap(find.text('网易云'));
      await tester.pumpAndSettle();

      Future<void> expectNetease() async {
        expect(requests, hasLength(3));
        expect(requests.skip(1).map((r) => r.method), everyElement('GET'));
        expect(
          requests.skip(1).map((r) => r.url.host),
          everyElement(AppConfig.neteaseApi.host),
        );
        expect(requests[1].url.path, '/search');
        expect(requests[1].url.queryParameters, {
          'keywords': '小雨',
          'limit': '30',
          'offset': '0',
          'type': '1',
        });
        expect(requests[2].url.path, '/song/detail');
        expect(requests[2].url.queryParameters, {'ids': '7'});
        expect(find.text('old'), findsNothing);
        expect(find.text('song-88-0'), findsNothing);
        expect(find.text('没有找到「小雨」相关歌曲'), findsNothing);
        expect(find.text('重试'), lateSuccess ? findsOneWidget : findsNothing);
        expect(
          find.text('搜索服务暂时不可用'),
          lateSuccess ? findsOneWidget : findsNothing,
        );
        expect(
          find.text('song-7-0'),
          lateSuccess ? findsNothing : findsOneWidget,
        );
        expect(await _storedHistory(), [if (!lateSuccess) '小雨', '旧词']);
      }

      await expectNetease();
      kugou.complete(lateSuccess ? _kugouSearchResponse() : _kugouRows([null]));
      await tester.pumpAndSettle();
      await expectNetease();
    });
  }

  testWidgets('切到专辑后忽略旧单曲响应，业务拒绝和全缺 ID 均可重试，仅真实空结果写历史', (tester) async {
    final first = Completer<http.Response>();
    final requests = <Uri>[];
    await _openSearch(tester, (url) async {
      requests.add(url);
      if (url.queryParameters['type'] == 'song') return first.future;
      return switch (requests.length) {
        2 => http.Response('{"status":0,"error_code":12,"data":[]}', 200),
        3 => http.Response(
          '{"status":1,"data":{"albums":[{"albumname":"Rain"}]}}',
          200,
        ),
        _ => http.Response('{"status":1,"data":{"albums":[]}}', 200),
      };
    }, size: const Size(844, 390));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.text('专辑'));
    await tester.pumpAndSettle();
    final empty = find.text('没有找到「小雨」相关专辑');
    expect(requests[1].queryParameters['type'], 'album');
    for (final count in [2, 3]) {
      expect(requests, hasLength(count));
      expect(await _storedHistory(), isEmpty);
      expect(find.text('搜索服务暂时不可用'), findsOneWidget);
      expect(empty, findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(requests.last, requests[1]);
    }
    first.complete(http.Response('refused', 403));
    await tester.pumpAndSettle();
    expect(requests, hasLength(4));
    expect(empty, findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(await _storedHistory(), ['小雨']);
  });

  testWidgets('网易云详情失败时重试保持音源和关键词，零命中不补详情', (tester) async {
    final initialKugou = Completer<http.Response>();
    final requests = <http.Request>[];
    var neteaseSearches = 0;
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      final isNetease = request.url.host == AppConfig.neteaseApi.host;
      if (!isNetease) return initialKugou.future;
      if (request.url.path == '/song/detail') {
        return http.Response('{"code":500,"songs":[]}', 200);
      }
      neteaseSearches++;
      return neteaseSearches == 1
          ? _neteaseSearchResponse([7])
          : http.Response('{"code":200,"result":{"songCount":0}}', 200);
    }, history: ['旧词']);
    await tester.tap(find.text('网易云'));
    await tester.pumpAndSettle();
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    final neteaseRequests = requests
        .where((request) => request.url.host == AppConfig.neteaseApi.host)
        .toList();
    expect(neteaseRequests.map((request) => request.url.path), [
      '/search',
      '/song/detail',
      '/search',
    ]);
    expect(neteaseRequests[1].url.queryParameters['ids'], '7');
    expect(neteaseSearches, 2);
    expect(find.text('没有找到「小雨」相关歌曲'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(await SearchHistoryService().getHistory(), ['小雨', '旧词']);
    initialKugou.complete(_kugouSearchResponse());
    await tester.pumpAndSettle();
  });

  testWidgets('网易云 7 到 88 失败保留历史，重试 7 到 7 成功并可重建读取', (tester) async {
    final initialKugou = Completer<http.Response>();
    final requests = <http.Request>[];
    var detailAttempts = 0;
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      final isNetease = request.url.host == AppConfig.neteaseApi.host;
      if (!isNetease) return initialKugou.future;
      if (request.url.path == '/search') return _neteaseSearchResponse([7]);
      detailAttempts++;
      return detailAttempts == 1
          ? _neteaseDetailResponse([88])
          : _neteaseDetailResponse([7]);
    }, history: ['旧词', '更旧词']);
    await tester.tap(find.text('网易云'));
    await tester.pumpAndSettle();
    expect(find.text('song-88-0'), findsNothing);
    expect(find.text('没有找到「小雨」相关歌曲'), findsNothing);
    expect(find.text('搜索服务暂时不可用'), findsOneWidget);
    expect(await SearchHistoryService().getHistory(), ['旧词', '更旧词']);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('song-7-0'), findsOneWidget);
    expect(find.text('搜索服务暂时不可用'), findsNothing);
    expect(await SearchHistoryService().getHistory(), ['小雨', '旧词', '更旧词']);
    final neteaseRequests = requests
        .where((request) => request.url.host == AppConfig.neteaseApi.host)
        .toList();
    expect(neteaseRequests.map((request) => request.url.path), [
      '/search',
      '/song/detail',
      '/search',
      '/song/detail',
    ]);
    expect(
      neteaseRequests
          .where((request) => request.url.path == '/song/detail')
          .map((request) => request.url.queryParameters['ids']),
      ['7', '7'],
    );

    final rebuildClient = ApiClient(
      client: MockClient((request) async => http.Response('{}', 200)),
    );
    addTearDown(rebuildClient.close);
    final rebuildApi = MusicApi(rebuildClient);
    final rebuildAuth = AuthController(rebuildApi, CacheService());
    addTearDown(rebuildAuth.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(api: rebuildApi, auth: rebuildAuth, player: _Player()),
        key: const ValueKey('rebuild-search-page'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNWidgets(3));
    expect(find.text('小雨'), findsOneWidget);
    expect(find.text('旧词'), findsOneWidget);
    expect(find.text('更旧词'), findsOneWidget);
    initialKugou.complete(_kugouSearchResponse());
    await tester.pumpAndSettle();
  });

  testWidgets('网易云部分详情按首次搜索顺序显示并跳过缺失项', (tester) async {
    final initialKugou = Completer<http.Response>();
    final requests = <http.Request>[];
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      if (request.url.host != AppConfig.neteaseApi.host) {
        return initialKugou.future;
      }
      if (request.url.path == '/search') {
        return _neteaseSearchResponse([9, 7, 12]);
      }
      return _neteaseDetailResponse([12, 88, 9]);
    });
    await tester.tap(find.text('网易云'));
    await tester.pumpAndSettle();
    expect(find.text('song-9-2'), findsOneWidget);
    expect(find.text('song-12-0'), findsOneWidget);
    expect(find.text('song-88-1'), findsNothing);
    expect(find.text('song-7-0'), findsNothing);
    expect(
      tester.getTopLeft(find.text('song-9-2')).dy,
      lessThan(tester.getTopLeft(find.text('song-12-0')).dy),
    );
    final neteaseRequests = requests
        .where((request) => request.url.host == AppConfig.neteaseApi.host)
        .toList();
    expect(neteaseRequests.map((request) => request.url.path), [
      '/search',
      '/song/detail',
    ]);
    expect(neteaseRequests[1].url.queryParameters['ids'], '9,7,12');
    expect(await SearchHistoryService().getHistory(), ['小雨']);
    initialKugou.complete(_kugouSearchResponse());
    await tester.pumpAndSettle();
  });

  testWidgets('切源切词时丢弃迟到酷狗和网易云详情，历史只写最终成功搜索', (tester) async {
    final initialKugou = Completer<http.Response>();
    final lateNeteaseDetail = Completer<http.Response>();
    final requests = <http.Request>[];
    var detailAttempts = 0;
    await _openSearchWithTransport(tester, (request) async {
      requests.add(request);
      final isNetease = request.url.host == AppConfig.neteaseApi.host;
      if (!isNetease) return initialKugou.future;
      if (request.url.path == '/search') {
        return request.url.queryParameters['keywords'] == '小雨'
            ? _neteaseSearchResponse([7])
            : _neteaseSearchResponse([7]);
      }
      detailAttempts++;
      return detailAttempts == 1
          ? lateNeteaseDetail.future
          : _neteaseDetailResponse([7]);
    });
    await tester.tap(find.text('网易云'));
    await tester.pump();
    await tester.pump();
    expect(
      requests.any(
        (request) =>
            request.url.host == AppConfig.neteaseApi.host &&
            request.url.path == '/song/detail',
      ),
      isTrue,
    );

    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '晴天');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('song-7-0'), findsOneWidget);
    expect(await SearchHistoryService().getHistory(), ['晴天']);

    lateNeteaseDetail.complete(_neteaseDetailResponse([88]));
    initialKugou.complete(_kugouSearchResponse());
    await tester.pumpAndSettle();
    expect(find.text('song-7-0'), findsOneWidget);
    expect(find.text('搜索服务暂时不可用'), findsNothing);
    expect(await SearchHistoryService().getHistory(), ['晴天']);
    final kugouRequests = requests
        .where((request) => request.url.host != AppConfig.neteaseApi.host)
        .toList();
    final neteaseRequests = requests
        .where((request) => request.url.host == AppConfig.neteaseApi.host)
        .toList();
    expect(kugouRequests.map((request) => request.url.path), ['/search']);
    expect(neteaseRequests.map((request) => request.url.path), [
      '/search',
      '/song/detail',
      '/search',
      '/song/detail',
    ]);
    expect(
      neteaseRequests
          .where((request) => request.url.path == '/search')
          .map((request) => request.url.queryParameters['keywords']),
      ['小雨', '晴天'],
    );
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

  testWidgets('网易云乱序详情按搜索顺序点播第二首，首曲仅有试听时保留已发布曲目', (tester) async {
    await _withNeteaseSearch(tester, (rig, urls, _) async {
      await tester.tap(find.text('song-7-0'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      // 列表循环在起播后还可能预取第一首。
      expect(urls.first.host, AppConfig.neteaseApi.host);
      expect(urls.first.queryParameters, {'id': '7', 'br': '128000'});
      final song = rig.player.currentSong!;
      expect(song.source, SongSource.netease);
      expect((song.id, song.hash), ('7', 'ne_7'));
      expect(rig.audio.loadedUrl, 'https://m7.music.126.net/7.mp3');
      expect(rig.player.isPlaying, isTrue);
      expect(rig.player.errorMessage, isNull);
      final media = rig.handler;
      final queue = media.queue.value;
      expect(queue.map((item) => (item.id, item.title)), [
        ('ne_9', 'song-9-1'),
        ('ne_7', 'song-7-0'),
      ]);
      void expectSecondPublished() {
        expect(media.playbackState.value.queueIndex, 1);
        expect(media.publishedSong, song);
        expect(media.mediaItem.value?.id, 'ne_7');
        expect(media.mediaItem.value?.title, 'song-7-0');
      }

      expectSecondPublished();
      final before = urls.length;
      await tester.tap(find.text('song-9-1'));
      await tester.pumpAndSettle();
      final trial = urls.skip(before).single;
      expect(trial.queryParameters, {'id': '9', 'br': '128000'});
      expect(rig.player.errorMessage, contains('该歌曲为网易云 VIP/版权曲目，暂不支持播放'));
      expect(rig.player.isPlaying, isFalse);
      expect(rig.audio.playCallCount, 1);
      expect(rig.audio.loadAttempts, ['https://m7.music.126.net/7.mp3']);
      expect(media.queue.value, same(queue));
      expectSecondPublished();
    });
  });

  testWidgets('网易云搜索无收藏和添加到歌单入口，更多下载按外源身份入队并拒绝试听', (tester) async {
    await _withNeteaseSearch(tester, (rig, urls, transfers) async {
      final downloads = rig.player.downloadController!;
      expect(find.byIcon(Icons.favorite_border_rounded), findsNothing);
      expect(find.byIcon(Icons.favorite_rounded), findsNothing);
      final more = find.byTooltip('更多');
      expect(more, findsNWidgets(2));
      await tester.tap(more.last);
      await tester.pumpAndSettle();
      expect(find.text('下一首播放'), findsOneWidget);
      expect(find.text('添加到歌单'), findsNothing);
      expect(find.text('查看歌手'), findsNothing);
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(urls.single.host, AppConfig.neteaseApi.host);
      expect(urls.single.queryParameters, {'id': '7', 'br': '999000'});
      final (song, quality, url) = transfers.started.single;
      expect(song.source, SongSource.netease);
      expect((song.id, song.hash), ('7', 'ne_7'));
      expect(quality, AudioQuality.lossless);
      expect(url, 'https://m7.music.126.net/7.mp3');
      expect(DownloadIndex.keyFor(song), 'ne_7');
      expect(downloads.entryFor(song)?.status, DownloadStatus.downloading);
      const kugou = Song(id: '7', hash: '7', title: 'song-7-0', artist: '未知艺人');
      expect(downloads.entryFor(kugou), isNull);

      await tester.tap(more.first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(urls, hasLength(2));
      expect(urls.last.queryParameters, {'id': '9', 'br': '999000'});
      expect(transfers.started, hasLength(1));
      final failed = downloads.downloadEntries.singleWhere(
        (entry) => entry.status == DownloadStatus.failed,
      );
      expect(failed.song.hash, 'ne_9');
      expect(failed.error, contains('该歌曲为网易云 VIP/版权曲目，暂不支持播放'));
      await downloads.cancelDownload(song);
      transfers.pending.completeError(StateError('已取消'));
      await tester.pump();
    });
  });
}
