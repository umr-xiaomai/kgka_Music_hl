import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/services/music_api.dart';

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
