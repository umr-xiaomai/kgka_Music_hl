import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Map<String, dynamic> _item(int index) => {
  'name': '歌单$index',
  'global_collection_id': 'gid-$index',
  'listid': 'list-$index',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('userPlaylistsAll 自动翻页拉全超过单页上限的歌单（issue #209）', () async {
    final requests = <Map<String, String>>[];
    final client = ApiClient(
      client: MockClient((request) async {
        expect(request.url.path, '/user/playlist');
        requests.add(Map<String, String>.of(request.url.queryParameters));
        final page = int.parse(request.url.queryParameters['page'] ?? '1');
        final size = int.parse(request.url.queryParameters['pagesize'] ?? '30');
        final start = (page - 1) * size;
        final count = start >= 132 ? 0 : (132 - start).clamp(0, size);
        return _json({
          'userid': '1',
          'info': [for (var i = start; i < start + count; i++) _item(i)],
        });
      }),
    );
    addTearDown(client.close);

    final playlists = await MusicApi(client).userPlaylistsAll();

    expect(requests.length, 2);
    expect(requests[0]['page'], '1');
    expect(requests[0]['pagesize'], '100');
    expect(requests[1]['page'], '2');
    expect(playlists.length, 132);
    expect(playlists.map((p) => p.id).toSet().length, 132);

    // 排序在合并之后统一做：前两个保持原位，其余整体反转。
    expect(playlists[0].id, 'gid-0');
    expect(playlists[1].id, 'gid-1');
    expect(playlists[2].id, 'gid-131');
    expect(playlists.last.id, 'gid-2');
  });

  test('同账号第二页被拒，刷新报错并保留内存和完整歌单缓存', () async {
    const user = LoginSession(userId: '1', token: 'test-1');
    const fileKey = 'cache_user_playlists_1';
    const legacyKey = 'ka_music_cached_playlists_1';
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final dir = await Directory.systemTemp.createTemp('ka-paging-');
    addTearDown(() => dir.delete(recursive: true));
    final disk = FileCacheStore(directory: dir);
    final pages = <String?>[];
    var reject = false;
    final client = ApiClient(
      client: MockClient((request) async {
        expect(request.url.path, '/user/playlist');
        expect(request.headers['X-Kg-Session-Id'], user.token);
        final page = request.url.queryParameters['page'];
        pages.add(page);
        if (page == '1') {
          return _json({
            'userid': user.userId,
            'info': List.generate(100, _item),
          });
        }
        return _json({
          'userid': user.userId,
          'status': reject ? 0 : 1,
          'info': [if (!reject) _item(100)],
        });
      }),
    );
    addTearDown(client.close);
    final api = MusicApi(client)..setSession(user);
    final auth = AuthController(api, CacheService(store: disk))
      ..session = user
      ..isRestoring = false;
    addTearDown(auth.dispose);

    expect(await auth.refreshLibrary(), isNull);
    final complete = auth.playlists.map((p) => p.toCache()).toList();
    expect(complete, hasLength(101));
    final file = await disk.readString(fileKey);
    expect(jsonDecode(file!)['payload']['playlists'], complete);
    expect(prefs.containsKey(legacyKey), isFalse);

    reject = true;
    expect(await auth.refreshLibrary(), LibraryRefreshIssue.playlists);
    expect(auth.errorMessage, '歌单读取失败，请重试');
    expect(pages, ['1', '2', '1', '2']);
    expect(auth.playlists.map((p) => p.toCache()), complete);
    expect(await disk.readString(fileKey), file);
  });

  test('userPlaylistsAll 不足一页时只请求一次', () async {
    var requests = 0;
    final client = ApiClient(
      client: MockClient((request) async {
        requests++;
        return _json({
          'userid': '1',
          'info': [for (var i = 0; i < 5; i++) _item(i)],
        });
      }),
    );
    addTearDown(client.close);

    final playlists = await MusicApi(client).userPlaylistsAll();

    expect(requests, 1);
    expect(playlists.length, 5);
  });

  test('userPlaylistsAll 对跨页重复 id 去重', () async {
    final client = ApiClient(
      client: MockClient((request) async {
        final page = int.parse(request.url.queryParameters['page'] ?? '1');
        // 第 1 页 100 条；第 2 页重复最后 10 条并追加 5 条新歌单。
        final items = <Map<String, dynamic>>[];
        if (page == 1) {
          for (var i = 0; i < 100; i++) {
            items.add(_item(i));
          }
        } else if (page == 2) {
          for (var i = 90; i < 105; i++) {
            items.add(_item(i));
          }
        }
        return _json({'userid': '1', 'info': items});
      }),
    );
    addTearDown(client.close);

    final playlists = await MusicApi(client).userPlaylistsAll();

    expect(playlists.length, 105);
    expect(playlists.map((p) => p.id).toSet().length, 105);
  });

  test('userPlaylistsAll 在服务端忽略 page 参数时不会死循环', () async {
    var requests = 0;
    final client = ApiClient(
      client: MockClient((request) async {
        requests++;
        // 无论 page 是多少都返回同一批 100 条。
        return _json({
          'userid': '1',
          'info': [for (var i = 0; i < 100; i++) _item(i)],
        });
      }),
    );
    addTearDown(client.close);

    final playlists = await MusicApi(client).userPlaylistsAll();

    expect(requests, 2);
    expect(playlists.length, 100);
  });
}
