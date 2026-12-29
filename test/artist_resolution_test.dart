import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/artist_detail_page.dart';
import 'package:kgka_music_hl/ui/widgets/clickable_artist_text.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('MusicApi.searchAuthors 与 ArtistDetailPage.resolveArtistId', () {
    test('searchAuthors 请求 /search/author 并解析 Heat 字段', () async {
      Uri? captured;
      final client = ApiClient(
        client: MockClient((request) async {
          captured = request.url;
          return jsonResponse({
            'status': 1,
            'data': [
              {
                'AuthorId': 1001,
                'AuthorName': '周杰伦',
                'Avatar': 'https://img.invalid/{size}/a.jpg',
                'SongCount': 320,
                'AlbumCount': 20,
                'Heat': 98765,
              },
            ],
          });
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client);
      final items = await api.searchAuthors('周杰伦');

      expect(captured?.path, '/search/author');
      expect(captured?.queryParameters['keywords'], '周杰伦');
      expect(items, hasLength(1));
      expect(items.single.id, '1001');
      expect(items.single.name, '周杰伦');
      expect(items.single.heat, 98765);
    });

    test('resolveArtistId 优先选择大小写折叠后的精确匹配而非高热度子串匹配', () async {
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/search/author') {
            return jsonResponse({
              'status': 1,
              'data': [
                {
                  'AuthorId': 9999,
                  'AuthorName': 'Taylor Swift Cover Band',
                  'Heat': 999999,
                },
                {'AuthorId': 2002, 'AuthorName': 'taylor swift', 'Heat': 50000},
              ],
            });
          }
          fail('不应回退到 ${request.url.path}');
        }),
      );
      addTearDown(client.close);

      final resolved = await ArtistDetailPage.resolveArtistId(
        MusicApi(client),
        '  Taylor Swift ',
      );
      expect(resolved, '2002');
    });

    test('resolveArtistId 无精确匹配时选择最高热度候选', () async {
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/search/author') {
            return jsonResponse({
              'status': 1,
              'data': [
                {'AuthorId': 1, 'AuthorName': '陈奕迅 Live', 'Heat': 1200},
                {'AuthorId': 2, 'AuthorName': '陈奕迅 Eason', 'Heat': 88000},
              ],
            });
          }
          fail('不应回退到 ${request.url.path}');
        }),
      );
      addTearDown(client.close);

      final resolved = await ArtistDetailPage.resolveArtistId(
        MusicApi(client),
        '陈奕迅',
      );
      expect(resolved, '2');
    });

    test('resolveArtistId 在 searchAuthors 为空时回退到 searchSongs', () async {
      final paths = <String>[];
      final client = ApiClient(
        client: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path == '/search/author') {
            return jsonResponse({'status': 1, 'data': []});
          }
          if (request.url.path == '/search') {
            return jsonResponse({
              'status': 1,
              'data': [
                {
                  'OriSongName': '测试曲',
                  'FileHash': 'HASH1',
                  'Singers': [
                    {'id': 3003, 'name': '林俊杰'},
                  ],
                },
              ],
            });
          }
          return jsonResponse({'status': 1, 'data': {}});
        }),
      );
      addTearDown(client.close);

      final resolved = await ArtistDetailPage.resolveArtistId(
        MusicApi(client),
        '林俊杰',
      );
      expect(paths, ['/search/author', '/search']);
      expect(resolved, '3003');
    });
  });

  group('openArtistDetail 多歌手路由', () {
    testWidgets('合唱歌曲弹出底部选择器，选择后进入对应歌手详情页', (tester) async {
      ThemeController();
      final requestedIds = <String>[];
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/artist/detail') {
            requestedIds.add(request.url.queryParameters['id'] ?? '');
            return jsonResponse({
              'status': 1,
              'data': {
                'author_id': request.url.queryParameters['id'],
                'author_name': '梁心颐',
              },
            });
          }
          return jsonResponse({'status': 1, 'data': {}});
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      final rig = PlaybackRig(api);
      try {
        await rig.player.settingsRestored;
        const duet = Song(
          id: 'duet-1',
          hash: 'DUET_HASH',
          title: '珊瑚海',
          artist: '周杰伦、梁心颐',
          artists: [
            ArtistRef(id: '101', name: '周杰伦'),
            ArtistRef(id: '102', name: '梁心颐'),
          ],
          source: SongSource.kugou,
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: Toast.navigatorKey,
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => openArtistDetail(
                    context: context,
                    api: api,
                    auth: auth,
                    player: rig.player,
                    song: duet,
                  ),
                  child: const Text('查看歌手'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('查看歌手'));
        await tester.pumpAndSettle();

        expect(find.text('周杰伦'), findsOneWidget);
        expect(find.text('梁心颐'), findsOneWidget);

        await tester.tap(find.text('梁心颐'));
        await tester.pumpAndSettle();

        expect(find.byType(ArtistDetailPage), findsOneWidget);
        expect(requestedIds, contains('102'));
      } finally {
        await rig.dispose();
      }
    });
  });
}
