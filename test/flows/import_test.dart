import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

import '../support/import_directory.dart';
import '../support/json_response.dart';
import '../support/no_disk_store.dart';

http.Response _ok(Object data) => jsonResponse({'status': 1, 'data': data});

void main() {
  late List<http.Request> writes;
  late List<String?> reads;
  late List<String> searches;
  late List<String> created;
  late AuthController auth;
  late bool incomplete;
  late bool failWrites;
  late int failWriteStatus;
  Completer<http.Response>? pendingSearch;
  Completer<http.Response>? pendingWrite;
  const target = PlaylistSummary(
    id: 'global',
    title: '歌单A',
    listId: '10',
    sourceGlobalId: 'global',
    type: 0,
  );

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('ka-import-flow-');
    useImportDirectory(root);
    addTearDown(() => root.delete(recursive: true));
  });

  Future<void> waitForWrite(WidgetTester tester, {bool pending = false}) async {
    final watch = Stopwatch()..start();
    while (pending ? writes.isEmpty : find.text('完成').evaluate().isEmpty) {
      if (watch.elapsed > const Duration(seconds: 5)) fail('等待导入写入超时');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
  }

  Future<void> openImport(
    WidgetTester tester,
    List<String> titles, {
    bool newPlaylist = false,
    String? createdId,
    String? refreshedName,
    bool duplicateName = false,
    bool uniqueHashes = false,
    int skippedCount = 0,
  }) async {
    SharedPreferences.setMockInitialValues({});
    writes = [];
    reads = [];
    searches = [];
    created = [];
    incomplete = false;
    failWrites = false;
    failWriteStatus = 503;
    pendingSearch = null;
    pendingWrite = null;
    final client = ApiClient(
      client: MockClient((request) async {
        switch (request.url.path) {
          case '/login/logout':
            return _ok({});
          case '/playlist/external/parse':
            return _ok({
              'sourcePlatform': '网易云音乐',
              'playlistName': '外站歌单',
              'songNames': titles,
              if (skippedCount > 0) 'skippedCount': skippedCount,
            });
          case '/playlist/create':
            created.add(request.url.queryParameters['name']!);
            return _ok({'listid': ?createdId});
          case '/playlist/track/all':
            reads.add(request.url.queryParameters['id']);
            if (newPlaylist) return _ok({'count': 0, 'songs': []});
            return _ok({
              'count': incomplete ? 2 : 1,
              'songs': request.url.queryParameters['page'] == '1'
                  ? [
                      {'name': '原曲', 'hash': 'original'},
                    ]
                  : [],
            });
          case '/search':
            final title = request.url.queryParameters['keywords']!;
            searches.add(title);
            if (pendingSearch != null) return pendingSearch!.future;
            return _ok([
              {
                'OriSongName': title,
                'FileHash': title == '原曲'
                    ? 'ORIGINAL'
                    : (uniqueHashes ? 'hash_$title' : 'new'),
              },
            ]);
          case '/playlist/tracks/add':
            writes.add(request);
            if (pendingWrite != null) return pendingWrite!.future;
            return newPlaylist || !failWrites
                ? _ok({})
                : http.Response('error', failWriteStatus);
          case '/user/playlist':
            return _ok({
              'info': [
                {
                  'name':
                      refreshedName ?? (newPlaylist ? created.single : '歌单A'),
                  'count': newPlaylist ? writes.length : 1,
                  'listid': '10',
                  'global_collection_id': 'collection',
                  'list_create_gid': 'global',
                  'type': 0,
                },
                if (duplicateName)
                  {
                    'name': created.single,
                    'listid': '82',
                    'list_create_gid': 'global82',
                    'type': 0,
                  },
              ],
            });
          default:
            fail('未预期的请求 ${request.url.path}');
        }
      }),
    );
    addTearDown(client.close);
    const account = LoginSession(token: 'test-only', userId: '7');
    final api = MusicApi(client)..setSession(account);
    auth = AuthController(api, CacheService(store: NoDiskStore()))
      ..session = account
      ..playlists = newPlaylist
          ? []
          : const [
              target,
              PlaylistSummary(
                id: 'other',
                title: '重复ID歌单',
                listId: '10',
                sourceGlobalId: 'other',
                type: 0,
              ),
            ];
    addTearDown(auth.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImportPlaylistSheet(api: api, auth: auth),
        ),
      ),
    );
    await tester.enterText(
      find.byType(TextField).first,
      'https://music.163.com/playlist?id=1',
    );
    await tester.tap(find.text('解析歌单'));
    await tester.pumpAndSettle();
    expect(find.text('新建歌单'), findsOneWidget);
    if (newPlaylist) {
      expect(find.text('新歌单名称'), findsOneWidget);
      await tester.ensureVisible(find.text('开始导入'));
      return;
    }
    await tester.ensureVisible(find.text('新建歌单'));
    await tester.tap(find.text('新建歌单'));
    await tester.pumpAndSettle();
    expect(find.text('重复ID歌单'), findsNothing);
    await tester.tap(find.text('歌单A').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('开始导入'));
  }

  testWidgets('空资料库导入到新歌单，按全局 ID 读、按账号内 ID 写，刷新后曲数可见', (tester) async {
    await openImport(tester, ['新曲'], newPlaylist: true);
    await tester.tap(find.text('开始导入'));
    await waitForWrite(tester);
    expect(created, ['外站歌单']);
    expect(reads, [target.id]);
    expect(writes, hasLength(1));
    expect(jsonDecode(writes.single.body)['listId'], target.listId);
    expect(find.text('导入完成：1/1 首'), findsOneWidget);
    expect(find.text('新增 1 · 已存在 0 · 未匹配 0 · 失败 0'), findsOneWidget);
    expect(auth.playlists.single.songCount, 1);
  });

  for (final id in [null, '82']) {
    testWidgets('创建返回 ID=$id，刷新只有无关新增歌单时停止导入', (tester) async {
      await openImport(
        tester,
        ['新曲'],
        newPlaylist: true,
        createdId: id,
        refreshedName: '无关歌单',
      );
      await tester.tap(find.text('开始导入'));
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      expect(reads, isEmpty);
      expect(find.textContaining('刷新'), findsOneWidget);
    });

    testWidgets('同名新歌单只按创建返回的 ID=$id 定位，无 ID 时拒绝猜测', (tester) async {
      await openImport(
        tester,
        ['新曲'],
        newPlaylist: true,
        createdId: id,
        duplicateName: true,
      );
      await tester.tap(find.text('开始导入'));
      await tester.pumpAndSettle();
      if (id == null) {
        expect(writes, isEmpty);
      } else {
        await waitForWrite(tester);
        expect(reads, ['global82']);
        expect(jsonDecode(writes.single.body)['listId'], '82');
      }
    });
  }

  testWidgets('目标列表不完整时不写入，失败后重试并按现有歌曲去重', (tester) async {
    await openImport(tester, ['原曲', '新曲', '新曲']);
    incomplete = true;
    await tester.tap(find.text('开始导入'));
    await tester.pumpAndSettle();
    expect(reads, isNotEmpty);
    expect(reads, everyElement(target.id));
    expect(find.textContaining('歌单数据不完整'), findsOneWidget);
    expect(searches, isEmpty);
    expect(writes, isEmpty);

    incomplete = false;
    failWrites = true;
    await tester.tap(find.text('开始导入'));
    await waitForWrite(tester);
    expect(find.text('新增 0 · 已存在 2 · 未匹配 0 · 失败 0 · 待确认 1'), findsOneWidget);
    expect(writes, hasLength(1));
    expect(jsonDecode(writes.first.body)['listId'], target.listId);
    expect(jsonDecode(writes.first.body)['songs'].single['hash'], 'new');
    failWrites = false;
    await tester.tap(find.text('重新导入（跳过已有歌曲）'));
    await waitForWrite(tester);
    expect(find.text('新增 1 · 已存在 2 · 未匹配 0 · 失败 0'), findsOneWidget);
    expect(writes, hasLength(2));
  });

  testWidgets('解析跳过曲目与 4xx 写入拒绝在界面展示具体原因', (tester) async {
    await openImport(tester, ['新曲'], skippedCount: 2);
    expect(find.textContaining('已跳过 2 首无标题歌曲'), findsOneWidget);
    failWrites = true;
    failWriteStatus = 400;
    await tester.tap(find.text('开始导入'));
    await waitForWrite(tester);
    expect(find.text('新增 0 · 已存在 0 · 未匹配 0 · 失败 1'), findsOneWidget);
    expect(find.text('请求失败的歌曲（可重新导入）'), findsOneWidget);
    await tester.ensureVisible(find.text('请求失败的歌曲（可重新导入）'));
    await tester.tap(find.text('请求失败的歌曲（可重新导入）'));
    await tester.pumpAndSettle();
    expect(find.textContaining('接口拒绝'), findsOneWidget);
  });

  testWidgets('搜索期间退出登录，迟到的命中结果不能触发歌单写入', (tester) async {
    await openImport(tester, ['慢歌']);
    pendingSearch = Completer<http.Response>();
    await tester.tap(find.text('开始导入'));
    await tester.pump();
    expect(searches, ['慢歌']);
    await auth.logout();
    pendingSearch!.complete(
      _ok([
        {'OriSongName': '慢歌', 'FileHash': 'late'},
      ]),
    );
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(find.textContaining('登录状态已变化'), findsOneWidget);
  });

  testWidgets('搜索在途时停止导入，页面立即结束，迟到结果不能触发写入', (tester) async {
    await openImport(tester, ['慢歌']);
    pendingSearch = Completer<http.Response>();
    await tester.tap(find.text('开始导入'));
    await tester.pump();
    expect(searches, ['慢歌']);
    await tester.ensureVisible(find.text('停止导入'));
    await tester.tap(find.text('停止导入'));
    await tester.pumpAndSettle();
    expect(find.text('已停止：0/1 首'), findsOneWidget);
    pendingSearch!.complete(
      _ok([
        {'OriSongName': '慢歌', 'FileHash': 'late'},
      ]),
    );
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(find.text('已停止：0/1 首'), findsOneWidget);
  });

  testWidgets('写入在途时停止导入，等待当前批次确认后结束，不再写入后续批次', (tester) async {
    final titles = List<String>.generate(21, (i) => '曲目${i + 1}');
    await openImport(tester, titles, uniqueHashes: true);
    pendingWrite = Completer<http.Response>();
    await tester.tap(find.text('开始导入'));
    await waitForWrite(tester, pending: true);
    expect(writes, hasLength(1));
    expect((jsonDecode(writes.single.body)['songs'] as List).length, 20);
    await tester.ensureVisible(find.text('停止导入'));
    await tester.tap(find.text('停止导入'));
    await tester.pump();
    expect(find.text('当前请求结束后停止…'), findsOneWidget);
    expect(find.textContaining('已停止'), findsNothing);

    pendingWrite!.complete(_ok({}));
    await waitForWrite(tester);
    expect(find.text('已停止：20/21 首'), findsOneWidget);
    expect(find.text('新增 20 · 已存在 0 · 未匹配 0 · 失败 0'), findsOneWidget);
    expect(writes, hasLength(1));
  });
}
