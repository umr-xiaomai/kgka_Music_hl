import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/widgets/import_playlist_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

const _user = LoginSession(userId: '7', token: 'test-7', t1: 't1');
const _target = PlaylistSummary(
  id: 'global',
  title: '目标歌单',
  listId: '10',
  sourceGlobalId: 'global',
  type: 0,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AuthController auth;
  late ApiClient client;
  late MusicApi api;
  late List<String> reads;
  late List<String> searches;
  late List<String> posts;
  late List<String> existing;
  late List<String> parsedSongs;
  late bool failParse;
  late bool failWrites;
  late Completer<http.Response>? pendingSearch;
  late Completer<http.Response>? pendingWrite;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    reads = [];
    searches = [];
    posts = [];
    existing = [];
    parsedSongs = ['首曲', '第二首'];
    failParse = false;
    failWrites = false;
    pendingSearch = null;
    pendingWrite = null;

    client = ApiClient(
      client: MockClient((request) async {
        switch (request.url.path) {
          case '/playlist/external/parse':
            if (failParse) return _ok({});
            return _ok({
              'sourcePlatform': '网易云音乐',
              'playlistName': '外站歌单',
              'songNames': parsedSongs,
            });
          case '/playlist/track/all':
            reads.add(request.url.queryParameters['id']!);
            return _ok({
              'count': existing.length,
              'songs': [
                for (final hash in existing) {'name': '已有歌曲', 'hash': hash},
              ],
            });
          case '/search':
            final title = request.url.queryParameters['keywords']!;
            searches.add(title);
            final wait = pendingSearch;
            if (wait != null) return wait.future;
            final hash = title == '首曲'
                ? 'A'
                : (title == '第二首' ? 'B' : 'H_$title');
            return _ok([
              {'OriSongName': title, 'FileHash': hash},
            ]);
          case '/playlist/tracks/add':
            final body = jsonDecode(request.body) as Map;
            final hashes = [
              for (final item in (body['songs'] as List))
                (item as Map)['hash'] as String,
            ];
            posts.addAll(hashes);
            if (failWrites) return http.Response('write failed', 503);
            final wait = pendingWrite;
            if (wait != null) {
              final response = await wait.future;
              if (response.statusCode >= 200 && response.statusCode < 300) {
                existing.addAll(hashes);
              }
              return response;
            }
            existing.addAll(hashes);
            return _ok({});
          case '/user/playlist':
            return _ok({
              'info': [
                {
                  'name': _target.title,
                  'count': existing.length,
                  'listid': _target.listId,
                  'list_create_gid': _target.id,
                  'type': 0,
                },
              ],
            });
          case '/login/logout':
            return _ok({});
          case '/user/vip/detail':
            return _ok({'userid': '7'});
          case '/user/detail':
            return _ok({'userid': '7'});
          default:
            fail('未预期的请求 ${request.method} ${request.url.path}');
        }
      }),
    );
    api = MusicApi(client)..setSession(_user);
    auth = AuthController(api, CacheService(store: NoDiskStore()))
      ..session = _user
      ..isRestoring = false
      ..playlists = const [_target];
    addTearDown(auth.dispose);
    addTearDown(client.close);
  });

  Future<void> pumpDirect(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImportPlaylistSheet(api: api, auth: auth),
        ),
      ),
    );
  }

  Future<void> pumpModal(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showImportPlaylistSheet(
                context: context,
                api: api,
                auth: auth,
              ),
              child: const Text('打开导入'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开导入'));
    await tester.pumpAndSettle();
  }

  Future<void> parseAndSelect(WidgetTester tester) async {
    await tester.enterText(find.byType(TextField).first, '测试歌单链接');
    await tester.tap(find.text('解析歌单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建歌单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('目标歌单').last);
    await tester.pumpAndSettle();
  }

  Future<void> waitFor(WidgetTester tester, String text) async {
    final watch = Stopwatch()..start();
    while (find.textContaining(text).evaluate().isEmpty) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        fail('等待“$text”超时，读取 $reads，搜索 $searches，写入 $posts');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  testWidgets('正常导入按匹配后的 hash 去重并展示完成结果', (tester) async {
    existing.add('A');
    await pumpDirect(tester);
    await parseAndSelect(tester);
    await tap(tester, '开始导入');
    await waitFor(tester, '导入完成');

    expect(reads, ['global']);
    expect(searches, ['首曲', '第二首']);
    expect(posts, ['B']);
    expect(find.text('导入完成：2/2 首'), findsOneWidget);
    expect(find.text('新增 1 · 已存在 1 · 未匹配 0 · 失败 0'), findsOneWidget);
  });

  testWidgets('写入失败显示失败列表并可重新导入', (tester) async {
    failWrites = true;
    await pumpDirect(tester);
    await parseAndSelect(tester);
    await tap(tester, '开始导入');
    await waitFor(tester, '导入完成');

    expect(posts, ['A', 'B']);
    expect(find.text('新增 0 · 已存在 0 · 未匹配 0 · 失败 0 · 待确认 2'), findsOneWidget);
    expect(find.text('结果待确认的歌曲（请核对歌单后再重试）'), findsOneWidget);

    failWrites = false;
    await tap(tester, '重新导入（跳过已有歌曲）');
    await waitFor(tester, '导入完成');
    expect(posts, ['A', 'B', 'A', 'B']);
    expect(find.text('新增 2 · 已存在 0 · 未匹配 0 · 失败 0'), findsOneWidget);
  });

  testWidgets('搜索期间停止立即结束，迟到结果不触发写入', (tester) async {
    pendingSearch = Completer<http.Response>();
    await pumpDirect(tester);
    await parseAndSelect(tester);
    await tester.tap(find.text('开始导入'));
    await tester.pump();
    expect(searches, ['首曲', '第二首']);

    await tap(tester, '停止导入');
    expect(find.text('已停止：0/2 首'), findsOneWidget);
    pendingSearch!.complete(
      _ok([
        {'OriSongName': '首曲', 'FileHash': 'A'},
      ]),
    );
    await tester.pumpAndSettle();
    expect(posts, isEmpty);
    expect(find.text('已停止：0/2 首'), findsOneWidget);
  });

  testWidgets('写入在途时停止，当前批次结束后不再写入后续批次', (tester) async {
    parsedSongs = List<String>.generate(21, (i) => '曲目${i + 1}');
    pendingWrite = Completer<http.Response>();
    await pumpDirect(tester);
    await parseAndSelect(tester);
    await tester.tap(find.text('开始导入'));
    await waitFor(tester, '停止导入');
    expect(posts, hasLength(20));

    await tester.tap(find.text('停止导入'));
    await tester.pump();
    expect(find.text('当前请求结束后停止…'), findsOneWidget);
    pendingWrite!.complete(_ok({}));
    pendingWrite = null;
    await waitFor(tester, '已停止');

    expect(posts, hasLength(20));
    expect(find.text('已停止：20/21 首'), findsOneWidget);
    expect(find.text('新增 20 · 已存在 0 · 未匹配 0 · 失败 0'), findsOneWidget);
  });

  testWidgets('关闭导入弹窗后重开重新读取并继续去重', (tester) async {
    parsedSongs = List<String>.generate(21, (i) => '曲目${i + 1}');
    pendingWrite = Completer<http.Response>();
    await pumpModal(tester);
    await parseAndSelect(tester);
    await tester.tap(find.text('开始导入'));
    await waitFor(tester, '停止导入');
    Navigator.of(tester.element(find.byType(ImportPlaylistSheet))).pop();
    await tester.pumpAndSettle();

    pendingWrite!.complete(_ok({}));
    pendingWrite = null;
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开导入'));
    await tester.pumpAndSettle();
    await parseAndSelect(tester);
    await tap(tester, '开始导入');
    await waitFor(tester, '导入完成');

    expect(existing, hasLength(21));
    expect(reads, ['global', 'global']);
    expect(posts, hasLength(21));
    expect(find.text('新增 1 · 已存在 20 · 未匹配 0 · 失败 0'), findsOneWidget);
  });

  testWidgets('退出账号清空旧歌单结果，迟到搜索不能串写', (tester) async {
    pendingSearch = Completer<http.Response>();
    await pumpDirect(tester);
    await parseAndSelect(tester);
    await tester.tap(find.text('开始导入'));
    await tester.pump();
    expect(searches, ['首曲', '第二首']);

    await tester.runAsync(auth.logout);
    pendingSearch!.complete(
      _ok([
        {'OriSongName': '首曲', 'FileHash': 'A'},
      ]),
    );
    await tester.pumpAndSettle();

    expect(posts, isEmpty);
    expect(find.text('外站歌单'), findsNothing);
    expect(find.textContaining('登录状态已变化'), findsOneWidget);
    expect(find.text('开始导入'), findsNothing);
  });

  testWidgets('外站歌单解析失败显示清晰错误', (tester) async {
    failParse = true;
    await pumpDirect(tester);
    await tester.enterText(find.byType(TextField).first, '坏链接');
    await tester.tap(find.text('解析歌单'));
    await tester.pumpAndSettle();

    expect(find.textContaining('解析失败'), findsOneWidget);
    expect(find.text('解析歌单'), findsOneWidget);
    expect(posts, isEmpty);
  });
}

http.Response _ok(Object data) => jsonResponse({'status': 1, 'data': data});
