import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';

http.Response jsonResponse(Object body) {
  return http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

MusicApi apiWyy(Future<http.Response> Function(Uri) handler) {
  return MusicApi(
    ApiClient(client: MockClient((request) => handler(request.url))),
  );
}

void main() {
  group('NetEaseSong fee 与 VIP 标识', () {
    test('fee=1/4 标记 needsVip，fee=0/8 不标', () {
      NetEaseSong vipSong(Object? fee) => NetEaseSong.fromJson({
            'id': 1,
            'name': 'T',
            'ar': [{}],
            'al': {},
            'dt': 1000,
            'fee': fee,
          });
      expect(vipSong(1).needsVip, isTrue);
      expect(vipSong(4).needsVip, isTrue);
      expect(vipSong(0).needsVip, isFalse, reason: '免费曲不标');
      expect(vipSong(8).needsVip, isFalse, reason: '无版权曲解析不到地址，不发 VIP 标');
      expect(vipSong(null).needsVip, isFalse, reason: '未知费用不误标');
    });

    test('fee 也可来自 privilege.fee（部分代理形态）', () {
      final song = NetEaseSong.fromJson({
        'id': 2,
        'name': 'T2',
        'ar': [],
        'al': {},
        'dt': 1000,
        'privilege': {'fee': 1},
      });
      expect(song.fee, 1);
      expect(song.toSong().needsVip, isTrue);
    });

    test('toSong 携带 needsVip 到 Song', () {
      final song = NetEaseSong.fromJson({
        'id': 3,
        'name': 'T3',
        'ar': [],
        'al': {},
        'dt': 1000,
        'fee': 1,
      }).toSong();
      expect(song.needsVip, isTrue);
    });

    test('needsVip 在复制和缓存往返后保持', () {
      final song = NetEaseSong.fromJson({
        'id': 4,
        'name': 'T4',
        'ar': [],
        'al': {},
        'dt': 1000,
        'fee': 4,
      }).toSong();

      expect(song.copyWith().needsVip, isTrue);
      expect(Song.fromCache(song.toCache()).needsVip, isTrue);
    });
  });

  group('MusicApi.neteaseSongUrl（issue #150 第一层修复）', () {
    test('免费全曲返回直链', () async {
      final api = apiWyy((uri) async {
        expect(uri.host, 'wyy.music.api.hoilai.cn');
        expect(uri.path, '/song/url');
        expect(uri.queryParameters['id'], '1436709403');
        expect(uri.queryParameters['br'], '320000');
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'id': 1436709403,
              'url': 'http://m802.music.126.net/demo/full.mp3',
              'br': 320000,
              'size': 8872365,
              'code': 200,
              'type': 'mp3',
            },
          ],
        });
      });

      final url = await api.neteaseSongUrl(
        const Song(
          id: '1436709403',
          title: '免费曲',
          artist: '歌手',
          hash: 'ne_1436709403',
          source: SongSource.netease,
        ),
        quality: AudioQuality.high,
      );

      expect(url, isNotNull);
      expect(
        url!.url,
        'https://m802.music.126.net/demo/full.mp3',
        reason: '可信 CDN 的 http 地址应升级为 https',
      );
      expect(url.hash, 'ne_1436709403');
    });

    test('VIP 曲返回试听片段（freeTrialInfo.end 小）时判定不可用', () async {
      final api = apiWyy((uri) async {
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'id': 1824020871,
              'url': 'http://m802.music.126.net/demo/trial.mp3',
              'br': 128012,
              'size': 500000,
              'freeTrialInfo': {
                'fragmentType': -1,
                'start': 0,
                'end': 30,
              },
            },
          ],
        });
      });

      final url = await api.neteaseSongUrl(
        const Song(
          id: '1824020871',
          title: 'VIP 曲',
          artist: '歌手',
          hash: 'ne_1824020871',
          source: SongSource.netease,
        ),
      );

      expect(url, isNull, reason: '试听片段不得作为完整歌曲播放/下载');
    });

    test('url 为空（无版权/区域限制）返回 null 而不是抛异常', () async {
      final api = apiWyy((uri) async {
        return jsonResponse({
          'code': 200,
          'data': [
            {'id': 516077896, 'url': null, 'br': 0},
          ],
        });
      });

      final url = await api.neteaseSongUrl(
        const Song(
          id: '516077896',
          title: '无版权曲',
          artist: '歌手',
          hash: 'ne_516077896',
          source: SongSource.netease,
        ),
      );

      expect(url, isNull);
    });

    test('网络异常时返回 null（不向调用方抛错）', () async {
      final api = apiWyy((uri) async {
        throw Exception('network down');
      });

      final url = await api.neteaseSongUrl(
        const Song(
          id: '347230',
          title: '任意',
          artist: '歌手',
          hash: 'ne_347230',
          source: SongSource.netease,
        ),
      );

      expect(url, isNull);
    });

    test('id 只有 ne_ 前缀 hash 时也能解析（老数据的兜底）', () async {
      final api = apiWyy((uri) async {
        expect(uri.queryParameters['id'], '347230');
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'id': 347230,
              'url': 'http://m802.music.126.net/demo/ok.mp3',
              'size': 720813,
            },
          ],
        });
      });

      final url = await api.neteaseSongUrl(
        const Song(
          id: '',
          title: 'T',
          artist: 'A',
          hash: 'ne_347230',
          source: SongSource.netease,
        ),
      );

      expect(url, isNotNull);
      expect(url!.url, contains('ok.mp3'));
    });

    test('码率映射：标准 128k / 高品 320k / 无损 999k', () async {
      final requested = <int>[];
      final api = apiWyy((uri) async {
        requested.add(int.parse(uri.queryParameters['br']!));
        return jsonResponse({
          'data': [
            {
              'id': 1,
              'url': 'http://m800.music.126.net/a.mp3',
              'size': 720813,
            },
          ],
        });
      });

      const song = Song(
        id: '1',
        title: 'T',
        artist: 'A',
        hash: 'ne_1',
        source: SongSource.netease,
      );
      await api.neteaseSongUrl(song, quality: AudioQuality.standard);
      await api.neteaseSongUrl(song, quality: AudioQuality.high);
      await api.neteaseSongUrl(song, quality: AudioQuality.lossless);

      expect(requested, [128000, 320000, 999000]);
    });

    const song = Song(
      id: '347230',
      title: 'T',
      artist: 'A',
      hash: 'ne_347230',
      source: SongSource.netease,
    );

    test('不可信域名 / 非 http(s) 地址一律拒绝', () async {
      final api = apiWyy((uri) async {
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'id': 347230,
              'url': 'http://evil.example/steal.mp3',
              'size': 720813,
            },
          ],
        });
      });

      final result = await api.neteaseSongUrlDetailed(song);
      expect(result.playUrl, isNull);
      expect(result.failure, NeteaseUrlFailure.invalidResponse);
      expect(result.userMessage, contains('返回异常'));
    });

    test('响应歌曲 ID 与请求不一致时拒绝（代理错位）', () async {
      final api = apiWyy((uri) async {
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'id': 999999,
              'url': 'http://m802.music.126.net/other.mp3',
            },
          ],
        });
      });

      final result = await api.neteaseSongUrlDetailed(song);
      expect(result.failure, NeteaseUrlFailure.invalidResponse);
    });

    test('缺失歌曲 ID 的成功条目按响应异常拒绝', () async {
      final api = apiWyy((uri) async {
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'url': 'http://m802.music.126.net/no-id.mp3',
              'size': 720813,
            },
          ],
        });
      });

      final result = await api.neteaseSongUrlDetailed(song);
      expect(result.playUrl, isNull);
      expect(result.failure, NeteaseUrlFailure.invalidResponse);
    });

    test('非法（非数字）歌曲 ID 同样拒绝', () async {
      final api = apiWyy((uri) async {
        return jsonResponse({
          'code': 200,
          'data': [
            {
              'id': 'abc',
              'url': 'http://m802.music.126.net/bad-id.mp3',
            },
          ],
        });
      });

      final result = await api.neteaseSongUrlDetailed(song);
      expect(result.playUrl, isNull);
      expect(result.failure, NeteaseUrlFailure.invalidResponse);
    });

    test('data 结构异常与服务明确无可用分开归类', () async {
      final malformed = apiWyy((uri) async {
        return jsonResponse({'code': 200, 'data': 'oops'});
      });
      expect(
        (await malformed.neteaseSongUrlDetailed(song)).failure,
        NeteaseUrlFailure.invalidResponse,
      );

      final empty = apiWyy((uri) async {
        return jsonResponse({'code': 200, 'data': []});
      });
      expect(
        (await empty.neteaseSongUrlDetailed(song)).failure,
        NeteaseUrlFailure.unavailable,
      );
    });

    test('只带 fragmentType 或 start>0 的片段同样判为试听', () async {
      Future<NeteaseSongUrlResult> resolve(Map<String, dynamic> trial) {
        final api = apiWyy((uri) async {
          return jsonResponse({
            'code': 200,
            'data': [
              {
                'id': 347230,
                'url': 'http://m802.music.126.net/trial.mp3',
                'freeTrialInfo': trial,
              },
            ],
          });
        });
        return api.neteaseSongUrlDetailed(song);
      }

      final byFragmentType = await resolve({'fragmentType': -1});
      expect(byFragmentType.failure, NeteaseUrlFailure.vipOrTrial);

      final byStart = await resolve({'start': 30, 'end': 0});
      expect(byStart.failure, NeteaseUrlFailure.vipOrTrial);

      final full = await resolve({'start': 0, 'end': 0});
      expect(full.failure, NeteaseUrlFailure.none);
    });

    test('接口失败码分类：-404 无版权 / 502 网络异常', () async {
      var code = -404;
      final api = apiWyy((uri) async {
        return jsonResponse({'code': code, 'data': []});
      });

      final missing = await api.neteaseSongUrlDetailed(song);
      expect(missing.failure, NeteaseUrlFailure.unavailable);

      code = 502;
      final network = await api.neteaseSongUrlDetailed(song);
      expect(network.failure, NeteaseUrlFailure.network);
    });

    test('网络异常与响应结构异常分开归类', () async {
      final failing = apiWyy((uri) async {
        throw Exception('network down');
      });
      expect(
        (await failing.neteaseSongUrlDetailed(song)).failure,
        NeteaseUrlFailure.network,
      );

      final empty = apiWyy((uri) async => jsonResponse({'code': 200}));
      expect(
        (await empty.neteaseSongUrlDetailed(song)).failure,
        NeteaseUrlFailure.unavailable,
      );
    });
  });
}
