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

void main() {
  group('ArtistAlbum.fromJson 封面', () {
    test('cover 只有文件名时改用 sizable_cover', () {
      final album = ArtistAlbum.fromJson({
        'album_id': 179652761,
        'album_name': '太阳之子',
        'cover': '20260319101420611881.jpg',
        'sizable_cover':
            'http://imge.kugou.com/stdmusic/{size}/20260319/20260319101420611881.jpg',
      });

      expect(
        album.coverUrl,
        'http://imge.kugou.com/stdmusic/480/20260319/20260319101420611881.jpg',
      );
    });

    test('搜索结果只有完整 img 时直接使用', () {
      final album = ArtistAlbum.fromJson({
        'albumid': 960399,
        'albumname': '魔杰座',
        'img': 'http://imge.kugou.com/stdmusic/240/20241118/20241118160622508429.jpg',
      });

      expect(
        album.coverUrl,
        'http://imge.kugou.com/stdmusic/240/20241118/20241118160622508429.jpg',
      );
    });

    test('所有候选都只是文件名时不给地址，避免渲染必然失败的图片', () {
      final album = ArtistAlbum.fromJson({
        'albumid': 1,
        'albumname': '无封面',
        'cover': 'abc.jpg',
      });

      expect(album.coverUrl, isNull);
    });
  });

  group('AlbumDetail 解析', () {
    test('cover 为文件名时使用 sizable_cover 并保留介绍', () {
      final detail = AlbumDetail.fromJson({
        'album_id': 179652761,
        'album_name': '太阳之子',
        'author_name': '周杰伦',
        'publish_date': '2026-03-25',
        'cover': '20260319101420611881.jpg',
        'sizable_cover':
            'http://imge.kugou.com/stdmusic/{size}/20260319/20260319101420611881.jpg',
        'intro': '专辑介绍正文',
      });

      expect(detail.name, '太阳之子');
      expect(detail.publishDate, '2026-03-25');
      expect(detail.intro, '专辑介绍正文');
      expect(
        detail.coverUrl,
        'http://imge.kugou.com/stdmusic/480/20260319/20260319101420611881.jpg',
      );
    });
  });

  group('ArtistDetail 介绍', () {
    test('拼接短简介与 long_intro 分段，跳过重复的「简介」分段', () {
      final detail = ArtistDetail.fromJson({
        'author_name': '周杰伦',
        'intro': '短简介',
        'long_intro': [
          {'title': '简介', 'content': '长简介'},
          {'title': '演艺经历', 'content': '经历正文'},
          {'title': '荣誉记录', 'content': ''},
        ],
      }, id: '3520');

      expect(detail.introText, '短简介\n\n演艺经历\n经历正文');
    });

    test('没有短简介时使用全部 long_intro 分段', () {
      final detail = ArtistDetail.fromJson({
        'author_name': '某歌手',
        'long_intro': [
          {'title': '简介', 'content': '长简介'},
        ],
      }, id: '1');

      expect(detail.introText, '简介\n长简介');
    });

    test('完全没有介绍时返回 null', () {
      final detail = ArtistDetail.fromJson({'author_name': '某歌手'}, id: '1');

      expect(detail.introText, isNull);
    });
  });

  group('MusicApi.artistAlbums 分页（issue #188）', () {
    test('按 page/pagesize 请求并解析列表', () async {
      final api = MusicApi(
        ApiClient(
          client: MockClient((request) async {
            expect(request.url.path, endsWith('/artist/albums'));
            expect(request.url.queryParameters['id'], '3520');
            expect(request.url.queryParameters['page'], '3');
            expect(request.url.queryParameters['pagesize'], '30');
            return jsonResponse({
              'data': [
                {
                  'album_id': 1,
                  'album_name': '专辑A',
                  'publish_date': '2020-01-01',
                },
                {'album_name': '缺少 id 的脏数据'},
                {
                  'album_id': 2,
                  'album_name': '专辑B',
                  'sizable_cover':
                      'https://imge.kugou.com/stdmusic/{size}/b.jpg',
                },
              ],
            });
          }),
        ),
      );

      final albums = await api.artistAlbums('3520', page: 3, pageSize: 30);

      expect(albums.length, 2, reason: '缺少 id 的条目应被过滤');
      expect(albums.first.name, '专辑A');
      expect(albums.last.coverUrl, contains('/480/'));
    });

    /// 构造只返回固定 JSON 的接口（`/artist/albums`）。
    MusicApi apiReturning(Object body) {
      return MusicApi(
        ApiClient(
          client: MockClient((request) async {
            expect(request.url.path, endsWith('/artist/albums'));
            return jsonResponse(body);
          }),
        ),
      );
    }

    test('用 extra.page_total 判定分页：脏数据不会提前结束', () async {
      final api = apiReturning({
        'data': [
          {'album_id': 1, 'album_name': '专辑A'},
          {'album_name': '缺少 id 的脏数据'},
        ],
        'total': 90,
        'extra': {'page_total': 3, 'page': 1, 'pagesize': 30},
      });

      final page = await api.artistAlbumsPage('3520', page: 1, pageSize: 30);

      expect(page.albums, hasLength(1));
      expect(page.hasMore, isTrue, reason: '过滤后只有 1 条，但接口还有 2 页');
      expect(page.total, 90);
    });

    test('保留嵌套 data 的列表和分页元数据', () async {
      final api = apiReturning({
        'status': 1,
        'data': {
          'albums': [
            {'album_id': 1, 'album_name': '专辑A'},
          ],
          'total': 80,
          'extra': {'page_total': 3},
        },
      });

      final page = await api.artistAlbumsPage('3520', page: 1, pageSize: 30);

      expect(page.albums.single.name, '专辑A');
      expect(page.hasMore, isTrue);
      expect(page.total, 80);
    });

    test('没有 page_total 时用 total 推算分页', () async {
      final api = apiReturning({
        'data': [
          {'album_id': 1, 'album_name': '专辑A'},
        ],
        'total': 45,
      });

      final first = await api.artistAlbumsPage('3520', page: 1, pageSize: 30);
      final second = await api.artistAlbumsPage('3520', page: 2, pageSize: 30);

      expect(first.hasMore, isTrue);
      expect(second.hasMore, isFalse, reason: '第 2 页已覆盖 45 张中的最后部分');
      expect(first.total, 45);
    });

    test('完全没有分页元数据时按过滤前条目数判断满页', () async {
      final items = List<Object>.generate(
        30,
        (i) => i < 2
            ? {'album_name': '脏数据$i'}
            : {'album_id': i, 'album_name': '专辑$i'},
      );
      final api = apiReturning({'data': items});

      final page = await api.artistAlbumsPage('3520', page: 1, pageSize: 30);

      expect(page.albums, hasLength(28));
      expect(
        page.hasMore,
        isTrue,
        reason: '原始一页是满的，不能因过滤后的 28 条提前结束分页',
      );
    });
  });

  group('MusicApi.albumDetail', () {
    test('解析已解包的数组响应', () async {
      final api = MusicApi(
        ApiClient(
          client: MockClient((request) async {
            expect(request.url.path, endsWith('/album/detail'));
            expect(request.url.queryParameters['id'], '179652761');
            return jsonResponse([
              {
                'album_id': 179652761,
                'album_name': '太阳之子',
                'sizable_cover':
                    'http://imge.kugou.com/stdmusic/{size}/20260319/a.jpg',
                'intro': '介绍',
              },
            ]);
          }),
        ),
      );

      final detail = await api.albumDetail('179652761');

      expect(detail.id, '179652761');
      expect(detail.intro, '介绍');
      expect(
        detail.coverUrl,
        'http://imge.kugou.com/stdmusic/480/20260319/a.jpg',
      );
    });

    test('空数组时返回占位数据而不抛异常', () async {
      final api = MusicApi(
        ApiClient(client: MockClient((request) async => jsonResponse([]))),
      );

      final detail = await api.albumDetail('1');

      expect(detail.name, '未知专辑');
      expect(detail.coverUrl, isNull);
    });
  });
}
