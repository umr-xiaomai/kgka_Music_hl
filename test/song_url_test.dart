import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/services/kugou_quality.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';

class _RecordingClient extends http.BaseClient {
  Uri? lastUri;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    lastUri = request.url;
    final body = jsonEncode({
      'url': ['https://example.com/song.mp3'],
      'hash': 'HASH_ALBUM',
    });
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      200,
      request: request,
      headers: {'content-type': 'application/json'},
    );
  }
}

void main() {
  test('直链仅提供 AAC 后缀时也能识别有损音源', () {
    final url = PlayUrl.fromJson({
      'url': ['https://example.invalid/song.AAC?preview=0'],
    });
    expect(url.isLossy, isTrue);
  });

  test('搜索 SQ/HQ 经缓存恢复后按档位取链，低码率 FLAC 不误降，歌曲身份不变', () async {
    final song = Song.fromCache(
      Song.fromSearch({
        'FileHash': 'base',
        'HQ': {'Hash': 'high'},
        'SQ': {'Hash': 'sq'},
      }).copyWith(albumAudioId: '12').toCache(),
    );
    final calls = <String>[];
    final api = MusicApi(
      ApiClient(
        client: MockClient((request) async {
          final q = request.url.queryParameters;
          calls.add("${q['hash']}:${q['quality']}");
          final ext = q['hash'] == 'base' ? 'flac' : 'mp3';
          return http.Response(
            jsonEncode({
              'url': ['https://example.org/song.$ext'],
              'br': ext == 'flac' ? 650 : 128,
            }),
            200,
          );
        }),
      ),
    );
    final (url, tier) = await api.resolveKugou(song, AudioQuality.lossless);
    expect(song.hash, 'base');
    expect(song.highHash, 'high');
    expect(tier, AudioQuality.lossless);
    expect(url.actualFormat, 'flac');
    expect(url.labelFor(tier), isEmpty);
    expect(calls, ['sq:flac', 'base:flac']);
  });

  test('无损返回 MP3 时改取 HQ，关闭降档时拒绝替代，验证失败不连试', () async {
    final song = Song.fromSearch({
      'FileHash': 'base',
      'HQ': {'Hash': 'hq'},
    });
    final calls = <String>[];
    var blocked = false;
    final api = MusicApi(
      ApiClient(
        client: MockClient((request) async {
          final hash = request.url.queryParameters['hash']!;
          calls.add(hash);
          return http.Response(
            jsonEncode(
              blocked
                  ? {'errcode': 20028}
                  : {
                      'url': ['https://example.org/$hash.mp3'],
                    },
            ),
            200,
          );
        }),
      ),
    );
    final (url, tier) = await api.resolveKugou(song, AudioQuality.lossless);
    expect(tier, AudioQuality.high);
    expect(url.url, endsWith('hq.mp3'));
    await expectLater(
      api.resolveKugou(song, AudioQuality.lossless, allowFallback: false),
      throwsA(isA<ApiException>()),
    );
    blocked = true;
    await expectLater(
      api.resolveKugou(song, AudioQuality.lossless),
      throwsA(isA<ApiException>()),
    );
    expect(calls, ['base', 'hq', 'base', 'base']);
  });

  test('关闭自动降档时拒绝无后缀无格式的 128K 替代音源，保留明确 FLAC 的低码率结果', () async {
    const song = Song(
      id: '1',
      title: '测试曲',
      artist: '测试歌手',
      hash: 'base',
      losslessHash: 'sq',
    );
    late Map<String, Object?> payload;
    final api = MusicApi(
      ApiClient(
        client: MockClient(
          (_) async => http.Response(jsonEncode(payload), 200),
        ),
      ),
    );

    // 无后缀、无格式、br 为 128000：isLosslessSubstitute 为 true，禁止降档时必须拒绝
    payload = {
      'url': ['https://example.org/stream/opaque-track'],
      'br': 128000,
    };
    await expectLater(
      api.resolveKugou(song, AudioQuality.lossless, allowFallback: false),
      throwsA(isA<ApiException>()),
    );

    // 明确声明 ext: flac（即使 URL 无后缀且 br 为 128000）应保留为无损
    payload = {
      'url': ['https://example.org/stream/opaque-flac'],
      'ext': 'flac',
      'br': 128000,
    };
    final (declaredFlac, declaredTier) = await api.resolveKugou(
      song,
      AudioQuality.lossless,
      allowFallback: false,
    );
    expect(declaredTier, AudioQuality.lossless);
    expect(declaredFlac.actualFormat, 'flac');

    // URL 后缀明确为 .flac 的低码率音源同样保留为无损
    payload = {
      'url': ['https://example.org/stream/quiet.flac'],
      'br': 96,
    };
    final (extFlac, extTier) = await api.resolveKugou(
      song,
      AudioQuality.lossless,
      allowFallback: false,
    );
    expect(extTier, AudioQuality.lossless);
    expect(extFlac.actualFormat, 'flac');
  });

  group('MusicApi.songUrl', () {
    test('不把 hash 等非数字 albumAudioId 传给播放接口', () async {
      final httpClient = _RecordingClient();
      final api = MusicApi(ApiClient(client: httpClient));

      await api.songUrl(
        const Song(
          id: 'HASH_ALBUM',
          title: '专辑歌曲',
          artist: '测试歌手',
          hash: 'HASH_ALBUM',
          albumId: '163970508',
          albumAudioId: 'HASH_ALBUM',
        ),
      );

      final query = httpClient.lastUri!.queryParameters;
      expect(query['album_id'], '163970508');
      expect(query.containsKey('album_audio_id'), isFalse);
    });

    test('保留合法的数字 albumAudioId', () async {
      final httpClient = _RecordingClient();
      final api = MusicApi(ApiClient(client: httpClient));

      await api.songUrl(
        const Song(
          id: 'HASH_SEARCH',
          title: '搜索歌曲',
          artist: '测试歌手',
          hash: 'HASH_SEARCH',
          albumId: '12345',
          albumAudioId: '800050863',
        ),
      );

      final query = httpClient.lastUri!.queryParameters;
      expect(query['album_audio_id'], '800050863');
    });
  });
}
