import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/main.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/json_response.dart';
import '../support/no_disk_store.dart';
import '../support/playback.dart';

// 只记录进入根应用收藏回调的歌曲，守卫和写入均由应用执行。
class _ObservedMedia extends MusicAudioHandler {
  _ObservedMedia({required super.player});

  final toggles = <Song>[];

  @override
  void attachFavoriteControl({
    required bool Function(Song) isFavorite,
    required Future<void> Function(Song) onToggle,
  }) {
    super.attachFavoriteControl(
      isFavorite: isFavorite,
      onToggle: (song) {
        toggles.add(song);
        return onToggle(song);
      },
    );
  }
}

const login = LoginSession(userId: '7', token: 'test-only');

// 仅延迟音频文件预检。装入时再次检查同一个文件，歌词读取同名 LRC。
class _LocalFile extends Fake implements File {
  _LocalFile(this.path, [this.ready]);

  @override
  final String path;
  final Completer<bool>? ready;
  bool checked = false;

  @override
  Future<bool> exists() {
    checked = true;
    return ready?.future ?? Future.value(true);
  }

  @override
  Future<int> length() async => (await readAsBytes()).length;

  @override
  Future<Uint8List> readAsBytes() async =>
      Uint8List.fromList(utf8.encode('[00:00.00]C'));

  Future<void> select(Future<void> Function() play) => IOOverrides.runZoned(
    play,
    createFile: (name) => name == path ? this : _LocalFile(name),
  );
}

class _PlaybackApp {
  _PlaybackApp(this.tester);
  final WidgetTester tester;
  final audio = ControllableAudioPlayer();
  late final media = _ObservedMedia(player: audio);
  late final AppShell shell;
  final urls = <String?>[];
  final favorites = <String>[];
  final favoriteRequests = <http.Request>[];
  final liked = <String>{};
  final updates = <Map<Object?, Object?>>[];
  final urlGates = <String, Completer<void>>{};
  Completer<void>? addGate;
  int lookups = 0;
  static const fileIds = {'HA': '901', 'HB': '902', 'HX': '903', 'HC': '905'};

  // 取链（含预取）、引擎加载尝试、播放调用。收藏读写另计。
  (int, int, int) get calls =>
      (urls.length, audio.loadAttempts.length, audio.playCallCount);

  Future<void> play(Future<void> operation) =>
      advancePlayback(tester, operation);

  void checkMedia(Song song, List<Song> queue, int index) {
    expect(audio.loadedUrl, endsWith('/${song.hash}.flac'));
    expect(media.loadedSong, song);
    expect(media.publishedSong, song);
    expect(shell.player.systemMediaSong, song);
    expect(media.mediaItem.value?.title, song.title);
    expect(media.mediaItem.value?.id, song.hash);
    expect(media.queue.value.map((item) => item.id), queue.map((s) => s.hash));
    expect(media.playbackState.value.queueIndex, index);
    expect(media.queue.value[index].id, song.hash);
  }

  Future<void> toggle(Song song) async {
    final adding = !shell.auth.isLiked(song);
    final before = calls;
    final writes = favorites.length;
    final reads = lookups;
    expect(media.toggles, hasLength(writes));
    await media.customAction('toggleFavorite');
    await tester.pump(const Duration(milliseconds: 120));
    expect(media.toggles, hasLength(writes + 1));
    expect(media.toggles.last, song);
    expect(favorites, hasLength(writes + 1));
    expect(
      favorites.last,
      adding ? 'add 42 ${song.hash}' : 'del 42 ${fileIds[song.hash]}',
    );
    expect(lookups, reads + (adding ? 0 : 1));
    expect(shell.auth.isLiked(song), adding);
    expect(liked.contains(song.hash), adding);
    expect(updates.last['title'], song.title);
    expect(updates.last['liked'], adding);
    expect(calls, before);
  }

  Future<void> run(Future<void> Function(_PlaybackApp) test) async {
    SharedPreferences.setMockInitialValues({
      'ka_music_user_id': login.userId!,
      'ka_music_token': login.token!,
      'settings.auto_claim_vip_enabled': false,
    });
    const session = MethodChannel('com.ryanheise.audio_session');
    final messenger = tester.binding.defaultBinaryMessenger;
    // 根应用只使用隔离偏好，启动时不访问宿主下载和缓存目录。
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(paths, (call) async {
      throw MissingPluginException(call.method);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    messenger.setMockMethodCallHandler(session, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(session, null));
    const widget = MethodChannel(WidgetSyncService.channelName);
    messenger.setMockMethodCallHandler(widget, (call) async {
      if (call.method == 'update') {
        updates.add(call.arguments as Map<Object?, Object?>);
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(widget, null));
    final client = ApiClient(
      client: MockClient((request) async {
        final query = request.url.queryParameters;
        switch (request.url.path) {
          case '/login/token':
            return jsonResponse({'userid': login.userId, 'token': login.token});
          case '/user/playlist':
            return jsonResponse({
              'info': [
                {
                  'name': '我喜欢',
                  'listid': '42',
                  'global_collection_id': 'liked',
                },
              ],
            });
          case '/playlist/track/all':
            if (favorites.isNotEmpty) {
              favoriteRequests.add(request);
              lookups++;
            }
            return jsonResponse({
              'songs': [
                for (final hash in liked)
                  {'hash': hash, 'fileid': fileIds[hash]},
              ],
            });
          case '/song/url':
            final hash = query['hash'];
            urls.add(hash);
            await urlGates[hash]?.future;
            return jsonResponse({
              'url': ['https://audio.invalid/$hash.flac'],
            });
          case '/playlist/tracks/add':
          case '/playlist/tracks/del':
            favoriteRequests.add(request);
            if (request.url.path.endsWith('/add')) {
              final data = jsonDecode(request.body);
              final hash = data['songs'].single['hash'] as String;
              liked.add(hash);
              favorites.add('add ${data['listId']} $hash');
              await addGate?.future;
            } else {
              liked.removeWhere((hash) => fileIds[hash] == query['fileids']);
              favorites.add('del ${query['listid']} ${query['fileids']}');
            }
        }
        return jsonResponse({'status': 1, 'data': {}});
      }),
    );
    final theme = ThemeController();
    addTearDown(theme.dispose);
    try {
      await tester.pumpWidget(
        KaMusicApp(
          client: client,
          api: MusicApi(client),
          audioHandler: media,
          themeController: theme,
        ),
      );
      await tester.pumpAndSettle();
      shell = tester.widget<AppShell>(find.byType(AppShell));
      expect(shell.auth.likedPlaylist?.listId, '42');
      expect(shell.auth.session?.userId, login.userId);
      await test(this);
      for (final request in favoriteRequests) {
        expect(request.headers['x-kg-session-id'], login.token);
        if (request.url.path == '/playlist/track/all') {
          expect(request.method, 'GET');
          expect(request.url.queryParameters['id'], 'liked');
        } else {
          expect(request.method, 'POST');
        }
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
    }
  }
}

void _appTest(String name, Future<void> Function(_PlaybackApp) run) {
  testWidgets(
    name,
    (tester) => _PlaybackApp(tester).run(run),
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}

void main() {
  const a = Song(id: '1', hash: 'HA', title: 'A', artist: '歌手');
  const b = Song(id: '2', hash: 'HB', title: 'B', artist: '歌手');
  const x = Song(id: '3', hash: 'HX', title: 'X', artist: '歌手');
  const y = Song(id: '4', hash: 'HY', title: 'Y', artist: '歌手');
  const c = Song(id: '5', hash: 'HC', title: 'C', artist: '歌手');
  const z = Song(id: '6', hash: 'HZ', title: 'Z', artist: '歌手');
  const d = Song(id: '7', hash: 'HD', title: 'D', artist: '歌手');
  late PlaybackRig rig;
  late MusicApi api;
  late List<http.Request> writes;
  late Completer<http.Response> stationResponse;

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

  void mediaTest(
    String name,
    Future<void> Function(WidgetTester) run, {
    List<Song> source = const [a, b],
  }) {
    testWidgets(name, (tester) async {
      SharedPreferences.setMockInitialValues({});
      writes = [];
      stationResponse = Completer<http.Response>();
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.method == 'POST') writes.add(request);
          if (request.url.path == '/fm/songs') return stationResponse.future;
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
        await advancePlayback(tester, rig.player.playSong(a, queue: source));
        await run(tester);
      } finally {
        await rig.dispose();
        client.close();
      }
    });
  }

  const localC = Song(
    id: '/isolated/C.mp3',
    hash: 'HC',
    title: 'C',
    artist: '歌手',
    source: SongSource.local,
  );

  group('电台与选曲', () {
    const station = FmStation(id: '42', name: '测试电台', type: 2);
    http.Response batch() => jsonResponse([
      {
        'songs': [
          {'hash': 'HX', 'audio_name': 'X', 'author_name': '歌手'},
        ],
      },
    ]);

    mediaTest('系统点选 C 已起播，迟到的电台不得替换队列', (tester) async {
      final p = rig.player;
      final fm = p.playFmStation(station, isMounted: () => true);
      await advancePlayback(tester, rig.handler.skipToQueueItem(2));
      expect(rig.handler.publishedSong, same(c));
      expect(rig.audio.playing, isTrue);
      stationResponse.complete(batch());
      final result = await fm;
      await advancePlayback(tester, result?.playback ?? Future<void>.value());
      expect(p.currentSong?.hash, 'HC');
      expect(p.queue, [a, b, c]);
      expect(rig.handler.queue.value.map((i) => i.id), ['HA', 'HB', 'HC']);
      expect(rig.handler.mediaItem.value?.id, 'HC');
      expect(rig.audio.playCallCount, 2);
      expect(result, isNull);
    }, source: const [a, b, c]);

    for (final system in [true, false]) {
      for (final back in [true, false]) {
        final action = '${system ? "系统" : "深链"}${back ? "上一首" : "下一首"}';
        mediaTest('$action后，迟到的电台批次不得替换新曲', (tester) async {
          final p = rig.player;
          final fm = p.playFmStation(station, isMounted: () => true);
          await advancePlayback(
            tester,
            system
                ? (back
                      ? rig.handler.skipToPrevious()
                      : rig.handler.skipToNext())
                : DeepLinkService.handleLink(
                    'kgka://control?action=${back ? "prev" : "next"}',
                    player: p,
                    api: api,
                  ),
          );
          final target = back ? c : b;
          expect(p.currentSong, same(target));
          stationResponse.complete(batch());
          expect(await fm, isNull);
          expect(rig.handler.publishedSong, same(target));
          expect(rig.audio.playCallCount, 2);
        }, source: const [a, b, c]);
      }
    }

    mediaTest('私人 FM 取得播放权，迟到的电台批次不得替换它', (tester) async {
      final p = rig.player;
      final fm = p.playFmStation(station, isMounted: () => true);
      expect(
        await advancePlayback(tester, p.startPersonalFm(initialSongs: [b])),
        isTrue,
      );
      stationResponse.complete(batch());
      expect(await fm, isNull);
      expect(p.isPersonalFmActive, isTrue);
      expect(rig.handler.publishedSong, same(b));
      expect(rig.audio.playCallCount, 2);
    });

    mediaTest('系统下一首等待放行时启动私人 FM，旧切歌不再接管', (tester) async {
      final skip = rig.handler.skipToNext();
      final fm = rig.player.startPersonalFm(initialSongs: [c]);
      await advancePlayback(tester, skip);
      expect(await advancePlayback(tester, fm), isTrue);
      expect(rig.handler.publishedSong, same(c));
      expect(rig.audio.playCallCount, 2);
    });

    mediaTest('自动续播不撤销等待中的电台', (tester) async {
      final fm = rig.player.playFmStation(station, isMounted: () => true);
      rig.audio.emitCompleted();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(rig.handler.publishedSong, same(b));
      stationResponse.complete(batch());
      await advancePlayback(tester, (await fm)!.playback);
      expect(rig.handler.publishedSong?.hash, 'HX');
      expect(rig.audio.playing, isTrue);
    });

    for (final system in [true, false]) {
      mediaTest('${system ? "系统" : "应用"}点选本地 C，预检期间旧电台响应不得抢播', (tester) async {
        final p = rig.player;
        final fm = p.playFmStation(station, isMounted: () => true);
        final ready = Completer<bool>();
        final file = _LocalFile(localC.id, ready);
        final select = file.select(
          () => system ? rig.handler.skipToQueueItem(2) : p.playSong(localC),
        );
        await tester.pump();
        expect(file.checked, isTrue);
        stationResponse.complete(batch());
        final result = await fm;
        ready.complete(true);
        await advancePlayback(tester, select);
        expect(p.currentSong?.hash, 'HC');
        expect(rig.audio.loadedUrl, localC.id);
        expect(rig.handler.publishedSong, same(localC));
        expect(rig.audio.loadAttempts, hasLength(2));
        expect(result, isNull);
      }, source: const [a, b, localC]);
    }

    mediaTest('本地 C 预检期间切换 A 音质不使 C 失效', (tester) async {
      final p = rig.player;
      final ready = Completer<bool>();
      final file = _LocalFile(localC.id, ready);
      final select = file.select(() => rig.handler.skipToQueueItem(2));
      await tester.pump();
      expect(file.checked, isTrue);

      await advancePlayback(
        tester,
        p.setAudioQuality(AudioQuality.high, reloadCurrent: true),
      );
      expect(rig.handler.publishedSong, same(a));
      expect(rig.audio.loadAttempts, hasLength(2));
      ready.complete(true);
      await advancePlayback(tester, select);
      expect(p.currentSong?.hash, 'HC');
      expect(rig.handler.publishedSong, same(localC));
      expect(rig.audio.loadedUrl, localC.id);
      expect(rig.audio.playing, isTrue);
      expect(rig.audio.playCallCount, 3);
    }, source: const [a, b, localC]);

    for (final pause in [true, false]) {
      mediaTest('本地 C 预检时${pause ? "暂停" : "编辑队列"}仍撤销选曲', (tester) async {
        final ready = Completer<bool>();
        final file = _LocalFile(localC.id, ready);
        final select = file.select(() => rig.handler.skipToQueueItem(2));
        await tester.pump();
        expect(file.checked, isTrue);
        if (pause) {
          await rig.handler.pause();
        } else {
          await rig.player.addToQueue(x);
        }
        ready.complete(true);
        await advancePlayback(tester, select);
        expect(rig.handler.publishedSong, same(a));
        expect(rig.audio.loadAttempts, hasLength(1));
        expect(rig.audio.playing, !pause);
      }, source: const [a, b, localC]);
    }

    mediaTest('电台点击立即撤销旧本地预检，即使取歌为空', (tester) async {
      final p = rig.player;
      final ready = Completer<bool>();
      final file = _LocalFile(localC.id, ready);
      final select = file.select(() => p.playSong(localC));
      expect(file.checked, isTrue);
      final fm = p.playFmStation(station, isMounted: () => true);
      ready.complete(true);
      await advancePlayback(tester, select);
      stationResponse.complete(jsonResponse([]));
      expect((await fm)?.songs, isEmpty);
      expect(rig.handler.publishedSong, same(a));
      expect(rig.audio.loadAttempts, hasLength(1));
    });

    mediaTest('取歌期间切换音质不撤销电台', (tester) async {
      final p = rig.player;
      final fm = p.playFmStation(station, isMounted: () => true);
      await advancePlayback(
        tester,
        p.setAudioQuality(AudioQuality.high, reloadCurrent: true),
      );
      expect(rig.audio.loadAttempts, hasLength(2));
      stationResponse.complete(batch());
      final result = await fm;
      await advancePlayback(tester, result!.playback);
      expect(rig.handler.publishedSong?.hash, 'HX');
      expect(rig.audio.playing, isTrue);
    });

    for (final outcome in ['无预览且为空', '取歌失败', '页面卸载', '新曲可播']) {
      mediaTest('待播 B 稳定前点击电台，$outcome', (tester) async {
        final p = rig.player;
        await p.addToQueue(b);
        final next = p.next();
        await tester.pump();
        expect(rig.audio.playing, isTrue);
        expect(rig.handler.publishedSong, same(b));
        expect(p.pendingSongs, [b]);
        expect((await p.getPlaybackStats()).totalPlays, 1);
        var mounted = true;
        final fm = p.playFmStation(station, isMounted: () => mounted);
        await tester.pump();
        switch (outcome) {
          case '取歌失败':
            stationResponse.complete(jsonResponse({}, statusCode: 400));
            await expectLater(fm, throwsA(isA<ApiException>()));
          case '无预览且为空':
            stationResponse.complete(jsonResponse([]));
            expect((await fm)?.songs, isEmpty);
          case '页面卸载':
            mounted = false;
            stationResponse.complete(batch());
            expect(await fm, isNull);
          case '新曲可播':
            stationResponse.complete(batch());
            await advancePlayback(tester, (await fm)!.playback);
        }
        await advancePlayback(tester, next);
        final replaced = outcome == '新曲可播';
        final title = replaced ? 'X' : 'B';
        expect(rig.audio.playing, isTrue);
        expect(rig.handler.mediaItem.value?.id, 'H$title');
        final history = await p.getPlaybackHistory();
        final stats = await p.getPlaybackStats();
        expect(
          (
            history.map((s) => s.title).join(),
            stats.songPlayCount['kugou:h${title.toLowerCase()}'],
            p.pendingSongs.length,
          ),
          ('${title}A', 1, 0),
        );
        if (!replaced) {
          await advancePlayback(tester, rig.handler.skipToNext());
          expect(rig.handler.publishedSong, same(c));
          expect((await p.getPlaybackStats()).songPlayCount['kugou:hb'], 1);
        }
      }, source: const [a, c]);
    }
  });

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

  for (final (scope, newSource) in const [
    ('同一来源', null),
    ('跨来源', [b]),
    ('跨来源仍含 A', [b, a]),
  ]) {
    final crossSource = newSource != null;
    _appTest('$scope · 切源失败后编辑待播，系统队列和收藏仍对应 A', (app) async {
      final tester = app.tester;
      final shell = app.shell;
      final media = app.media;
      final audio = app.audio;
      final player = shell.player;
      final urls = app.urls;
      final favorites = app.favorites;
      final updates = app.updates;

      final source = crossSource ? const [x, a] : const [a, b];
      await advancePlayback(tester, player.playSong(a, queue: source));
      if (!crossSource) await player.addToQueue(x);
      final oldQueue = media.queue.value;
      final oldItem = media.mediaItem.value;
      final oldIndex = media.playbackState.value.queueIndex;
      expect(oldIndex, crossSource ? 1 : 0);
      expect(
        oldQueue.map((item) => item.title),
        crossSource ? ['X', 'A'] : ['A', 'X', 'B'],
      );
      expect(media.publishedSong, a);
      expect(media.mediaItem.value?.title, 'A');

      audio.failNextSetUrl = true;
      await advancePlayback(
        tester,
        crossSource
            ? player.playSong(b, queue: newSource)
            : player.playQueueAt(1),
      );
      expect(player.currentSong, b);
      expect(player.currentIndex, crossSource ? 0 : 1);
      expect(player.errorMessage, contains('load failed'));
      expect(media.loadedSong, a);
      expect(media.publishedSong, a);
      expect(media.mediaItem.value?.title, 'A');
      expect(media.queue.value, same(oldQueue));
      expect(media.playbackState.value.queueIndex, oldIndex);
      final beforeEdit = List.of(urls);
      expect(beforeEdit, [a.hash, if (crossSource) x.hash, b.hash]);
      if (!crossSource) {
        await media.customAction('toggleFavorite');
        expect(favorites, ['add 42 HA']);
        expect(shell.auth.isLiked(a), isTrue);
      }
      expect(await player.addToQueue(y), isTrue);
      await media.customAction('toggleFavorite');
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.currentSong, b);
      expect(find.text('B\n歌手', findRichText: true), findsOneWidget);
      expect(player.errorMessage, contains('load failed'));
      expect(player.queue, newSource ?? source);
      expect(player.pendingSongs, crossSource ? [y] : [x, y]);
      expect(audio.loadedUrl, endsWith('/HA.flac'));
      expect(media.loadedSong, a);
      expect(audio.loadAttempts, [endsWith('/HA.flac'), endsWith('/HB.flac')]);
      expect(audio.playCallCount, 1);
      expect(urls, beforeEdit);
      expect(
        {
          '系统曲目': media.publishedSong?.title,
          '标题': media.mediaItem.value?.title,
          '队列': media.queue.value.map((item) => item.title).toList(),
          '索引': media.playbackState.value.queueIndex,
          '收藏回调': media.toggles.map((song) => song.title).toList(),
          '收藏请求': favorites,
        },
        {
          '系统曲目': 'A',
          '标题': 'A',
          '队列': crossSource ? ['X', 'A'] : ['A', 'X', 'Y', 'B'],
          '索引': oldIndex,
          '收藏回调': crossSource ? ['A'] : ['A', 'A'],
          '收藏请求': ['add 42 HA', if (!crossSource) 'del 42 901'],
        },
        reason: '取链 $urls',
      );
      if (crossSource) {
        expect(media.queue.value, same(oldQueue));
        expect(media.mediaItem.value, same(oldItem));
      }
      expect(media.queue.value[oldIndex!].id, a.hash);
      expect(player.systemMediaSong, a);
      expect(updates.last['title'], 'A');
      expect(updates.last['liked'], crossSource);
      expect(app.lookups, crossSource ? 0 : 1);
      expect(shell.auth.isLiked(a), crossSource);
      expect(shell.auth.isLiked(b), isFalse);

      // 只有主动重试并成功加载 B，系统才切到 B。原有待播仍在。
      await advancePlayback(tester, media.play());
      expect(player.errorMessage, isNull);
      expect(media.loadedSong, b);
      expect(media.publishedSong, b);
      expect(media.mediaItem.value?.title, 'B');
      expect(media.playbackState.value.queueIndex, crossSource ? 0 : 1);
      expect(media.queue.value.map((item) => item.title), [
        if (!crossSource) 'A',
        'B',
        if (!crossSource) 'X',
        'Y',
        if (newSource?.contains(a) == true) 'A',
      ]);
      expect(player.pendingSongs, crossSource ? [y] : [x, y]);
      expect(audio.loadAttempts, hasLength(3));
      expect(audio.playCallCount, 2);
    });
  }

  for (final action in ['仅暂停', '系统播放', '应用播放', '系统播放后再暂停']) {
    _appTest('B 取链中暂停 · $action，装入后遵守最后一次操作', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a]));
      final gate = app.urlGates[b.hash] = Completer<void>();
      final loading = p.playSong(b, queue: const [a, b]);
      await app.tester.pump();
      expect(app.urls.last, b.hash);
      expect(p.currentSong, b);
      await app.media.pause();
      if (action == '应用播放') {
        await app.play(p.play());
      } else if (action != '仅暂停') {
        await app.play(app.media.play());
      }
      if (action == '系统播放后再暂停') await app.media.pause();
      expect(app.audio.playing, isFalse);
      expect(app.audio.playCallCount, 1);
      app.checkMedia(a, [a], 0);

      gate.complete();
      await app.play(loading);
      app.checkMedia(b, [a, b], 1);
      expect(app.urls.where((hash) => hash == b.hash), hasLength(1));
      final resume = action == '系统播放' || action == '应用播放';
      expect(app.audio.playing, resume);
      expect(app.audio.playCallCount, resume ? 2 : 1);
      if (resume) expect(p.debugPlaybackGuard.lastPause, isNull);
    });
  }

  mediaTest('B 装入前系统播放通过检查，随后永久失焦仍不得起播', (tester) async {
    final gate = rig.audio.nextLoad = Completer<void>();
    final loading = rig.player.playQueueAt(1);
    await tester.pump();
    expect(rig.audio.nextLoad, isNull);
    await rig.handler.pause();
    await advancePlayback(tester, rig.handler.play());
    rig.session.interruptions.add(
      AudioInterruptionEvent(true, AudioInterruptionType.unknown),
    );
    gate.complete();
    await advancePlayback(tester, loading);
    expect(rig.handler.loadedSong, b);
    expect(rig.audio.playCallCount, 1);
    expect(rig.audio.playing, isFalse);
  });

  for (final outcome in ['暂停', '装入失败', '取链失败']) {
    _appTest('B 取链中切档 · $outcome后重启仍选中 B', (app) async {
      final fail = outcome != '暂停';
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a]));
      await app.tester.pump(const Duration(milliseconds: 600));
      expect((await PlaybackStateStore().readQueue()).song?.hash, a.hash);

      final original = app.urlGates[b.hash] = Completer<void>();
      final loading = p.playSong(b, queue: const [a, b]);
      await app.tester.pump();
      expect(app.urls.last, b.hash);
      final replacement = app.urlGates[b.hash] = Completer<void>();
      final reload = p.setAudioQuality(AudioQuality.high, reloadCurrent: true);
      await app.tester.pump();
      expect(app.urls.where((hash) => hash == b.hash), hasLength(2));
      expect(app.audio.playing, isTrue);
      if (outcome == '装入失败') {
        app.audio.failNextSetUrl = true;
      } else if (!fail) {
        await p.pause();
      }
      if (outcome == '取链失败') {
        replacement.completeError(ApiException('切档取链失败'));
      } else {
        replacement.complete();
      }
      await app.play(reload);
      expect(app.audio.playing, isFalse);
      if (outcome == '取链失败') {
        expect(app.audio.loadAttempts, hasLength(1));
        expect(app.media.loadedSong, same(a));
      }
      original.complete();
      await app.play(loading);
      expect(p.currentSong, b);
      expect(p.errorMessage, switch (outcome) {
        '装入失败' => contains('load failed'),
        '取链失败' => contains('切档取链失败'),
        _ => isNull,
      });
      expect(app.media.publishedSong, fail ? a : b);
      expect(app.audio.playCallCount, 1);
      expect(app.audio.playing, isFalse);

      // 在旧播放器退出前读回，避免退出保存掩盖定时保存缺失。
      await app.tester.pump(const Duration(milliseconds: 600));
      final restarted = PlaybackRig(app.shell.api);
      try {
        await restarted.player.settingsRestored;
        expect(await restarted.player.restoreQueueState(), isTrue);
        expect(restarted.player.currentSong?.hash, b.hash);
        expect(restarted.player.queue.map((song) => song.hash), [
          a.hash,
          b.hash,
        ]);
        expect(restarted.player.currentIndex, 1);
      } finally {
        await restarted.dispose();
      }
    });
  }

  _appTest('私人 FM 首曲取链中系统暂停，回滚普通队列并解除切歌静音', (app) async {
    final player = app.shell.player;
    await app.play(player.playSong(a, queue: const [a, c]));
    final volume = app.audio.volume;
    final gate = app.urlGates[b.hash] = Completer<void>();
    final fm = player.startPersonalFm(initialSongs: [b]);
    await app.tester.pump();
    expect(app.urls.last, b.hash);
    expect(app.audio.volume, 0);
    await app.media.pause();
    gate.complete();
    expect(await advancePlayback(app.tester, fm), isFalse);
    expect(player.queue, [a, c]);
    expect(player.currentSong, a);
    expect((player.isPersonalFmActive, app.audio.volume), (false, volume));
    expect(app.audio.playing, isFalse);
    expect(app.audio.playCallCount, 1);
  });

  testWidgets('暂停 A 时私人 FM 取歌，切换音质不得继承未接管的 FM 起播意图', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final fmResponse = Completer<http.Response>();
    final client = ApiClient(
      client: MockClient((request) async {
        switch (request.url.path) {
          case '/personal/fm':
            return fmResponse.future;
          case '/song/url':
            final hash = request.url.queryParameters['hash'];
            return jsonResponse({
              'url': ['https://audio.invalid/$hash.flac'],
            });
          default:
            return jsonResponse({});
        }
      }),
    );
    final api = MusicApi(client)..setSession(login);
    final rig = PlaybackRig(api);
    try {
      await rig.player.settingsRestored;
      await advancePlayback(tester, rig.player.playSong(a, queue: const [a]));
      await rig.player.pause();
      final fm = rig.player.startPersonalFm();
      await tester.pump();
      expect(rig.player.isLoadingPersonalFm, isTrue);
      await advancePlayback(
        tester,
        rig.player.setAudioQuality(AudioQuality.high, reloadCurrent: true),
      );
      expect(rig.audio.loadAttempts, hasLength(2));
      expect(rig.handler.publishedSong, same(a));
      expect(rig.audio.playCallCount, 1);
      expect(rig.audio.playing, isFalse);
      fmResponse.complete(jsonResponse({'song_list': []}));
      expect(await fm, isFalse);
      expect(rig.audio.playing, isFalse);
    } finally {
      await rig.dispose();
      client.close();
    }
  });

  group('P2-B', () {
    for (final (scope, target) in const [
      ('同源', null),
      ('跨源', [b]),
      ('跨源含 A', [b, a]),
    ]) {
      final cross = target != null;
      _appTest('$scope · 失败后连续编辑、清空、重试并重新同步', (app) async {
        final p = app.shell.player;
        final media = app.media;
        final source = cross ? const [x, a] : const [a, b, c];
        await app.play(p.playSong(a, queue: source));
        if (!cross) {
          await p.addToQueue(x);
          await p.addToQueue(y);
        }
        app.audio.failNextSetUrl = true;
        await app.play(cross ? p.playSong(b, queue: target) : p.playQueueAt(1));
        final before = app.calls;
        expect(before, (cross ? 3 : 2, 2, 1));
        expect(app.urls, ['HA', if (cross) 'HX', 'HB']);
        final original = media.queue.value;
        Future<void> check(
          List<Song> visible,
          List<Song> pending,
          List<Song> published,
        ) async {
          expect(p.currentSong, b);
          expect(p.currentIndex, visible.indexOf(b));
          expect(p.errorMessage, contains('load failed'));
          expect(p.queue, visible);
          expect(p.pendingSongs, pending);
          expect(app.calls, before);
          app.checkMedia(a, cross ? source : published, cross ? 1 : 0);
          if (cross) expect(media.queue.value, same(original));
          await app.toggle(a);
          expect(find.text('B\n歌手', findRichText: true), findsOneWidget);
          expect(app.shell.auth.isLiked(b), isFalse);
        }

        final selected = target ?? source;
        if (cross) {
          await p.addToQueue(y);
          await check(selected, [y], source);
        }
        await p.addToQueue(z);
        await check(selected, [if (!cross) x, y, z], [a, x, y, z, b, c]);
        await p.movePending(p.pendingSongs.length - 1, 0);
        await check(selected, [z, if (!cross) x, y], [a, z, x, y, b, c]);
        await p.removePendingAt(1);
        await check(selected, [z, if (!cross) y], [a, z, y, b, c]);
        if (!cross) {
          await p.removeQueueAt(2);
          await check([a, b], [z, y], [a, z, y, b]);
        }
        final lastValid = media.queue.value;
        if (selected.contains(a)) {
          await p.removeQueueAt(p.queue.indexOf(a));
          await check([b], [z, if (!cross) y], [a, z, y, b]);
          expect(media.queue.value, same(lastValid));
        }
        await p.clearUpcoming();
        await check([b], [], [a, z, y, b]);
        expect(media.queue.value, same(lastValid));
        await p.addToQueue(y);
        await check([b], [y], [a, z, y, b]);
        media.resyncMediaSession();
        app.checkMedia(a, cross ? source : [a, z, y, b], cross ? 1 : 0);
        await app.play(media.play());
        expect(p.errorMessage, isNull);
        expect(p.queue, [b]);
        expect(p.pendingSongs, [y]);
        app.checkMedia(b, [b, y], 0);
        expect(app.calls, (before.$1 + 2, 3, 2));
        expect(app.urls, ['HA', if (cross) 'HX', 'HB', 'HB', 'HY']);
        await app.toggle(b);
        await p.addToQueue(z);
        app.checkMedia(b, [b, y, z], 0);
        expect(app.calls, (before.$1 + 2, 3, 2));
      });
    }

    for (final cross in [false, true]) {
      for (final fail in [false, true]) {
        _appTest('引擎加载中增删排序，跨源=$cross，失败=$fail', (app) async {
          final p = app.shell.player;
          final media = app.media;
          final source = cross ? const [x, a] : const [a, b, c];
          await app.play(p.playSong(a, queue: source));
          final gate = app.audio.nextLoad = Completer<void>();
          final loading = cross
              ? p.playSong(b, queue: const [b, a])
              : p.playQueueAt(1);
          await app.tester.pump();
          expect(app.audio.loadAttempts.last, endsWith('/HB.flac'));
          final before = app.calls;
          expect(before, (cross ? 3 : 2, 2, 1));
          await p.addToQueue(y);
          await p.addToQueue(z);
          await p.movePending(1, 0);
          await p.removePendingAt(1);
          expect(p.queue, cross ? [b, a] : source);
          expect(p.pendingSongs, [z]);
          expect(p.isPreparing, isTrue);
          expect(app.calls, before);
          final prior = cross ? source : [a, z, b, c];
          app.checkMedia(a, prior, cross ? 1 : 0);
          final published = <List<String>>[];
          final sub = media.queue.listen(
            (q) => published.add(q.map((s) => s.title).toList()),
          );
          addTearDown(sub.cancel);
          app.audio.failNextSetUrl = fail;
          gate.complete();
          await app.play(loading);
          if (fail) {
            expect(p.errorMessage, contains('load failed'));
            expect(app.calls, before);
            app.checkMedia(a, prior, cross ? 1 : 0);
            expect(published, hasLength(1));
            await app.play(media.play());
          }
          final expected = cross ? [b, z, a] : [a, b, z, c];
          expect(p.currentSong, b);
          expect(p.errorMessage, isNull);
          expect(p.pendingSongs, [z]);
          app.checkMedia(b, expected, cross ? 0 : 1);
          expect(published.skip(1), [expected.map((s) => s.title).toList()]);
          expect(app.calls, (before.$1 + (fail ? 2 : 1), fail ? 3 : 2, 2));
          media.resyncMediaSession();
          app.checkMedia(b, expected, cross ? 0 : 1);
        });
      }
    }

    _appTest('换源加载中系统暂停，删除前项并编辑后按最新索引发布，不自动起播', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [x, a]));
      final gate = app.audio.nextLoad = Completer<void>();
      final loading = p.playSong(b, queue: const [c, b, a]);
      await app.tester.pump();
      expect(app.audio.loadAttempts.last, endsWith('/HB.flac'));
      await app.media.pause();
      await p.removeQueueAt(0);
      await p.addToQueue(y);
      app.checkMedia(a, [x, a], 1);
      expect(app.calls, (3, 2, 1));
      gate.complete();
      await app.play(loading);
      expect(p.isPlaying, isFalse);
      expect(app.audio.playing, isFalse);
      expect(app.calls, (3, 2, 1));
      app.checkMedia(b, [b, y, a], 0);
      await p.addToQueue(z);
      app.checkMedia(b, [b, y, z, a], 0);
      await app.play(app.media.play());
      expect(app.calls, (3, 2, 2));
    });

    _appTest('加载超时后重建，重试中编辑仍采用最后的队列', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [x, a]));
      final first = app.audio.nextLoad = Completer<void>();
      final loading = p.playSong(b, queue: const [b, a]);
      await app.tester.pump();
      expect(app.calls, (3, 2, 1));
      await p.addToQueue(y);
      final retry = app.audio.nextLoad = Completer<void>();
      await app.tester.pump(MusicAudioHandler.defaultNetworkSourceLoadTimeout);
      expect(app.audio.stopCallCount, 1);
      expect(app.media.loadedSong, isNull);
      expect(app.media.publishedSong, a);
      expect(app.media.playbackState.value.queueIndex, 1);
      expect(app.audio.loadAttempts.map((u) => Uri.parse(u).path), [
        '/HA.flac',
        '/HB.flac',
        '/HB.flac',
      ]);
      await p.addToQueue(z);
      await p.movePending(1, 0);
      expect(app.calls, (3, 3, 1));
      retry.complete();
      await app.play(loading);
      first.completeError(StateError('old player stopped'));
      await app.tester.pump();
      expect(p.errorMessage, isNull);
      expect(p.pendingSongs, [z, y]);
      app.checkMedia(b, [b, z, y, a], 0);
      expect(app.calls, (4, 3, 2));
    });

    for (final oldFirst in [false, true]) {
      _appTest('重试 B 取链未返回时改选 C，旧取链先返回=$oldFirst', (app) async {
        final p = app.shell.player;
        await app.play(p.playSong(a, queue: const [x, a]));
        app.audio.failNextSetUrl = true;
        await app.play(p.playSong(b, queue: const [b, a]));
        final old = app.urlGates[b.hash] = Completer<void>();
        final latest = app.urlGates[c.hash] = Completer<void>();
        final retry = app.media.play();
        await app.tester.pump();
        expect(app.urls, ['HA', 'HX', 'HB', 'HB']);
        final change = p.playSong(c, queue: const [a, c]);
        await app.tester.pump();
        expect(app.urls.last, 'HC');
        expect(app.calls, (5, 2, 1));
        if (oldFirst) {
          old.complete();
          await app.play(retry);
        }
        await p.addToQueue(y);
        app.checkMedia(a, [x, a], 1);
        expect(app.calls, (5, 2, 1));
        latest.complete();
        await app.play(change);
        if (!oldFirst) {
          old.complete();
          await app.play(retry);
        }
        expect(p.currentSong, c);
        app.checkMedia(c, [a, c, y], 1);
        await p.addToQueue(z);
        app.checkMedia(c, [a, c, y, z], 1);
        expect(app.calls, (6, 3, 2));
      });
    }

    _appTest('B 的重试已进入引擎才换源，迟到的成功不能发布 B 或提前放开新来源', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [x, a]));
      app.audio.failNextSetUrl = true;
      await app.play(p.playSong(b, queue: const [b, a]));
      final old = app.audio.nextLoad = Completer<void>();
      final retry = app.media.play();
      await app.tester.pump();
      expect(app.calls, (4, 3, 1));
      final next = app.audio.nextLoad = Completer<void>();
      final change = p.playSong(c, queue: const [a, c, b]);
      await app.tester.pump();
      expect(p.currentSong, c);
      expect(app.calls, (5, 3, 1));
      old.complete();
      await app.play(retry);
      expect(app.audio.loadAttempts.last, endsWith('/HC.flac'));
      expect(app.audio.loadedUrl, endsWith('/HB.flac'));
      expect(app.media.loadedSong, b);
      await p.addToQueue(y);
      expect(app.media.publishedSong?.hash, a.hash);
      expect(app.media.mediaItem.value?.id, a.hash);
      expect(app.media.queue.value.map((i) => i.id), ['HX', 'HA']);
      expect(app.media.playbackState.value.queueIndex, 1);
      await app.toggle(a);
      expect(app.calls, (5, 4, 1));
      next.complete();
      await app.play(change);
      app.checkMedia(c, [a, c, y, b], 1);
      expect(app.calls, (6, 4, 2));
    });

    _appTest('连续点同一个 B，旧加载成功、新加载失败，系统播放仍须重试并发布', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b, c]));
      final old = app.audio.nextLoad = Completer<void>();
      final first = p.playQueueAt(1);
      await app.tester.pump();
      expect(app.calls, (2, 2, 1));
      final latest = app.audio.nextLoad = Completer<void>();
      final second = p.playQueueAt(1);
      await app.tester.pump();
      old.complete();
      await app.play(first);
      expect(app.calls, (3, 3, 1));
      app.audio.failNextSetUrl = true;
      latest.complete();
      await app.play(second);
      expect(p.errorMessage, contains('load failed'));
      expect(app.audio.loadedUrl, endsWith('/HB.flac'));
      expect(app.media.loadedSong, b);
      await p.addToQueue(y);
      expect(app.media.publishedSong?.hash, a.hash);
      expect(app.media.queue.value.map((i) => i.id), ['HA', 'HY', 'HB', 'HC']);
      await app.play(app.media.play());
      expect(app.media.publishedSong?.hash, b.hash);
      expect(p.errorMessage, isNull);
      app.checkMedia(b, [a, b, y, c], 1);
      expect(app.calls, (5, 4, 2));
    });

    _appTest('恢复队列预载期间补全来源，沿用新位置且保持暂停', (app) async {
      final p = app.shell.player;
      p.restoreFromServerQueue(const [a]);
      final gate = app.audio.nextLoad = Completer<void>();
      final loading = p.prepareRestoredSong(expectedSong: a);
      await app.tester.pump();
      expect(app.calls, (1, 1, 0));
      expect(
        await p.replaceQueueIfMatches(
          expectedQueue: p.queue,
          newQueue: const [c, a, b],
        ),
        isTrue,
      );
      gate.complete();
      await app.play(loading);
      expect(p.queue, [c, a, b]);
      expect(p.currentIndex, 1);
      app.checkMedia(a, [c, a, b], 1);
      expect(app.calls, (1, 1, 0));
    });

    _appTest('发布同一首 A 到新来源时索引随位置更新，暂停时也一致', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [x, a]));
      await app.media.pause();
      final gate = app.audio.nextLoad = Completer<void>();
      final loading = p.playSong(a, queue: const [a, b]);
      await app.tester.pump();
      await app.media.pause();
      gate.complete();
      await app.play(loading);
      expect(p.isPlaying, isFalse);
      app.checkMedia(a, [a, b], 0);
    });

    for (final cancel in [false, true]) {
      _appTest('临时 X 加载失败、确认前改序、取消起播=$cancel、切 B 失败后接续', (app) async {
        final p = app.shell.player;
        final media = app.media;
        await app.play(p.playSong(a, queue: const [a, b, c]));
        await p.addToQueue(x);
        await p.addToQueue(y);
        app.audio.failNextSetUrl = true;
        await app.play(p.playPendingAt(0));
        expect(p.errorMessage, contains('load failed'));
        expect(p.queue, [a, x, b, c]);
        expect(p.currentIndex, 1);
        expect(p.pendingSongs, [x, y]);
        await p.addToQueue(z);
        await p.movePending(2, 0);
        expect(p.pendingSongs, [z, x, y]);
        app.checkMedia(a, [a, z, x, y, b, c], 0);
        expect(app.calls, (3, 2, 1));
        final retry = media.play();
        await app.tester.pump();
        // 引擎已加载，尚未跨过起播稳定窗口。X 仍在待播，系统只显示一次。
        expect(p.errorMessage, isNull);
        expect(p.currentSong, x);
        expect(app.calls, (4, 3, 2));
        app.checkMedia(x, [a, x, z, y, b, c], 1);
        await p.movePending(2, 0);
        expect(p.pendingSongs, [y, z, x]);
        app.checkMedia(x, [a, x, y, z, b, c], 1);
        expect(app.calls, (4, 3, 2));
        if (cancel) await media.pause();
        await app.play(retry);
        if (cancel) {
          expect(p.pendingSongs, [y, z, x]);
          expect(app.audio.playing, isFalse);
          expect(app.calls, (4, 3, 2));
          await app.play(media.play());
        }
        expect(p.pendingSongs, [y, z]);
        expect(app.calls, cancel ? (4, 3, 3) : (5, 3, 2));
        await media.pause();
        await app.play(media.play());
        expect(p.pendingSongs, [y, z]);
        await app.toggle(x);
        app.audio.failNextSetUrl = true;
        await app.play(p.playQueueAt(2));
        expect(p.currentSong, b);
        expect(p.currentIndex, 1);
        expect(p.errorMessage, contains('load failed'));
        expect(p.queue, [a, b, c]);
        final before = app.calls;
        // X 离开展示列表后已无法定位，保持最后一份有效发布。
        await p.removePendingAt(1);
        expect(p.pendingSongs, [y]);
        app.checkMedia(x, [a, x, y, z, b, c], 1);
        await app.toggle(x);
        expect(app.calls, before);
        await app.play(p.previous());
        expect(p.currentSong, x);
        expect(p.queue, [a, x, b, c]);
        app.checkMedia(x, [a, x, y, b, c], 1);
        await app.play(p.next());
        expect(p.currentSong, y);
        expect(p.pendingSongs, isEmpty);
        expect(p.queue, [a, y, b, c]);
        await app.play(p.next());
        expect(p.queue, [a, b, c]);
        app.checkMedia(b, [a, b, c], 1);
      });
    }

    _appTest('空播放器首次添加、暂停编辑、清空和继续不重载', (app) async {
      final p = app.shell.player;
      expect(await p.addToQueue(a), isTrue);
      expect(p.currentSong, a);
      expect(app.media.publishedSong, a);
      expect(app.media.loadedSong, isNull);
      expect(app.media.mediaItem.value?.id, a.hash);
      expect(app.media.playbackState.value.queueIndex, 0);
      expect(app.calls, (0, 0, 0));
      await app.play(app.media.play());
      await app.media.pause();
      await p.seek(const Duration(seconds: 17));
      await p.addToQueue(x);
      await p.addToQueue(y);
      await p.movePending(1, 0);
      app.checkMedia(a, [a, y, x], 0);
      await p.clearUpcoming();
      expect(p.pendingSongs, isEmpty);
      expect(app.audio.position, const Duration(seconds: 17));
      expect(app.audio.playing, isFalse);
      app.checkMedia(a, [a], 0);
      expect(app.calls, (1, 1, 1));
      await app.play(p.play());
      expect(app.calls, (1, 1, 2));
      expect(app.audio.playing, isTrue);
    });

    _appTest('切歌后 A 的收藏回执迟到，小部件保持 B 的标题和收藏状态', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b]));
      final add = app.addGate = Completer<void>();
      final toggling = app.media.customAction('toggleFavorite');
      await app.tester.pump();
      expect(app.media.toggles, [a]);
      expect(app.favorites, ['add 42 HA']);
      expect(app.shell.auth.isLikePending(a), isTrue);
      await app.play(p.playQueueAt(1));
      await app.tester.pump(const Duration(milliseconds: 120));
      app.checkMedia(b, [a, b], 1);
      expect(app.updates.last['title'], 'B');
      final start = app.updates.length;
      add.complete();
      await toggling;
      await app.tester.pump(const Duration(milliseconds: 120));
      expect(app.favorites, ['add 42 HA']);
      expect(app.shell.auth.isLiked(a), isTrue);
      expect(app.shell.auth.isLiked(b), isFalse);
      expect(app.updates.last['liked'], isFalse);
      expect(app.shell.auth.isLikePending(a), isFalse);
      await app.toggle(b);
      await app.toggle(b);
      expect(app.favorites, ['add 42 HA', 'add 42 HB', 'del 42 902']);
      expect(app.updates.skip(start).map((u) => u['title']), everyElement('B'));
      expect(app.liked, {'HA'});
      expect(app.calls, (3, 2, 2));
    });

    for (final system in [true, false]) {
      _appTest('新来源重载同一首 A 失败，播放重试后恢复编辑同步，系统入口=$system', (app) async {
        final p = app.shell.player;
        await app.play(p.playSong(a, queue: const [x, a]));
        app.audio.failNextSetUrl = true;
        await app.play(p.playSong(a, queue: const [a, b]));
        expect(p.errorMessage, contains('load failed'));
        await p.addToQueue(y);
        app.checkMedia(a, [x, a], 1);
        await app.play(system ? app.media.play() : p.play());
        await p.addToQueue(z);
        expect(app.media.queue.value.map((i) => i.id), [
          'HA',
          'HY',
          'HZ',
          'HB',
        ]);
        expect(p.errorMessage, isNull);
        app.checkMedia(a, [a, y, z, b], 0);
        expect(app.calls, (5, 3, 2));
      });
    }
  });

  group('P3', () {
    for (final moved in [false, true]) {
      mediaTest('本地 C 预检时 B 装入，${moved ? "同位置同曲但锚点变更" : "位置与锚点未变"}', (
        tester,
      ) async {
        final p = rig.player;
        final media = rig.handler;
        if (moved) {
          // [A,B,C,B,C] → [A,B,C,C]，第 2 项同为待播 C，锚点从 A 变为 B。
          await p.addToQueue(b);
          await p.addToQueue(localC);
        }
        final load = rig.audio.nextLoad = Completer<void>();
        final loadingB = p.playQueueAt(1);
        await tester.pump();
        expect(rig.audio.loadAttempts, hasLength(2));
        expect(media.publishedSong, same(a));
        expect(media.queue.value[2].id, 'HC');
        final ready = Completer<bool>();
        final file = _LocalFile(localC.id, ready);
        final click = file.select(() => media.skipToQueueItem(2));
        await tester.pump();
        expect(file.checked, isTrue);
        load.complete();
        await advancePlayback(tester, loadingB);
        expect(media.publishedSong, same(b));
        expect(media.queue.value[2].id, 'HC');
        ready.complete(true);
        await advancePlayback(tester, click);
        expect(p.currentSong?.hash, moved ? 'HB' : 'HC');
        expect(media.publishedSong, same(moved ? b : localC));
        expect(media.playbackState.value.queueIndex, moved ? 1 : 2);
        expect(rig.audio.playing, isTrue);
        expect(rig.audio.playCallCount, moved ? 2 : 3);
        if (!moved) expect(rig.audio.loadedUrl, localC.id);
      }, source: const [a, b, localC]);
    }

    Future<void> failB(
      _PlaybackApp app,
      List<Song> source,
      List<Song> pending,
    ) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: source));
      for (final item in pending) {
        await p.addToQueue(item);
      }
      final published = [a, ...pending, ...source.skip(1)];
      app.checkMedia(a, published, 0);
      app.audio.failNextSetUrl = true;
      await app.play(p.playQueueAt(1));
      expect(p.currentSong, b);
      expect(p.currentIndex, 1);
      expect(p.errorMessage, contains('load failed'));
      expect(p.queue, same(source));
      expect(p.pendingSongs, pending);
      expect(p.playRequestSerial, 2);
      expect(app.urls, ['HA', 'HB']);
      expect(app.audio.loadAttempts.last, endsWith('/HB.flac'));
      expect(app.calls, (2, 2, 1));
      app.checkMedia(a, published, 0);
    }

    for (final entry in ['系统点选', '应用待播', '系统下一首']) {
      _appTest('B 加载失败后$entry X', (app) async {
        final p = app.shell.player;
        final media = app.media;
        const source = [a, b];
        final lists = <List<String>>[];
        final ids = <String>[];
        final indices = <int>[];
        final queueSub = media.queue
            .where((q) => q.isNotEmpty)
            .listen((q) => lists.add(q.map((i) => i.id).toList()));
        final itemSub = media.mediaItem.map((s) => s?.id).distinct().listen((
          id,
        ) {
          if (id != null) ids.add(id);
        });
        final stateSub = media.playbackState
            .map((s) => s.queueIndex)
            .distinct()
            .listen((i) {
              if (i != null) indices.add(i);
            });
        addTearDown(queueSub.cancel);
        addTearDown(itemSub.cancel);
        addTearDown(stateSub.cancel);
        await failB(app, source, [x]);
        expect(media.queue.value[1].id, 'HX');
        final select = switch (entry) {
          '系统点选' => media.skipToQueueItem(1),
          '应用待播' => p.playPendingAt(0),
          _ => media.skipToNext(),
        };
        await app.tester.pump();
        expect(p.currentSong?.hash, 'HX');
        expect(p.errorMessage, isNull);
        expect(p.playRequestSerial, 3);
        expect(p.pendingSongs, [x]);
        final systemItem = entry == '系统点选';
        final visible = systemItem ? [a, x, b] : [a, b, x];
        expect(p.currentIndex, systemItem ? 1 : 2);
        expect(p.queue, visible);
        app.checkMedia(x, visible, p.currentIndex);
        await app.play(select);
        expect(app.calls, (4, 3, 2));
        expect(app.urls, ['HA', 'HB', 'HX', systemItem ? 'HB' : 'HA']);
        expect(lists, [
          ['HA', 'HB'],
          ['HA', 'HX', 'HB'],
          if (!systemItem) ['HA', 'HB', 'HX'],
        ]);
        expect(p.pendingSongs, isEmpty);
        expect(app.audio.playing, isTrue);
        expect(ids, ['HA', 'HX']);
        expect(indices, [0, p.currentIndex]);
        await app.play(media.skipToNext());
        expect(p.currentSong, systemItem ? b : a);
        expect(p.queue, same(source));
        expect(p.pendingSongs, isEmpty);
        expect(p.playRequestSerial, 4);
      });
    }

    for (final (name, before, index, remaining, after, current, next, resume)
        in const [
          ('选 X', [a, x, y, b, c], 1, [y], [a, x, y, b, c], 1, y, b),
          ('选 Y', [a, x, y, b, c], 2, [x], [a, y, x, b, c], 1, x, b),
          ('重选 A', [a, x, y, b, c], 0, [x, y], [a, x, y, b, c], 0, x, b),
          ('重试 B', [a, x, y, b, c], 3, [x, y], [a, b, x, y, c], 1, x, c),
          ('选 C', [a, x, y, b, c], 4, [x, y], [a, b, c, x, y], 2, x, a),
          ('加 Z', [a, x, y, z, b, c], 3, [x, y], [a, z, x, y, b, c], 1, x, b),
          ('移 Y', [a, y, x, b, c], 1, [x], [a, y, x, b, c], 1, x, b),
          ('删 X', [a, y, b, c], 1, <Song>[], [a, y, b, c], 1, b, c),
          ('删 C', [a, x, y, b], 2, [x], [a, y, x, b], 1, x, b),
        ]) {
      _appTest('同源 B 失败 · $name，回退与前进', (app) async {
        final p = app.shell.player;
        final media = app.media;
        await failB(app, const [a, b, c], [x, y]);
        switch (name) {
          case '加 Z':
            await p.addToQueue(z);
          case '移 Y':
            await p.movePending(1, 0);
          case '删 X':
            await p.removePendingAt(0);
          case '删 C':
            await p.removeQueueAt(2);
        }
        app.checkMedia(a, before, 0);
        expect(app.calls, (2, 2, 1));
        final target = before[index];
        expect(media.queue.value[index].id, target.hash);
        await app.play(media.skipToQueueItem(index));
        expect(p.currentSong, target);
        expect(p.currentIndex, current);
        expect(p.errorMessage, isNull);
        expect(p.pendingSongs, remaining);
        expect(p.playRequestSerial, 3);
        app.checkMedia(target, after, current);
        await app.play(media.skipToNext());
        expect(p.currentSong, next);
        final rest = remaining.skip(1).toList();
        expect(p.pendingSongs, rest);
        await app.play(media.skipToPrevious());
        expect(p.currentSong, target);
        expect(p.pendingSongs, rest);
        await app.play(media.skipToNext());
        expect(p.currentSong, next);
        expect(p.pendingSongs, rest);
        for (final song in rest) {
          await app.play(media.skipToNext());
          expect(p.currentSong, song);
        }
        // 待播结束只沿来源步骤的锚点走，失败的 B 未进入历史。
        await app.play(media.skipToNext());
        expect(p.currentSong, resume);
        expect(p.queue, name == '删 C' ? [a, b] : [a, b, c]);
      });
    }

    Future<void> reject(_PlaybackApp app, int index) async {
      final p = app.shell.player;
      final calls = app.calls;
      final serial = p.playRequestSerial;
      final published = app.media.publishedSong;
      final current = app.media.playbackState.value.queueIndex;
      final song = p.currentSong;
      final pending = p.pendingSongs;
      final queue = app.media.queue.value;
      await app.play(app.media.skipToQueueItem(index));
      expect(p.playRequestSerial, serial);
      expect(app.calls, calls);
      expect(p.currentSong, same(song));
      expect(p.pendingSongs, same(pending));
      expect(app.media.queue.value, same(queue));
      expect(app.media.publishedSong, same(published));
      expect(app.media.playbackState.value.queueIndex, current);
    }

    for (final source in const [
      [b],
      [b, a],
      [b, x],
      [a, x, b],
    ]) {
      _appTest('跨源到 ${source.map((s) => s.title)}，拒绝旧位置，成功后再同步', (app) async {
        final p = app.shell.player;
        await app.play(p.playSong(a, queue: const [x, a]));
        final original = app.media.queue.value;
        app.audio.failNextSetUrl = true;
        await app.play(p.playSong(b, queue: source));
        expect(p.errorMessage, contains('load failed'));
        expect(p.queue, same(source));
        final calls = app.calls;
        await reject(app, 0);
        await reject(app, 1);
        await p.addToQueue(y);
        await p.addToQueue(z);
        await p.movePending(1, 0);
        expect(p.pendingSongs, [z, y]);
        await p.removePendingAt(1);
        if (source.length > 1) {
          await p.removeQueueAt(source.indexOf(b) == 0 ? 1 : 0);
          expect(p.queue, hasLength(source.length - 1));
        }
        expect(p.pendingSongs, [z]);
        expect(app.media.queue.value, same(original));
        await p.clearUpcoming();
        expect(p.queue, [b]);
        expect(p.pendingSongs, isEmpty);
        await p.addToQueue(x);
        app.media.resyncMediaSession();
        app.checkMedia(a, [x, a], 1);
        await reject(app, 0);
        await reject(app, 1);
        expect(app.calls, calls);
        await app.play(app.media.play());
        app.checkMedia(b, [b, x], 0);
        await app.play(app.media.skipToQueueItem(1));
        app.checkMedia(x, [b, x], 1);
        expect(p.pendingSongs, isEmpty);
      });
    }

    for (final choosePending in [true, false]) {
      _appTest('待播 B 与来源 B 同标识，按位置接续，待播=$choosePending', (app) async {
        const requestB = Song(id: '92', hash: 'HB', title: 'B', artist: '歌手');
        final p = app.shell.player;
        final media = app.media;
        await failB(app, const [a, b, c], [requestB, x]);
        app.checkMedia(a, [a, requestB, x, b, c], 0);
        final index = choosePending ? 1 : 3;
        expect(media.queue.value[index].id, 'HB');
        await app.play(media.skipToQueueItem(index));
        expect(p.currentSong, same(choosePending ? requestB : b));
        expect(p.pendingSongs, [x]);
        app.checkMedia(choosePending ? requestB : b, [a, b, x, c], 1);
        await app.play(media.skipToQueueItem(2));
        expect(p.pendingSongs, isEmpty);
        app.checkMedia(
          x,
          choosePending ? [a, x, b, c] : [a, b, x, c],
          choosePending ? 1 : 2,
        );
        await app.play(media.skipToNext());
        expect(p.currentSong, choosePending ? b : c);
      });
    }

    _appTest('同一 B 从待播变为来源，列表、对象、索引相同，点 X 使用新锚点', (app) async {
      final p = app.shell.player;
      final media = app.media;
      await app.play(p.playSong(a, queue: const [a, b, c]));
      await p.addToQueue(b);
      await p.addToQueue(x);
      await app.play(media.skipToQueueItem(1));
      final list = media.queue.value;
      app.checkMedia(b, [a, b, x, c], 1);
      // 同对象、同索引，主动在原来源选择 B 建立普通步骤。
      await app.play(p.playSong(b));
      expect(media.queue.value, same(list));
      app.checkMedia(b, [a, b, x, c], 1);
      await app.play(media.skipToQueueItem(2));
      app.checkMedia(x, [a, b, x, c], 2);
      await app.play(media.skipToNext());
      expect(p.currentSong, c);
    });

    _appTest('待播 B 已加载未确认，同对象按来源重选失败，发布仍保留待播锚点', (app) async {
      final p = app.shell.player;
      final media = app.media;
      await app.play(p.playSong(a, queue: const [a, b, c]));
      await p.addToQueue(b);
      await p.addToQueue(x);
      final first = media.skipToQueueItem(1);
      await app.tester.pump();
      app.checkMedia(b, [a, b, x, c], 1);
      expect(p.pendingSongs, [b, x]);
      await media.pause();
      await app.play(first);
      app.audio.failNextSetUrl = true;
      await app.play(p.playSong(b));
      expect(p.errorMessage, contains('load failed'));
      await p.addToQueue(y);
      app.checkMedia(b, [a, b, x, y, c], 1);
      await app.play(media.skipToQueueItem(2));
      expect(p.pendingSongs, [b, y]);
      app.checkMedia(x, [a, x, b, y, b, c], 1);
    });

    for (final (index, target) in const [(1, x), (3, y), (4, b)]) {
      _appTest('临时 X 离开展示后旧列表删 Z，仍能选位置 $index', (app) async {
        final p = app.shell.player;
        final media = app.media;
        await app.play(p.playSong(a, queue: const [a, b, c]));
        for (final item in [x, y, z]) {
          await p.addToQueue(item);
        }
        await app.play(media.skipToQueueItem(1));
        await p.movePending(0, 1);
        app.checkMedia(x, [a, x, z, y, b, c], 1);
        app.audio.failNextSetUrl = true;
        await app.play(p.playQueueAt(2));
        expect(p.queue, [a, b, c]);
        expect(p.errorMessage, contains('load failed'));
        await p.removePendingAt(0);
        app.checkMedia(x, [a, x, z, y, b, c], 1);
        await reject(app, 2);
        await app.play(media.skipToQueueItem(index));
        expect(p.currentSong, target);
        expect(p.pendingSongs, target == y ? isEmpty : [y]);
        if (target == x) {
          app.checkMedia(x, [a, x, y, b, c], 1);
          await p.removeQueueAt(0);
          app.checkMedia(x, [x, y, b, c], 0);
          await app.play(media.skipToQueueItem(1));
          app.checkMedia(y, [y, b, c], 0);
        }
        if (target != b) {
          await app.play(media.skipToNext());
          expect(p.currentSong, b);
        }
        expect(p.queue, target == x ? [b, c] : [a, b, c]);
      });
    }

    _appTest('同列表重发，位置与锚点未变的系统点选仍生效', (app) async {
      await failB(app, const [a, b, c], [x]);
      final select = app.media.skipToQueueItem(1);
      app.media.resyncMediaSession();
      await app.play(select);
      app.checkMedia(x, [a, x, b, c], 1);
      expect(app.shell.player.pendingSongs, isEmpty);
    });

    _appTest('补全后按新对象选曲，越界与等待期间标识变更均拒绝', (app) async {
      final p = app.shell.player;
      final media = app.media;
      const source = [a, b, c];
      await failB(app, source, [x]);
      final old = media.skipToQueueItem(1);
      media.resyncMediaSession();
      final original = media.queue.value;
      await media.updateQueue([
        original[0],
        original[2],
        original[1],
        original[3],
      ]);
      await app.play(old);
      expect(app.calls, (2, 2, 1));
      await reject(app, -1);
      await reject(app, 4);
      await reject(app, 1);
      final copyA = Song.fromCache(a.toCache());
      final copyB = Song.fromCache(b.toCache());
      final copyC = Song.fromCache(c.toCache());
      expect(copyA, isNot(same(a)));
      expect(
        await p.replaceQueueIfMatches(
          expectedQueue: source,
          newQueue: [copyC, copyA, copyB],
        ),
        isTrue,
      );
      app.checkMedia(a, [copyC, copyA, x, copyB], 1);
      media.resyncMediaSession();
      expect(app.calls, (2, 2, 1));
      await app.play(media.skipToQueueItem(2));
      app.checkMedia(x, [copyC, copyA, x, copyB], 2);
      await app.play(media.skipToNext());
      expect(p.currentSong, same(copyB));
    });

    _appTest('来源相同对象出现两次，点后一项按该位置接续', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b, b, c]));
      await p.addToQueue(x);
      await app.play(app.media.skipToQueueItem(3));
      app.checkMedia(b, [a, b, b, x, c], 2);
      expect(p.currentIndex, 2);
      await app.play(app.media.skipToQueueItem(3));
      app.checkMedia(x, [a, b, b, x, c], 3);
      await app.play(app.media.skipToNext());
      expect(p.currentSong, c);
    });

    _appTest('重复来源应用点选保留第二个出现位置', (app) async {
      final p = app.shell.player;
      final media = app.media;
      const source = [a, b, a, d];
      await app.play(p.playSong(a, queue: source));
      await app.play(p.playQueueAt(2));

      expect(p.currentSong, same(a));
      expect(p.currentIndex, 2);
      expect(media.playbackState.value.queueIndex, 2);
      app.checkMedia(a, source, 2);
      await app.play(media.skipToNext());
      expect(p.currentSong, same(d));
    });

    for (final shared in [true, false]) {
      final kind = shared ? '同对象' : '同曲新对象';
      _appTest('删除首个 A 后第二个 A 平移并保留历史（$kind）', (app) async {
        final p = app.shell.player;
        final second = shared ? a : Song.fromCache(a.toCache());
        await app.play(p.playSong(d, queue: [a, b, second, d]));
        await app.play(p.playQueueAt(0));
        await app.play(p.playQueueAt(2));
        expect(p.currentIndex, 2);

        await p.removeQueueAt(0);
        expect(p.queue, [b, second, d]);
        expect(p.currentIndex, 1);
        app.checkMedia(second, [b, second, d], 1);
        await app.play(app.media.skipToNext());
        expect(p.currentSong?.hash, d.hash);
        await app.play(app.media.skipToPrevious());
        expect(p.currentSong, same(second));
        expect(p.currentIndex, 1);
        await app.play(app.media.skipToPrevious());
        expect(p.currentSong?.hash, d.hash);
      });
    }

    _appTest('刷新重复来源换新对象后应用与系统仍定位第二个 A', (app) async {
      final p = app.shell.player;
      const source = [a, b, a, d];
      await app.play(p.playSong(a, queue: source));
      await app.play(p.playQueueAt(2));
      expect(p.currentIndex, 2);

      final refreshed = [for (final s in source) Song.fromCache(s.toCache())];
      expect(
        await p.replaceQueueIfMatches(
          expectedQueue: source,
          newQueue: refreshed,
        ),
        isTrue,
      );
      expect(p.queue, refreshed);
      expect(
        (p.currentIndex, app.media.playbackState.value.queueIndex),
        (2, 2),
      );
      app.checkMedia(a, refreshed, 2);
      await app.play(app.media.skipToNext());
      expect(p.currentSong, same(refreshed.last));
    });

    _appTest('来源刷新替换 Song 实例后系统点击当前项仍返回当前步骤', (app) async {
      final p = app.shell.player;
      const source = [a, b, c];
      await app.play(p.playSong(b, queue: source));

      final refreshed = [
        for (final song in source) Song.fromCache(song.toCache()),
      ];
      expect(
        await p.replaceQueueIfMatches(
          expectedQueue: source,
          newQueue: refreshed,
        ),
        isTrue,
      );
      app.checkMedia(b, refreshed, 1);

      await app.play(app.media.skipToQueueItem(1));
      expect(p.currentSong, same(b));
      expect(p.currentIndex, 1);
      app.checkMedia(b, refreshed, 1);
    });

    _appTest('删除唯一来源时未确认的已装入待播不重复回填', (app) async {
      final p = app.shell.player;
      final media = app.media;
      await app.play(p.playSong(a, queue: const [a]));
      await p.addToQueue(b);
      await p.addToQueue(c);

      final load = app.audio.nextLoad = Completer<void>();
      final select = media.skipToQueueItem(1);
      await app.tester.pump();
      expect(app.audio.loadAttempts, hasLength(2));
      await media.pause();
      load.complete();
      await app.play(select);
      expect(app.audio.loadedUrl, endsWith('/HB.flac'));
      expect(app.audio.playing, isFalse);
      expect(p.pendingSongs, [b, c]);

      await p.removeQueueAt(0);
      expect(p.queue, [b]);
      expect(p.pendingSongs, [b, c]);
      await app.play(media.play());
      expect(p.currentSong, same(b));
      expect(p.pendingSongs, [c]);
      await app.play(media.skipToNext());
      expect(p.currentSong, same(c));
    });

    _appTest('删掉原发布 A 后拒绝旧 A 与已删除的 X，清空不复活', (app) async {
      final p = app.shell.player;
      await failB(app, const [a, b, c], [x]);
      await p.removeQueueAt(0);
      await p.removePendingAt(0);
      app.checkMedia(a, [a, x, b, c], 0);
      await reject(app, 0);
      await reject(app, 1);
      await p.clearUpcoming();
      await reject(app, 2);
      expect(p.queue, [b]);
      expect(p.pendingSongs, isEmpty);
    });

    for (final action in ['排序', '删除', '清空', '暂停', '补全', '换来源', '选 C']) {
      _appTest('点 X 等待检查时$action，旧操作不生效', (app) async {
        final p = app.shell.player;
        final media = app.media;
        const source = [a, b, c];
        await app.play(p.playSong(a, queue: source));
        await p.addToQueue(x);
        await p.addToQueue(y);
        final original = media.queue.value;
        final calls = app.calls;
        // 等待 _allowExternal 时先编辑、暂停或切歌。
        final old = media.skipToQueueItem(1);
        switch (action) {
          case '排序':
            await p.movePending(0, 1);
          case '删除':
            await p.removePendingAt(0);
          case '清空':
            await p.clearUpcoming();
          case '暂停':
            await media.pause();
          case '补全':
            expect(
              await p.replaceQueueIfMatches(
                expectedQueue: source,
                newQueue: [a, b, c, z],
              ),
              isTrue,
            );
          case '换来源':
            await app.play(p.playSong(a, queue: const [a, x, y, b, c]));
          case '选 C':
            await app.play(p.playQueueAt(2));
        }
        await app.play(old);
        final replaced = action == '换来源' || action == '选 C';
        expect(p.playRequestSerial, replaced ? 2 : 1);
        expect(p.currentSong, action == '选 C' ? c : a);
        expect(app.audio.loadAttempts, hasLength(replaced ? 2 : 1));
        if (!replaced) expect(app.calls, calls);
        expect(p.pendingSongs, switch (action) {
          '排序' => [y, x],
          '删除' => [y],
          '换来源' || '清空' => <Song>[],
          _ => [x, y],
        });
        if (action == '暂停') expect(app.audio.playing, isFalse);
        if (action == '换来源') {
          expect(media.queue.value, same(original));
          await app.play(media.skipToQueueItem(1));
          await app.play(media.skipToNext());
          expect(p.currentSong, y);
        }
      });
    }

    for (final focus in [true, false]) {
      mediaTest('点 X 受到${focus ? "失焦" : "断连"}限制，再次操作仍受保护', (tester) async {
        final p = rig.player;
        await p.addToQueue(x);
        final click = rig.handler.skipToQueueItem(1);
        if (focus) {
          rig.session.interruptions.add(
            AudioInterruptionEvent(true, AudioInterruptionType.pause),
          );
        } else {
          rig.session.noisy.add(null);
        }
        await advancePlayback(tester, click);
        await advancePlayback(tester, rig.handler.skipToQueueItem(1));
        // 断连经两级流异步送达，X 已被接受并进入取链。失焦是同步送达。
        expect(p.playRequestSerial, focus ? 1 : 2);
        expect(rig.audio.loadAttempts, hasLength(focus ? 1 : 2));
        expect(rig.handler.publishedSong, focus ? a : x);
        expect(rig.audio.playCallCount, 1);
        expect(rig.audio.playing, isFalse);
        expect(p.pendingSongs, [x]);
      });
    }

    for (final cancel in [true, false]) {
      _appTest('系统 X 加载失败，重试后确认前${cancel ? "暂停" : "改选 Y"}，不提前消费', (app) async {
        final p = app.shell.player;
        final media = app.media;
        await app.play(p.playSong(a, queue: const [a, b, c]));
        await p.addToQueue(x);
        await p.addToQueue(y);
        app.audio.failNextSetUrl = true;
        await app.play(media.skipToQueueItem(1));
        expect(p.currentSong, x);
        expect(p.errorMessage, contains('load failed'));
        expect(p.pendingSongs, [x, y]);
        app.checkMedia(a, [a, x, y, b, c], 0);
        final retry = media.skipToQueueItem(1);
        await app.tester.pump();
        app.checkMedia(x, [a, x, y, b, c], 1);
        expect(p.pendingSongs, [x, y]);
        if (cancel) {
          await media.pause();
          await app.play(retry);
          expect(app.audio.playing, isFalse);
          expect(p.pendingSongs, [x, y]);
          await app.play(media.play());
          expect(p.pendingSongs, [y]);
          await app.play(media.skipToQueueItem(2));
        } else {
          await app.play(media.skipToQueueItem(2));
          await app.play(retry);
          expect(p.pendingSongs, [x]);
          app.checkMedia(y, [a, y, x, b, c], 1);
          await app.play(media.skipToQueueItem(2));
        }
        expect(p.pendingSongs, isEmpty);
        await app.play(media.skipToNext());
        expect(p.currentSong, b);
      });
    }

    for (final phase in ['取链', '引擎', '旧引擎成功后新加载失败']) {
      _appTest('系统 X 仍在$phase，点 Y，旧请求迟到', (app) async {
        final p = app.shell.player;
        final media = app.media;
        await app.play(p.playSong(a, queue: const [a, b, c]));
        await p.addToQueue(x);
        await p.addToQueue(y);
        final gate = Completer<void>();
        if (phase == '取链') {
          app.urlGates[x.hash] = gate;
        } else {
          app.audio.nextLoad = gate;
        }
        final old = media.skipToQueueItem(1);
        await app.tester.pump();
        expect(p.currentSong, x);
        app.checkMedia(a, [a, x, y, b, c], 0);
        expect(app.audio.loadAttempts, hasLength(phase == '取链' ? 1 : 2));
        final last = media.skipToQueueItem(2);
        await app.tester.pump();
        expect(p.currentSong, y);
        expect(p.pendingSongs, [x, y]);
        if (phase == '取链') await app.play(last);
        final failed = phase == '旧引擎成功后新加载失败';
        final yLoad = Completer<void>();
        if (failed) app.audio.nextLoad = yLoad;
        gate.complete();
        await app.tester.pump();
        if (failed) {
          app.audio.failNextSetUrl = true;
          yLoad.complete();
        }
        await app.play(last);
        await app.play(old);
        if (failed) {
          expect(p.errorMessage, contains('load failed'));
          expect(media.loadedSong, x);
          expect(app.audio.loadedUrl, endsWith('/HX.flac'));
          expect(media.publishedSong, a);
          expect(media.playbackState.value.queueIndex, 0);
          expect(p.pendingSongs, [x, y]);
          expect(app.audio.playCallCount, 1);
          await app.play(media.skipToQueueItem(2));
        }
        app.checkMedia(y, [a, y, x, b, c], 1);
        expect(p.pendingSongs, [x]);
        expect(app.audio.playCallCount, 2);
        expect(p.playRequestSerial, failed ? 4 : 3);
      });
    }

    _appTest('点 X 进入音源查询后暂停，保留加载但不得起播', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b]));
      await p.addToQueue(x);
      final loading = app.urlGates['HX'] = Completer<void>();
      final select = app.media.skipToQueueItem(1);
      await app.tester.pump();
      expect(app.calls, (3, 1, 1));
      expect(p.currentSong, x);
      app.checkMedia(a, [a, x, b], 0);
      await app.media.pause();
      loading.complete();
      await app.play(select);
      expect(app.calls, (3, 2, 1));
      app.checkMedia(x, [a, x, b], 1);
      expect(p.pendingSongs, [x]);
      expect(app.audio.playing, isFalse);
    });

    _appTest('点 X 尚在检查，改点 Y，只有最后一项发起加载', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b]));
      await p.addToQueue(x);
      await p.addToQueue(y);
      final old = app.media.skipToQueueItem(1);
      final newer = app.media.skipToQueueItem(2);
      await app.play(Future.wait([old, newer]));
      expect(p.currentSong, y);
      expect(p.pendingSongs, [x]);
      expect(app.audio.loadAttempts, hasLength(2));
      expect(app.audio.playCallCount, 2);
    });

    _appTest('系统待播与来源同一首，旧列表冻结时删待播，拒绝旧待播但来源仍可选', (app) async {
      final p = app.shell.player;
      final media = app.media;
      await app.play(p.playSong(a, queue: const [a, b, c]));
      await p.addToQueue(x);
      await p.addToQueue(b);
      await app.play(media.skipToQueueItem(1));
      app.audio.failNextSetUrl = true;
      await app.play(p.playQueueAt(3));
      await p.removePendingAt(0);
      app.checkMedia(x, [a, x, b, b, c], 1);
      await reject(app, 2);
      await app.play(media.skipToQueueItem(3));
      app.checkMedia(b, [a, b, c], 1);
      await app.play(media.skipToNext());
      expect(p.currentSong, c);
    });

    _appTest('未起播 X 已离开展示且待播被删除，不能由旧当前项复活', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b]));
      await p.addToQueue(x);
      final load = app.media.skipToQueueItem(1);
      await app.tester.pump();
      await app.media.pause();
      await app.play(load);
      expect(p.pendingSongs, [x]);
      app.audio.failNextSetUrl = true;
      await app.play(p.playQueueAt(2));
      await p.removePendingAt(0);
      expect(p.queue, [a, b]);
      expect(p.pendingSongs, isEmpty);
      app.checkMedia(x, [a, x, b], 1);
      await reject(app, 1);
      await app.play(app.media.skipToQueueItem(2));
      app.checkMedia(b, [a, b], 1);
    });

    _appTest('重复点临时 X 失败，仍能按已发布 X 编辑待播与点 Y', (app) async {
      final p = app.shell.player;
      await app.play(p.playSong(a, queue: const [a, b]));
      await p.addToQueue(x);
      final load = app.media.skipToQueueItem(1);
      await app.tester.pump();
      await app.media.pause();
      await app.play(load);
      app.audio.failNextSetUrl = true;
      await app.play(p.playPendingAt(0));
      expect(p.errorMessage, contains('load failed'));
      expect(p.queue, [a, x, b]);
      await p.addToQueue(y);
      app.checkMedia(x, [a, x, y, b], 1);
      await app.play(app.media.skipToQueueItem(2));
      app.checkMedia(y, [a, y, x, b], 1);
      expect(p.pendingSongs, [x]);
    });

    _appTest('旧列表保留临时 X，检查中删除 Y，不能把点击交给同位置的 Z', (app) async {
      final p = app.shell.player;
      final media = app.media;
      await app.play(p.playSong(a, queue: const [a, b, c]));
      for (final s in [x, y, z]) {
        await p.addToQueue(s);
      }
      await app.play(media.skipToQueueItem(1));
      app.audio.failNextSetUrl = true;
      await app.play(p.playQueueAt(2));
      final list = media.queue.value;
      final calls = app.calls;
      final old = media.skipToQueueItem(2);
      await p.removePendingAt(0);
      await app.play(old);
      expect(media.queue.value, same(list));
      expect(p.pendingSongs, [z]);
      expect(app.calls, calls);
      await p.removeQueueAt(0);
      expect(p.queue, [b, c]);
      await app.play(media.skipToQueueItem(3));
      app.checkMedia(z, [z, b, c], 0);
      await app.play(media.skipToNext());
      expect(p.currentSong, b);
    });

    testWidgets('首次展示待播，音频会话未就绪时暂停，放行后不取链', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ready = Completer<AudioSession>();
      final session = StubSession();
      final audio = ControllableAudioPlayer();
      final media = MusicAudioHandler(player: audio);
      final urls = <String?>[];
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/song/url') {
            urls.add(request.url.queryParameters['hash']);
          }
          return jsonResponse({});
        }),
      );
      final player = PlayerController(
        MusicApi(client)..setSession(login),
        media,
        audioSessionProvider: () => ready.future,
      );
      addTearDown(client.close);
      addTearDown(session.close);
      try {
        await player.settingsRestored;
        await player.addToQueue(a);
        await player.addToQueue(x);
        final click = media.skipToQueueItem(1);
        await tester.pump();
        expect(player.playRequestSerial, 0);
        await media.pause();
        ready.complete(session);
        await advancePlayback(tester, click);
        expect(player.playRequestSerial, 0);
        expect(player.pendingSongs, [x]);
        expect(urls, isEmpty);
        expect(audio.loadAttempts, isEmpty);
        expect(audio.playCallCount, 0);
      } finally {
        player.dispose();
      }
    });
  });
}
