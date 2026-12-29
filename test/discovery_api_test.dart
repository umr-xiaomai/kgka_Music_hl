import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';

import 'support/json_response.dart';

MusicApi apiWith(Future<http.Response> Function(http.Request) handler) {
  return MusicApi(ApiClient(client: MockClient(handler)));
}

void main() {
  group('SearchArtistItem 解析', () {
    test('读取歌手 ID、名字、头像与统计数', () {
      final item = SearchArtistItem.fromJson({
        'AuthorId': 3520,
        'AuthorName': '周杰伦',
        'Avatar': 'http://singerimg.kugou.com/uploadpic/softhead/240/a.jpg',
        'AudioCount': 1904,
        'AlbumCount': 49,
        'VideoCount': 2860,
        'FansNum': 26139256,
      });

      expect(item.id, '3520');
      expect(item.name, '周杰伦');
      expect(item.songCount, 1904);
      expect(item.albumCount, 49);
      expect(item.mvCount, 2860);
      expect(item.fansCount, 26139256);
      final ref = item.toArtistRef();
      expect(ref.id, '3520');
      expect(ref.name, '周杰伦');
    });

    test('缺 avatar 时回退首帧图，并过滤非法项', () {
      final item = SearchArtistItem.fromJson({
        'AuthorId': 7,
        'AuthorName': '某歌手',
        'FirstFrameImage': 'http://singerimg.kugou.com/uploadpic/{size}/b.jpg',
      });

      expect(item.avatarUrl, contains('/480/'));
      expect(SearchArtistItem.fromJson({'AuthorName': '缺少 ID'}).id, isEmpty);
    });
  });

  group('PlaylistSummary.fromSearchSpecial 解析', () {
    test('使用 gid 作为 id 并标记 sourceGlobalId', () {
      final playlist = PlaylistSummary.fromSearchSpecial({
        'specialname': '周杰伦必听热歌',
        'specialid': 6409645,
        'gid': 'collection_3_2132029040_287_0',
        'song_count': 194,
        'nickname': '酷乐推荐',
        'total_play_count': 41302412,
        'img': 'http://imge.kugou.com/soft/collection/150/a.jpg',
      });

      expect(playlist.id, 'collection_3_2132029040_287_0');
      expect(playlist.title, '周杰伦必听热歌');
      expect(playlist.subtitle, '酷乐推荐');
      expect(playlist.songCount, 194);
      expect(playlist.playCount, 41302412);
      expect(
        playlist.coverUrl,
        'http://imge.kugou.com/soft/collection/150/a.jpg',
      );
      // 歌单详情页据此区分普通歌单与收藏专辑。
      expect(playlist.isCollectedAlbum, isFalse);
    });

    test('缺少 gid 时回退 specialid，仍不误判为收藏专辑', () {
      final playlist = PlaylistSummary.fromSearchSpecial({
        'specialname': '老格式歌单',
        'specialid': 123,
      });

      expect(playlist.id, '123');
      expect(playlist.isCollectedAlbum, isFalse);
    });
  });

  group('PlaylistTagCategory 解析', () {
    test('读取大类与子标签，过滤空标签', () {
      final category = PlaylistTagCategory.fromJson({
        'tag_id': 5,
        'tag_name': '场景',
        'son': [
          {'tag_id': 587, 'tag_name': '学习'},
          {'tag_id': 660, 'tag_name': '工作'},
          {'tag_id': 0, 'tag_name': ''},
        ],
      });

      expect(category.id, '5');
      expect(category.name, '场景');
      expect(category.children.map((c) => c.id), ['587', '660']);
      expect(category.children.first.name, '学习');
    });
  });

  group('SongRanking 解析', () {
    test('读取跨平台上榜记录与概览', () {
      final ranking = SongRanking.fromJson({
        'album_audio_id': 39612569,
        'info': [
          {
            'platform': 1,
            'platform_name': '酷狗音乐',
            'platform_logo': 'https://cdn.kugou.com/a.png',
            'last_time': '2026-12-27',
            'ranking_num': 10,
            'ranking_times': 6903,
          },
          {
            'platform': 2,
            'platform_name': 'QQ音乐',
            'platform_logo': 'http://cdn.kugou.com/b.png',
            'last_time': '2026-12-27',
            'ranking_num': 4,
            'ranking_times': 881,
          },
        ],
        'platform_num': 2,
        'platform_total': 17,
        'title1': '已上榜 2/17',
        'title2': '收录全球海内外17个音乐平台上榜信息',
      });

      expect(ranking.isEmpty, isFalse);
      expect(ranking.entries.length, 2);
      expect(ranking.entries.first.platformName, '酷狗音乐');
      expect(ranking.entries.first.rankingNum, 10);
      expect(ranking.entries.first.rankingTimes, 6903);
      expect(ranking.entries.first.lastTime, '2026-12-27');
      expect(ranking.platformNum, 2);
      expect(ranking.platformTotal, 17);
      expect(ranking.title, '已上榜 2/17');
    });

    test('没有 info 时视为空成绩单', () {
      expect(SongRanking.fromJson({'info': []}).isEmpty, isTrue);
    });
  });

  group('SceneModule 解析', () {
    test('按 music_tag.module_id 识别模块并读取子标签', () {
      final module = SceneModule.fromJson({
        'scene_id': 1,
        'label': '催眠/纯音/雨声',
        'title': '助眠专区',
        'color': '#256688',
        'pic': 'http://cdn.kugou.com/p.jpg',
        'music_tag': {
          'module_id': 595,
          'module_extra': [
            {
              'tag_id': 42907,
              'quku_tag_id': 94301,
              'tag_name': '快速入睡',
              'pic': 'http://cdn.kugou.com/tag.jpg',
            },
            {'tag_id': 0, 'tag_name': ''},
          ],
        },
      });

      expect(module.id, '595');
      expect(module.label, '催眠/纯音/雨声');
      expect(module.title, '助眠专区');
      expect(module.backgroundColor, '#256688');
      expect(module.pic, 'http://cdn.kugou.com/p.jpg');
      expect(module.bgPic, isNull);
      expect(module.posterUrl, 'http://cdn.kugou.com/p.jpg');
      expect(module.tags.length, 1);
      expect(module.tags.single.tagId, '42907');
      expect(module.tags.single.name, '快速入睡');
    });

    test('解析 bg_pic 且 posterUrl 优先使用 bgPic 并在缺失时回退 pic', () {
      final withBoth = SceneModule.fromJson({
        'scene_id': 1,
        'label': '催眠/纯音/雨声',
        'pic': 'http://cdn.kugou.com/icon.png',
        'bg_pic': 'http://cdn.kugou.com/bg_720x470.jpg',
        'music_tag': {'module_id': 595, 'module_extra': []},
      });
      expect(withBoth.pic, 'http://cdn.kugou.com/icon.png');
      expect(withBoth.bgPic, 'http://cdn.kugou.com/bg_720x470.jpg');
      expect(withBoth.posterUrl, 'http://cdn.kugou.com/bg_720x470.jpg');

      final onlyBgPic = SceneModule.fromJson({
        'scene_id': 2,
        'label': '心情专区',
        'pic': '',
        'bg_pic': 'http://cdn.kugou.com/mood_bg.jpg',
        'music_tag': {'module_id': 601, 'module_extra': []},
      });
      expect(onlyBgPic.bgPic, 'http://cdn.kugou.com/mood_bg.jpg');
      expect(onlyBgPic.pic, 'http://cdn.kugou.com/mood_bg.jpg');
      expect(onlyBgPic.posterUrl, 'http://cdn.kugou.com/mood_bg.jpg');

      final onlyPic = SceneModule.fromJson({
        'scene_id': 3,
        'label': '助眠专区',
        'pic': 'http://cdn.kugou.com/only_pic.png',
        'bg_pic': '',
        'music_tag': {'module_id': 602, 'module_extra': []},
      });
      expect(onlyPic.bgPic, isNull);
      expect(onlyPic.pic, 'http://cdn.kugou.com/only_pic.png');
      expect(onlyPic.posterUrl, 'http://cdn.kugou.com/only_pic.png');

      final neither = SceneModule.fromJson({
        'scene_id': 4,
        'label': '无图专区',
        'music_tag': {'module_id': 603, 'module_extra': []},
      });
      expect(neither.bgPic, isNull);
      expect(neither.pic, isNull);
      expect(neither.posterUrl, isNull);
    });
  });

  group('SingerListResult 解析', () {
    test('读取分组、筛选项并跳过空分组', () {
      final result = SingerListResult.fromJson({
        'info': [
          {
            'title': '热门',
            'singer': [
              {
                'singerid': 3520,
                'singername': '周杰伦',
                'imgurl': 'http://singerimg.kugou.com/uploadpic/{size}/a.jpg',
                'songcount': 100,
                'fanscount': 26139292,
              },
            ],
          },
          {'title': 'U', 'singer': []},
        ],
        'enu_list': {
          'types': [
            {'value': '全部', 'key': 0, 'musician': '0'},
            {'value': '华语', 'key': 1, 'musician': '0'},
            {'value': '音乐人', 'key': 0, 'musician': '3'},
          ],
          'sextypes': [
            {'key': 0, 'value': '全部'},
            {'key': 1, 'value': '男'},
          ],
        },
      });

      expect(result.groups.map((g) => g.title), ['热门']);
      final singer = result.groups.single.singers.single;
      expect(singer.id, '3520');
      expect(singer.name, '周杰伦');
      expect(singer.avatarUrl, contains('/480/'));
      expect(singer.toArtistRef().id, '3520');
      expect(result.types.map((t) => t.label), ['全部', '华语', '音乐人']);
      expect(result.types.last.isMusician, isTrue);
      expect(result.sexTypes.map((t) => t.label), ['全部', '男']);
    });
  });

  group('Song.fromSearch 兼容场景与相似推荐', () {
    test('场景歌曲读取 album_audio_id、cover 与 timelength 毫秒时长', () {
      final song = Song.fromSearch({
        'hash': '093E3BFCF9D27380C6A2440940DE6178',
        'author_name': 'Relax α Wave',
        'songname': 'Instant Zee\'s',
        'album_name': '守护睡眠',
        'album_id': 38164482,
        'album_audio_id': 260962269,
        'cover': 'http://imge.kugou.com/stdmusic/{size}/c.jpg',
        'timelength': 115408,
        'bitrate': 128,
      });

      expect(song.id, '260962269');
      expect(song.albumAudioId, '260962269');
      expect(song.hash, '093E3BFCF9D27380C6A2440940DE6178');
      expect(song.albumName, '守护睡眠');
      expect(song.coverUrl, 'http://imge.kugou.com/stdmusic/480/c.jpg');
      expect(song.duration, const Duration(milliseconds: 115408));
      expect(song.artist, 'Relax α Wave');
    });

    test('AI 推荐歌曲读取 mixsongid、多档 hash 与 trans_param 封面', () {
      final song = Song.fromSearch({
        'mixsongid': 106894223,
        'hash': 'CCC0444336B522B4416D669EC8F93B2C',
        'hash_320': 'C339E3B9DB5C9F897F0DD67B36EBA3EA',
        'hash_flac': '6C5354A9D8B7B7E1438FC113EBAE6723',
        'author_name': '封茗囧菌、洛少爷',
        'songname': '倘若无我',
        'album_id': 8494167,
        'time_length': 243,
        'trans_param': {
          'union_cover': 'http://imge.kugou.com/stdmusic/{size}/d.jpg',
        },
      });

      expect(song.id, '106894223');
      expect(song.title, '倘若无我');
      expect(song.highHash, 'C339E3B9DB5C9F897F0DD67B36EBA3EA');
      expect(song.losslessHash, '6C5354A9D8B7B7E1438FC113EBAE6723');
      expect(song.duration, const Duration(seconds: 243));
      expect(song.coverUrl, 'http://imge.kugou.com/stdmusic/480/d.jpg');
      expect(song.albumAudioId, '106894223');
    });
  });

  group('MusicApi 新接口', () {
    test('searchArtists 发送关键词并过滤缺少 ID 的项', () async {
      final api = apiWith((request) async {
        expect(request.url.path, endsWith('/search/author'));
        expect(request.url.queryParameters['keywords'], '周杰伦');
        expect(request.url.queryParameters['page'], '1');
        return jsonResponse([
          {'AuthorId': 3520, 'AuthorName': '周杰伦', 'AudioCount': 1904},
          {'AuthorName': '缺 ID'},
        ]);
      });

      final artists = await api.searchArtists('周杰伦');

      expect(artists.map((a) => a.id), ['3520']);
      expect(artists.single.songCount, 1904);
    });

    test('searchArtists 遇到失败对象时抛出而不是返回空列表', () async {
      final api = apiWith((request) async {
        return jsonResponse({
          'status': 0,
          'error_code': 20028,
          'error_msg': '需要验证',
          'data': {'lists': []},
        });
      });

      await expectLater(api.searchArtists('周杰伦'), throwsA(isA<ApiException>()));
    });

    test('searchPlaylists 解析歌单搜索结果', () async {
      final api = apiWith((request) async {
        expect(request.url.path, endsWith('/search/special'));
        expect(request.url.queryParameters['keywords'], '雨');
        return jsonResponse([
          {
            'specialname': '雨声助眠',
            'specialid': 6409645,
            'gid': 'collection_3_1_2_0',
            'song_count': 30,
            'nickname': '某用户',
            'total_play_count': 1234,
            'img': 'http://imge.kugou.com/a.jpg',
          },
        ]);
      });

      final playlists = await api.searchPlaylists('雨');

      expect(playlists.single.id, 'collection_3_1_2_0');
      expect(playlists.single.title, '雨声助眠');
      expect(playlists.single.songCount, 30);
    });

    test('playlistTags 读取分类与子标签', () async {
      final api = apiWith((request) async {
        expect(request.url.path, endsWith('/playlist/tags'));
        return jsonResponse([
          {
            'tag_id': 5,
            'tag_name': '场景',
            'son': [
              {'tag_id': 587, 'tag_name': '学习'},
            ],
          },
        ]);
      });

      final tags = await api.playlistTags();

      expect(tags.single.name, '场景');
      expect(tags.single.children.single.id, '587');
    });

    test('playlistComments 与 albumComments 携带分页参数并解析评论', () async {
      http.Request? seen;
      final api = apiWith((request) async {
        seen = request;
        return jsonResponse({
          'status': 1,
          'err_code': 0,
          'count': 1822,
          'current_page': 2,
          'maxPage': 911,
          'list': [
            {
              'id': 1696107152,
              'content': '周董生日快乐',
              'addtime': '2026-03-15 09:59:49',
              'user_name': '彭于晏',
              'user_pic': 'http://imge.kugou.com/u.jpg',
              'like': {'count': 10, 'likenum': 10},
              'reply_num': 0,
            },
          ],
        });
      });

      final page = await api.playlistComments(
        'collection_3_2132029040_287_0',
        page: 2,
        pageSize: 20,
      );

      expect(seen!.url.path, endsWith('/comment/playlist'));
      expect(seen!.url.queryParameters['id'], 'collection_3_2132029040_287_0');
      expect(seen!.url.queryParameters['page'], '2');
      expect(seen!.url.queryParameters['pagesize'], '20');
      expect(page.count, 1822);
      expect(page.list!.single.content, '周董生日快乐');

      await api.albumComments('1645030', page: 1, pageSize: 20);
      expect(seen!.url.path, endsWith('/comment/album'));
      expect(seen!.url.queryParameters['id'], '1645030');
    });

    test('songRanking 空结果返回 null，有数据时读取上榜记录', () async {
      var call = 0;
      final api = apiWith((request) async {
        expect(request.url.path, endsWith('/song/ranking'));
        expect(request.url.queryParameters['album_audio_id'], '39612569');
        call++;
        if (call == 1) {
          return jsonResponse({
            'errcode': 0,
            'status': 1,
            'data': {'album_audio_id': 39612569, 'info': []},
          });
        }
        return jsonResponse({
          'errcode': 0,
          'status': 1,
          'data': {
            'info': [
              {
                'platform': 1,
                'platform_name': '酷狗音乐',
                'ranking_num': 10,
                'ranking_times': 6903,
                'last_time': '2026-12-27',
              },
            ],
            'platform_num': 1,
            'platform_total': 17,
            'title1': '已上榜 1/17',
          },
        });
      });

      expect(await api.songRanking('39612569'), isNull);

      final ranking = await api.songRanking('39612569');
      expect(ranking, isNotNull);
      expect(ranking!.entries.single.platformName, '酷狗音乐');
      expect(ranking.platformTotal, 17);
      expect(ranking.title, '已上榜 1/17');
    });

    test('favoriteCounts 批量查询并映射 mixsongid 到收藏数', () async {
      final api = apiWith((request) async {
        expect(request.url.path, endsWith('/favorite/count'));
        expect(request.url.queryParameters['mixsongids'], '39612569,32100650');
        return jsonResponse({
          'errcode': 0,
          'status': 1,
          'data': {
            'list': [
              {'mixsongid': 39612569, 'count': 49013219, 'count_text': '4901w'},
              {'mixsongid': 32100650, 'count': 48460423},
            ],
          },
        });
      });

      final counts = await api.favoriteCounts(['39612569', '32100650', ' ']);

      expect(counts, {'39612569': 49013219, '32100650': 48460423});
    });

    test('favoriteCounts 空输入不发请求', () async {
      final api = apiWith((request) async {
        fail('不应发起请求');
      });

      expect(await api.favoriteCounts(const []), isEmpty);
    });

    test('sceneModules 与 sceneSongs 传递模块和标签参数', () async {
      http.Request? songRequest;
      final api = apiWith((request) async {
        if (request.url.path.endsWith('/scene/lists')) {
          return jsonResponse({
            'errcode': 0,
            'status': 1,
            'data': {
              'list': [
                {
                  'label': '催眠/纯音/雨声',
                  'scene_id': 1,
                  'music_tag': {
                    'module_id': 595,
                    'module_extra': [
                      {'tag_id': 42907, 'tag_name': '快速入睡'},
                    ],
                  },
                },
              ],
            },
          });
        }
        songRequest = request;
        return jsonResponse({
          'errcode': 0,
          'status': 1,
          'data': {
            'list': [
              {
                'hash': 'HASH_SCENE',
                'songname': '雨声',
                'author_name': '自然音',
                'album_audio_id': 260962269,
                'timelength': 118000,
              },
              {'songname': '缺 hash'},
            ],
          },
        });
      });

      final modules = await api.sceneModules();
      expect(modules.single.id, '595');
      expect(modules.single.tags.single.tagId, '42907');

      final songs = await api.sceneSongs(
        moduleId: '595',
        tagId: '42907',
        page: 2,
        pageSize: 15,
      );
      expect(songRequest!.url.queryParameters['id'], '595');
      expect(songRequest!.url.queryParameters['module_id'], '595');
      expect(songRequest!.url.queryParameters['tag'], '42907');
      expect(songRequest!.url.queryParameters['page'], '2');
      expect(songRequest!.url.queryParameters['pagesize'], '15');
      expect(songs.single.hash, 'HASH_SCENE');
      expect(songs.single.albumAudioId, '260962269');
    });

    test('singerList 传递筛选参数并读取分组', () async {
      final api = apiWith((request) async {
        expect(request.url.path, endsWith('/singer/list'));
        expect(request.url.queryParameters['sextype'], '1');
        expect(request.url.queryParameters['type'], '2');
        expect(request.url.queryParameters['hotsize'], '5');
        return jsonResponse({
          'errcode': 0,
          'status': 1,
          'data': {
            'info': [
              {
                'title': '热门',
                'singer': [
                  {'singerid': 1, 'singername': '周杰伦'},
                ],
              },
            ],
            'enu_list': {
              'types': [
                {'value': '全部', 'key': 0, 'musician': '0'},
              ],
              'sextypes': [
                {'key': 1, 'value': '男'},
              ],
            },
          },
        });
      });

      final result = await api.singerList(sextype: 1, type: 2, hotsize: 5);

      expect(result.groups.single.singers.single.name, '周杰伦');
      expect(result.sexTypes.single.key, 1);
    });

    test('aiRecommend 解析推荐歌曲，空 ID 不发请求', () async {
      var calls = 0;
      final api = apiWith((request) async {
        calls++;
        expect(request.url.path, endsWith('/ai/recommend'));
        expect(request.url.queryParameters['album_audio_id'], '39612569');
        return jsonResponse({
          'status': 1,
          'error_code': 0,
          'data': {
            'song_list': [
              {
                'mixsongid': 106894223,
                'hash': 'HASH_AI',
                'songname': '倘若无我',
                'author_name': '封茗囧菌',
                'time_length': 243,
              },
            ],
          },
        });
      });

      expect(await api.aiRecommend(''), isEmpty);
      expect(calls, 0);

      final songs = await api.aiRecommend('39612569');
      expect(calls, 1);
      expect(songs.single.hash, 'HASH_AI');
      expect(songs.single.albumAudioId, '106894223');
    });
  });
}
