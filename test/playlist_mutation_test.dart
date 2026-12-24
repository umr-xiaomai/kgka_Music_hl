import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const song = Song(id: '7', hash: 'abc', title: '曲目', artist: '歌手');
  final mutations = <String, Future<void> Function(MusicApi)>{
    '/playlist/create': (api) => api.createPlaylist('测试'),
    '/playlist/add': (api) =>
        api.collectPlaylist(name: '测试', globalCollectionId: 'G'),
    '/playlist/del': (api) => api.deletePlaylist('1'),
    '/playlist/tracks/add': (api) => api.addToPlaylist('1', song),
    '/playlist/tracks/del': (api) => api.removeFromPlaylist('1', song),
  };

  test('创建歌单只接受一致的 ID，旧响应可只确认成功', () async {
    Object response = {'status': 1};
    final client = ApiClient(
      client: MockClient((_) async => http.Response(jsonEncode(response), 200)),
    );
    addTearDown(client.close);
    final api = MusicApi(client);
    expect(await api.createPlaylist('测试'), isNull);
    response = {
      'status': 1,
      'listid': 82,
      'data': {'listId': '82'},
    };
    expect(await api.createPlaylist('测试'), '82');
    response = {
      'status': 1,
      'listid': 82,
      'data': {'listId': '10'},
    };
    await expectLater(
      api.createPlaylist('测试'),
      throwsA(isA<PlaylistWriteUnconfirmed>()),
    );
  });

  for (final drop in [false, true]) {
    test('创建已落库后${drop ? "连接中断" : "返回 503"}，不重发 POST', () async {
      final prior = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prior);
      SharedPreferences.setMockInitialValues({});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final previous = AppConfig.customBaseUrl;
      addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
      await AppConfig.saveCustomBaseUrl('http://127.0.0.1:${server.port}');
      final created = <String>[];
      server.listen((req) async {
        await req.drain<void>();
        if (req.method == 'POST' && req.uri.path == '/playlist/create') {
          created.add(req.uri.queryParameters['name']!);
        }
        if (drop) {
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.destroy();
        } else {
          req.response.statusCode = 503;
          await req.response.close();
        }
      });
      final client = ApiClient();
      addTearDown(client.close);
      await expectLater(
        MusicApi(client).createPlaylist('测试'),
        throwsA(
          isA<ApiException>().having(
            (e) => e.message,
            'message',
            contains('刷新歌单'),
          ),
        ),
      );
      expect(created, ['测试']);
    });
  }

  for (final entry in mutations.entries) {
    test('${entry.key} 校验外层与 data 内层，任何一层拒绝都不能成功', () async {
      Object? response;
      final client = ApiClient(
        client: MockClient((request) async {
          expect(request.url.path, entry.key);
          expect(request.method, 'POST');
          return http.Response(jsonEncode(response), 200);
        }),
      );
      addTearDown(client.close);
      final api = MusicApi(client);
      for (response in [
        {'success': false, 'error_code': 123},
        {
          'status': 0,
          'data': {'status': 1},
        },
        {
          'status': 1,
          'data': {'error_code': '123'},
        },
        {
          'data': {'success': false},
        },
        {'status': 1, 'data': false},
        false,
        '<html>bad gateway</html>',
      ]) {
        await expectLater(
          entry.value(api),
          throwsA(isA<ApiException>()),
          reason: '$response',
        );
      }
      for (response in [
        {'status': 1},
        {
          'data': {'status': '1', 'error_code': '0'},
        },
        {
          'code': 200,
          'data': {'listid': 1},
        },
      ]) {
        await entry.value(api);
      }
    });
  }
  test('读取歌单仍可在 503 后恢复', () async {
    var count = 0;
    final client = ApiClient(
      client: MockClient(
        (_) async => ++count == 1
            ? http.Response('', 503)
            : http.Response('{"info":[]}', 200),
      ),
    );
    addTearDown(client.close);
    expect(await MusicApi(client).userPlaylists(), isEmpty);
    expect(count, 2);
  });
}
