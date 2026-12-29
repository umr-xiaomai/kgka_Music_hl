import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playlist_import_service.dart';
import 'package:kgka_music_hl/services/qq_playlist_service.dart';

http.Response qqPage(List<Map<String, Object>> songs, {int total = 1}) =>
    http.Response(
      jsonEncode({
        'code': 0,
        'req_0': {
          'code': 0,
          'data': {
            'code': 0,
            'dirinfo': {'title': '测试歌单', 'songnum': total},
            'songlist': songs,
          },
        },
      }),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

Map<String, Object> qqSong(String id, String artist) => {
  'mid': id,
  'name': '同名歌曲',
  'interval': 180,
  'singer': [
    {'name': artist},
  ],
};

const candidate = Song(
  id: '1',
  hash: 'HASH',
  title: '同名歌曲',
  artist: '歌手甲',
  duration: Duration(seconds: 180),
);
const sourceTrack = ExternalPlaylistTrack(
  title: '同名歌曲',
  artist: '歌手甲',
  duration: Duration(seconds: 180),
);

class ImportApi extends Fake implements MusicApi {
  List<Song> candidates = [candidate];
  final added = <Song>[];
  bool failAdd = false;
  @override
  Future<List<Song>> searchSongs(
    String keywords, {
    int page = 1,
    int pageSize = 30,
  }) async => candidates;
  @override
  Future<void> addSongsToPlaylist(String listId, List<Song> songs) async {
    if (failAdd) throw StateError('write failed');
    added.addAll(songs);
  }
}

void main() {
  test(
    'QQ links in share text and Markdown are recognized, unrelated hosts excluded',
    () {
      expect(
        QqPlaylistService.shareUri(
          '[分享](https://c6.y.qq.com/base/fcgi-bin/u?__=abc)',
        )?.query,
        '__=abc',
      );
      expect(
        QqPlaylistService.shareUri(
          'https://y.qq.com.evil.example/playlist/123',
        ),
        isNull,
      );
      expect(
        QqPlaylistService.shareUri('https://music.163.com/playlist?id=123'),
        isNull,
      );
    },
  );

  test(
    'short link redirect resolves playlist ID before requesting a webpage',
    () async {
      final hosts = <String>[];
      final client = MockClient((request) async {
        hosts.add(request.url.host);
        expect(request.headers.containsKey('X-Kg-Session-Id'), false);
        if (request.url.host == 'c6.y.qq.com') {
          return http.Response(
            '',
            302,
            headers: {
              'location':
                  'https://i.y.qq.com/n2/m/share/details/taoge.html?id=123&openinqqmusic=1',
            },
          );
        }
        final payload = jsonDecode(request.url.queryParameters['data']!);
        expect(payload['req_0']['param']['disstid'], 123);
        return qqPage([qqSong('one', '歌手甲')]);
      });
      final result = await QqPlaylistService(
        client,
      ).load(Uri.parse('https://c6.y.qq.com/base/fcgi-bin/u?__=abc'));
      expect(hosts, ['c6.y.qq.com', 'u.y.qq.com']);
      expect(result.importTracks.single.artist, '歌手甲');
      expect(result.importTracks.single.duration, const Duration(seconds: 180));
    },
  );

  test('pagination retains same-title songs by different singers', () async {
    final offsets = <int>[];
    final client = MockClient((request) async {
      final offset =
          jsonDecode(
                request.url.queryParameters['data']!,
              )['req_0']['param']['song_begin']
              as int;
      offsets.add(offset);
      return offset == 0
          ? qqPage([qqSong('one', '歌手甲'), qqSong('two', '歌手乙')], total: 3)
          : qqPage([qqSong('three', '歌手丙')], total: 3);
    });
    final result = await QqPlaylistService(
      client,
    ).load(Uri.parse('https://y.qq.com/n/ryqq_v2/playlist/123'));
    expect(offsets, [0, 2]);
    expect(result.importTracks.length, 3);
    expect(result.songNames.toSet().length, 1);
  });

  test('private or unavailable playlist produces a useful error', () async {
    final client = MockClient(
      (_) async => http.Response('{"code":0,"req_0":{"code":1000}}', 200),
    );
    await expectLater(
      QqPlaylistService(
        client,
      ).load(Uri.parse('https://y.qq.com/n/ryqq/playlist/123')),
      throwsA(isA<FormatException>()),
    );
  });

  test('external redirects are rejected', () async {
    var calls = 0;
    final client = MockClient((_) async {
      calls++;
      return http.Response(
        '',
        302,
        headers: {'location': 'https://example.com/playlist/123'},
      );
    });
    await expectLater(
      QqPlaylistService(
        client,
      ).load(Uri.parse('https://c6.y.qq.com/base/fcgi-bin/u?__=abc')),
      throwsA(isA<FormatException>()),
    );
    expect(calls, 1);
  });

  test('pagination stops if QQ repeats a page', () async {
    final client = MockClient(
      (_) async => qqPage([qqSong('one', '歌手甲')], total: 10),
    );
    await expectLater(
      QqPlaylistService(
        client,
      ).load(Uri.parse('https://y.qq.com/n/ryqq/playlist/123')),
      throwsA(isA<FormatException>()),
    );
  });

  test(
    'unavailable tracks keep the original total so the UI can disclose the difference',
    () async {
      var calls = 0;
      final client = MockClient(
        (_) async =>
            qqPage(calls++ == 0 ? [qqSong('one', '歌手甲')] : [], total: 2),
      );
      final result = await QqPlaylistService(
        client,
      ).load(Uri.parse('https://y.qq.com/n/ryqq/playlist/123'));
      expect(result.tracks.length, 1);
      expect(result.totalSongCount, 2);
    },
  );

  test(
    'matching rejects a cover, live version and different duration',
    () async {
      final api = ImportApi()
        ..candidates = [
          const Song(
            id: 'cover',
            hash: 'C',
            title: '同名歌曲',
            artist: '歌手乙',
            duration: Duration(seconds: 180),
          ),
          const Song(
            id: 'live',
            hash: 'L',
            title: '同名歌曲 (Live)',
            artist: '歌手甲',
            duration: Duration(seconds: 180),
          ),
          const Song(
            id: 'long',
            hash: 'D',
            title: '同名歌曲',
            artist: '歌手甲',
            duration: Duration(seconds: 250),
          ),
          candidate,
        ];
      expect(await PlaylistImportService(api).match(sourceTrack), candidate);
      api.candidates.removeLast();
      expect(await PlaylistImportService(api).match(sourceTrack), isNull);
    },
  );

  test(
    'legacy title-only imports do not take an unrelated first result',
    () async {
      final api = ImportApi();
      expect(
        await PlaylistImportService(
          api,
        ).match(const ExternalPlaylistTrack(title: '另一个歌名')),
        isNull,
      );
    },
  );

  test('duplicates in destination and source are skipped', () async {
    final api = ImportApi();
    final service = PlaylistImportService(api);
    var result = await service.import(
      listId: '1',
      tracks: [sourceTrack, sourceTrack],
      existingHashes: {},
      onProgress: (_) {},
      shouldCancel: () => false,
    );
    expect(result.added, 1);
    expect(result.duplicates, 1);
    expect(api.added.length, 1);
    result = await service.import(
      listId: '1',
      tracks: [sourceTrack],
      existingHashes: {'hash'},
      onProgress: (_) {},
      shouldCancel: () => false,
    );
    expect(result.added, 0);
    expect(result.duplicates, 1);
  });

  test(
    'failed writes are not reported as imported and do not stop later songs',
    () async {
      final api = ImportApi()..failAdd = true;
      final result = await PlaylistImportService(api).import(
        listId: '1',
        tracks: [sourceTrack, sourceTrack],
        existingHashes: {},
        onProgress: (_) {},
        shouldCancel: () => false,
      );
      expect(result.added, 0);
      expect(result.duplicates, 1);
      expect(result.failed.length, 1);
      expect(result.processed, 2);
    },
  );

  test(
    'concurrent search pool is bounded at 4 workers and writes in batches of 20',
    () async {
      var activeSearches = 0;
      var peakSearches = 0;
      final writeBatches = <int>[];
      final api = _BatchImportApi(
        onSearch: (keywords) async {
          activeSearches++;
          if (activeSearches > peakSearches) peakSearches = activeSearches;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          activeSearches--;
          final title = keywords.split(' ').last;
          return [
            Song(
              id: title,
              hash: 'HASH_$title',
              title: title,
              artist: '歌手',
              duration: const Duration(seconds: 180),
            ),
          ];
        },
        onAdd: (songs) async {
          writeBatches.add(songs.length);
        },
      );

      final tracks = [
        for (var i = 0; i < 45; i++)
          ExternalPlaylistTrack(
            title: 'Track_$i',
            artist: '歌手',
            duration: const Duration(seconds: 180),
          ),
      ];
      final result = await PlaylistImportService(api).import(
        listId: '10',
        tracks: tracks,
        existingHashes: const {},
        onProgress: (_) {},
        shouldCancel: () => false,
      );
      expect(peakSearches, greaterThan(1));
      expect(peakSearches, lessThanOrEqualTo(4));
      expect(writeBatches, [20, 20, 5]);
      expect(result.added, 45);
      expect(result.processed, 45);
    },
  );

  test(
    'PlaylistWriteUnconfirmed marks entire batch as unconfirmed without retrying',
    () async {
      var writeCalls = 0;
      final api = _BatchImportApi(
        onSearch: (keywords) async {
          final title = keywords.split(' ').last;
          return [
            Song(
              id: title,
              hash: 'HASH_$title',
              title: title,
              artist: '歌手',
              duration: const Duration(seconds: 180),
            ),
          ];
        },
        onAdd: (songs) async {
          writeCalls++;
          throw PlaylistWriteUnconfirmed(statusCode: 503);
        },
      );

      final tracks = [
        const ExternalPlaylistTrack(
          title: 'SongA',
          artist: '歌手',
          duration: Duration(seconds: 180),
        ),
        const ExternalPlaylistTrack(
          title: 'SongB',
          artist: '歌手',
          duration: Duration(seconds: 180),
        ),
      ];
      final result = await PlaylistImportService(api).import(
        listId: '10',
        tracks: tracks,
        existingHashes: const {},
        onProgress: (_) {},
        shouldCancel: () => false,
      );
      expect(writeCalls, 1);
      expect(result.added, 0);
      expect(result.failed, isEmpty);
      expect(result.unconfirmed, hasLength(2));
      expect(result.processed, 2);
    },
  );

  test(
    'cancellation via cancelSignal wakes waiting search workers immediately',
    () async {
      final gate = Completer<List<Song>>();
      final cancel = Completer<void>();
      var cancelled = false;
      final api = _BatchImportApi(
        onSearch: (_) => gate.future,
        onAdd: (_) async {},
      );
      final importFuture = PlaylistImportService(api).import(
        listId: '10',
        tracks: const [
          ExternalPlaylistTrack(title: 'A'),
          ExternalPlaylistTrack(title: 'B'),
          ExternalPlaylistTrack(title: 'C'),
          ExternalPlaylistTrack(title: 'D'),
        ],
        existingHashes: const {},
        onProgress: (_) {},
        shouldCancel: () => cancelled,
        cancelSignal: cancel.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      cancelled = true;
      cancel.complete();
      final result = await importFuture.timeout(const Duration(seconds: 1));
      expect(result.processed, 0);
      expect(result.added, 0);
    },
  );

  test('categorizes timeout, network, and API rejection failures', () async {
    final api = _BatchImportApi(
      onSearch: (keywords) async {
        if (keywords.contains('Timeout')) {
          throw TimeoutException('search timeout');
        }
        if (keywords.contains('Network')) {
          throw const SocketException('offline');
        }
        throw ApiException('rejected', statusCode: 400);
      },
      onAdd: (_) async {},
    );
    final result = await PlaylistImportService(api).import(
      listId: '10',
      tracks: const [
        ExternalPlaylistTrack(title: 'Timeout'),
        ExternalPlaylistTrack(title: 'Network'),
        ExternalPlaylistTrack(title: 'ApiErr'),
      ],
      existingHashes: const {},
      onProgress: (_) {},
      shouldCancel: () => false,
    );
    expect(result.failures, hasLength(3));
    expect(result.failures.map((f) => f.reason).toSet(), {
      PlaylistImportFailureReason.timeout,
      PlaylistImportFailureReason.network,
      PlaylistImportFailureReason.apiRejected,
    });
  });

  test(
    'ExternalPlaylistParseResult.fromJson parses structured tracks and stays compatible with legacy songNames',
    () {
      final structured = ExternalPlaylistParseResult.fromJson({
        'sourcePlatform': '网易云音乐',
        'playlistName': '结构化歌单',
        'totalSongCount': 3,
        'tracks': [
          {
            'title': '晴天',
            'artist': '周杰伦',
            'durationMs': 269000,
            'sourceId': 'ne-100',
            'album': '叶惠美',
          },
          {'title': '', 'artist': '无标题'},
          {
            'name': '稻香',
            'artists': [
              {'name': '周杰伦'},
            ],
            'interval': 223,
            'id': 'ne-101',
            'album': {'name': '魔杰座'},
          },
        ],
      });
      expect(structured.tracks, hasLength(2));
      expect(structured.skippedCount, 1);
      expect(structured.tracks[0].artist, '周杰伦');
      expect(
        structured.tracks[0].duration,
        const Duration(milliseconds: 269000),
      );
      expect(structured.tracks[0].sourceId, 'ne-100');
      expect(structured.tracks[0].album, '叶惠美');
      expect(structured.tracks[1].duration, const Duration(seconds: 223));
      expect(structured.tracks[1].sourceId, 'ne-101');
      expect(structured.tracks[1].album, '魔杰座');

      final legacy = ExternalPlaylistParseResult.fromJson({
        'sourcePlatform': '网易云音乐',
        'playlistName': '旧版歌单',
        'songNames': ['晴天', '七里香'],
      });
      expect(legacy.tracks, isEmpty);
      expect(legacy.importTracks.map((t) => t.title), ['晴天', '七里香']);
      expect(legacy.skippedCount, 0);
    },
  );

  test(
    'QqPlaylistService.load preserves sourceId, album, and skippedCount for untitled tracks',
    () async {
      final client = MockClient((_) async {
        return qqPage([
          {
            'mid': 'qq_mid_1',
            'name': '夜曲',
            'interval': 226,
            'album': {'name': '十一月的萧邦'},
            'singer': [
              {'name': '周杰伦'},
            ],
          },
          {
            'mid': 'qq_mid_untitled',
            'name': '   ',
            'interval': 180,
            'singer': [
              {'name': '未知'},
            ],
          },
        ], total: 2);
      });
      final result = await QqPlaylistService(
        client,
      ).load(Uri.parse('https://y.qq.com/n/ryqq_v2/playlist/123'));
      expect(result.tracks, hasLength(1));
      expect(result.tracks.single.sourceId, 'qq_mid_1');
      expect(result.tracks.single.album, '十一月的萧邦');
      expect(result.skippedCount, 1);
    },
  );
}

class _BatchImportApi extends Fake implements MusicApi {
  _BatchImportApi({required this.onSearch, required this.onAdd});

  final Future<List<Song>> Function(String keywords) onSearch;
  final Future<void> Function(List<Song> songs) onAdd;

  @override
  Future<List<Song>> searchSongs(
    String keywords, {
    int page = 1,
    int pageSize = 30,
  }) => onSearch(keywords);

  @override
  Future<void> addSongsToPlaylist(String listId, List<Song> songs) =>
      onAdd(songs);
}
