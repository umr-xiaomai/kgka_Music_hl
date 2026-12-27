import 'dart:async';
import 'dart:convert';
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

import 'support/json_response.dart';

MusicApi _singleResponse(String route, Object body) {
  final requests = <String>[];
  final client = ApiClient(
    client: MockClient((request) async {
      requests.add('${request.method} ${request.url.path}');
      return jsonResponse(body);
    }),
  );
  addTearDown(client.close);
  addTearDown(() => expect(requests, [route]));
  return MusicApi(client);
}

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

  group('每日推荐', () {
    Future<DailyRecommend> daily(Object body) =>
        _singleResponse('GET /recommend/songs', body).dailyRecommend();

    const empty = {'song_list': []};
    const denied = {'status': 0, 'error_code': 42};
    for (final (name, body) in [
      ('直接返回拒绝', {...denied, ...empty}),
      ('外层拒绝', {...denied, 'data': empty}),
      (
        '内层拒绝',
        {
          'status': 1,
          'data': {...denied, ...empty},
        },
      ),
      ('同层冲突', {'error_code': 0, 'errcode': 42, ...empty}),
      ('可空错误码旁的别名拒绝', {'error_code': null, 'errcode': 42, ...empty}),
      ('状态非整数', {'status': [], ...empty}),
      ('错误码非整数', {'error_code': '?', ...empty}),
      ('错误码别名显式为空', {'errorCode': null, ...empty}),
      ('成功标记冲突', {'status': 1, 'success': false, ...empty}),
      ('缺少列表', {'status': 1}),
      ('列表非数组', {'song_list': {}}),
      (
        '行非对象',
        {
          'song_list': [null],
        },
      ),
      (
        '整页没有可用歌曲',
        {
          'song_list': [{}],
        },
      ),
      (
        '整页只有无效歌曲标识',
        {
          'song_list': [
            {'hash': []},
          ],
        },
      ),
    ]) {
      test('$name时不能作为空推荐返回', () async {
        await expectLater(daily(body), throwsA(isA<ApiException>()));
      });
    }

    test('可空状态和错误码按缺省处理，保留歌曲和有效空页', () async {
      final result = await daily({
        'status': 1,
        'error_code': null,
        'song_list': [
          {'hash': 'A'},
        ],
      });
      expect(result.songs.single.hash, 'A');
      final none = await daily({
        'code': 200,
        'data': {'status': null, 'error_code': null, ...empty},
      });
      expect(none.songs, isEmpty);
    });

    test('保留直接返回的歌曲和明确成功的空列表', () async {
      final result = await daily({
        'song_list': [
          {'hash': 'A'},
        ],
      });
      expect(result.songs.single.hash, 'A');
      final none = await daily({
        'code': 200,
        'data': {'status': '1', 'errorCode': '0', ...empty},
      });
      expect(none.songs, isEmpty);
    });
  });

  test('首页三栏区分 HTTP 200 外层拒绝和成功空列表', () async {
    for (final (path, data, read) in [
      (
        '/top/playlist',
        {'special_list': [], 'status': null, 'error_code': null},
        (MusicApi api) => api.recommendedPlaylists(),
      ),
      ('/top/song', [], (MusicApi api) => api.topSongs()),
      ('/top/album', {'chn': []}, (MusicApi api) => api.topAlbums()),
    ]) {
      final route = 'GET $path';
      expect(await read(_singleResponse(route, data)), isEmpty, reason: path);
      final ok = _singleResponse(route, {'status': '1', 'data': data});
      expect(await read(ok), isEmpty, reason: path);
      for (final failure in [
        {'status': 0},
        {'status': 1, 'error_code': 42},
      ]) {
        final api = _singleResponse(route, {...failure, 'data': data});
        await expectLater(
          read(api),
          throwsA(isA<ApiException>()),
          reason: '$path $failure',
        );
      }
    }
    final songs = [
      {'hash': 'A'},
    ];
    for (final body in [
      songs,
      {'status': 1, 'data': songs},
    ]) {
      final api = _singleResponse('GET /top/song', body);
      expect((await api.topSongs()).single.hash, 'A');
    }
  });

  test('专辑商店仍拒绝显式为空的状态和错误码', () async {
    for (final key in ['status', 'error_code']) {
      final api = _singleResponse('GET /album/shop', {
        key: null,
        'album_list': [],
      });
      await expectLater(api.albumShop(), throwsA(isA<ApiException>()));
    }
  });

  group('错误码别名', () {
    test('歌单读取仅允许契约错误码 error_code 显式为空', () async {
      const empty = {'error_code': null, 'info': []};
      const route = 'GET /user/playlist';
      expect(await _singleResponse(route, empty).userPlaylistsAll(), isEmpty);
      final summaries = _singleResponse(route, {
        'errorCode': null,
        'data': empty,
      });
      final tracks = _singleResponse('GET /playlist/track/all', {
        'data': {'error_code': null, 'errcode': null, 'songs': []},
      });
      final malformed = throwsA(
        isA<ApiException>().having((e) => e.message, '原因', contains('数据不完整')),
      );
      await Future.wait([
        expectLater(summaries.userPlaylistsAll(), malformed),
        expectLater(tracks.playlistSongPage('10'), malformed),
      ]);
    });

    const conflict = {'error_code': 0, 'errcode': '42'};
    for (final (name, body) in [
      ('内层冲突', {'status': 1, 'data': conflict}),
      ('外层冲突', {'error_code': '0', 'errorCode': 42, 'data': true}),
      ('只有 errcode 拒绝', {'status': 1, 'errcode': 42}),
      ('外层不可解析但内层明确拒绝', {'errorCode': '?', 'data': conflict}),
    ]) {
      test('删除歌单时$name，返回明确拒绝', () async {
        final api = _singleResponse('POST /playlist/del', body);
        await expectLater(
          api.deletePlaylist('10'),
          throwsA(
            isA<ApiException>()
                .having((e) => e is PlaylistWriteUnconfirmed, '未确认', isFalse)
                .having((e) => e.message, '错误码', contains('42')),
          ),
        );
      });
    }

    for (final key in ['errorCode', 'status', 'code', 'success']) {
      test('外层成功也不能掩盖内层无法解析的 $key', () async {
        final api = _singleResponse('POST /playlist/del', {
          'status': 1,
          'data': {'error_code': 0, key: []},
        });
        await expectLater(
          api.deletePlaylist('10'),
          throwsA(isA<PlaylistWriteUnconfirmed>()),
        );
      });
    }

    test('单独的 errcode 整数字符串 0 可确认写入', () async {
      final api = _singleResponse('POST /playlist/del', {'errcode': '0'});
      await api.deletePlaylist('10');
    });

    test('酷狗空列表不能掩盖内层冲突', () async {
      final api = _singleResponse('GET /search', {
        'status': 1,
        'data': {...conflict, 'lists': []},
      });
      await expectLater(api.searchSongs('小雨'), throwsA(isA<ApiException>()));
    });

    test('网易云空列表不能掩盖 result 层冲突', () async {
      final api = _singleResponse('GET /search', {
        'code': 200,
        'result': {'error_code': 0, 'errorCode': 42, 'songs': []},
      });
      await expectLater(
        api.searchNetEaseSongs('小雨'),
        throwsA(isA<ApiException>()),
      );
    });
  });

  test('歌单摘要满页在切号后返回时，不用新凭据续页', () async {
    final first = Completer<http.Response>();
    final sent = Completer<void>();
    final requests = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        final page = request.url.queryParameters['page'];
        requests.add('${request.headers['X-Kg-Session-Id']}/$page');
        if (page != '1') return jsonResponse({'info': []});
        sent.complete();
        return first.future;
      }),
    );
    addTearDown(client.close);
    final api = MusicApi(client)
      ..setSession(const LoginSession(userId: '7', token: 'A'));
    addTearDown(() => expect(requests, ['A/1']));
    final reading = api.userPlaylistsAll();
    await sent.future;
    api.setSession(const LoginSession(userId: '8', token: 'B'));
    first.complete(
      jsonResponse({
        'info': [
          for (var i = 0; i < 100; i++) {'global_collection_id': 'gid-$i'},
        ],
      }),
    );
    await expectLater(
      reading.then((rows) => rows.length),
      throwsA(isA<ApiException>().having((e) => e.message, '原因', '会话已切换')),
    );
  });

  test('歌单摘要第二页超时时优先报告已切换的 API 会话', () async {
    final sent = Completer<void>();
    final pageTwo = Completer<http.Response>();
    final requests = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        final page = request.url.queryParameters['page'];
        requests.add('${request.headers['X-Kg-Session-Id']}/$page');
        if (page == '1') {
          return jsonResponse({
            'info': [
              {'global_collection_id': 'gid-1'},
            ],
          });
        }
        sent.complete();
        return pageTwo.future;
      }),
    );
    addTearDown(client.close);
    final api = MusicApi(client)
      ..setSession(const LoginSession(userId: '7', token: 'A'));
    final reading = api.userPlaylistsAll(pageSize: 1);
    await sent.future;
    api.setSession(const LoginSession(userId: '8', token: 'B'));
    pageTwo.completeError(TimeoutException('旧请求超时'));
    await expectLater(
      reading,
      throwsA(isA<ApiException>().having((e) => e.message, '原因', '会话已切换')),
    );
    expect(requests, ['A/1', 'A/2']);
  });

  group('网易云搜歌', () {
    MusicApi searchApi(
      List<int> hits,
      List<int> details, {
      int limit = 30,
      int offset = 0,
    }) {
      final paths = <String>[];
      final transport = MockClient((request) async {
        final url = request.url;
        paths.add(url.path);
        expect(request.method, 'GET');
        expect(url.host, AppConfig.neteaseApi.host);
        if (url.path == '/search') {
          expect(url.queryParameters, {
            'keywords': '小雨',
            'type': '1',
            'limit': '$limit',
            'offset': '$offset',
          });
          return http.Response(
            jsonEncode({
              'code': 200,
              'result': {
                'songs': [
                  for (final id in hits) {'id': id},
                ],
              },
            }),
            200,
          );
        }
        expect(url.path, '/song/detail');
        expect(url.queryParameters, {'ids': hits.join(',')});
        return http.Response(
          jsonEncode({
            'code': 200,
            'songs': [
              for (final (index, id) in details.indexed)
                {'id': id, 'name': 'song-$id-$index'},
            ],
          }),
          200,
        );
      });
      final client = ApiClient(client: transport);
      addTearDown(client.close);
      addTearDown(() {
        expect(paths, ['/search', if (hits.isNotEmpty) '/song/detail']);
      });
      return MusicApi(client);
    }

    test('只请求 7 却只收到 88 时拒绝详情，允许重试', () async {
      final api = searchApi([7], [88]);
      await expectLater(
        api.searchNetEaseSongs('小雨').then((songs) => songs.map((s) => s.id)),
        throwsFormatException,
      );
    });

    test('命中 7 时保留详情和网易云歌曲身份', () async {
      final api = searchApi([7], [7]);
      final song = (await api.searchNetEaseSongs('小雨')).single;
      expect(song.id, '7');
      expect(song.albumAudioId, '7');
      expect(song.hash, 'ne_7');
      expect(song.source, SongSource.netease);
      expect(song.title, 'song-7-0');
    });

    test('按指定分页搜索，乱序详情按本页搜索顺序展示', () async {
      final api = searchApi([12, 7, 9], [9, 12, 7], limit: 3, offset: 6);
      final songs = await api.searchNetEaseSongs('小雨', limit: 3, offset: 6);
      expect(songs.map((s) => s.id), ['12', '7', '9']);
    });

    test('详情混入无关 ID 时只保留请求的歌曲', () async {
      final api = searchApi([7, 9], [88, 7, 0, 9, 99]);
      final songs = await api.searchNetEaseSongs('小雨');
      expect(songs.map((s) => s.id), ['7', '9']);
    });

    test('部分命中时跳过缺失项，保留其余歌曲的相对顺序', () async {
      final api = searchApi([9, 7, 12], [12, 88, 9]);
      final songs = await api.searchNetEaseSongs('小雨');
      expect(songs.map((s) => s.id), ['9', '12']);
    });

    test('搜索和详情重复时每个 ID 按首次命中位置展示首条详情', () async {
      final api = searchApi([9, 7, 9], [7, 9, 7, 9]);
      final songs = await api.searchNetEaseSongs('小雨');
      expect(songs.map((s) => s.title), ['song-9-1', 'song-7-0']);
    });

    test('搜索命中但详情为空时仍可重试', () async {
      final api = searchApi([7], []);
      await expectLater(api.searchNetEaseSongs('小雨'), throwsFormatException);
    });

    test('搜索结果为空时正常返回空列表且不请求详情', () async {
      final api = searchApi([], []);
      expect(await api.searchNetEaseSongs('小雨'), isEmpty);
    });
  });

  test('酷狗专辑搜索区分真实空列表和全无专辑 ID，混合列表保留有效行', () async {
    Future<List<ArtistAlbum>> search(List<Object?> rows) =>
        _singleResponse('GET /search', {
          'status': 1,
          'data': {'albums': rows},
        }).searchAlbums('小雨');

    const missing = {'albumname': 'Rain'};
    expect(await search([]), isEmpty);
    await expectLater(search([missing, null]), throwsFormatException);
    final albums = await search([
      missing,
      {'albumid': 42},
    ]);
    expect(albums.single.id, '42');
  });

  group('酷狗搜歌', () {
    Future<List<Song>> search(Object data) {
      var calls = 0;
      final transport = MockClient((request) async {
        calls++;
        expect(request.method, 'GET');
        expect(request.url.host, AppConfig.apiUri('/search').host);
        expect(request.url.path, '/search');
        expect(request.url.queryParameters, {
          'keywords': '小雨',
          'page': '1',
          'pagesize': '30',
          'type': 'song',
        });
        return http.Response(jsonEncode({'status': 1, 'data': data}), 200);
      });
      final client = ApiClient(client: transport);
      addTearDown(client.close);
      addTearDown(() => expect(calls, 1));
      return MusicApi(client).searchSongs('小雨');
    }

    test('总数为 1 但唯一行缺少 hash 时报告解析失败', () async {
      await expectLater(
        search({
          'total': 1,
          'lists': [
            {'MixSongID': 7, 'OriSongName': 'Rain'},
          ],
        }),
        throwsFormatException,
      );
    });

    test('非空列表全是非对象行时也报告解析失败', () async {
      await expectLater(search([null, 'bad']), throwsFormatException);
    });

    test('非标量 hash 无法作为唯一命中', () async {
      await expectLater(
        search({
          'lists': [
            {'FileHash': []},
          ],
        }),
        throwsFormatException,
      );
    });

    test('非标量 hash 不遮住备用字段，跳过全坏行', () async {
      final songs = await search({
        'lists': [
          {'FileHash': [], 'hash': ' A '},
          {'hash': {}, 'hash_320': 320},
          {'hash_320': false, 'hash_flac': 'C'},
          {'hash_flac': []},
        ],
      });
      expect(songs.map((s) => s.hash), ['A', '320', 'C']);
    });

    test('部分有效时按原顺序保留歌曲和各档备用 hash', () async {
      final songs = await search({
        'lists': [
          {'FileHash': 'A', 'MixSongID': 7, 'OriSongName': 'Rain'},
          {'FileHash': '  '},
          {'hash_320': 'B'},
          null,
          {'hash_flac': 'C'},
          {'hash': 'A'},
        ],
      });
      expect(songs.map((song) => song.hash), ['A', 'B', 'C', 'A']);
      expect(songs.first.id, '7');
      expect(songs.first.title, 'Rain');
      expect(songs.first.source, SongSource.kugou);
    });

    test('空列表正常返回空结果', () async {
      expect(await search({'lists': []}), isEmpty);
    });

    test('只有明确零计数也正常返回空结果', () async {
      expect(await search({'total': 0}), isEmpty);
    });

    test('数据层明确拒绝时仍报告服务错误', () async {
      await expectLater(
        search({'status': 0, 'lists': []}),
        throwsA(isA<ApiException>()),
      );
    });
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

  test('replaceSession 和 clearSession 都会清理 cookie', () {
    final client = ApiClient();
    addTearDown(client.close);

    client.replaceSession(
      token: 'token',
      t1: 't1',
      sessionId: 'session',
      cookie: 'sid=cookie',
    );
    expect(client.cookie, 'sid=cookie');

    client.clearSession();
    expect(client.token, isNull);
    expect(client.t1, isNull);
    expect(client.sessionId, isNull);
    expect(client.cookie, isNull);

    client.replaceSession(cookie: '');
    expect(client.cookie, isNull);
  });

  test('普通请求保留直接赋值的 token、t1 和 sessionId', () async {
    http.Request? captured;
    final client = ApiClient(
      client: MockClient((request) async {
        captured = request;
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    client.token = 'direct-token';
    client.t1 = 'direct-t1';
    client.sessionId = 'direct-session';

    await client.get('/version');

    expect(captured!.headers['X-Kg-Session-Id'], 'direct-session');
    expect(captured!.headers['t1'], 'direct-t1');
  });

  test('切换 baseUrl origin 后上传不发送旧会话凭据', () async {
    SharedPreferences.setMockInitialValues({});
    final previous = AppConfig.customBaseUrl;
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    await AppConfig.saveCustomBaseUrl('https://first.example.org');

    final requests = <http.Request>[];
    final client = ApiClient(
      client: MockClient((request) async {
        requests.add(request);
        return http.Response('{"status":1}', 200);
      }),
    );
    addTearDown(client.close);
    client.replaceSession(
      token: 'old-token',
      t1: 'old-t1',
      sessionId: 'old-session',
      cookie: 'old-cookie=1',
    );
    await AppConfig.saveCustomBaseUrl('https://second.example.org');

    await client.postMultipartBytes(
      '/upload',
      fieldName: 'file',
      bytes: [1, 2, 3],
      attachCookie: true,
    );

    expect(requests, hasLength(1));
    expect(requests.single.headers['X-Kg-Session-Id'], isNull);
    expect(requests.single.headers['t1'], isNull);
    expect(requests.single.headers['Cookie'], isNull);
    expect(client.token, isNull);
    expect(client.t1, isNull);
    expect(client.sessionId, isNull);
    expect(client.cookie, isNull);
  });

  test('JSON、multipart 和 envelope 请求都禁止自动跟随重定向', () async {
    final requests = <http.Request>[];
    final client = ApiClient(
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          '',
          302,
          headers: {'location': 'http://attacker.example.org/collect'},
        );
      }),
    );
    addTearDown(client.close);
    client.replaceSession(
      token: 'token',
      t1: 't1',
      sessionId: 'session',
      cookie: 'sid=cookie',
    );

    await expectLater(client.get('/redirect'), throwsA(isA<ApiException>()));
    await expectLater(
      client.postEnvelope('/redirect', retry: false),
      throwsA(isA<ApiException>()),
    );
    await expectLater(
      client.postMultipartBytes(
        '/redirect',
        fieldName: 'file',
        bytes: [1],
        attachCookie: true,
      ),
      throwsA(isA<ApiException>()),
    );

    expect(requests, hasLength(3));
    expect(requests.every((request) => !request.followRedirects), isTrue);
  });

  test('multipart 不注入 JSON Content-Type，匿名响应不覆盖 sessionId', () async {
    http.Request? captured;
    final client = ApiClient(
      client: MockClient((request) async {
        captured = request;
        return http.Response(
          '{"status":1}',
          200,
          headers: {'x-kg-session-id': 'anonymous-response'},
        );
      }),
    );
    addTearDown(client.close);
    client.replaceSession(sessionId: 'active-session');

    await client.postMultipartBytes(
      '/upload',
      fieldName: 'file',
      bytes: [1, 2],
    );

    final contentTypes = captured!.headers.entries
        .where((entry) => entry.key.toLowerCase() == 'content-type')
        .toList();
    expect(contentTypes, hasLength(1));
    expect(contentTypes.single.value, startsWith('multipart/form-data;'));
    expect(contentTypes.single.value, isNot(contains('application/json')));
    expect(client.sessionId, 'active-session');
  });

  test('multipart 取消会抛出 ApiException 且不会重试', () async {
    final sent = Completer<void>();
    final response = Completer<http.Response>();
    var calls = 0;
    final client = ApiClient(
      client: MockClient((_) async {
        calls++;
        sent.complete();
        return response.future;
      }),
    );
    addTearDown(client.close);
    final cancel = Completer<void>();
    final upload = client.postMultipartBytes(
      '/upload',
      fieldName: 'file',
      bytes: [1, 2, 3],
      cancelToken: cancel.future,
      retry: true,
    );
    await sent.future;
    cancel.complete();

    await expectLater(
      upload,
      throwsA(
        isA<ApiException>().having(
          (error) => error.message,
          'message',
          '请求已取消',
        ),
      ),
    );
    expect(calls, 1);
    response.complete(http.Response('{"status":1}', 200));
  });

  test('requireStatus200 可拒绝 multipart 的其他 2xx 状态', () async {
    final client = ApiClient(
      client: MockClient((_) async => http.Response('{"status":1}', 201)),
    );
    addTearDown(client.close);

    await expectLater(
      client.postMultipartBytes(
        '/upload',
        fieldName: 'file',
        bytes: [1],
        requireStatus200: true,
      ),
      throwsA(
        isA<ApiException>().having((error) => error.statusCode, 'status', 201),
      ),
    );
  });

  test('自定义 baseUrl 拒绝 userInfo，同时保留本机 HTTP 地址', () {
    expect(
      AppConfig.validateCustomBaseUrl('https://user:password@example.org'),
      contains('用户名或密码'),
    );
    expect(AppConfig.validateCustomBaseUrl('http://127.0.0.1:8080'), isNull);
    expect(AppConfig.validateCustomBaseUrl('http://[::1]:8080'), isNull);
  });
}
