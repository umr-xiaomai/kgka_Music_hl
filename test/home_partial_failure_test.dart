import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:kgka_music_hl/ui/pages/album_shop_page.dart';
import 'package:kgka_music_hl/ui/pages/app_shell.dart';
import 'package:kgka_music_hl/ui/pages/home_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';

import 'support/home.dart';
import 'support/json_response.dart';
import 'support/playback.dart';

void _homeTest(
  String name, {
  bool stale = false,
  http.Response? albumResponse,
  Future<void> Function(HomeCase home)? afterPlay,
}) {
  homeTest(name, (home) async {
    if (stale) await home.prefs.setString('cache_home', home.oldCache);
    if (albumResponse != null) home.albumResponses[1] = albumResponse;
    await home.mount();
    await home.playDaily();
    await afterPlay?.call(home);
  });
}

// 沿用 HomeCase 的请求计数、账号和存储，只替换本例指定的 HTTP 响应。
Future<void> _mountWithResponses(
  HomeCase home,
  http.Response? Function(Uri url) respond,
) async {
  final client = ApiClient(
    client: MockClient((request) async {
      final fallback = await home.respond(request);
      return respond(request.url) ?? fallback;
    }),
  );
  addTearDown(client.close);
  final app = home.app(home.rig) as MaterialApp;
  final shell = app.home! as AppShell;
  await home.tester.pumpWidget(
    MaterialApp(
      navigatorKey: app.navigatorKey,
      home: AppShell(
        api: MusicApi(client)..setSession(home.auth.session),
        auth: shell.auth,
        player: shell.player,
        cache: shell.cache,
        downloads: shell.downloads,
        theme: shell.theme,
        localMusic: shell.localMusic,
      ),
    ),
  );
}

Finder _cover(int id) => find.byWidgetPredicate((widget) {
  if (widget is! Image) return false;
  final image = widget.image;
  final provider = image is ResizeImage ? image.imageProvider : image;
  return provider is NetworkImage &&
      provider.url == 'https://image.invalid/$id.jpg';
});

Finder _onHome(String title) =>
    find.descendant(of: find.byType(HomePage), matching: find.text(title));

void _checkSnapshot(
  String? raw,
  String user,
  String hash,
  int album,
  DateTime since,
) {
  expect(raw, isNotNull);
  final snapshot = jsonDecode(raw!);
  expect(
    snapshot['savedAt'],
    inInclusiveRange(
      since.millisecondsSinceEpoch,
      DateTime.now().millisecondsSinceEpoch,
    ),
  );
  final data = snapshot['payload'];
  expect(
    data.keys,
    containsAll(['playlists', 'topSongs', 'recommendedSongCards']),
  );
  expect(data['userId'], user);
  expect(data['daily']['songs'].single['hash'], hash);
  expect(data['albums'].single['mediaId'], album);
  expect(data['topAlbums'].single['name'], '独立新碟');
}

enum _Old { daily, shop, retry }

Future<Completer<http.Response>> _startOld(HomeCase home, _Old old) async {
  final response = Completer<http.Response>();
  switch (old) {
    case _Old.daily:
      home.dailyResponses[1] = response.future;
    case _Old.shop:
      home.albumResponses[1] = response.future;
    case _Old.retry:
      home.albumResponses[1] = denied();
      home.albumResponses[2] = response.future;
  }
  await home.mount();
  await home.pumpUntil(
    () =>
        home.daily == 1 &&
        home.albums == 1 &&
        _onHome('独立新碟').evaluate().isNotEmpty,
  );
  if (old == _Old.retry) await home.retry(twice: true);
  expect(home.cache, isNull);
  expect(
    find.byTooltip('播放全部'),
    old == _Old.daily ? findsNothing : findsOneWidget,
  );
  return response;
}

void _retryTests() {
  for (final (path, label, list, key) in const [
    ('/top/playlist', '推荐歌单', 'special_list', 'playlists'),
    ('/top/song', '新歌速递', 'song_list', 'topSongs'),
    ('/top/album', '新碟上架', 'chn', 'topAlbums'),
  ]) {
    homeTest('$label 外层拒绝保留旧栏和完整快照，仅重试该栏后合入新内容', (home) async {
      final requests = <String>[];
      var attempts = 0;
      home.dailyResponses[2] = dailySongs('B');
      await _mountWithResponses(home, (url) {
        requests.add(url.path);
        if (url.path != path) return null;
        if (++attempts == 2) {
          return jsonResponse({
            'status': 0,
            'data': {list: []},
          });
        }
        final name = attempts == 1 ? '旧内容' : '新内容';
        final item = switch (path) {
          '/top/playlist' => {'specialid': '7', 'specialname': name},
          '/top/song' => {'hash': 'H7', 'songname': name},
          _ => {'albumid': '7', 'albumname': name},
        };
        return jsonResponse({
          'status': 1,
          'data': {
            list: [item],
          },
        });
      });
      await home.pumpUntil(() => home.cache != null);
      final original = home.cache;
      final title = key == 'topAlbums' ? 'name' : 'title';
      expect(home.payload[key].single[title], '旧内容');

      await home.refresh();
      await home.tester.pumpAndSettle();
      expect(_onHome('B'), findsWidgets);
      expect(home.cache, original, reason: '局部失败不得改写完整快照及 savedAt');
      expect(_onHome('旧内容'), findsWidgets);
      final retry = _onHome('重试$label');
      expect(retry, findsOneWidget);
      requests.clear();
      await home.tester.tap(retry);
      await home.pumpUntil(() => home.cache != original);
      expect(requests, [path]);
      expect(retry, findsNothing);
      expect(_onHome('新内容'), findsWidgets);
      expect(_onHome('旧内容'), findsNothing);
      expect(home.payload[key].single[title], '新内容');
      expect(home.payload['daily']['songs'].single['hash'], 'HB');
    });
  }

  for (final stale in [true, false]) {
    homeTest('每日 HTTP 200 业务拒绝，${stale ? "保留同号旧推荐" : "其余栏目全空"}时仅重试每日', (
      home,
    ) async {
      await home.rig.player.settingsRestored;
      home.rig.player.restoreFromServerQueue([restoredSong]);
      final old = stale ? home.snapshot(DateTime(2020)) : null;
      if (old != null) await home.prefs.setString('cache_home', old);
      home.albumResponses[1] = jsonResponse({'album_list': []});
      home.newReleasesResponse = jsonResponse({'chn': []});
      home.dailyResponses[1] = jsonResponse({
        'status': 0,
        'error_code': 42,
        'song_list': [],
      });
      final retry = Completer<http.Response>();
      home.dailyResponses[2] = retry.future;
      await home.mount();
      await home.tester.pumpAndSettle();
      expect(home.rig.player.autoPlayOnStartupEnabled, isTrue);
      expect(home.rig.player.canStartAutomatically, isTrue);
      expect(_onHome(restoredSong.title), stale ? findsWidgets : findsNothing);
      expect(home.cache, old);
      home.expectSilent();

      final retryAction = find.textContaining(RegExp(r'^重试'));
      await home.tester.tap(retryAction);
      if (stale) await home.tester.tap(retryAction);
      await home.tester.pump();
      expect(home.daily, 2);
      expect(
        (
          home.albums,
          home.newReleases,
          home.playlists,
          home.topSongs,
          home.cards.length,
          home.personalFm,
          home.shortVideoFm,
        ),
        (1, 1, 1, 1, 6, 1, 1),
      );
      final button = find.text('重试每日推荐');
      final pending = find.ancestor(
        of: button,
        matching: find.bySubtype<TextButton>(),
      );
      expect(home.tester.widget<TextButton>(pending).enabled, isFalse);
      expect(_onHome(restoredSong.title), stale ? findsWidgets : findsNothing);
      expect(home.cache, old);
      home.expectSilent();
      await home.rig.player.setAutoPlayOnStartupEnabled(false);
      retry.complete(dailySongs('B'));
      await home.pumpUntil(() => _onHome('B').evaluate().isNotEmpty);
      expect(button, findsNothing);
      expect(home.payload['daily']['songs'].single['hash'], 'HB');
      home.expectSilent();
    }, autoPlay: true);
  }

  for (final car in [false, true]) {
    homeTest('${car ? "车机" : "普通"}慢专辑迟到拒绝，连点只重试一次，再失败后恢复不抢暂停', (home) async {
      final first = Completer<http.Response>();
      final second = Completer<http.Response>();
      home.albumResponses[1] = first.future;
      home.albumResponses[2] = second.future;
      await home.prefs.setString('cache_home', home.oldCache);
      await home.mount();
      await home.playDaily();
      expect(_onHome('独立新碟'), findsWidgets);
      expect(home.cache, home.oldCache);
      if (car) expect(_cover(7), findsOneWidget);
      await home.rig.handler.pause();
      await home.tester.pump();
      home.expectPlayback(playing: false);
      first.complete(denied());
      await home.retry(twice: true);
      expect(_onHome('独立新碟'), findsWidgets);
      expect(_onHome('A'), findsWidgets);
      expect(find.byTooltip('播放全部'), findsOneWidget);
      final retry = find.ancestor(
        of: find.text('重试专辑商店'),
        matching: find.bySubtype<TextButton>(),
      );
      expect(home.tester.widget<TextButton>(retry).enabled, isFalse);
      second.complete(denied());
      await home.pumpUntil(() => home.tester.widget<TextButton>(retry).enabled);
      expect(home.cache, home.oldCache);
      if (car) expect(_cover(7), findsOneWidget);
      final start = DateTime.now();
      await home.retry();
      await home.pumpUntil(() => home.cache != home.oldCache);
      expect((home.daily, home.albums, home.newReleases), (1, 3, 1));
      expect((home.playlists, home.topSongs), (1, 1));
      expect(home.cards, hasLength(6));
      expect(_onHome('重试专辑商店'), findsNothing);
      expect(_onHome('独立新碟'), findsWidgets);
      if (car) {
        expect(_cover(7), findsNothing);
        expect(_cover(42), findsOneWidget);
      }
      _checkSnapshot(home.cache, home.user, 'HA', 42, start);
      home.expectPlayback(playing: false);
    }, car: car);
  }

  for (final old in _Old.values) {
    for (final lateOld in [true, false]) {
      homeTest('下拉期间旧${old.name}${lateOld ? "后" : "先"}返回，只接受新轮次', (home) async {
        final first = await _startOld(home, old);
        final start = DateTime.now();
        final current = Completer<http.Response>();
        final albumCount = home.albums + 1;
        home.dailyResponses[2] = old == _Old.daily
            ? current.future
            : dailySongs('B');
        home.albumResponses[albumCount] = old == _Old.daily
            ? shopPage(88)
            : current.future;
        await home.refresh();
        expect(home.albums, albumCount);
        expect(home.cards, hasLength(12));
        expect(home.newReleases, 2);
        expect((home.playlists, home.topSongs), (2, 2));
        expect(_onHome('独立新碟'), findsWidgets);
        expect(home.cache, isNull);
        void releaseOld() =>
            first.complete(old == _Old.daily ? dailySongs('旧轮') : shopPage(7));
        if (!lateOld) {
          releaseOld();
          await home.tester.pump();
          await home.tester.pump(const Duration(milliseconds: 350));
          expect(_onHome('旧轮'), findsNothing);
          expect(_cover(7), findsNothing);
          expect(home.cache, isNull);
        }
        current.complete(old == _Old.daily ? dailySongs('B') : shopPage(88));
        await home.pumpUntil(
          () => home.cache != null && _onHome('B').evaluate().isNotEmpty,
        );
        final saved = home.cache;
        _checkSnapshot(saved, home.user, 'HB', 88, start);
        if (lateOld) releaseOld();
        await home.tester.pump();
        await home.tester.pump(const Duration(milliseconds: 400));
        expect(_onHome('旧轮'), findsNothing);
        expect(_onHome('重试专辑商店'), findsNothing);
        if (old != _Old.daily) {
          expect(_cover(7), findsNothing);
          expect(_cover(88), findsOneWidget);
        }
        expect(_onHome('B'), findsWidgets);
        expect(_onHome('独立新碟'), findsWidgets);
        expect(home.cache, saved);
        expect((home.daily, home.albums), (2, albumCount));
        home.expectSilent();
        await home.tester.tap(find.byTooltip('播放全部'));
        await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
        home.expectPlayback(hash: 'HB');
      }, car: old != _Old.daily);
    }
  }
}

Future<String> _switch(HomeCase home) async {
  final other = '9${home.user}';
  await home.auth.loginWithSession(
    LoginSession(userId: other, token: 'other', t1: 't1'),
  );
  expect(home.auth.session?.userId, other);
  await home.tester.pump();
  return other;
}

void _useIsolatedPlaybackPrefs(HomeCase home) {
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = home.tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    paths,
    (call) async => throw MissingPluginException(call.method),
  );
  addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
}

void _fmTests() {
  Future<void> startSingleSongFm(HomeCase home) async {
    final player = home.rig.player;
    await player.settingsRestored;
    await advancePlayback(
      home.tester,
      player.startPersonalFm(initialSongs: [restoredSong]),
    );
  }

  for (final personal in [true, false]) {
    final station = personal ? '私人' : '短视频';
    homeTest('系统下一首取消$station FM，迟到的取歌错误不弹提示', (home) async {
      final late = Completer<http.Response>();
      final replies = personal
          ? home.personalFmResponses
          : home.shortVideoFmResponses;
      replies[2] = late.future;
      const next = Song(id: 'HB', hash: 'HB', title: 'B', artist: '歌手');
      home.rig.player.restoreFromServerQueue([restoredSong, next]);
      await home.mount();
      await home.tester.pumpAndSettle();
      await home.tester.tap(_onHome(personal ? '猜你喜欢' : '短视频热歌'));
      await home.pumpUntil(
        () => (personal ? home.personalFm : home.shortVideoFm) == 2,
      );
      await advancePlayback(home.tester, home.rig.handler.skipToNext());
      late.complete(denied());
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 300));
      expect(home.rig.handler.publishedSong, same(next));
      expect(home.rig.audio.playing, isTrue);
      expect(home.rig.player.errorMessage, isNull);
      expect(find.byIcon(Icons.error_outline_rounded), findsNothing);
    }, car: true);
  }

  homeTest('未取消的私人 FM 取歌失败仍显示提示', (home) async {
    home.personalFmResponses[2] = denied();
    await home.mount();
    await home.tester.pumpAndSettle();
    await home.tester.tap(_onHome('猜你喜欢'));
    await home.pumpUntil(() => home.rig.player.errorMessage != null);
    await home.tester.pump(const Duration(milliseconds: 300));
    expect(find.text(home.rig.player.errorMessage!), findsOneWidget);
    await home.tester.pump(const Duration(seconds: 4));
    await home.tester.pump(const Duration(milliseconds: 200));
  }, car: true);

  homeTest('私人 FM 已激活后切号，下一次点击启动新账号而不是切换旧账号', (home) async {
    home.personalFmResponses[1] = dailySongs('PA');
    home.personalFmResponses[2] = dailySongs('PB');
    await home.mount();
    await home.tester.pumpAndSettle();
    await home.tester.tap(_onHome('歌手 · PA'));
    await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
    await home.pumpUntil(() => !home.rig.player.isLoadingPersonalFm);
    expect(home.rig.player.isPersonalFmActive, isTrue);

    await _switch(home);
    await home.pumpUntil(() => _onHome('歌手 · PB').evaluate().isNotEmpty);
    expect(home.rig.player.isPersonalFmActive, isFalse);
    await home.tester.tap(_onHome('歌手 · PB'));
    await home.pumpUntil(() => home.rig.audio.playCallCount == 2);
    await home.pumpUntil(() => !home.rig.player.isLoadingPersonalFm);
    expect(home.urls, ['HPA', 'HPB']);
    expect(home.rig.audio.playing, isTrue);
    expect(home.rig.player.currentSong?.hash, 'HPB');
    expect(home.rig.player.isPersonalFmActive, isTrue);
  }, car: true);

  homeTest('私人 FM 重启仅同号恢复，切号后首页点播新批次', (home) async {
    _useIsolatedPlaybackPrefs(home);
    await startSingleSongFm(home);
    await home.tester.pump(const Duration(milliseconds: 600));
    final store = PlaybackStateStore();
    final snapshot = await store.readQueue();
    expect(snapshot.song?.hash, restoredSong.hash);
    final restarted = PlaybackRig(home.api);
    try {
      await restarted.player.settingsRestored;
      await restarted.player.restoreQueueState();
      expect(restarted.player.isPersonalFmActive, isTrue);
      home.personalFmResponses[2] = dailySongs('PB');
      await home.mount(restarted);
      await home.tester.pumpAndSettle();
      await _switch(home);
      expect(restarted.player.isPersonalFmActive, isFalse);
      await home.pumpUntil(() => _onHome('歌手 · PB').evaluate().isNotEmpty);
      await home.tester.tap(_onHome('猜你喜欢'));
      await home.pumpUntil(() => restarted.audio.playCallCount == 1);
      expect(restarted.handler.publishedSong?.hash, 'HPB');
    } finally {
      await home.unmount();
      await restarted.dispose();
    }
    for (final navigation in [
      snapshot.navigation,
      {'fm': true},
    ]) {
      await store.writeQueue(
        mode: home.rig.player.playbackMode,
        song: snapshot.song,
        queue: snapshot.queue,
        origin: null,
        navigation: navigation,
      );
      final other = PlaybackRig(home.api);
      try {
        await other.player.settingsRestored;
        await other.player.restoreQueueState();
        expect(other.player.isPersonalFmActive, isFalse);
        expect(other.player.currentSong, isNull);
        if (!navigation.containsKey('fmAccountId')) {
          home.api.setSession(null);
          await other.player.restoreQueueState();
          await other.player.prepareRestoredSong(autoPlay: true);
          await other.player.next();
          expect(other.audio.loadAttempts, isEmpty);
          expect(home.personalFm, 2);
          home.api.setSession(home.auth.session);
          expect(other.player.isPersonalFmActive, isFalse);
          expect(other.player.currentSong, isNull);
        }
      } finally {
        await other.dispose();
      }
    }
  }, car: true);

  homeTest('私人 FM 队尾续杯合并应用、系统与深链的连续下一首', (home) async {
    await startSingleSongFm(home);
    final player = home.rig.player;
    final batch = Completer<http.Response>();
    home.personalFmResponses[1] = batch.future;
    final refill = player.next();
    await home.pumpUntil(() => home.personalFm == 1);
    await player.next();
    await home.rig.handler.skipToNext();
    await DeepLinkService.handleLink(
      'kgka://control?action=next',
      player: player,
      api: home.api,
    );
    batch.complete(dailySongs('B'));
    await advancePlayback(home.tester, refill);
    expect(home.personalFm, 1);
    expect(home.rig.handler.publishedSong?.hash, 'HB');
    expect(home.rig.audio.playCallCount, 2);
  });

  homeTest('私人 FM 自动续杯进入下一首取链后切号，旧歌不得起播', (home) async {
    await startSingleSongFm(home);
    final rig = home.rig;
    final late = Completer<http.Response>();
    home.personalFmResponses[1] = dailySongs('B');
    home.urlResponses['HB'] = late.future;
    rig.audio.emitCompleted();
    await home.pumpUntil(() => home.urls.contains('HB'));
    await _switch(home);
    expect(rig.player.isPreparing, isFalse);
    await advancePlayback(home.tester, rig.handler.play());
    late.complete(
      jsonResponse({
        'url': ['https://audio.invalid/HB.flac'],
      }),
    );
    await home.tester.pump();
    await home.tester.pump(const Duration(milliseconds: 400));
    expect(rig.audio.playCallCount, 1);
    expect(rig.audio.loadAttempts, hasLength(1));
    expect(rig.audio.playing, isFalse);
    expect(rig.player.isPersonalFmActive, isFalse);
  });

  for (final personal in [true, false]) {
    final station = personal ? '私人' : '短视频';
    homeTest('$station FM 首曲取链中换档再切号，旧账号地址返回后不得起播', (home) async {
      final lateUrl = Completer<http.Response>();
      final title = personal ? 'PA' : 'VA';
      final hash = 'H$title';
      if (personal) {
        home.personalFmResponses[1] = dailySongs(title);
      } else {
        home.shortVideoFmResponses[1] = fmSongs(title);
        home.shortVideoFmResponses[2] = fmSongs(title);
      }
      home.dailyResponses[2] = dailySongs('B');
      home.urlResponses[hash] = lateUrl.future;
      home.rig.player.restoreFromServerQueue([restoredSong]);
      await home.mount();
      await home.pumpUntil(() => _onHome('歌手 · $title').evaluate().isNotEmpty);
      await home.tester.tap(_onHome(personal ? '猜你喜欢' : '短视频热歌'));
      await home.pumpUntil(() => home.urls.contains(hash));
      final reload = home.rig.player.setAudioQuality(
        AudioQuality.high,
        reloadCurrent: true,
      );
      await home.pumpUntil(() => home.urls.length == 2);
      await _switch(home);
      await home.pumpUntil(() => _onHome('B').evaluate().isNotEmpty);
      lateUrl.complete(
        jsonResponse({
          'url': ['https://audio.invalid/$hash.flac'],
        }),
      );
      await advancePlayback(home.tester, reload);
      await home.tester.pump(const Duration(milliseconds: 400));
      home.expectSilent(requested: [hash, hash]);
      expect(home.rig.player.currentSong?.hash, 'HR');
      expect(home.rig.player.queue.single.hash, 'HR');
      expect(home.rig.player.isPersonalFmActive, isFalse);
      expect(_onHome('歌手 · $title'), findsNothing);
    }, car: true);
  }

  homeTest('车机同一首页切号后点私人 FM，只播放新账号的预览', (home) async {
    home.personalFmResponses[1] = dailySongs('PA');
    home.personalFmResponses[2] = dailySongs('PB');
    home.shortVideoFmResponses[1] = fmSongs('VA');
    home.shortVideoFmResponses[2] = fmSongs('VB');
    home.dailyResponses[2] = dailySongs('B');
    await home.mount();
    await home.tester.pumpAndSettle();
    final state = home.tester.state(find.byType(HomePage));
    expect(_onHome('歌手 · PA'), findsOneWidget);
    expect(_onHome('歌手 · VA'), findsOneWidget);
    await _switch(home);
    await home.pumpUntil(() => _onHome('B').evaluate().isNotEmpty);
    expect(home.tester.state(find.byType(HomePage)), same(state));
    await home.tester.tap(_onHome('猜你喜欢'));
    await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
    home.expectPlayback(hash: 'HPB');
    expect((home.personalFm, home.shortVideoFm), (2, 2));
    expect(_onHome('歌手 · PA'), findsNothing);
    expect(_onHome('歌手 · VA'), findsNothing);
    expect(_onHome('歌手 · VB'), findsOneWidget);
  }, car: true);

  for (final click in [true, false]) {
    homeTest('车机同一首页切号，旧短视频 FM ${click ? "点播" : "预览"}迟到不覆盖新账号', (home) async {
      final late = Completer<http.Response>();
      if (click) home.shortVideoFmResponses[1] = fmSongs('VA');
      home.shortVideoFmResponses[click ? 2 : 1] = late.future;
      home.shortVideoFmResponses[click ? 3 : 2] = fmSongs('VB');
      home.dailyResponses[2] = dailySongs('B');
      home.rig.player.restoreFromServerQueue([restoredSong]);
      await home.mount();
      await home.pumpUntil(() => _onHome('A').evaluate().isNotEmpty);
      if (click) {
        expect(_onHome('歌手 · VA'), findsOneWidget);
        await home.tester.tap(_onHome('短视频热歌'));
        await home.pumpUntil(() => home.shortVideoFm == 2);
      }
      await _switch(home);
      await home.pumpUntil(() => _onHome('B').evaluate().isNotEmpty);
      late.complete(fmSongs('旧号'));
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 400));
      home.expectSilent();
      expect(home.rig.player.queue.single.hash, 'HR');
      expect(home.rig.player.currentSong?.hash, 'HR');
      expect(_onHome('歌手 · 旧号'), findsNothing);
      expect(_onHome('歌手 · VB'), findsOneWidget);
      expect(home.shortVideoFm, click ? 3 : 2);
    }, car: true);
  }
}

void _cacheTests() {
  late HomeDisk loginDisk;
  homeTest(
    '读取本地资料期间挂载，新鲜空快照等同号核对结束才预载',
    (home) async {
      await home.prefs.setString('ka_music_user_id', home.user);
      await home.prefs.setString('ka_music_token', 'test-only');
      home.auth
        ..session = null
        ..isRestoring = true;
      home.api.setSession(null);
      home.rig.player.restoreFromServerQueue([restoredSong]);
      loginDisk.raw = home.snapshot(DateTime.now(), playable: false);
      final profile = loginDisk.profileRead = Completer<void>();
      final response = home.renewal = Completer<http.Response>();
      final restoring = home.auth.restore();
      await home.auth.localCredentialsRestored;
      await home.mount();
      await home.tester.pumpAndSettle();
      expect(_cover(7), findsOneWidget);
      expect(home.checks, 0);
      home.expectSilent();
      profile.complete();
      await home.pumpUntil(() => home.checks == 1);
      home.expectSilent();
      response.complete(
        jsonResponse({'userid': home.user, 'token': 'renewed'}),
      );
      await restoring;
      await home.pumpUntil(() => home.rig.handler.publishedSong != null);
      expect(home.daily, 0);
      home.expectPlayback(hash: 'HR', playing: false, calls: 0);
    },
    autoPlay: true,
    car: true,
    store: () => loginDisk = HomeDisk(),
  );

  for (final (match, fresh) in [(true, false), (false, false), (false, true)]) {
    final cache = fresh ? '新鲜快照自播' : '过期快照刷新';
    homeTest('$cache 等待登录核对，${match ? "同号放行一次" : "异号清会话且不请求首页"}', (home) async {
      await home.prefs.setString('ka_music_user_id', home.user);
      await home.prefs.setString('ka_music_token', 'test-only');
      await home.prefs.setString(
        'cache_home',
        home.snapshot(fresh ? DateTime.now() : DateTime(2020)),
      );
      home.auth
        ..session = null
        ..isRestoring = true;
      home.api.setSession(null);
      final response = home.renewal = Completer<http.Response>();
      await home.mount();
      final restoring = home.auth.restore();
      await home.pumpUntil(
        () =>
            home.checks == 1 &&
            _onHome(restoredSong.title).evaluate().isNotEmpty,
      );
      if (fresh) {
        expect(home.rig.player.autoPlayOnStartupEnabled, isTrue);
        await home.tester.pump(const Duration(milliseconds: 400));
        home.expectSilent();
        // 凭据仍未核对完，重建后也不能从内存快照起播。
        await home.unmount();
        await home.mount();
        await home.tester.pump();
        await home.tester.pump(const Duration(milliseconds: 400));
        expect(_onHome(restoredSong.title), findsWidgets);
      }
      expect((home.daily, home.albums, home.newReleases), (0, 0, 0));
      expect(home.cards, isEmpty);
      home.expectSilent();
      response.complete(
        jsonResponse({
          'userid': match ? home.user : 'other',
          'token': 'renewed',
        }),
      );
      await restoring;
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 400));
      if (match) {
        await home.pumpUntil(() => _onHome('A').evaluate().isNotEmpty);
        expect((home.daily, home.albums, home.newReleases), (1, 1, 1));
        expect(home.cards, hasLength(6));
      } else {
        expect(home.auth.isLoggedIn, isFalse);
        expect(_onHome(restoredSong.title), findsNothing);
        expect((home.daily, home.albums, home.newReleases), (0, 0, 0));
        expect(home.cards, isEmpty);
      }
      home.expectSilent();
    }, autoPlay: fresh);
  }
  for (final old in _Old.values) {
    homeTest('同一首页切号后旧${old.name}迟到，不改展示、播放和新账号快照', (home) async {
      final first = await _startOld(home, old);
      final state = home.tester.state(find.byType(HomePage));
      final start = DateTime.now();
      home.dailyResponses[2] = dailySongs('B');
      home.albumResponses[home.albums + 1] = shopPage(88);
      final other = await _switch(home);
      await home.pumpUntil(
        () => home.cache != null && _onHome('B').evaluate().isNotEmpty,
      );
      expect(home.tester.state(find.byType(HomePage)), same(state));
      final saved = home.cache;
      _checkSnapshot(saved, other, 'HB', 88, start);
      expect(_cover(88), findsOneWidget);
      await home.rig.player.setAutoPlayOnStartupEnabled(true);
      first.complete(old == _Old.daily ? dailySongs('旧号') : shopPage(7));
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 400));
      expect(_onHome('A'), findsNothing);
      expect(_onHome('旧号'), findsNothing);
      expect(_onHome('B'), findsWidgets);
      expect(_cover(7), findsNothing);
      expect(_cover(88), findsOneWidget);
      expect(home.cache, saved);
      home.expectSilent();
      await home.tester.tap(find.byTooltip('播放全部'));
      await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
      home.expectPlayback(hash: 'HB');
    }, car: true);
  }
  for (final logout in [true, false]) {
    homeTest('${logout ? "退出账号" : "销毁首页"}后旧每日返回，不展示、不自播、不落盘', (home) async {
      final first = await _startOld(home, _Old.daily);
      if (logout) {
        await home.auth.logout();
        expect(home.auth.isLoggedIn, isFalse);
      } else {
        await home.unmount();
      }
      first.complete(dailySongs('旧号'));
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 400));
      expect(_onHome('旧号'), findsNothing);
      expect(home.cache, isNull);
      home.expectSilent();
    }, autoPlay: true);
  }
  homeTest('同账号当天旧格式快照可播，重建只读内存', (home) async {
    final now = DateTime.now();
    final earlier = now.subtract(const Duration(minutes: 29));
    final fresh = home.snapshot(
      DateUtils.isSameDay(now, earlier) ? earlier : now,
    );
    await home.prefs.setString('cache_home', fresh);
    await home.mount();
    await home.pumpUntil(
      () => _onHome(restoredSong.title).evaluate().isNotEmpty,
    );
    expect(home.cache, fresh);
    await home.unmount();
    await home.prefs.remove('cache_home');
    await home.mount();
    await home.tester.pump();
    expect(_onHome(restoredSong.title), findsWidgets);
    expect((home.daily, home.albums, home.newReleases), (0, 0, 0));
    expect(home.cards, isEmpty);
    await home.tester.tap(find.byTooltip('播放全部'));
    await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
    home.expectPlayback(hash: 'HR');
  });
  for (final reason in ['30 分钟', '跨天', '未来', '异账号']) {
    homeTest('旧格式快照$reason 时重新请求，同号先展示旧推荐', (home) async {
      final now = DateTime.now();
      final savedAt = switch (reason) {
        '30 分钟' => now.subtract(const Duration(minutes: 30)),
        '跨天' => DateUtils.dateOnly(
          now,
        ).subtract(const Duration(milliseconds: 1)),
        '未来' => now.add(const Duration(minutes: 5)),
        _ => now,
      };
      final foreign = reason == '异账号';
      final old = home.snapshot(savedAt, account: foreign ? '999' : null);
      await home.prefs.setString('cache_home', old);
      final pending = Completer<http.Response>();
      home.dailyResponses[1] = pending.future;
      await home.mount();
      await home.pumpUntil(
        () => home.daily == 1 && _onHome('独立新碟').evaluate().isNotEmpty,
      );
      expect(
        _onHome(restoredSong.title),
        foreign ? findsNothing : findsWidgets,
      );
      expect(home.cache, old);
      home.expectSilent();
      pending.complete(dailySongs('A'));
      await home.pumpUntil(
        () => home.cache != old && _onHome('A').evaluate().isNotEmpty,
      );
      _checkSnapshot(home.cache, home.user, 'HA', 42, now);
      expect(_onHome(restoredSong.title), findsNothing);
    });
  }
  for (final change in ['切 C', '退出']) {
    late HomeDisk disk;
    homeTest('A 写入悬置，B 等待落盘时$change，不补写 B', (home) async {
      final start = DateTime.now();
      await home.mount();
      await home.pumpUntil(() => disk.writes.length == 1);
      home.dailyResponses[2] = dailySongs('B');
      home.albumResponses[2] = shopPage(88);
      await _switch(home);
      await home.pumpUntil(() => _onHome('B').evaluate().isNotEmpty);
      if (change == '退出') {
        await home.unmount();
        await home.auth.logout();
      } else {
        home.dailyResponses[3] = dailySongs('C');
        home.albumResponses[3] = shopPage(99);
        await home.auth.loginWithSession(
          LoginSession(userId: '8${home.user}', token: 'third', t1: 't1'),
        );
        await home.pumpUntil(() => _onHome('C').evaluate().isNotEmpty);
      }
      disk.first.complete();
      await home.tester.pump();
      if (change == '退出') {
        expect(disk.writes, hasLength(1));
        _checkSnapshot(disk.raw, home.user, 'HA', 42, start);
      } else {
        expect(disk.writes, hasLength(2));
        _checkSnapshot(disk.raw, '8${home.user}', 'HC', 99, start);
      }
    }, store: () => disk = HomeDisk());
  }
  for (final rebuild in [false, true]) {
    late HomeDisk disk;
    homeTest('A 慢写时能点播，切 B${rebuild ? " 并重建首页" : ""}后最终落盘 B', (home) async {
      final start = DateTime.now();
      await home.mount();
      await home.playDaily();
      expect(disk.writes, hasLength(1));
      _checkSnapshot(disk.writes.single, home.user, 'HA', 42, start);
      expect(disk.raw, isNull);
      await home.rig.handler.pause();
      await home.tester.pump();
      home.dailyResponses[2] = dailySongs('B');
      home.albumResponses[2] = shopPage(88);
      final other = await _switch(home);
      await home.pumpUntil(() => _onHome('B').evaluate().isNotEmpty);
      if (rebuild) {
        await home.unmount();
        await home.mount();
        await home.tester.pump();
        expect(_onHome('B'), findsWidgets);
        expect((home.daily, home.albums), (2, 2));
      }
      expect(disk.writes, hasLength(1));
      disk.first.complete();
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 100));
      _checkSnapshot(disk.raw, other, 'HB', 88, start);
      expect(disk.writes, hasLength(2));
      expect(home.cache, isNull);
      home.expectPlayback(playing: false);
    }, store: () => disk = HomeDisk());
  }
}

void _startupTests() {
  for (final action in ['等待完成', '系统暂停', '切号', '下拉刷新']) {
    homeTest('每日先返回合法空，队列后恢复，$action 时核对预载', (home) async {
      // 让真实恢复流程只读取本例的隔离偏好。
      _useIsolatedPlaybackPrefs(home);
      await home.prefs.setString(
        'playback.queue',
        jsonEncode([restoredSong.toCache()]),
      );
      final restored = Completer<void>();
      home.playbackRestored = restored.future;
      home.dailyResponses[1] = jsonResponse({'song_list': []});
      await home.mount();
      await home.pumpUntil(() => home.cache != null);
      expect(home.payload['daily']['songs'], isEmpty);
      expect(home.rig.player.currentSong, isNull);
      expect(home.rig.player.autoPlayOnStartupEnabled, isTrue);
      home.expectSilent();
      expect(
        await advancePlayback(home.tester, home.rig.player.restoreQueueState()),
        isTrue,
      );
      expect(home.rig.player.currentSong?.hash, 'HR');
      await home.tester.pump();
      home.expectSilent();
      home.dailyResponses[2] = denied();
      switch (action) {
        case '系统暂停':
          await home.rig.handler.pause();
        case '切号':
          await _switch(home);
        case '下拉刷新':
          await home.refresh();
      }
      restored.complete();
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 400));
      if (action == '等待完成') {
        home.expectPlayback(hash: 'HR', playing: false, calls: 0);
      } else {
        home.expectSilent();
      }
    }, autoPlay: true);
  }

  for (final empty in [false, true]) {
    homeTest('推荐自播开启，每日悬置后${empty ? "明确返回空才预载" : "拒绝也不预载"}', (home) async {
      await home.rig.player.settingsRestored;
      home.rig.player.restoreFromServerQueue([restoredSong]);
      final response = await _startOld(home, _Old.daily);
      expect(home.rig.player.currentSong?.hash, 'HR');
      expect(home.rig.player.autoPlayOnStartupEnabled, isTrue);
      expect(home.rig.player.canStartAutomatically, isTrue);
      home.expectSilent();
      response.complete(empty ? jsonResponse({'song_list': []}) : denied());
      if (empty) {
        await home.pumpUntil(() => home.rig.handler.publishedSong != null);
        home.expectPlayback(hash: 'HR', playing: false, calls: 0);
        expect(home.payload['daily']['songs'], isEmpty);
      } else {
        await home.pumpUntil(() => find.text('重试每日推荐').evaluate().isNotEmpty);
        await home.tester.pump(const Duration(milliseconds: 400));
        home.expectSilent();
        expect(home.cache, isNull);
      }
    }, autoPlay: true);
  }
  homeTest('每日未回先点旧推荐再暂停，返回新每日不覆盖手动选曲', (home) async {
    final response = Completer<http.Response>();
    home.dailyResponses[1] = response.future;
    await home.prefs.setString('cache_home', home.snapshot(DateTime(2020)));
    await home.mount();
    await home.pumpUntil(
      () => home.daily == 1 && find.byTooltip('播放全部').evaluate().isNotEmpty,
    );
    home.expectSilent();
    await home.tester.tap(find.byTooltip('播放全部'));
    await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
    await home.rig.handler.pause();
    await home.tester.pump();
    home.expectPlayback(hash: 'HR', playing: false);
    response.complete(dailySongs('A'));
    await home.pumpUntil(() => _onHome('A').evaluate().isNotEmpty);
    await home.tester.pump(const Duration(milliseconds: 400));
    home.expectPlayback(hash: 'HR', playing: false);
  }, autoPlay: true);

  for (final action in ['系统暂停', '关自播', '退出', '切号', '销毁']) {
    homeTest('每日已返回，延迟自播前$action 使旧回调失效', (home) async {
      final first = await _startOld(home, _Old.daily);
      first.complete(dailySongs('A'));
      await home.tester.pump();
      await home.tester.pump();
      expect(_onHome('A'), findsWidgets);
      expect(home.rig.player.autoPlayOnStartupEnabled, isTrue);
      home.expectSilent();
      switch (action) {
        case '系统暂停':
          await home.rig.handler.pause();
        case '关自播':
          await home.rig.player.setAutoPlayOnStartupEnabled(false);
        case '退出':
          await home.auth.logout();
        case '切号':
          home.dailyResponses[2] = denied();
          await _switch(home);
        case '销毁':
          await home.unmount();
      }
      await home.tester.pump();
      await home.tester.pump(const Duration(milliseconds: 400));
      home.expectSilent();
    }, autoPlay: true);
  }

  homeTest('推荐自播开启，下拉后旧每日迟到不接管播放', (home) async {
    final first = await _startOld(home, _Old.daily);
    home.dailyResponses[2] = denied();
    await home.refresh();
    await home.pumpUntil(() => find.text('重试每日推荐').evaluate().isNotEmpty);
    first.complete(dailySongs('旧轮'));
    await home.tester.pump();
    await home.tester.pump(const Duration(milliseconds: 400));
    expect(_onHome('旧轮'), findsNothing);
    expect(home.cache, isNull);
    home.expectSilent();
  }, autoPlay: true);
}

void _paginationTests() {
  for (final failFirst in [false, true]) {
    homeTest('专辑商店分页${failFirst ? "坏页后滚动重试原页" : "正常翻页"}，明确空页结束', (home) async {
      final failed = Completer<http.Response>();
      if (failFirst) home.albumResponses[1] = failed.future;
      final page = failFirst ? 2 : 1;
      home.albumResponses[page] = jsonResponse({
        'code': 200,
        'data': {
          'status': 1,
          'album_list': List.generate(
            30,
            (i) => {'media_id': 100 + i, 'album_name': '次页$i'},
          ),
        },
      });
      home.albumResponses[page + 1] = jsonResponse({'album_list': []});
      final initial = List.generate(
        8,
        (i) =>
            AlbumShopItem.fromJson({'media_id': i + 1, 'album_name': '首批$i'}),
      );
      await home.tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          home: AlbumShopPage(
            api: home.api,
            auth: home.auth,
            player: home.rig.player,
            initialAlbums: initial,
          ),
        ),
      );
      final scroll = find.byType(CustomScrollView);
      await home.tester.drag(scroll, const Offset(0, -120));
      await home.pumpUntil(() => home.pages.isNotEmpty);
      if (failFirst) {
        expect(home.pages, ['2']);
        failed.complete(
          jsonResponse({
            'status': 0,
            'data': {'album_list': []},
          }),
        );
        await home.tester.pump();
        await home.tester.pump(const Duration(milliseconds: 400));
        expect(find.text('已加载全部'), findsNothing);
        expect(home.pages, ['2']);
        await home.tester.drag(scroll, const Offset(0, -80));
      }
      await home.pumpUntil(() => home.pages.length == page);
      expect(home.pages, [if (failFirst) '2', '2']);
      await home.tester.drag(scroll, const Offset(0, -360));
      await home.tester.pump();
      expect(find.text('次页0'), findsOneWidget);
      await home.tester.drag(scroll, const Offset(0, -5400));
      await home.pumpUntil(() => home.pages.length == page + 1);
      await home.tester.drag(scroll, const Offset(0, -240));
      await home.pumpUntil(() => find.text('已加载全部').evaluate().isNotEmpty);
      expect(find.text('次页29'), findsOneWidget);
      await home.tester.drag(scroll, const Offset(0, 70));
      await home.tester.pump();
      expect(home.pages, [if (failFirst) '2', '2', '3']);
      expect(home.cache, isNull);
    });
  }
}

void main() {
  _paginationTests();
  _fmTests();
  _startupTests();
  _cacheTests();
  _retryTests();
  _homeTest('六路正常时首页播放全部发布 HA');
  homeTest('第 2 张推荐卡 403 时展示并缓存其余成功卡，仍可点播每日推荐', (home) async {
    home.rejectCard = true;
    await _mountWithResponses(home, (url) {
      if (url.path != '/top/card') return null;
      final id = url.queryParameters['card_id'];
      if (id == '2') return null;
      return jsonResponse({
        'rec_desc': '推荐卡$id',
        'song_list': [
          {'hash': 'C$id', 'songname': '单曲$id'},
        ],
      });
    });
    await home.playDaily();
    expect(_onHome('推荐卡1'), findsOneWidget);
    expect(_onHome('推荐卡3'), findsOneWidget);
    expect(_onHome('经典怀旧金曲'), findsNothing);
    final cards = home.payload['recommendedSongCards'] as List;
    expect(cards.map((card) => card['cardId']), [1, 3, 4, 5, 6]);
    expect(cards.map((card) => card['songs'].single['hash']), [
      'C1',
      'C3',
      'C4',
      'C5',
      'C6',
    ]);
  });
  _homeTest(
    '仅专辑商店 403 仍可播放，不写残缺快照',
    albumResponse: denied(),
    afterPlay: (home) async => expect(home.cache, isNull),
  );

  homeTest('专辑商店仍悬置时就能播放每日推荐', (home) async {
    final pending = Completer<http.Response>();
    home.albumResponses[1] = pending.future;
    await home.mount();
    await home.playDaily();
    expect(pending.isCompleted, isFalse);
    expect(home.cache, isNull);
    pending.complete(shopPage(42));
    await home.pumpUntil(() => home.cache != null);
    expect(home.payload['albums'].single['mediaId'], 42);
    home.expectPlayback();
  });
  _homeTest(
    '局部重试只重取专辑，不重复点播',
    albumResponse: denied(),
    afterPlay: (home) async {
      await home.tester.tap(find.text('重试专辑商店'));
      await home.pumpUntil(() => home.cache != null);
      expect((home.daily, home.albums), (1, 2));
      expect(home.cards, hasLength(6));
      expect(home.payload['userId'], home.user);
      expect(home.payload['albums'].single['mediaId'], 42);
      expect(home.payload['daily']['songs'].single['hash'], 'HA');
      home.expectPlayback();
    },
  );
  for (final (label, response) in [
    ('HTTP 403', denied()),
    (
      '非对象行',
      jsonResponse({
        'album_list': [
          {'media_id': 42},
          null,
        ],
      }),
    ),
    (
      '非正和无效 ID',
      jsonResponse({
        'album_list': [
          {'media_id': -1},
          {'media_id': 'x'},
          {'media_id': 0},
        ],
      }),
    ),
    (
      '外层冲突',
      jsonResponse({
        'success': true,
        'code': 403,
        'data': {'status': 1, 'album_list': []},
      }),
    ),
    (
      '内层冲突',
      jsonResponse({
        'code': 200,
        'data': {'status': 1, 'success': false, 'album_list': []},
      }),
    ),
    ('缺列表', jsonResponse({})),
    ('列表类型错误', jsonResponse({'album_list': {}})),
    (
      '无有效行',
      jsonResponse({
        'album_list': [{}],
      }),
    ),
    (
      '外层拒绝',
      jsonResponse({
        'status': 0,
        'data': {'album_list': []},
      }),
    ),
    (
      '内层拒绝',
      jsonResponse({
        'data': {'error_code': 3, 'album_list': []},
      }),
    ),
  ]) {
    _homeTest(
      '同账号专辑$label 保留旧专辑及保存时间',
      stale: true,
      albumResponse: response,
      afterPlay: (home) async {
        expect(home.cache, home.oldCache);
        expect(home.payload['albums'].single['mediaId'], 7);
      },
    );
  }
  _homeTest(
    '包裹的成功空列表清除同账号旧专辑',
    stale: true,
    albumResponse: jsonResponse({
      'status': 1,
      'data': {'album_list': []},
    }),
    afterPlay: (home) async {
      expect(home.payload['albums'], isEmpty);
      expect(home.payload['daily']['songs'].single['hash'], 'HA');
    },
  );
  _homeTest(
    '原始成功空列表清除同账号旧专辑',
    stale: true,
    albumResponse: jsonResponse({'album_list': []}),
    afterPlay: (home) async {
      expect(home.payload['albums'], isEmpty);
      expect(home.payload['daily']['songs'].single['hash'], 'HA');
    },
  );
}
