import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/json_response.dart';
import '../support/no_disk_store.dart';
import '../support/playback.dart';

void main() {
  const a = Song(id: '1', hash: 'HA', title: 'A', artist: '歌手');
  const b = Song(id: '2', hash: 'HB', title: 'B', artist: '歌手');
  const x = Song(id: '3', hash: 'HX', title: 'X', artist: '歌手');
  const login = LoginSession(userId: '7', token: 'test-only');
  late PlaybackRig rig;
  late MusicApi api;
  late List<http.Request> writes;

  testWidgets('定时暂停撤销还在取链的播放意图，用户之后仍可手动起播', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final release = Completer<void>();
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path != '/song/url') return jsonResponse({});
        await release.future;
        return jsonResponse({
          'url': ['https://audio.invalid/A.flac'],
        });
      }),
    );
    addTearDown(client.close);
    final rig = PlaybackRig(MusicApi(client));
    try {
      await rig.player.settingsRestored;
      rig.player.setSleepTimer(Duration.zero);
      final loading = rig.player.playSong(a);
      await tester.pump();
      expect(rig.player.isPreparing, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(rig.player.sleepTimerRemaining, isNull);
      release.complete();
      await advancePlayback(tester, loading);
      expect(rig.audio.playCallCount, 0);
      expect(rig.audio.playing, isFalse);
      await advancePlayback(tester, rig.player.play());
      expect(rig.audio.playing, isTrue);
    } finally {
      await rig.dispose();
    }
  });

  testWidgets('无损预取只返回 128K 且缺少格式，顺播与直接点播都取 320K', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final requested = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path != '/song/url') return jsonResponse({});
        final query = request.url.queryParameters;
        if (query['hash'] == a.hash) {
          return jsonResponse({
            'url': ['https://audio.invalid/a.flac'],
          });
        }
        requested.add(query['quality']!);
        final high = query['quality'] == '320';
        return jsonResponse({
          'url': [
            high
                ? 'https://audio.invalid/high.mp3'
                : 'https://audio.invalid/low',
          ],
          'br': high ? 320000 : 128000,
        });
      }),
    );
    addTearDown(client.close);
    final rig = PlaybackRig(MusicApi(client));
    try {
      await rig.player.settingsRestored;
      await advancePlayback(
        tester,
        rig.player.playSong(a, queue: const [a, b]),
      );
      await tester.pump();
      expect(requested, contains('flac'));
      await advancePlayback(tester, rig.player.next());
      expect(rig.audio.loadedUrl, endsWith('high.mp3'));
      expect(rig.player.activeAudioQuality, AudioQuality.high);
      await advancePlayback(tester, rig.player.playSong(b, queue: const [b]));
      expect(rig.audio.loadedUrl, endsWith('high.mp3'));
      expect(rig.player.audioQuality, AudioQuality.lossless);
    } finally {
      await rig.dispose();
    }
  });

  void mediaTest(String name, Future<void> Function(WidgetTester) run) {
    testWidgets(name, (tester) async {
      SharedPreferences.setMockInitialValues({});
      writes = [];
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.method == 'POST') writes.add(request);
          final hash = request.url.queryParameters['hash'];
          return jsonResponse({
            'status': 1,
            'data': request.url.path == '/song/url'
                ? {
                    'url': ['https://audio.invalid/$hash.mp3'],
                    'hash': hash,
                  }
                : {},
          });
        }),
      );
      api = MusicApi(client)..setSession(login);
      rig = PlaybackRig(api);
      try {
        await rig.player.settingsRestored;
        await advancePlayback(
          tester,
          rig.player.playSong(a, queue: const [a, b]),
        );
        await run(tester);
      } finally {
        await rig.dispose();
        client.close();
      }
    });
  }

  mediaTest('系统队列点播 X 后接续 B，回退仍能找到 X，定位到达引擎', (tester) async {
    final player = rig.player;
    final media = rig.handler;
    final before = player.seekRevision;
    await media.seek(const Duration(seconds: 30));
    expect(player.seekRevision, before + 1);
    expect(rig.audio.lastSeekTarget, const Duration(seconds: 30));

    await player.addToQueue(x);
    expect(media.queue.value.map((item) => item.title), ['A', 'X', 'B']);
    await advancePlayback(tester, media.skipToQueueItem(1));
    expect(player.currentSong?.hash, x.hash);
    expect(rig.audio.loadedUrl, endsWith('/HX.mp3'));
    expect(player.pendingSongs, isEmpty);
    await advancePlayback(tester, media.skipToNext());
    expect(media.mediaItem.value?.title, 'B');
    await advancePlayback(tester, media.skipToPrevious());
    expect(media.mediaItem.value?.title, 'X');
    await advancePlayback(tester, media.skipToQueueItem(2));
    expect(rig.audio.loadedUrl, endsWith('/HB.mp3'));
    expect(player.queue, [a, b]);
  });

  mediaTest('切到 B 失败，通知显示 A，实际收藏请求和本机收藏均为 A', (tester) async {
    final auth = AuthController(api, CacheService(store: NoDiskStore()))
      ..session = login
      ..playlists = const [
        PlaylistSummary(id: 'liked', title: '我喜欢', listId: '42'),
      ];
    addTearDown(auth.dispose);
    final media = rig.handler;
    media.attachFavoriteControl(
      isFavorite: auth.isLiked,
      onToggle: auth.toggleLike,
    );
    bool hasFavorite() => media.playbackState.value.controls.any(
      (control) => control.customAction?.name == 'toggleFavorite',
    );
    rig.audio.failNextSetUrl = true;
    await advancePlayback(tester, rig.player.playQueueAt(1));
    expect(rig.player.currentSong, b);
    expect(rig.player.errorMessage, contains('load failed'));
    expect(media.mediaItem.value?.title, 'A');
    expect(media.loadedSong, a);
    expect(hasFavorite(), isTrue);
    await media.customAction('toggleFavorite');
    final request = writes.single;
    expect(request.url.path, '/playlist/tracks/add');
    expect(request.headers['x-kg-session-id'], login.token);
    final payload = jsonDecode(request.body);
    expect(payload['listId'], '42');
    expect(payload['songs'].single['hash'], 'HA');
    expect(auth.isLiked(a), isTrue);
    expect(auth.isLiked(b), isFalse);

    const external = Song(
      id: '9',
      hash: 'ne_9',
      source: SongSource.netease,
      title: '其他音源',
      artist: '歌手',
    );
    await media.loadSong(
      song: external,
      url: 'https://audio.invalid/9.mp3',
      queueSongs: const [external],
      queueIndex: 0,
    );
    expect(media.mediaItem.value?.title, external.title);
    expect(hasFavorite(), isFalse);
    await media.customAction('toggleFavorite');
    expect(writes, hasLength(1));
  });
}
