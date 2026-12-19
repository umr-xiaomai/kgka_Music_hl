import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart'
    show PlaybackMode;
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/audio_route_monitor.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/deep_link_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/playback.dart';

class _PlaybackApi extends MusicApi {
  _PlaybackApi(super.client);
  int searches = 0;
  SongClimax? climax;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.high,
    bool hashOnly = false,
  }) async =>
      PlayUrl(url: 'https://audio.invalid/${song.hash}.mp3', hash: song.hash);

  @override
  Future<SongClimax?> songClimax(String hash) async => climax;

  @override
  Future<List<Song>> searchSongs(
    String keyword, {
    int page = 1,
    int pageSize = 30,
  }) async {
    searches++;
    return [];
  }
}

void main() {
  const a = Song(id: '1', hash: 'HA', title: 'A', artist: '歌手');
  const b = Song(id: '2', hash: 'HB', title: 'B', artist: '歌手');

  // 让播放器自己的起播确认、重试和完成兜底定时器在测试时钟内运行。
  void sessionTest(
    String name,
    Future<void> Function(WidgetTester, PlaybackRig, _PlaybackApi) run,
  ) {
    testWidgets(name, (tester) async {
      SharedPreferences.setMockInitialValues({});
      final client = ApiClient(
        client: MockClient((_) async => http.Response('{}', 200)),
      );
      final api = _PlaybackApi(client);
      final rig = PlaybackRig(api);
      try {
        await rig.player.settingsRestored;
        await run(tester, rig, api);
      } finally {
        await rig.dispose();
        client.close();
      }
    });
  }

  sessionTest('单曲循环先由位置兜底，再由原生完成事件触发下一轮', (tester, rig, api) async {
    final audio = rig.audio;
    await advancePlayback(tester, rig.player.playSong(a, queue: const [a]));
    rig.player.playbackMode = PlaybackMode.singleLoop;
    final before = audio.seekCount;
    audio.emitPosition(const Duration(milliseconds: 99900));
    await tester.pump(const Duration(milliseconds: 900));
    expect(audio.seekCount, before + 1);
    expect(audio.lastSeekTarget, Duration.zero);
    audio.emitCompleted();
    await tester.pump(const Duration(milliseconds: 800));
    expect(audio.seekCount, before + 2);
    expect(audio.lastSeekTarget, Duration.zero);
    expect(audio.playing, isTrue);
  });

  sessionTest('手动定位退出高潮试听，正常试听到点按完成暂停', (tester, rig, api) async {
    api.climax = const SongClimax(
      hash: 'HA',
      startTime: Duration(seconds: 20),
      endTime: Duration(seconds: 40),
    );
    final player = rig.player;
    await advancePlayback(tester, player.playSong(a, queue: const [a]));
    expect(await advancePlayback(tester, player.playClimaxPreview()), isTrue);
    await player.seek(const Duration(seconds: 25));
    rig.audio.emitPosition(const Duration(seconds: 45));
    await tester.pump();
    expect(rig.audio.playing, isTrue);
    expect(await advancePlayback(tester, player.playClimaxPreview()), isTrue);
    rig.audio.emitPosition(const Duration(seconds: 41));
    await tester.pump();
    expect(rig.audio.playing, isFalse);
    expect(player.debugPlaybackGuard.lastPause, PauseCause.completion);
  });

  sessionTest('永久失焦后，主动开私人 FM 和切音质仍可播放', (tester, rig, api) async {
    final player = rig.player;
    void loseFocus() => player.debugPlaybackGuard.recordInterruptionBegin(
      InterruptionPhase.permanent,
      wasPlaying: rig.audio.playing,
      currentRoute: AudioRouteSnapshot.unknown(),
    );
    loseFocus();
    expect(
      await advancePlayback(
        tester,
        player.startPersonalFm(initialSongs: const [a]),
      ),
      isTrue,
    );
    expect(rig.audio.playing, isTrue);
    loseFocus();
    await advancePlayback(
      tester,
      player.setAudioQuality(AudioQuality.standard, reloadCurrent: true),
    );
    expect(rig.audio.playing, isTrue);
  });

  sessionTest('首次起播回落，重试前失去播放权限则不再请求引擎', (tester, rig, api) async {
    rig.handler.attachPlaybackGate(
      (_) =>
          rig.audio.playCallCount == 0 ? PlayDecision.allow : PlayDecision.deny,
    );
    rig.audio.failFirstPlayAttempt = true;
    await advancePlayback(
      tester,
      rig.handler.playInternal(PlayOrigin.automatic),
    );
    expect(rig.audio.playCallCount, 1);
    expect(rig.audio.playing, isFalse);
  });

  sessionTest('未登录时不搜索，冷启动控制命令等待播放恢复', (tester, rig, api) async {
    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    addTearDown(auth.dispose);
    await auth.restore();
    await DeepLinkService.handleLink(
      'kgka://play?keyword=晴天',
      player: rig.player,
      api: api,
      auth: auth,
    );
    expect(api.searches, 0);
    expect(rig.player.currentSong, isNull);
    final restore = Completer<void>();
    final next = DeepLinkService.handleLink(
      'kgka://control?action=next',
      player: rig.player,
      api: api,
      auth: auth,
      playbackRestored: restore.future,
    );
    await tester.pump();
    expect(rig.player.currentSong, isNull);
    rig.player.restoreFromServerQueue(const [a, b]);
    restore.complete();
    await advancePlayback(tester, next);
    expect(rig.player.currentSong?.hash, b.hash);
  });
}
