import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/playlist_detail_page.dart';
import 'package:kgka_music_hl/ui/pages/playlist_plaza_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/idle_player.dart';
import 'support/json_response.dart';
import 'support/no_disk_store.dart';

/// `/playlist/tags` 的分类结构：场景 [学习, 运动]、风格 [流行, 摇滚]。
const _tagsEnvelope = {
  'status': 1,
  'data': [
    {
      'tag_id': 1,
      'tag_name': '场景',
      'son': [
        {'tag_id': 11, 'tag_name': '学习'},
        {'tag_id': 12, 'tag_name': '运动'},
      ],
    },
    {
      'tag_id': 2,
      'tag_name': '风格',
      'son': [
        {'tag_id': 21, 'tag_name': '流行'},
        {'tag_id': 22, 'tag_name': '摇滚'},
      ],
    },
  ],
};

Map<String, Object> _playlistJson(String title, {required String id}) => {
  'global_collection_id': id,
  'specialname': title,
  'nickname': '阿凯',
  'play_count': 23456,
};

http.Response _playlistResponse(List<Map<String, Object>> items) {
  return jsonResponse({
    'status': 1,
    'data': {'special_list': items},
  });
}

/// 按 `category_id` 每个标签返回一个同名歌单的极简后端。
Future<http.Response> _simpleHandler(http.Request request) async {
  final url = request.url;
  if (url.path == '/playlist/tags') return jsonResponse(_tagsEnvelope);
  if (url.path == '/top/playlist') {
    final id = url.queryParameters['category_id'];
    return _playlistResponse([_playlistJson('分类$id歌单', id: 'g$id')]);
  }
  return jsonResponse({});
}

class _RouteObserver extends NavigatorObserver {
  final pushed = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
  }
}

typedef _Harness = ({MusicApi api, AuthController auth, IdlePlayer player});

Future<_Harness> _pumpPlaza(
  WidgetTester tester,
  Future<http.Response> Function(http.Request request) handler, {
  Size size = const Size(390, 844),
  NavigatorObserver? observer,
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
  final player = IdlePlayer();

  await tester.pumpWidget(
    MaterialApp(
      navigatorObservers: [?observer],
      home: PlaylistPlazaPage(api: api, auth: auth, player: player),
    ),
  );
  await tester.pumpAndSettle();
  return (api: api, auth: auth, player: player);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('首次进入拉取分类与子标签，点击子标签按 category_id 加载歌单', (tester) async {
    final requests = <Uri>[];
    await _pumpPlaza(tester, (request) async {
      requests.add(request.url);
      return _simpleHandler(request);
    });

    // 先请求分类，再默认选中第一个大类与其第一个子标签
    expect(requests.first.path, '/playlist/tags');
    for (final label in const ['场景', '风格', '学习', '运动']) {
      expect(find.text(label), findsOneWidget);
    }
    final initialList = requests.singleWhere((u) => u.path == '/top/playlist');
    expect(initialList.queryParameters['category_id'], '11');
    expect(initialList.queryParameters['page'], '1');
    expect(find.text('分类11歌单'), findsOneWidget);
    expect(find.text('阿凯 · 2.3 万次播放'), findsOneWidget);

    // 切换子标签：用该标签 id 重新请求第 1 页并替换列表
    requests.clear();
    await tester.tap(find.text('运动'));
    await tester.pumpAndSettle();
    final switched = requests.singleWhere((u) => u.path == '/top/playlist');
    expect(switched.queryParameters['category_id'], '12');
    expect(switched.queryParameters['page'], '1');
    expect(find.text('分类12歌单'), findsOneWidget);
    expect(find.text('分类11歌单'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换大类会更新子标签并按新 category_id 请求，迟到响应被丢弃', (tester) async {
    final requests = <Uri>[];
    final pendingPopular = Completer<http.Response>();
    await _pumpPlaza(tester, (request) async {
      requests.add(request.url);
      if (request.url.path == '/top/playlist' &&
          request.url.queryParameters['category_id'] == '21') {
        return pendingPopular.future;
      }
      return _simpleHandler(request);
    });
    expect(find.text('分类11歌单'), findsOneWidget);

    await tester.tap(find.text('风格'));
    await tester.pump();

    // 子标签换成「风格」的两个，并已请求「流行」的第 1 页（尚未返回）
    expect(find.text('流行'), findsOneWidget);
    expect(find.text('摇滚'), findsOneWidget);
    expect(find.text('学习'), findsNothing);
    expect(find.text('运动'), findsNothing);
    expect(
      requests
          .where((u) => u.queryParameters['category_id'] == '21')
          .single
          .queryParameters['page'],
      '1',
    );

    // 「流行」还在路上时切到「摇滚」
    await tester.tap(find.text('摇滚'));
    await tester.pumpAndSettle();
    expect(find.text('分类22歌单'), findsOneWidget);

    // 「流行」的响应后到，必须按请求代次丢弃，不能覆盖当前列表
    pendingPopular.complete(
      _playlistResponse([_playlistJson('迟到的流行歌单', id: 'g21')]),
    );
    await tester.pumpAndSettle();
    expect(find.text('迟到的流行歌单'), findsNothing);
    expect(find.text('分类22歌单'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('标签下没有歌单时显示空态，不显示错误', (tester) async {
    await _pumpPlaza(tester, (request) async {
      if (request.url.path == '/top/playlist') {
        return _playlistResponse(const []);
      }
      return _simpleHandler(request);
    });

    expect(find.text('这个分类暂时没有歌单'), findsOneWidget);
    expect(find.text('歌单加载失败'), findsNothing);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('分类接口失败显示可重试错误，点重试后恢复', (tester) async {
    var failing = true;
    await _pumpPlaza(tester, (request) async {
      if (request.url.path == '/playlist/tags' && failing) {
        return jsonResponse({'status': 0, 'error_code': 20010});
      }
      return _simpleHandler(request);
    });

    expect(find.text('歌单分类加载失败'), findsOneWidget);
    expect(find.text('歌单分类暂时不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    failing = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('场景'), findsOneWidget);
    expect(find.text('分类11歌单'), findsOneWidget);
    expect(find.text('歌单分类加载失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('滚动到底按页加载，满页才继续请求下一页', (tester) async {
    final requests = <Uri>[];
    await _pumpPlaza(tester, (request) async {
      requests.add(request.url);
      if (request.url.path == '/top/playlist') {
        final page = int.parse(request.url.queryParameters['page']!);
        if (page == 1) {
          return _playlistResponse([
            for (var i = 0; i < 30; i++)
              _playlistJson('分页歌单 ${i + 1}', id: 'p$i'),
          ]);
        }
        if (page == 2) {
          return _playlistResponse([
            for (var i = 0; i < 5; i++)
              _playlistJson('分页歌单 ${31 + i}', id: 'q$i'),
          ]);
        }
        return _playlistResponse(const []);
      }
      return _simpleHandler(request);
    });

    expect(find.text('分页歌单 1'), findsOneWidget);
    expect(
      requests.where((u) => u.queryParameters['page'] == '2'),
      isEmpty,
      reason: '未滚动到底时不应预加载下一页',
    );

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -4000));
    await tester.pumpAndSettle();

    final secondPage = requests
        .where(
          (u) => u.path == '/top/playlist' && u.queryParameters['page'] == '2',
        )
        .toList();
    expect(secondPage, hasLength(1));
    expect(secondPage.single.queryParameters['category_id'], '11');

    // 第二页只有 5 条（不足一页）→ 到底后不再请求下一页
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -4000));
    await tester.pumpAndSettle();
    expect(requests.where((u) => u.queryParameters['page'] == '3'), isEmpty);
    expect(find.text('已加载全部'), findsOneWidget);
    expect(find.text('加载失败，点击重试'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('翻页失败保留已有列表并提示重试，点重试后补齐下一页', (tester) async {
    final requests = <Uri>[];
    var failNextPage = true;
    await _pumpPlaza(tester, (request) async {
      requests.add(request.url);
      if (request.url.path == '/top/playlist') {
        final page = int.parse(request.url.queryParameters['page']!);
        if (page == 2 && failNextPage) {
          // 4xx 不重试，直接作为翻页失败抛出。
          return jsonResponse({'status': 0}, statusCode: 400);
        }
        if (page == 1) {
          return _playlistResponse([
            for (var i = 0; i < 30; i++)
              _playlistJson('翻页歌单 ${i + 1}', id: 'p$i'),
          ]);
        }
        return _playlistResponse([
          for (var i = 0; i < 3; i++)
            _playlistJson('第二页歌单 ${i + 1}', id: 'q$i'),
        ]);
      }
      return _simpleHandler(request);
    });

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -4000));
    await tester.pumpAndSettle();

    // 翻页失败：不整页替换成错误态，已有列表仍在，底部给出重试入口
    expect(find.text('歌单加载失败'), findsNothing);
    expect(find.text('加载失败，点击重试'), findsOneWidget);
    expect(find.text('继续下滑加载更多'), findsNothing);

    failNextPage = false;
    await tester.tap(find.text('加载失败，点击重试'));
    await tester.pumpAndSettle();
    expect(
      requests.where(
        (u) => u.path == '/top/playlist' && u.queryParameters['page'] == '2',
      ),
      hasLength(2),
    );
    expect(find.text('加载失败，点击重试'), findsNothing);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -2000));
    await tester.pumpAndSettle();
    expect(find.text('第二页歌单 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下拉刷新重新拉取当前标签第 1 页', (tester) async {
    final requests = <Uri>[];
    var version = 0;
    await _pumpPlaza(tester, (request) async {
      requests.add(request.url);
      if (request.url.path == '/top/playlist') {
        final id = request.url.queryParameters['category_id'];
        return _playlistResponse([
          _playlistJson('第$version版歌单 $id', id: 'g$id'),
        ]);
      }
      return _simpleHandler(request);
    });
    expect(find.text('第0版歌单 11'), findsOneWidget);

    version = 1;
    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, 320),
      1000,
    );
    await tester.pumpAndSettle();

    expect(find.text('第1版歌单 11'), findsOneWidget);
    expect(find.text('第0版歌单 11'), findsNothing);
    final lists = requests.where((u) => u.path == '/top/playlist').toList();
    expect(lists, hasLength(2));
    expect(lists.last.queryParameters['category_id'], '11');
    expect(lists.last.queryParameters['page'], '1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击歌单卡片带着歌单信息进入歌单详情页', (tester) async {
    final observer = _RouteObserver();
    final harness = await _pumpPlaza(
      tester,
      _simpleHandler,
      observer: observer,
    );
    expect(find.text('分类11歌单'), findsOneWidget);

    await tester.tap(find.text('分类11歌单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final route = observer.pushed.last;
    expect(route, isA<MaterialPageRoute<dynamic>>());
    final detail =
        (route as MaterialPageRoute<dynamic>).builder(
              tester.element(find.byType(MaterialApp)),
            )
            as PlaylistDetailPage;
    expect(detail.playlist.id, 'g11');
    expect(detail.playlist.title, '分类11歌单');
    expect(detail.api, same(harness.api));
    expect(detail.auth, same(harness.auth));
    expect(detail.player, same(harness.player));

    await tester.pumpAndSettle();
    expect(find.byType(PlaylistDetailPage), findsOneWidget);
  });

  testWidgets('360 窄屏下分类、子标签与网格都不溢出', (tester) async {
    await _pumpPlaza(tester, (request) async {
      if (request.url.path == '/top/playlist') {
        return _playlistResponse([
          for (var i = 0; i < 6; i++)
            _playlistJson('一个很长很长很长很长很长很长的歌单标题 $i', id: 'n$i'),
        ]);
      }
      return _simpleHandler(request);
    }, size: const Size(360, 780));

    for (final label in const ['场景', '风格', '学习', '运动']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('风格'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('摇滚'));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -1200));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
