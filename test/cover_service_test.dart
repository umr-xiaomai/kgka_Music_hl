import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cover_service.dart';

/// 封面补取的失败分类与重试行为。
///
/// 覆盖的是「网络问题要重试、歌曲没封面不重试」这条区分——早期实现把两者
/// 混为一谈并写负缓存，导致网络抖动一次后该歌曲永久没有封面。

Song _song({
  String id = '111',
  String? coverUrl,
  SongSource source = SongSource.netease,
}) => Song(
  id: id,
  title: '测试',
  artist: '测试',
  hash: 'HASH$id',
  coverUrl: coverUrl,
  source: source,
);

http.Response _json(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  group('自带封面', () {
    test('歌曲自带封面时直接返回，不发请求', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({});
        }),
        retryBaseDelay: Duration.zero,
      );
      final url = await service.resolveForPlayback(
        _song(coverUrl: 'https://x/a.jpg'),
      );
      expect(url, 'https://x/a.jpg');
      expect(calls, 0);
    });

    test('非网易云音源缺封面时不发请求，直接返回 null', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({});
        }),
        retryBaseDelay: Duration.zero,
      );
      final url = await service.resolveForPlayback(
        _song(source: SongSource.kugou),
      );
      expect(url, isNull);
      expect(calls, 0);
    });
  });

  group('拿到封面', () {
    test('首次请求成功即返回，不重试', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({
            'songs': [
              {
                'al': {'picUrl': 'https://p1.music.126.net/cover.jpg'},
              },
            ],
          });
        }),
        retryBaseDelay: Duration.zero,
      );
      final url = await service.resolveForPlayback(_song());
      expect(url, 'https://p1.music.126.net/cover.jpg');
      expect(calls, 1);
    });

    test('成功后写入缓存，第二次不再请求', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({
            'songs': [
              {
                'al': {'picUrl': 'https://p1.music.126.net/cover.jpg'},
              },
            ],
          });
        }),
        retryBaseDelay: Duration.zero,
      );
      final song = _song();
      await service.resolveForPlayback(song);
      await service.resolveForPlayback(song);
      expect(calls, 1);
      expect(service.resolveSync(song), 'https://p1.music.126.net/cover.jpg');
    });
  });

  group('歌曲本身没有封面（确定性结论）', () {
    test('songs 为空时只请求一次，不重试', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({'songs': <Object>[]});
        }),
        retryBaseDelay: Duration.zero,
      );
      final url = await service.resolveForPlayback(_song());
      expect(url, isNull);
      expect(calls, 1, reason: '歌曲没封面重试多少次都一样');
    });

    test('picUrl 为空时只请求一次，不重试', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({
            'songs': [
              {
                'al': {'picUrl': ''},
              },
            ],
          });
        }),
        retryBaseDelay: Duration.zero,
      );
      expect(await service.resolveForPlayback(_song()), isNull);
      expect(calls, 1);
    });

    test('缺封面会写负缓存，后续调用不再请求', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({'songs': <Object>[]});
        }),
        retryBaseDelay: Duration.zero,
      );
      final song = _song();
      await service.resolveForPlayback(song);
      await service.resolveForPlayback(song);
      expect(calls, 1);
      expect(service.isKnownMissingCover(song), isTrue);
    });

    test('确认没封面后 resolveSync 返回 null 且 isKnownMissingCover 为真', () async {
      final service = CoverService(
        client: MockClient((_) async => _json({'songs': <Object>[]})),
        retryBaseDelay: Duration.zero,
      );
      final song = _song();
      // 补取之前：不认为已确认缺封面。
      expect(service.isKnownMissingCover(song), isFalse);
      await service.resolveForPlayback(song);
      expect(service.isKnownMissingCover(song), isTrue);
      expect(service.resolveSync(song), isNull);
    });
  });

  group('网络问题（暂时性）', () {
    test('非 200 时重试到上限', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({}, status: 500);
        }),
        retryBaseDelay: Duration.zero,
      );
      expect(await service.resolveForPlayback(_song()), isNull);
      expect(calls, CoverService.maxAttempts);
    });

    test('抛异常时重试到上限', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          throw http.ClientException('boom');
        }),
        retryBaseDelay: Duration.zero,
      );
      expect(await service.resolveForPlayback(_song()), isNull);
      expect(calls, CoverService.maxAttempts);
    });

    test('响应体不是预期结构时重试到上限', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json(<String>['unexpected']);
        }),
        retryBaseDelay: Duration.zero,
      );
      expect(await service.resolveForPlayback(_song()), isNull);
      expect(calls, CoverService.maxAttempts);
    });

    test('网络失败不写负缓存，下次调用会重新尝试', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          return _json({}, status: 500);
        }),
        retryBaseDelay: Duration.zero,
      );
      final song = _song();
      await service.resolveForPlayback(song);
      final first = calls;
      await service.resolveForPlayback(song);
      expect(calls, greaterThan(first), reason: '网络失败必须能再试');
      expect(service.isKnownMissingCover(song), isFalse);
    });

    test('中途恢复后拿到封面并缓存', () async {
      var calls = 0;
      final service = CoverService(
        client: MockClient((_) async {
          calls++;
          if (calls < 3) return _json({}, status: 500);
          return _json({
            'songs': [
              {
                'al': {'picUrl': 'https://p1.music.126.net/ok.jpg'},
              },
            ],
          });
        }),
        retryBaseDelay: Duration.zero,
      );
      final song = _song();
      expect(
        await service.resolveForPlayback(song),
        'https://p1.music.126.net/ok.jpg',
      );
      expect(calls, 3);
      // 已缓存：不再请求。
      final before = calls;
      await service.resolveForPlayback(song);
      expect(calls, before);
    });
  });

  test('业务拒绝和限流不会自动重试或记作缺图', () async {
    var calls = 0;
    final service = CoverService(
      client: MockClient((_) async {
        calls++;
        if (calls == 1) return _json({'code': -460});
        if (calls == 2) return _json({}, status: 429);
        return _json({
          'songs': [
            {
              'al': {'picUrl': 'https://x/ok'},
            },
          ],
        });
      }),
      retryBaseDelay: Duration.zero,
    );
    final song = _song();
    expect(await service.resolveForPlayback(song), isNull);
    expect(await service.resolveForPlayback(song), isNull);
    expect(service.isKnownMissingCover(song), isFalse);
    expect(await service.resolveForPlayback(song), 'https://x/ok');
    expect(calls, 3);
  });

  test('列表不启动退避，和播放页同时补图时复用首个请求', () async {
    var calls = 0;
    final service = CoverService(
      client: MockClient((_) async {
        calls++;
        if (calls == 1) return _json({}, status: 503);
        return _json({
          'songs': [
            {
              'al': {'picUrl': 'https://x/ok'},
            },
          ],
        });
      }),
      retryBaseDelay: Duration.zero,
    );
    final song = _song();
    final list = service.resolve(song);
    final foreground = service.resolveForPlayback(song);
    final background = service.resolveForPlayback(song);
    expect(await list, isNull);
    expect(await foreground, 'https://x/ok');
    expect(await background, 'https://x/ok');
    expect(calls, 2);
  });

  group('isKnownMissingCover', () {
    test('自带封面的歌曲不算缺封面', () async {
      final service = CoverService(
        client: MockClient((_) async => _json({})),
        retryBaseDelay: Duration.zero,
      );
      expect(
        service.isKnownMissingCover(_song(coverUrl: 'https://x/a.jpg')),
        isFalse,
      );
    });

    test('非网易云音源缺封面视为已确认', () async {
      final service = CoverService(
        client: MockClient((_) async => _json({})),
        retryBaseDelay: Duration.zero,
      );
      expect(
        service.isKnownMissingCover(_song(source: SongSource.kugou)),
        isTrue,
        reason: '非网易云音源没有补取途径，等下去没有意义',
      );
    });

    test('songId 为空视为已确认', () async {
      final service = CoverService(
        client: MockClient((_) async => _json({})),
        retryBaseDelay: Duration.zero,
      );
      expect(service.isKnownMissingCover(_song(id: '')), isTrue);
    });
  });
}
