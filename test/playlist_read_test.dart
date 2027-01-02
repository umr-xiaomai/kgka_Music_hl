import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/widgets/import_playlist_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/import_directory.dart';
import 'support/playlist_pages.dart';

const _account = LoginSession(userId: '7', token: 'test-only');
const _playlist = {
  'name': '目标歌单',
  'list_create_gid': 'global',
  'listid': '10',
  'type': 0,
  'count': 1,
};
const _song = Song(id: '55', title: '原曲', artist: '歌手', hash: 'old');
const _track = {'fileid': '55', 'hash': 'old', 'name': '原曲'};
const _empty = {'count': 0, 'songs': []};
const _rejected = {'status': 0, 'error_code': 42};
const _summaryKey = 'cache_user_playlists_7';
const _emptyKey = 'ka_music_playlist_empty_count_7';
const _likedKey = 'ka_music_liked_hashes';
const _detailKey = 'cache_playlist_7_global';

Map<String, Object> _ok(Object data) => {'status': 1, 'data': data};

class _PlaylistReadStore extends FileCacheStore {
  _PlaylistReadStore({required super.directory});

  Completer<void>? pauseNextSummaryWrite;
  final summaryWriteStarted = Completer<void>();
  var activeSummaryWrites = 0;
  var maxActiveSummaryWrites = 0;

  @override
  Future<bool> writeString(
    String key,
    String value, {
    bool flush = false,
  }) async {
    if (key == _summaryKey) {
      activeSummaryWrites++;
      if (activeSummaryWrites > maxActiveSummaryWrites) {
        maxActiveSummaryWrites = activeSummaryWrites;
      }
      if (!summaryWriteStarted.isCompleted) summaryWriteStarted.complete();
      final pause = pauseNextSummaryWrite;
      pauseNextSummaryWrite = null;
      if (pause != null) await pause.future;
      try {
        return await super.writeString(key, value, flush: flush);
      } finally {
        activeSummaryWrites--;
      }
    }
    return super.writeString(key, value, flush: flush);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late _PlaylistReadStore store;
  late ApiClient client;
  late MusicApi api;
  late AuthController auth;
  late Object summaries;
  late Object tracks;
  Object Function(Uri)? pageResponse;
  var matchHash = 'new';
  late List<String> requests;
  late List<String> addedTo;
  VoidCallback? afterAdd;

  setUp(() async {
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prior);
    SharedPreferences.setMockInitialValues({
      'settings.auto_claim_vip_enabled': false,
    });
    prefs = await SharedPreferences.getInstance();
    final dir = await Directory.systemTemp.createTemp('ka-playlist-');
    useImportDirectory(dir);
    addTearDown(() => dir.delete(recursive: true));
    store = _PlaylistReadStore(directory: dir);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('http://127.0.0.1:${server.port}');
    requests = [];
    addedTo = [];
    afterAdd = null;
    pageResponse = null;
    matchHash = 'new';
    summaries = _ok({
      'info': [_playlist],
    });
    tracks = _ok({
      'count': 1,
      'songs': [_track],
    });
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final route = '${request.method} ${request.uri.path}';
      requests.add(route);
      final Object response;
      switch (route) {
        case 'GET /user/playlist':
          response = summaries;
        case 'GET /playlist/track/all':
          expect(request.uri.queryParameters['id'], 'global');
          response = pageResponse?.call(request.uri) ?? tracks;
        case 'GET /register/dev':
          response = true;
        case 'GET /user/detail':
        case 'GET /user/vip/detail':
          response = _ok({});
        case 'POST /playlist/external/parse':
          response = _ok({
            'playlistName': '外站歌单',
            'sourcePlatform': '网易云音乐',
            'songNames': ['新曲'],
          });
        case 'GET /search':
          response = _ok([
            {'OriSongName': '新曲', 'FileHash': matchHash},
          ]);
        case 'POST /playlist/create':
          response = {'status': 1, 'listid': 11};
        case 'POST /playlist/tracks/add':
          addedTo.add(jsonDecode(body)['listId'] as String);
          afterAdd?.call();
          response = {'status': 1};
        default:
          fail('意外请求 $route');
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    client = ApiClient();
    addTearDown(client.close);
    api = MusicApi(client)..setSession(_account);
    auth = AuthController(api, CacheService(store: store))
      ..session = _account
      ..isRestoring = false;
    addTearDown(auth.dispose);
  });

  Future<void> seedDetail() async {
    final songs = [_song.toCache()];
    await auth.playlistCache.write(_detailKey, {
      'complete': true,
      'info': auth.playlists.single.toCache(),
      'songs': songs,
    });
    await auth.playlistCache.write('${_detailKey}_full', {'songs': songs});
  }

  group('摘要与曲目读取契约', () {
    const rows = {
      'info': [_playlist],
      'songs': [_track],
    };
    const empty = {'info': [], 'songs': []};
    final rejected = <String, Object>{
      '外层拒绝且内层为空': {..._rejected, 'data': empty},
      '外层拒绝且内层标成功并有数据': {
        'status': '0',
        'data': {'status': 1, ...rows},
      },
      '外层成功但内层拒绝': _ok({..._rejected, ...rows}),
      '外层错误码与成功状态冲突': {'status': 1, 'error_code': '42', 'data': rows},
      '内层仅有错误码': _ok({'error_code': 42, ...empty}),
      '外层 success 为 false': {'success': false, 'data': rows},
      '内层 code 拒绝': _ok({'code': 403, ...empty}),
      '内层 errorCode 拒绝': _ok({'errorCode': 42, ...empty}),
      '外层错误码别名冲突': {'error_code': 0, 'errcode': 42, 'data': rows},
      '内层直接返回 false': _ok(false),
      '状态无法解析': _ok({'status': 'unknown', ...empty}),
      '成功标记类型错误': _ok({'success': 'false', ...empty}),
      '错误码无法解析': {'error_code': 'unknown', 'data': empty},
      '成功但缺少列表': _ok({'count': 0}),
      '列表类型错误': _ok({'info': {}, 'songs': '[]'}),
      '空首页与总数矛盾': _ok({'list_count': '1', 'count': 1, ...empty}),
      '空首页总数无法解析': _ok({'list_count': '?', 'count': '?', ...empty}),
      '行类型错误': _ok({
        'info': [null],
        'songs': [null],
      }),
      '错误页': '<html>error</html>',
    };
    for (final entry in rejected.entries) {
      test(entry.key, () async {
        summaries = tracks = entry.value;
        final failure = throwsA(isA<ApiException>());
        await expectLater(api.userPlaylistsAll(), failure);
        await expectLater(api.playlistSongPage('global'), failure);
        await expectLater(api.playlistSongs('global', fetchAll: true), failure);
        await expectLater(api.playlistSongsForExport('global'), failure);
        expect(requests, [
          'GET /user/playlist',
          ...List.filled(3, 'GET /playlist/track/all'),
        ]);
      });
    }

    test('非空摘要全部缺少歌单标识时不能作为空列表', () async {
      summaries = _ok({
        'info': [
          {'name': '缺少标识'},
        ],
      });
      await expectLater(api.userPlaylists(), throwsA(isA<ApiException>()));
    });

    test('总数非零时仍允许读到末尾的空页', () async {
      summaries = _ok({'list_count': 1, 'info': []});
      tracks = _ok({'count': '1', 'songs': []});
      expect(await api.userPlaylists(page: 2), isEmpty);
      final page = await api.playlistSongPage('global', page: 2);
      expect(page.rawItemCount, 0);
      expect(page.songs, isEmpty);
    });

    for (final data in [empty, rows]) {
      final hasRows = data['info']!.isNotEmpty;
      test('成功${hasRows ? "非空" : "空"}列表兼容直接对象、data、可空状态和整数字符串', () async {
        for (final value in [
          data,
          _ok(data),
          _ok({
            'list_count': hasRows ? '1' : 0,
            'count': hasRows ? 1 : '0',
            ...data,
          }),
          {'status': null, 'error_code': null, ...data},
          {
            'code': 200,
            'data': {'status': '1', 'error_code': '0', ...data},
          },
        ]) {
          summaries = tracks = value;
          final lists = await api.userPlaylistsAll();
          final page = await api.playlistSongPage('global');
          final songs = await api.playlistSongs('global', fetchAll: true);
          expect(lists.map((e) => e.id), hasRows ? ['global'] : isEmpty);
          expect(page.rawItemCount, hasRows ? 1 : 0);
          expect(songs.map((e) => e.hash), hasRows ? ['old'] : isEmpty);
        }
      });
    }
  });

  test('连续两次拒绝且缺少 info，每次均保留摘要、缓存和空计数', () async {
    await auth.refreshLibrary();
    final original = auth.playlists.single.toCache();
    final file = await store.readString(_summaryKey);
    expect(file, isNotNull);
    expect(prefs.getInt(_emptyKey), 0);

    summaries = _rejected;
    requests.clear();
    final counts = <int?>[];
    final errors = <String?>[];
    for (var i = 0; i < 2; i++) {
      await auth.refreshLibrary();
      counts.add(prefs.getInt(_emptyKey));
      errors.add(auth.errorMessage);
      expect(auth.playlists.map((p) => p.toCache()), [original]);
      expect(await store.readString(_summaryKey), file);
    }
    expect(requests, ['GET /user/playlist', 'GET /user/playlist']);
    expect(counts, [0, 0]);
    expect(errors, everyElement(isNotNull));
  });

  test('确认成功的空摘要仍然首次回退、第二次清空缓存', () async {
    await auth.refreshLibrary();
    summaries = _ok({'info': []});
    await auth.refreshLibrary();
    expect(auth.errorMessage, isNull);
    expect(prefs.getInt(_emptyKey), 1);
    expect(auth.playlists.single.id, 'global');
    expect(await store.containsKey(_summaryKey), isTrue);
    await auth.refreshLibrary();
    expect(auth.errorMessage, isNull);
    expect(prefs.getInt(_emptyKey), 2);
    expect(auth.playlists, isEmpty);
    expect(await store.containsKey(_summaryKey), isFalse);
  });

  test('喜欢同步确认成功且曲目确实为空时仍更新喜欢并失效详情', () async {
    summaries = _ok({
      'info': [
        {..._playlist, 'is_def': 2},
      ],
    });
    await auth.refreshLibrary();
    expect(auth.isLiked(_song), isTrue);
    await seedDetail();
    tracks = _ok(_empty);
    await auth.refreshLibrary();
    expect(auth.isLiked(_song), isFalse);
    expect(auth.likedCount, 0);
    expect(jsonDecode(prefs.getString(_likedKey)!), isEmpty);
    expect(await store.containsKey(_detailKey), isFalse);
    expect(await store.containsKey('${_detailKey}_full'), isFalse);
  });

  test('同键并发摘要写按调用顺序串行，后写结果不被前写回滚', () async {
    summaries = _ok({
      'info': [
        {..._playlist, 'name': 'A 摘要'},
      ],
    });
    final release = Completer<void>();
    store.pauseNextSummaryWrite = release;
    final first = auth.refreshLibrary();
    await store.summaryWriteStarted.future;

    summaries = _ok({
      'info': [
        {..._playlist, 'name': 'B 摘要'},
      ],
    });
    final second = auth.refreshLibrary();
    for (var i = 0; i < 100 && requests.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(
      requests.where((request) => request == 'GET /user/playlist'),
      hasLength(2),
    );
    expect(store.maxActiveSummaryWrites, 1);

    release.complete();
    expect(await first, isNull);
    expect(await second, isNull);
    expect(auth.playlists.single.title, 'B 摘要');
    final saved = jsonDecode((await store.readString(_summaryKey))!);
    expect(saved['payload']['playlists'].single['title'], 'B 摘要');
  });

  test('无登出直接切号时详情缓存键随 UID 变化，不读旧账号私有缓存', () async {
    await auth.refreshLibrary();
    await seedDetail();
    expect(await store.containsKey(_detailKey), isTrue);

    await auth.loginWithSession(
      const LoginSession(userId: '8', token: 'B', t1: 't1'),
    );
    expect(auth.session!.userId, '8');
    final newKey = auth.playlistDetailCacheKey('global');
    expect(newKey, 'cache_playlist_8_global');
    expect(await store.containsKey(newKey!), isFalse);

    final oldCache = await auth.playlistCache.read<Map<String, dynamic>>(
      _detailKey,
      decode: (json) => json,
    );
    expect(oldCache?.data['songs'], isNotEmpty);
  });

  Future<void> startImport(WidgetTester tester, {bool create = false}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImportPlaylistSheet(api: api, auth: auth),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, '测试歌单链接');
    await tester.tap(find.text('解析歌单'));
    await _pumpUntil(tester, () => find.text('新建歌单').evaluate().isNotEmpty);
    if (!create) {
      await tester.ensureVisible(find.text('新建歌单'));
      await tester.tap(find.text('新建歌单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('目标歌单').last);
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(find.text('开始导入'));
    await tester.tap(find.text('开始导入'));
  }

  testWidgets('目标跨页换歌，停止搜索和写入，原面板重试识别移到首位的重复曲目', (tester) async {
    await tester.runAsync(() async {
      await auth.refreshLibrary();
      await seedDetail();
    });
    Future<List<String?>> details() async => [
      await store.readString(_detailKey),
      await store.readString('${_detailKey}_full'),
    ];
    final before = await tester.runAsync(details);
    expect(before, everyElement(isNotNull));
    requests.clear();
    matchHash = 'b';
    final pages = <String>[];
    var stable = false;
    pageResponse = (uri) {
      final query = uri.queryParameters;
      pages.add("${query['page']}/${query['pagesize']}");
      return _ok(
        playlistPage(uri, version: !stable && pages.last == '1/200' ? 11 : 12),
      );
    };
    await startImport(tester);
    await _pumpUntil(
      tester,
      () =>
          find.textContaining('导入出错').evaluate().isNotEmpty ||
          find.text('完成').evaluate().isNotEmpty,
    );
    expect(addedTo, isEmpty);
    expect(requests.where((r) => r == 'GET /search'), isEmpty);
    expect(requests, [
      'POST /playlist/external/parse',
      ...List.filled(3, 'GET /playlist/track/all'),
    ]);
    expect(await tester.runAsync(details), before);
    expect(auth.playlists.single.id, 'global');
    expect(find.textContaining('目标歌单未能完整加载'), findsOneWidget);
    expect(find.textContaining('ApiException'), findsNothing);
    expect(find.text('目标歌单'), findsOneWidget);
    stable = true;
    await tester.ensureVisible(find.text('开始导入'));
    await tester.tap(find.text('开始导入'));
    await _pumpUntil(tester, () => find.text('完成').evaluate().isNotEmpty);
    client.close();
    await tester.pump();
    expect(find.textContaining('导入出错'), findsNothing);
    expect(find.textContaining('新增 0 · 已存在 1'), findsOneWidget);
    expect(pages, ['1/200', '2/200', '1/1', '1/200', '2/200', '1/1']);
    expect(requests.where((r) => r == 'GET /search'), hasLength(1));
    expect(
      requests.where((r) => r == 'POST /playlist/external/parse'),
      hasLength(1),
    );
    expect(addedTo, isEmpty);
  });

  testWidgets('导入时目标已创建但刷新被拒，提示选择已有歌单，不继续搜索或写入', (tester) async {
    summaries = _rejected;
    await startImport(tester, create: true);
    await _pumpUntil(
      tester,
      () => find.textContaining('已创建').evaluate().isNotEmpty,
    );
    client.close();
    await tester.pump();
    expect(requests, [
      'POST /playlist/external/parse',
      'POST /playlist/create',
      'GET /user/playlist',
    ]);
    expect(addedTo, isEmpty);
    expect(find.textContaining('歌单刷新失败'), findsOneWidget);
    expect(find.textContaining('选择已有歌单'), findsOneWidget);
  });

  for (final body in [
    _empty,
    {
      'count': 1,
      'songs': [_track],
    },
  ]) {
    testWidgets('目标拒绝附 ${body['count']} 首时提示读取失败，原面板直接重试一次', (tester) async {
      await tester.runAsync(() async {
        await auth.refreshLibrary();
        await seedDetail();
      });
      final before = await tester.runAsync(() => store.readString(_detailKey));
      final full = await tester.runAsync(
        () => store.readString('${_detailKey}_full'),
      );
      expect(before, isNotNull);
      expect(full, isNotNull);
      expect(auth.playlists.single.songCount, 1);
      tracks = {..._rejected, 'data': body};
      requests.clear();
      await startImport(tester);
      await _pumpUntil(
        tester,
        () => find.textContaining('导入出错').evaluate().isNotEmpty,
      );
      expect(requests, [
        'POST /playlist/external/parse',
        'GET /playlist/track/all',
      ]);
      expect(addedTo, isEmpty);
      expect(auth.playlists.single.id, 'global');
      expect(auth.playlists.single.songCount, 1);
      expect(await tester.runAsync(() => store.readString(_detailKey)), before);
      expect(
        await tester.runAsync(() => store.readString('${_detailKey}_full')),
        full,
      );
      expect(find.textContaining('ApiException'), findsNothing);
      expect(find.text('导入出错：目标歌单读取失败，请重试'), findsOneWidget);
      tracks = _ok({
        'count': 1,
        'songs': [_track],
      });
      await tester.ensureVisible(find.text('开始导入'));
      await tester.tap(find.text('开始导入'));
      await _pumpUntil(tester, () => find.text('完成').evaluate().isNotEmpty);
      client.close();
      await tester.pump();
      expect(find.textContaining('导入出错'), findsNothing);
      expect(find.text('导入完成：1/1 首'), findsOneWidget);
      expect(addedTo, ['10']);
      expect(requests.where((r) => r == 'GET /search'), hasLength(1));
      expect(
        requests.where((r) => r == 'POST /playlist/external/parse'),
        hasLength(1),
      );
    });
  }

  for (final liked in [false, true]) {
    testWidgets('导入已写入，${liked ? "喜欢" : "摘要"}被拒仍显示新增一首并提示下拉刷新', (tester) async {
      if (liked) {
        summaries = _ok({
          'info': [
            {..._playlist, 'is_def': 2},
          ],
        });
      }
      await tester.runAsync(() async {
        await auth.refreshLibrary();
        await seedDetail();
      });
      requests.clear();
      if (!liked) summaries = _rejected;
      if (liked) {
        afterAdd = () {
          tracks = {..._rejected, 'data': _empty};
        };
      }
      await startImport(tester);
      await _pumpUntil(tester, () => find.text('完成').evaluate().isNotEmpty);
      client.close();
      await tester.pump();
      expect(find.text('导入完成：1/1 首'), findsOneWidget);
      expect(find.textContaining('新增 1'), findsOneWidget);
      expect(find.textContaining('重新导入'), findsNothing);
      expect(addedTo, ['10']);
      expect(requests, [
        'POST /playlist/external/parse',
        'GET /playlist/track/all',
        'GET /search',
        'POST /playlist/tracks/add',
        'GET /user/playlist',
        if (liked) 'GET /playlist/track/all',
      ]);
      expect(auth.errorMessage, isNull);
      expect(find.textContaining(liked ? '喜欢未能同步' : '歌单刷新失败'), findsOneWidget);
      expect(find.textContaining('下拉刷新'), findsOneWidget);
    });
  }
}

// 回环 HTTP 与文件 I/O 使用真实事件循环，等到面板渲染出结果再断言请求。
Future<void> _pumpUntil(WidgetTester tester, bool Function() ready) async {
  final timer = Stopwatch()..start();
  while (!ready()) {
    if (timer.elapsed > const Duration(seconds: 5)) fail('等待导入面板响应超时');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pumpAndSettle();
}
