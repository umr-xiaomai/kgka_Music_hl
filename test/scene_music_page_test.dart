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
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/scene_music_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

/// 记录播放调用的假播放器。
class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );

  final played = <({Song song, List<Song>? queue})>[];

  @override
  DownloadController? get downloadController => null;

  @override
  Song? get currentSong => null;

  @override
  bool get isPlaying => false;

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
    played.add((song: song, queue: queue));
  }
}

/// 场景音乐的两个模块：第二个模块用来验证切换模块会自动选中首标签。
List<Map<String, dynamic>> _modules() => [
  _module(
    id: 595,
    label: '催眠/纯音/雨声',
    title: '助眠专区',
    color: '#256688',
    tags: [(42907, '快速入睡'), (42908, '白噪音')],
  ),
  _module(
    id: 600,
    label: 'DJ/流行/嗨歌',
    title: '派对现场',
    tags: [(50001, '夜店'), (50002, '电音')],
  ),
];

Map<String, dynamic> _module({
  required int id,
  required String label,
  String? title,
  String? color,
  required List<(int, String)> tags,
}) => {
  'label': label,
  'title': ?title,
  'color': ?color,
  'music_tag': {
    'module_id': id,
    'module_extra': [
      for (final tag in tags) {'tag_id': tag.$1, 'tag_name': tag.$2},
    ],
  },
};

Map<String, dynamic> _song(int index, {String prefix = '场景歌曲'}) => {
  'hash': 'HASH_$prefix$index',
  'songname': '$prefix$index',
  'author_name': '歌手$index',
  'album_audio_id': 1000 + index,
  'timelength': 180000,
  'img': 'http://imge.kugou.com/stdmusic/cover.jpg',
};

Future<http.Response> _ok(Map<String, dynamic> data) async =>
    jsonResponse({'errcode': 0, 'status': 1, 'data': data});

/// 服务端返回的失败对象：不带 `data`，客户端解包后仍能读到 `status: 0`。
Future<http.Response> _rejected() async =>
    jsonResponse({'status': 0, 'error_code': 20028});

/// 打开场景音乐页。
///
/// 沿用 MockClient + ApiClient + MusicApi，AuthController 走隔离的缓存存储。
Future<_Player> _openScene(
  WidgetTester tester,
  Future<http.Response> Function(http.Request request) handler, {
  Size size = const Size(1080, 720),
  String? initialModuleId,
  _Player? player,
}) async {
  SharedPreferences.setMockInitialValues({});
  final theme = ThemeController();
  addTearDown(theme.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = ApiClient(client: MockClient(handler));
  addTearDown(client.close);
  final api = MusicApi(client);
  final auth = AuthController(api, CacheService(store: NoDiskStore()));
  addTearDown(auth.dispose);
  final controller = player ?? _Player();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: Toast.navigatorKey,
      home: SceneMusicPage(
        api: api,
        auth: auth,
        player: controller,
        initialModuleId: initialModuleId,
      ),
    ),
  );
  await tester.pump();
  return controller;
}

void main() {
  testWidgets('加载模块后默认选中第一个模块与其首标签，并按约定参数请求歌曲', (tester) async {
    final requests = <Uri>[];
    await _openScene(tester, (request) async {
      requests.add(request.url);
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      if (request.url.path.endsWith('/scene/audio/list')) {
        return _ok({
          'list': [_song(0), _song(1)],
        });
      }
      return jsonResponse({});
    });
    await tester.pumpAndSettle();

    expect(find.text('场景音乐'), findsOneWidget);
    expect(find.text('催眠/纯音/雨声'), findsOneWidget);
    expect(find.text('助眠专区'), findsOneWidget);
    // 标签条与列表标题都显示当前标签名。
    expect(find.text('快速入睡'), findsNWidgets(2));
    expect(find.text('白噪音'), findsOneWidget);
    expect(find.text('场景歌曲0'), findsOneWidget);
    expect(find.text('歌手0'), findsOneWidget);

    final songRequests = requests
        .where((url) => url.path.endsWith('/scene/audio/list'))
        .toList();
    expect(songRequests, hasLength(1), reason: '首屏只应请求一次歌曲');
    final query = songRequests.single.queryParameters;
    expect(query['id'], '595');
    expect(query['module_id'], '595');
    expect(query['tag'], '42907');
    expect(query['page'], '1');
    expect(query['pagesize'], '30');
  });

  testWidgets('initialModuleId 命中时直接选中该模块', (tester) async {
    final tags = <String>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      tags.add(request.url.queryParameters['tag'] ?? '');
      return _ok({
        'list': [_song(0)],
      });
    }, initialModuleId: '600');
    await tester.pumpAndSettle();

    expect(tags, ['50001']);
    expect(find.text('夜店'), findsNWidgets(2));
  });

  testWidgets('切换子标签重新请求并替换列表', (tester) async {
    final songRequests = <Map<String, String>>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      final query = request.url.queryParameters;
      songRequests.add(query);
      final songs = query['tag'] == '42908'
          ? [_song(8, prefix: '白噪音歌曲')]
          : [_song(0)];
      return _ok({'list': songs});
    });
    await tester.pumpAndSettle();
    expect(find.text('场景歌曲0'), findsOneWidget);

    await tester.tap(find.text('白噪音'));
    await tester.pumpAndSettle();

    expect(songRequests.last['id'], '595');
    expect(songRequests.last['tag'], '42908');
    expect(songRequests.last['page'], '1');
    expect(find.text('白噪音歌曲8'), findsOneWidget);
    expect(find.text('场景歌曲0'), findsNothing);
  });

  testWidgets('切换模块自动选中它的第一个标签并请求对应 tag', (tester) async {
    final songRequests = <Map<String, String>>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      final query = request.url.queryParameters;
      songRequests.add(query);
      final songs = query['tag'] == '50001'
          ? [_song(5, prefix: '夜店歌曲')]
          : [_song(0)];
      return _ok({'list': songs});
    });
    await tester.pumpAndSettle();

    await tester.tap(find.text('DJ/流行/嗨歌'));
    await tester.pumpAndSettle();

    expect(songRequests.last['id'], '600');
    expect(songRequests.last['module_id'], '600');
    expect(songRequests.last['tag'], '50001');
    expect(songRequests.last['page'], '1');
    expect(find.text('夜店歌曲5'), findsOneWidget);
    expect(find.text('夜店'), findsNWidgets(2));
    expect(find.text('电音'), findsOneWidget);
    // 上一模块的标签与歌曲都不残留
    expect(find.text('白噪音'), findsNothing);
    expect(find.text('场景歌曲0'), findsNothing);
  });

  testWidgets('切换后旧请求迟到不覆盖新选择', (tester) async {
    final held = Completer<void>();
    final tagRequests = <String>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      final tag = request.url.queryParameters['tag'] ?? '';
      tagRequests.add(tag);
      if (tag == '42908') {
        // 白噪音：挂起，模拟迟到响应。
        await held.future;
        return _ok({
          'list': [_song(9, prefix: '旧标签歌曲')],
        });
      }
      if (tag == '50001') {
        return _ok({
          'list': [_song(5, prefix: '夜店歌曲')],
        });
      }
      return _ok({
        'list': [_song(0)],
      });
    });
    await tester.pumpAndSettle();
    expect(find.text('场景歌曲0'), findsOneWidget);

    await tester.tap(find.text('白噪音'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tagRequests, ['42907', '42908']);
    expect(find.text('加载中…'), findsOneWidget);

    // 旧请求还没回来就切到另一个模块。
    await tester.tap(find.text('DJ/流行/嗨歌'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tagRequests.last, '50001');
    expect(find.text('夜店歌曲5'), findsOneWidget);

    held.complete();
    await tester.pumpAndSettle();

    expect(find.text('夜店歌曲5'), findsOneWidget, reason: '新选择的结果应保留');
    expect(find.text('旧标签歌曲9'), findsNothing, reason: '迟到响应不得写进列表');
    expect(find.text('加载中…'), findsNothing);
  });

  testWidgets('场景没有歌曲时显示空态而不是错误态', (tester) async {
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      return _ok({'list': []});
    });
    await tester.pumpAndSettle();

    expect(find.text('这个场景暂时没有歌曲'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('歌曲加载失败显示可重试错误态，重试成功后展示列表', (tester) async {
    var rejected = true;
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      if (rejected) {
        return _rejected();
      }
      return _ok({
        'list': [_song(0)],
      });
    });
    await tester.pumpAndSettle();

    expect(find.text('场景歌曲加载失败'), findsOneWidget);
    expect(find.text('场景音乐暂时不可用'), findsOneWidget);
    expect(find.text('这个场景暂时没有歌曲'), findsNothing);

    rejected = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('场景歌曲0'), findsOneWidget);
    expect(find.text('场景歌曲加载失败'), findsNothing);
  });

  testWidgets('模块列表加载失败显示可重试错误态，重试成功后渲染模块', (tester) async {
    var rejected = true;
    await _openScene(tester, (request) async {
      if (rejected) {
        return _rejected();
      }
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      return _ok({
        'list': [_song(0)],
      });
    });
    await tester.pumpAndSettle();

    expect(find.text('场景音乐加载失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('催眠/纯音/雨声'), findsNothing);

    rejected = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('催眠/纯音/雨声'), findsOneWidget);
    expect(find.text('场景歌曲0'), findsOneWidget);
    expect(find.text('场景音乐加载失败'), findsNothing);
  });

  testWidgets('下拉刷新失败保留已有列表，重试后刷新成功', (tester) async {
    var rejectSongs = false;
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      if (rejectSongs) {
        return _rejected();
      }
      return _ok({
        'list': [_song(0)],
      });
    });
    await tester.pumpAndSettle();
    expect(find.text('场景歌曲0'), findsOneWidget);

    rejectSongs = true;
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pumpAndSettle();

    expect(find.text('场景歌曲0'), findsOneWidget, reason: '刷新失败不得清空列表');
    expect(find.text('场景歌曲加载失败'), findsNothing);
    expect(find.text('场景歌曲刷新失败，已保留当前列表'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    rejectSongs = false;
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pumpAndSettle();
    expect(find.text('场景歌曲0'), findsOneWidget);
    expect(find.text('场景歌曲刷新失败，已保留当前列表'), findsNothing);
  });

  testWidgets('第 1 页满一页时滚到底加载第 2 页，不足一页后不再请求', (tester) async {
    final pages = <int>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      final page = int.parse(request.url.queryParameters['page'] ?? '1');
      pages.add(page);
      if (page == 1) {
        return _ok({
          'list': [for (var i = 0; i < 30; i++) _song(i)],
        });
      }
      if (page == 2) {
        return _ok({
          'list': [for (var i = 0; i < 3; i++) _song(100 + i)],
        });
      }
      return _ok({'list': []});
    });
    await tester.pumpAndSettle();
    expect(pages, [1]);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(pages, [1, 2]);
    expect(find.text('场景歌曲102'), findsOneWidget);

    // 第 2 页不足 30 条 → 滚到底也不再请求第 3 页。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(pages, [1, 2]);
    expect(find.text('已加载全部'), findsOneWidget);
  });

  testWidgets('首屏不足一页时滚到底也不请求下一页', (tester) async {
    final pages = <int>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      pages.add(int.parse(request.url.queryParameters['page'] ?? '1'));
      return _ok({
        'list': [_song(0), _song(1)],
      });
    });
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(pages, [1]);
    expect(find.text('已加载全部'), findsOneWidget);
  });

  testWidgets('翻页失败保留已有列表，点底部重试后补齐', (tester) async {
    var rejectPage2 = true;
    final pages = <int>[];
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      final page = int.parse(request.url.queryParameters['page'] ?? '1');
      pages.add(page);
      if (page == 1) {
        return _ok({
          'list': [for (var i = 0; i < 30; i++) _song(i)],
        });
      }
      if (rejectPage2) {
        return _rejected();
      }
      return _ok({
        'list': [_song(100)],
      });
    });
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pumpAndSettle();

    expect(pages, [1, 2]);
    expect(find.text('加载失败，点击重试'), findsOneWidget);
    expect(find.text('场景歌曲29'), findsOneWidget, reason: '失败时保留已加载的歌曲');

    rejectPage2 = false;
    await tester.tap(find.text('加载失败，点击重试'));
    await tester.pumpAndSettle();

    expect(pages, [1, 2, 2]);
    expect(find.text('场景歌曲100'), findsOneWidget);
    expect(find.text('加载失败，点击重试'), findsNothing);
  });

  testWidgets('点击歌曲与播放全部都把当前列表作为播放队列', (tester) async {
    final player = await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      return _ok({
        'list': [_song(0), _song(1)],
      });
    });
    await tester.pumpAndSettle();

    await tester.tap(find.text('场景歌曲1'));
    await tester.pump();
    expect(player.played.single.song.title, '场景歌曲1');
    expect(player.played.single.queue?.map((song) => song.title), [
      '场景歌曲0',
      '场景歌曲1',
    ]);

    await tester.tap(find.text('播放全部'));
    await tester.pump();
    expect(player.played, hasLength(2));
    expect(player.played.last.song.title, '场景歌曲0');
    expect(player.played.last.queue?.map((song) => song.title), [
      '场景歌曲0',
      '场景歌曲1',
    ]);
  });

  testWidgets('360dp 窄屏下模块、标签与歌曲行都不溢出', (tester) async {
    await _openScene(tester, (request) async {
      if (request.url.path.endsWith('/scene/lists')) {
        return _ok({'list': _modules()});
      }
      return _ok({
        'list': [_song(0), _song(1)],
      });
    }, size: const Size(360, 780));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('催眠/纯音/雨声'), findsOneWidget);
    expect(find.text('快速入睡'), findsNWidgets(2));
    expect(find.text('场景歌曲0'), findsOneWidget);

    await tester.tap(find.text('DJ/流行/嗨歌'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('夜店'), findsNWidgets(2));

    await tester.tap(find.text('催眠/纯音/雨声'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('快速入睡'), findsNWidgets(2));
  });
}
