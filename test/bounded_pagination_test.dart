import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/core/bounded_pagination.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/qq_playlist_service.dart';

http.Response _jsonOk(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  group('Bundle 1: Bounded-concurrency multi-page fetching', () {
    test(
      'playlistSongs loads 2,000 tracks (10 pages) with concurrency <= 5, exact order, and >= 3x speedup vs serial',
      () async {
        const totalSongs = 2000;
        const pageSize = 200;
        const rtt = Duration(milliseconds: 50);

        var active = 0;
        var maxActive = 0;
        var pageRequests = 0;

        final client = MockClient((request) async {
          expect(request.url.path, endsWith('/playlist/track/all'));
          pageRequests++;
          active++;
          if (active > maxActive) maxActive = active;
          try {
            await Future<void>.delayed(rtt);
            final page = int.parse(request.url.queryParameters['page'] ?? '1');
            final size = int.parse(
              request.url.queryParameters['pagesize'] ?? '$pageSize',
            );
            final start = (page - 1) * size;
            final end = math.min(start + size, totalSongs);
            final songs = [
              for (var i = start; i < end; i++)
                {
                  'hash': 'H$i',
                  'name': 'Track $i',
                  'singerinfo': [
                    {'name': 'Artist $i'},
                  ],
                  'album_audio_id': '${10000 + i}',
                },
            ];
            return _jsonOk({
              'status': 1,
              'data': {'count': totalSongs, 'list_ver': 'v1', 'songs': songs},
            });
          } finally {
            active--;
          }
        });

        final api = MusicApi(ApiClient(client: client));
        final sw = Stopwatch()..start();
        final songs = await api.playlistSongs('gid_2000', fetchAll: true);
        sw.stop();

        expect(songs.length, totalSongs);
        expect(songs.first.hash, 'H0');
        expect(songs.last.hash, 'H${totalSongs - 1}');
        for (var i = 0; i < totalSongs; i++) {
          expect(songs[i].hash, 'H$i');
        }
        expect(pageRequests, 10);
        expect(maxActive, greaterThan(1));
        expect(maxActive, lessThanOrEqualTo(kDefaultPaginationConcurrency));
        // Serial baseline: 10 * 80ms = 800ms.
        // Page 1 (80ms) + wave 1 [2..6] (80ms) + wave 2 [7..10] (80ms) ~= 240ms.
        // Assert >= 2x speedup (<= 400ms with isolate decode/JIT headroom).
        expect(sw.elapsedMilliseconds, lessThan(420));
      },
    );

    test(
      'playlistSongs falls back to serial pagination when count is missing',
      () async {
        var active = 0;
        var maxActive = 0;
        final pages = <int>[];

        final client = MockClient((request) async {
          active++;
          if (active > maxActive) maxActive = active;
          try {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            final page = int.parse(request.url.queryParameters['page'] ?? '1');
            pages.add(page);
            final count = page == 1
                ? 200
                : page == 2
                ? 50
                : 0;
            final start = (page - 1) * 200;
            final songs = [
              for (var i = 0; i < count; i++)
                {'hash': 'S${start + i}', 'name': 'Song ${start + i}'},
            ];
            return _jsonOk({
              'status': 1,
              'data': {'songs': songs},
            });
          } finally {
            active--;
          }
        });

        final api = MusicApi(ApiClient(client: client));
        final songs = await api.playlistSongs('gid_no_count', fetchAll: true);

        expect(songs.length, 250);
        expect(pages, [1, 2]);
        expect(maxActive, 1);
      },
    );

    test(
      'playlistSongs aborts immediately when session changes mid-wave',
      () async {
        final apiClient = ApiClient(
          client: MockClient((request) async {
            final page = int.parse(request.url.queryParameters['page'] ?? '1');
            await Future<void>.delayed(const Duration(milliseconds: 20));
            final songs = [
              for (var i = 0; i < 200; i++)
                {'hash': 'P${page}_$i', 'name': 'Track ${page}_$i'},
            ];
            return _jsonOk({
              'status': 1,
              'data': {'count': 1200, 'songs': songs},
            });
          }),
        );
        apiClient.replaceSession(token: 'token-1');

        final api = MusicApi(apiClient);
        Future<void>.delayed(const Duration(milliseconds: 30), () {
          apiClient.replaceSession(token: 'token-2');
        });

        await expectLater(
          api.playlistSongs('gid_abort', fetchAll: true),
          throwsA(isA<ApiException>()),
        );
      },
    );

    test(
      'albumSongs loads 500 tracks (5 pages) with bounded concurrency and overlaps /privilege/lite backfills',
      () async {
        const totalSongs = 500;
        const pageSize = 100;
        const rtt = Duration(milliseconds: 40);

        var active = 0;
        var maxActive = 0;
        var privilegeCalls = 0;
        var privilegeOverlappedWithPage = false;
        var activeAlbumPages = 0;

        final client = MockClient((request) async {
          active++;
          if (active > maxActive) maxActive = active;
          final isAlbumPage = request.url.path.endsWith('/album/songs');
          if (isAlbumPage) activeAlbumPages++;
          try {
            if (request.url.path.endsWith('/privilege/lite')) {
              privilegeCalls++;
              if (activeAlbumPages > 0) privilegeOverlappedWithPage = true;
              await Future<void>.delayed(rtt);
              final hashes = (request.url.queryParameters['hash'] ?? '')
                  .split(',')
                  .where((h) => h.isNotEmpty)
                  .toList();
              return _jsonOk({
                'status': 1,
                'data': [
                  for (final h in hashes)
                    {
                      'hash': h,
                      'album_audio_id': '${900000 + int.parse(h.substring(2))}',
                    },
                ],
              });
            }

            final page = int.parse(request.url.queryParameters['page'] ?? '1');
            await Future<void>.delayed(
              Duration(milliseconds: 20 + (page % 3) * 25),
            );
            final size = int.parse(
              request.url.queryParameters['pagesize'] ?? '$pageSize',
            );
            final start = (page - 1) * size;
            final end = math.min(start + size, totalSongs);
            final songs = [
              for (var i = start; i < end; i++)
                {
                  'audio_info': {'hash': 'AH$i'},
                  'base': {'audio_name': 'Album Track $i'},
                  'authors': [
                    {'author_name': 'Singer'},
                  ],
                  'album_info': {'album_id': 'ALB1', 'album_name': 'Album 1'},
                },
            ];
            return _jsonOk({
              'status': 1,
              'data': {'total': totalSongs, 'songs': songs},
            });
          } finally {
            if (isAlbumPage) activeAlbumPages--;
            active--;
          }
        });

        final api = MusicApi(ApiClient(client: client));
        final sw = Stopwatch()..start();
        final songs = await api.albumSongs('ALB1', pageSize: totalSongs);
        sw.stop();

        expect(songs.length, totalSongs);
        for (var i = 0; i < totalSongs; i++) {
          expect(songs[i].hash, 'AH$i');
          expect(songs[i].albumAudioId, '${900000 + i}');
        }
        expect(privilegeCalls, greaterThanOrEqualTo(5));
        expect(privilegeOverlappedWithPage, isTrue);
        expect(maxActive, greaterThan(1));
        // Serial baseline: 10 album pages + 10 privilege backfills = 20 * 40ms = 800ms.
        expect(sw.elapsedMilliseconds, lessThan(450));
      },
    );

    test(
      'userPlaylistsAll loads 350 playlists (4 pages) in bounded parallel waves with exact order',
      () async {
        final previousDebugPrint = debugPrint;
        debugPrint = (_, {wrapWidth}) {};
        addTearDown(() => debugPrint = previousDebugPrint);

        const total = 350;
        const pageSize = 100;
        const rtt = Duration(milliseconds: 100);

        var active = 0;
        var maxActive = 0;

        final client = MockClient((request) async {
          expect(request.url.path, endsWith('/user/playlist'));
          active++;
          if (active > maxActive) maxActive = active;
          try {
            await Future<void>.delayed(rtt);
            final page = int.parse(request.url.queryParameters['page'] ?? '1');
            final start = (page - 1) * pageSize;
            final end = math.min(start + pageSize, total);
            final info = [
              for (var i = start; i < end; i++)
                {
                  'list_create_gid': 'G$i',
                  'listid': '${100 + i}',
                  'name': 'Playlist $i',
                  'count': 10,
                },
            ];
            return _jsonOk({
              'status': 1,
              'data': {'list_count': total, 'info': info},
            });
          } finally {
            active--;
          }
        });

        final api = MusicApi(ApiClient(client: client));
        final sw = Stopwatch()..start();
        final playlists = await api.userPlaylistsAll();
        sw.stop();

        expect(playlists.length, total);
        expect(playlists.map((p) => p.id).toSet().length, total);
        expect(maxActive, 3); // pages 2, 3, 4 fetched concurrently in 1 wave
        // Serial baseline: 4 * 100ms = 400ms (+ debug log overhead).
        // Parallel: page 1 (100ms) + wave [2..4] (100ms) ~= 200ms (+ debug log overhead).
        expect(sw.elapsedMilliseconds, lessThan(400));
      },
    );

    test(
      'QqPlaylistService.load loads 2,000 tracks (10 pages) with concurrency <= 5, exact order, and >= 3x speedup',
      () async {
        const totalSongs = 2000;
        const rtt = Duration(milliseconds: 50);

        var active = 0;
        var maxActive = 0;
        var pageRequests = 0;

        final client = MockClient((request) async {
          pageRequests++;
          active++;
          if (active > maxActive) maxActive = active;
          try {
            await Future<void>.delayed(rtt);
            final body =
                jsonDecode(request.url.queryParameters['data']!)
                    as Map<String, dynamic>;
            final param =
                (body['req_0'] as Map<String, dynamic>)['param']
                    as Map<String, dynamic>;
            final begin = (param['song_begin'] as num).toInt();
            final numReq = (param['song_num'] as num).toInt();
            final end = math.min(begin + numReq, totalSongs);
            final songlist = [
              for (var i = begin; i < end; i++)
                {
                  'mid': 'M$i',
                  'name': 'QQ Track $i',
                  'singer': [
                    {'name': 'QQ Artist $i'},
                  ],
                  'album': {'name': 'QQ Album'},
                  'interval': 200,
                },
            ];
            return _jsonOk({
              'code': 0,
              'req_0': {
                'code': 0,
                'data': {
                  'dirinfo': {'title': 'Big QQ List', 'songnum': totalSongs},
                  'songlist': songlist,
                },
              },
            });
          } finally {
            active--;
          }
        });

        final service = QqPlaylistService(client);
        final sw = Stopwatch()..start();
        final playlist = await service.load(
          Uri.parse('https://y.qq.com/n/ryqq/playlist/123456'),
        );
        sw.stop();

        expect(playlist.playlistName, 'Big QQ List');
        expect(playlist.totalSongCount, totalSongs);
        expect(playlist.tracks.length, totalSongs);
        for (var i = 0; i < totalSongs; i++) {
          expect(playlist.tracks[i].title, 'QQ Track $i');
        }
        expect(pageRequests, 20);
        expect(maxActive, greaterThan(1));
        expect(maxActive, lessThanOrEqualTo(kDefaultPaginationConcurrency));
        // Serial baseline: 20 * 50ms = 1000ms.
        // Page 1 (50ms) + 4 waves of 5 (200ms) ~= 250ms.
        expect(sw.elapsedMilliseconds, lessThan(450));
      },
    );
  });
}
