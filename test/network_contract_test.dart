import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cover_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('读取响应体超时后中止传输，不重试、不采用晚到的会话头', () async {
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prior);
    SharedPreferences.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('http://127.0.0.1:${server.port}');
    var attempts = 0;
    final closed = Completer<void>();
    server.listen((req) async {
      attempts++;
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.write(
        'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nX-Kg-Session-Id: late\r\n\r\n{',
      );
      await socket.flush();
      await socket.drain<void>();
      await socket.close();
      if (!closed.isCompleted) closed.complete();
    });
    final client = ApiClient(requestTimeout: const Duration(milliseconds: 500))
      ..sessionId = 'initial';
    addTearDown(client.close);
    await expectLater(
      client.get('/search'),
      throwsA(
        isA<ApiException>().having((e) => e.message, 'message', contains('超时')),
      ),
    );
    await closed.future.timeout(const Duration(seconds: 3));
    expect(attempts, 1);
    expect(client.sessionId, 'initial');
  });

  test('普通请求有时限，提交歌单仍只写一次并等待确认', () async {
    final response = Completer<http.Response>();
    var calls = 0;
    final client = ApiClient(
      requestTimeout: const Duration(milliseconds: 5),
      client: MockClient((r) {
        calls++;
        return response.future;
      }),
    );
    addTearDown(client.close);
    final write = MusicApi(client).createPlaylist('test');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    response.complete(http.Response('{"status":1}', 200));
    await write;
    expect(calls, 1);
  });

  test('网易云封面升级 HTTPS，附单一 UA 与 Referer，其他域名不附带', () async {
    final requests = <http.Request>[];
    final client = MockClient((r) async {
      requests.add(r);
      return http.Response.bytes([1, 2], 200);
    });
    addTearDown(client.close);
    final covers = CoverService(client: client);
    expect(
      await covers.downloadCover('http://p1.music.126.net/a?param=600y600'),
      [1, 2],
    );
    expect(
      requests.single.url.toString(),
      'https://p1.music.126.net/a?param=600y600',
    );
    expect(requests.single.headers['user-agent'], CoverService.imageUserAgent);
    expect(requests.single.headers['referer'], 'https://music.163.com/');
    await covers.downloadCover('https://music.126.net.example.org/a');
    expect(requests.last.headers['referer'], isNull);
    expect(requests.last.headers['user-agent'], isNull);
  });

  test('自定义酷狗主站不接收网易云请求，外部接口不收发酷狗会话', () async {
    SharedPreferences.setMockInitialValues({});
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('https://custom.example.org');
    final requests = <http.Request>[];
    final transport = MockClient((r) async {
      requests.add(r);
      return http.Response(
        r.url.path == '/song/detail'
            ? '{"code":200,"songs":[]}'
            : '{"code":200,"data":[]}',
        200,
        headers: {'x-kg-session-id': 'external'},
      );
    });
    final client = ApiClient(client: transport)
      ..sessionId = 'local'
      ..t1 = 'local';
    addTearDown(client.close);
    const song = Song(
      id: '7',
      hash: '',
      title: 'test',
      artist: 'a',
      source: SongSource.netease,
    );
    await MusicApi(
      client,
    ).neteaseSongUrlDetailed(song, quality: AudioQuality.high);
    final covers = CoverService(client: transport);
    final results = await Future.wait([
      covers.resolve(song),
      covers.resolve(song),
    ]).timeout(const Duration(seconds: 2));
    expect(results, [null, null]);
    expect(await covers.resolve(song), isNull);
    expect(requests.map((r) => r.url.path), ['/song/url', '/song/detail']);
    for (final r in requests) {
      expect(r.url.host, 'wyy.music.api.hoilai.cn');
      expect(r.headers['X-Kg-Session-Id'], isNull);
      expect(r.headers['t1'], isNull);
    }
    expect(client.sessionId, 'local');
  });

  test(
    'AppConfig.validateCustomBaseUrl / saveCustomBaseUrl 拒绝非法地址并规范化尾部斜杠',
    () async {
      SharedPreferences.setMockInitialValues({});
      final previous = AppConfig.customBaseUrl;
      addTearDown(() async {
        await AppConfig.saveCustomBaseUrl(previous);
      });

      expect(AppConfig.validateCustomBaseUrl(''), isNull);
      expect(AppConfig.validateCustomBaseUrl('not-a-url'), isNotNull);
      expect(AppConfig.validateCustomBaseUrl('ftp://example.com'), isNotNull);
      expect(
        AppConfig.validateCustomBaseUrl('https://bad host.com'),
        isNotNull,
      );
      expect(
        AppConfig.validateCustomBaseUrl('https://api.example.com/v1/'),
        isNull,
      );

      await expectLater(
        () => AppConfig.saveCustomBaseUrl('invalid'),
        throwsA(isA<FormatException>()),
      );
      await AppConfig.saveCustomBaseUrl('https://api.example.com/v1/');
      expect(AppConfig.customBaseUrl, 'https://api.example.com/v1');
    },
  );
}
