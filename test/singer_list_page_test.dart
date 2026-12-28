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
import 'package:kgka_music_hl/ui/pages/artist_detail_page.dart';
import 'package:kgka_music_hl/ui/pages/singer_list_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/idle_player.dart';
import 'support/json_response.dart';
import 'support/no_disk_store.dart';

/// 其它接口（歌手页加载歌手详情等）的兜底响应，避免测试里出现真网络解析。
const _plainEnvelope = {'status': 1, 'errcode': 0, 'data': <String, Object>{}};

/// `/singer/list` 的筛选项：含实测无效的「音乐人」（musician=3），界面必须剔除。
const _enuList = {
  'types': [
    {'value': '全部', 'key': 0, 'musician': '0'},
    {'value': '华语', 'key': 1, 'musician': '0'},
    {'value': '欧美', 'key': 5, 'musician': '0'},
    {'value': '音乐人', 'key': 0, 'musician': '3'},
  ],
  'sextypes': [
    {'key': 0, 'value': '全部'},
    {'key': 1, 'value': '男'},
    {'key': 2, 'value': '组合'},
  ],
};

Map<String, Object> _singerListEnvelope({
  required List<Map<String, Object>> hot,
  List<Map<String, Object>> aGroup = const [],
  List<Map<String, Object>>? info,
}) => {
  'status': 1,
  'errcode': 0,
  'data': {
    'info':
        info ??
        [
          if (hot.isNotEmpty) {'title': '热门', 'singer': hot},
          if (aGroup.isNotEmpty) {'title': 'A', 'singer': aGroup},
        ],
    'enu_list': _enuList,
  },
};

List<Map<String, Object>> _hot() => [
  {'singerid': 3520, 'singername': '周杰伦', 'songcount': 1904, 'albumcount': 49},
  {'singerid': 3521, 'singername': '林俊杰', 'songcount': 486, 'albumcount': 30},
];

List<Map<String, Object>> _aGroup() => [
  {'singerid': 5062, 'singername': '阿黛尔', 'songcount': 120},
];

bool _isSingerList(Uri url) => url.path.endsWith('/singer/list');

List<Uri> _singerRequests(List<Uri> requests) =>
    requests.where(_isSingerList).toList();

Future<List<Uri>> _openPage(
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

  final requests = <Uri>[];
  final client = ApiClient(
    client: MockClient((request) {
      requests.add(request.url);
      return respond(request.url);
    }),
  );
  addTearDown(client.close);
  final api = MusicApi(client);
  final auth = AuthController(api, CacheService(store: NoDiskStore()));
  addTearDown(auth.dispose);

  await tester.pumpWidget(
    MaterialApp(
      home: SingerListPage(api: api, auth: auth, player: IdlePlayer()),
    ),
  );
  await tester.pump();
  return requests;
}

void main() {
  testWidgets('首屏按默认筛选请求 /singer/list，热门与字母分组可切换，点击歌手进入详情', (tester) async {
    final requests = await _openPage(tester, (url) async {
      if (_isSingerList(url)) {
        return jsonResponse(
          _singerListEnvelope(hot: _hot(), aGroup: _aGroup()),
        );
      }
      return jsonResponse(_plainEnvelope);
    });
    await tester.pumpAndSettle();

    final first = _singerRequests(requests).single;
    expect(first.queryParameters['sextype'], '0');
    expect(first.queryParameters['type'], '0');
    expect(
      int.parse(first.queryParameters['hotsize']!),
      inInclusiveRange(12, 20),
    );

    expect(find.text('全部歌手'), findsOneWidget);
    // 默认选中「热门」：字母条 + 分组标题各一处。
    expect(find.text('热门'), findsNWidgets(2));
    expect(find.text('共 2 位歌手'), findsOneWidget);
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('1904 首歌曲 · 49 张专辑'), findsOneWidget);

    // 切到字母 A：只换展示的分组，不再请求。
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(find.text('阿黛尔'), findsOneWidget);
    expect(find.text('林俊杰'), findsNothing);
    expect(find.text('共 1 位歌手'), findsOneWidget);
    expect(_singerRequests(requests), hasLength(1));

    await tester.tap(find.text('阿黛尔'));
    await tester.pumpAndSettle();
    expect(find.byType(ArtistDetailPage), findsOneWidget);
  });

  testWidgets('隐藏无效的「音乐人」筛选，点击地区/性别重新请求且参数正确，切筛选后字母回到热门', (tester) async {
    final requests = await _openPage(tester, (url) async {
      if (_isSingerList(url)) {
        final type = url.queryParameters['type'];
        final sex = url.queryParameters['sextype'];
        if (type == '0' && sex == '0') {
          return jsonResponse(
            _singerListEnvelope(hot: _hot(), aGroup: _aGroup()),
          );
        }
        return jsonResponse(
          _singerListEnvelope(
            hot: [
              {
                'singerid': 7001,
                'singername': '筛选-type$type-sex$sex',
                'songcount': 7,
              },
            ],
          ),
        );
      }
      return jsonResponse(_plainEnvelope);
    });
    await tester.pumpAndSettle();

    // 「音乐人」传参无效，界面不显示成可点按钮。
    expect(find.text('音乐人'), findsNothing);
    expect(find.text('华语'), findsOneWidget);

    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(find.text('阿黛尔'), findsOneWidget);

    await tester.tap(find.text('华语'));
    await tester.pumpAndSettle();
    expect(requests.last.queryParameters['type'], '1');
    expect(requests.last.queryParameters['sextype'], '0');
    expect(find.text('筛选-type1-sex0'), findsOneWidget);
    // 新结果没有 A 组：回到第一个分组，字母条跟着更新。
    expect(find.text('阿黛尔'), findsNothing);
    expect(find.text('A'), findsNothing);
    expect(find.text('热门'), findsNWidgets(2));

    await tester.tap(find.text('组合'));
    await tester.pumpAndSettle();
    expect(requests.last.queryParameters['sextype'], '2');
    expect(requests.last.queryParameters['type'], '1');
    expect(find.text('筛选-type1-sex2'), findsOneWidget);
  });

  testWidgets('迟到的旧筛选响应被丢弃，不覆盖新筛选结果', (tester) async {
    final pending = <Completer<http.Response>>[];
    await _openPage(tester, (url) {
      if (!_isSingerList(url)) {
        return Future.value(jsonResponse(_plainEnvelope));
      }
      final type = url.queryParameters['type'];
      if (type == '1') {
        final completer = Completer<http.Response>();
        pending.add(completer);
        return completer.future;
      }
      return Future.value(
        jsonResponse(
          _singerListEnvelope(
            hot: [
              {'singerid': 9001, 'singername': '结果-type$type', 'songcount': 3},
            ],
          ),
        ),
      );
    });
    await tester.pumpAndSettle();
    expect(find.text('结果-type0'), findsOneWidget);

    // 华语请求挂起：期间保留上一份名单，不闪白。
    await tester.tap(find.text('华语'));
    await tester.pump();
    expect(pending, hasLength(1));
    expect(find.text('结果-type0'), findsOneWidget);

    await tester.tap(find.text('欧美'));
    await tester.pumpAndSettle();
    expect(find.text('结果-type5'), findsOneWidget);

    pending.single.complete(
      jsonResponse(
        _singerListEnvelope(
          hot: [
            {'singerid': 9002, 'singername': '迟到的华语结果', 'songcount': 3},
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('结果-type5'), findsOneWidget);
    expect(find.text('迟到的华语结果'), findsNothing);
  });

  testWidgets('切回本页已加载过的筛选直接用内存缓存，不再请求', (tester) async {
    final requests = await _openPage(tester, (url) async {
      if (_isSingerList(url)) {
        final type = url.queryParameters['type'];
        return jsonResponse(
          _singerListEnvelope(
            hot: [
              {'singerid': 8001, 'singername': '结果-type$type', 'songcount': 3},
            ],
          ),
        );
      }
      return jsonResponse(_plainEnvelope);
    });
    await tester.pumpAndSettle();
    expect(_singerRequests(requests), hasLength(1));

    await tester.tap(find.text('华语'));
    await tester.pumpAndSettle();
    expect(find.text('结果-type1'), findsOneWidget);
    expect(_singerRequests(requests), hasLength(2));

    // 地区行的「全部」（第一行）回到初始筛选：命中缓存。
    await tester.tap(find.text('全部').first);
    await tester.pumpAndSettle();
    expect(find.text('结果-type0'), findsOneWidget);
    expect(_singerRequests(requests), hasLength(2), reason: '已加载过的筛选不应重新请求');
  });

  testWidgets('加载失败显示可重试错误态，重试成功后恢复列表', (tester) async {
    var failing = true;
    await _openPage(tester, (url) async {
      if (_isSingerList(url)) {
        if (failing) {
          return jsonResponse({'status': 0, 'error_code': 20028, 'data': {}});
        }
        return jsonResponse(_singerListEnvelope(hot: _hot()));
      }
      return jsonResponse(_plainEnvelope);
    });
    await tester.pumpAndSettle();

    expect(find.text('歌手列表加载失败'), findsOneWidget);
    expect(find.text('歌手列表暂时不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    failing = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('歌手列表加载失败'), findsNothing);
  });

  testWidgets('没有任何歌手时展示空态而不是错误态', (tester) async {
    await _openPage(tester, (url) async {
      if (_isSingerList(url)) {
        return jsonResponse(_singerListEnvelope(hot: const [], info: const []));
      }
      return jsonResponse(_plainEnvelope);
    });
    await tester.pumpAndSettle();

    expect(find.text('没有找到歌手'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(find.text('歌手列表加载失败'), findsNothing);
  });

  testWidgets('360 窄屏下筛选条、字母条与歌手网格不溢出', (tester) async {
    await _openPage(tester, (url) async {
      if (_isSingerList(url)) {
        return jsonResponse(
          _singerListEnvelope(hot: _hot(), aGroup: _aGroup()),
        );
      }
      return jsonResponse(_plainEnvelope);
    }, size: const Size(360, 780));
    await tester.pumpAndSettle();

    expect(find.text('周杰伦'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(find.text('阿黛尔'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('华语'));
    await tester.pumpAndSettle();
    expect(find.text('阿黛尔'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 系统大字体下同样不溢出。
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(find.text('阿黛尔'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
