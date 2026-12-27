import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

const a = Song(id: '1', hash: 'HA', title: 'A', artist: '歌手');
const b = Song(id: '2', hash: 'HB', title: 'B', artist: '歌手');
const c = Song(id: '3', hash: 'HC', title: 'C', artist: '歌手');
const x = Song(id: '4', hash: 'HX', title: 'X', artist: '歌手');
const _key = 'cache_lyric_HB';
const _desktop = MethodChannel('kgka_music_hl/desktop_lyrics');
const _bluetooth = MethodChannel('kgka_music_hl/bluetooth_lyrics');
const _superLyric = MethodChannel('kgka_music_hl/super_lyric');

String _lrc(String tag) => '[00:00.00]$tag 第一句\n[00:30.00]$tag 第二句';
List<String> _lines(String tag) => ['$tag 第一句', '$tag 第二句'];

class _FullDisk extends InMemorySharedPreferencesStore {
  _FullDisk() : super.empty();
  int failures = 0;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key.endsWith(_key)) {
      failures++;
      throw FileSystemException('full');
    }
    return super.setValue(valueType, key, value);
  }
}

class _Cache extends CacheService {
  _Cache() : super(store: NoDiskStore());
  int reads = 0, hits = 0, writes = 0;
  bool failRead = false;
  Completer<void>? heldRead;
  (int, int, int) get calls => (reads, hits, writes);

  @override
  Future<CacheResult<T>?> read<T>(
    String key, {
    required T Function(Map<String, dynamic>) decode,
    Duration ttl = const Duration(hours: 24),
  }) async {
    if (key == _key) {
      reads++;
      if (failRead) throw const FormatException('read');
    }
    final result = await super.read(key, decode: decode, ttl: ttl);
    if (key == _key && result != null) {
      hits++;
      final gate = heldRead;
      heldRead = null;
      await gate?.future;
    }
    return result;
  }

  @override
  Future<void> write(String key, Map<String, dynamic> payload) {
    if (key == _key) writes++;
    return super.write(key, payload);
  }

  Future<void> seed(
    String tag, {
    bool stale = false,
    List<Object>? lines,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({
        'savedAt':
            (stale ? DateTime(2020) : DateTime.now()).millisecondsSinceEpoch,
        'payload': {
          'lines':
              lines ?? parseLyrics(_lrc(tag)).map((l) => l.toCache()).toList(),
        },
      }),
    );
  }
}

class _Playback {
  _Playback(this.tester);
  final WidgetTester tester;
  final cache = _Cache();
  bool disposed = false;
  final urls = <String>[];
  final titles = <String>[];
  final queues = <List<String>>[];
  final commits = <List<String>>[];
  final desktop = <MethodCall>[];
  final bluetooth = <MethodCall>[];
  final system = <MethodCall>[];
  Completer<void>? registration;
  Iterable<String> get systemLines => system
      .where((call) => call.method == 'sendLyric')
      .map((call) => (call.arguments as Map)['lyricText'] as String);
  int searches = 0, downloads = 0;
  Completer<void>? linkGate;
  Completer<void>? lyricGate;
  String result = 'B';
  String? reject;
  late final client = ApiClient(client: MockClient(_respond));
  late final api = MusicApi(client);
  late final rig = PlaybackRig(api);
  PlayerController get p => rig.player;
  MusicAudioHandler get media => rig.handler;
  ControllableAudioPlayer get audio => rig.audio;
  (int, int) get requests => (searches, downloads);
  (int, int, int) get calls =>
      (urls.length, audio.loadAttempts.length, audio.playCallCount);
  Future<void> run(Future<void> op) => advancePlayback(tester, op);
  Future<void> quality([AudioQuality q = AudioQuality.high]) =>
      p.setAudioQuality(q, reloadCurrent: true);

  Future<http.Response> _respond(http.Request request) async {
    final query = request.url.queryParameters;
    final hash = query['hash'];
    final path = request.url.path;
    if (path == '/song/url') {
      final quality = query['quality'];
      urls.add('$hash.$quality');
      if (hash == 'HB' && quality == '320') await linkGate?.future;
      return jsonResponse({
        'url': ['https://audio.invalid/$hash.$quality'],
      });
    }
    if (path == '/search/lyric') {
      if (hash == 'HB' || query['keywords'] == '歌手 B') {
        searches++;
        if (reject == 'search' || reject == 'keywords' && hash == null) {
          return jsonResponse({}, statusCode: 403);
        }
        if (result.isEmpty) {
          if (hash == null) await lyricGate?.future;
          return jsonResponse({'candidates': []});
        }
      }
      return jsonResponse({'id': hash, 'accesskey': 'test'});
    }
    if (path == '/lyric') {
      final id = query['id']!;
      var tag = id.substring(1);
      if (id == 'HB') {
        downloads++;
        tag = result;
        final failure = reject == 'download';
        final gate = lyricGate;
        lyricGate = null;
        await gate?.future;
        if (failure) return jsonResponse({}, statusCode: 403);
        if (tag.isEmpty) return jsonResponse({'decodedContent': ''});
      }
      return jsonResponse({'decodedContent': _lrc(tag)});
    }
    return jsonResponse({});
  }

  Future<void> start() async {
    SharedPreferences.setMockInitialValues({
      'settings.bluetooth_lyrics_enabled': true,
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(
      paths,
      (call) async => throw MissingPluginException(call.method),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    final channels = {
      _desktop: desktop,
      _bluetooth: bluetooth,
      _superLyric: system,
    };
    channels.forEach((channel, output) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        output.add(call);
        if (call.method == 'registerPublisher') await registration?.future;
        return true;
      });
    });
    p.cacheService = cache;
    await p.settingsRestored;
    var previous = p.lyrics;
    p.addListener(() {
      if (!identical(p.lyrics, previous)) {
        previous = p.lyrics;
        if (previous.isNotEmpty) {
          commits.add(previous.map((l) => l.text).toList());
        }
      }
    });
    final items = media.mediaItem.listen((item) {
      if (item != null) titles.add('${item.id}:${item.title}');
    });
    final queue = media.queue.listen((items) {
      if (items.isNotEmpty) queues.add(items.map((i) => i.id).toList());
    });
    addTearDown(() async {
      await items.cancel();
      await queue.cancel();
      for (final channel in channels.keys) {
        messenger.setMockMethodCallHandler(channel, null);
      }
      client.close();
    });
  }

  void recovered({String tag = 'B', bool playing = false, int line = 0}) {
    check(b, index: 1, quality: '320', tag: tag, playing: playing, line: line);
    expect(p.pendingSongs, isEmpty);
    expect(media.queue.value.map((m) => m.id), ['HA', 'HB']);
    expect(p.activeAudioQuality, AudioQuality.high);
  }

  Future<void> playA() async {
    await run(p.playSong(a, queue: const [a, b]));
    expect(urls, ['HA.flac', 'HB.flac']);
    check(a);
  }

  void check(
    Song song, {
    String? tag,
    int index = 0,
    int line = 0,
    bool playing = true,
    String quality = 'flac',
    bool sync = true,
  }) {
    final label = tag ?? song.title;
    final lines = label.isEmpty ? <String>[] : _lines(label);
    expect(p.currentSong, same(song));
    expect(p.currentIndex, index);
    expect(p.errorMessage, isNull);
    expect(audio.loadedUrl, endsWith('/${song.hash}.$quality'));
    expect(media.loadedSong, same(song));
    expect(media.publishedSong, same(song));
    expect(p.systemMediaSong, same(song));
    expect(media.playbackState.value.queueIndex, index);
    expect(media.queue.value[index].id, song.hash);
    expect(audio.playing, playing);
    expect(p.isPlaying, playing);
    expect(p.lyrics.map((l) => l.text), lines);
    expect(p.activeLyricIndex, lines.isEmpty ? -1 : line);
    final item = media.mediaItem.value!;
    final text = lines.isEmpty ? null : lines[line];
    expect(item.id, song.hash);
    expect(item.title, sync && text != null ? text : song.title);
    expect(item.extras?['kaTrackTitle'], song.title);
    for (final key in [
      'lyric',
      'currentLyric',
      'org.akanework.lyricinfo.CURRENT_LYRIC',
    ]) {
      expect(item.extras?[key], text);
    }
    if (text != null) {
      final info = jsonDecode(item.extras!['lyricInfo'] as String);
      expect(info['lyric'], text);
      expect(info['songId'], song.id);
      expect(info['songName'], song.title);
    } else {
      expect(item.extras?['lyricInfo'], isNull);
    }
  }

  void failed() {
    expect(p.currentSong, b);
    expect(p.currentIndex, 1);
    expect(p.errorMessage, contains('load failed'));
    expect(p.lyrics, isEmpty);
    expect(audio.loadedUrl, endsWith('/HA.flac'));
    expect(media.loadedSong, a);
    expect(media.publishedSong, a);
    expect(media.mediaItem.value!.id, 'HA');
    expect(media.mediaItem.value!.title, 'A 第一句');
    expect(media.playbackState.value.queueIndex, 0);
    expect(audio.playing, isFalse);
    expect(titles.where((s) => s.startsWith('HB:')), isEmpty);
    expect(systemLines.where((line) => line.startsWith('B ')), isEmpty);
  }

  Future<void> failB() async {
    await playA();
    final gate = audio.nextLoad = Completer<void>();
    final load = p.playQueueAt(1);
    await tester.pump();
    expect(audio.loadAttempts.last, endsWith('/HB.flac'));
    expect(p.lyrics, isEmpty);
    expect(media.publishedSong, a);
    audio.failNextSetUrl = true;
    gate.complete();
    await run(load);
    failed();
    expect(calls, (2, 2, 1));
  }
}

void _test(
  String name,
  Future<void> Function(_Playback) body, {
  bool delayRegistration = false,
}) {
  testWidgets(name, (tester) async {
    final f = _Playback(tester);
    if (delayRegistration) f.registration = Completer<void>();
    await f.start();
    try {
      await body(f);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (!f.disposed) await f.rig.dispose();
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

void main() {
  group('P4 核心', () {
    for (final cached in [false, true]) {
      _test('歌词先完成，切歌失败后重载 320K 再系统播放，缓存=$cached', (f) async {
        if (cached) await f.cache.seed('B');
        await f.failB();
        expect(f.cache.calls, cached ? (1, 1, 0) : (1, 0, 1));
        await f.run(f.quality());
        expect(f.p.activeAudioQuality, AudioQuality.high);
        expect(f.audio.playing, isFalse);
        expect(f.media.mediaItem.value!.id, 'HB');
        await f.run(f.media.play());
        for (final second in [1, 31, 99]) {
          f.audio.emitPosition(Duration(seconds: second));
          await f.tester.pump();
          f.check(b, index: 1, quality: '320', line: second < 30 ? 0 : 1);
          expect(f.p.position, Duration(seconds: second));
        }
        expect(f.requests, cached ? (0, 0) : (1, 1));
        expect(f.systemLines, ['A 第一句', 'B 第一句', 'B 第二句']);
        expect(f.cache.calls, cached ? (1, 1, 0) : (1, 0, 1));
        expect(f.urls, ['HA.flac', 'HB.flac', 'HB.320']);
        expect(f.calls, (3, 3, 2));
        expect(f.commits, [_lines('A'), _lines('B')]);
        expect(f.queues, [
          ['HA', 'HB'],
        ]);
      });
    }
    for (final action in ['首次播放', '已播放切音质', '失败直接重试']) {
      _test(action, (f) async {
        if (action == '失败直接重试') {
          await f.failB();
          await f.run(f.media.play());
        } else {
          await f.playA();
          await f.run(f.p.playQueueAt(1));
        }
        final reload = action == '已播放切音质';
        if (reload) {
          f.audio.emitPosition(const Duration(seconds: 31));
          await f.run(f.quality());
          expect(f.audio.position.inSeconds, 31);
        }
        f.check(
          b,
          index: 1,
          quality: reload ? '320' : 'flac',
          line: reload ? 1 : 0,
        );
        expect(f.requests, (1, 1));
        expect(f.commits, [_lines('A'), _lines('B')]);
      });
    }
  });
  group('P4-B 在途与重试', () {
    for (final phase in ['失败后', '重载取链中', '重载成功后', '相邻任务']) {
      _test('在$phase返回歌词只提交一次', (f) async {
        final words = f.lyricGate = Completer<void>();
        if (phase == '相邻任务') {
          await f.playA();
          final source = f.audio.nextLoad = Completer<void>();
          final load = f.p.playQueueAt(1);
          await f.tester.pump();
          f.audio.failNextSetUrl = true;
          source.complete();
          scheduleMicrotask(words.complete);
          await f.run(load);
          f.failed();
        } else {
          await f.failB();
        }
        expect(f.requests, (1, 1));
        if (phase == '失败后') {
          words.complete();
          await f.tester.pump();
          f.failed();
        }
        final link = f.linkGate = Completer<void>();
        final reload = f.quality();
        await f.tester.pump();
        if (phase == '重载取链中') {
          words.complete();
          await f.tester.pump();
        }
        expect(f.p.lyrics, isEmpty);
        expect(f.media.mediaItem.value!.title, 'A 第一句');
        link.complete();
        await f.run(reload);
        if (phase == '重载成功后') {
          f.recovered(tag: '');
          words.complete();
          await f.tester.pump();
        }
        f.recovered();
        expect(f.requests, (1, 1));
        expect(f.cache.calls, (1, 0, 1));
        expect(f.commits, [_lines('A'), _lines('B')]);
        expect(f.calls, (3, 3, 1));
      });
    }

    for (final stage in ['search', 'download', 'keywords']) {
      _test('$stage 请求失败不能缓存为空，重载成功时补取一次', (f) async {
        f.reject = stage;
        if (stage == 'keywords') f.result = '';
        await f.failB();
        expect(f.cache.writes, 0);
        f.reject = null;
        f.result = '恢复';
        await f.run(f.quality());
        f.recovered(tag: '恢复');
        await f.run(f.quality(AudioQuality.standard));
        f.check(b, index: 1, quality: '128', playing: false, tag: '恢复');
        expect(f.cache.writes, 1);
        expect(f.requests, (
          stage == 'keywords' ? 3 : 2,
          stage == 'download' ? 2 : 1,
        ));
        expect(f.calls, (4, 4, 1));
      });
    }
    _test('搜索一直失败，同次恢复不循环补取', (f) async {
      f.reject = 'search';
      await f.failB();
      await f.run(f.quality());
      await f.run(f.quality(AudioQuality.standard));
      await f.run(f.media.play());
      f.check(b, index: 1, quality: '128', tag: '');
      expect(f.requests, (2, 0));
      expect(f.cache.writes, 0);
      expect(f.calls, (4, 4, 2));
    });
    for (final action in ['再次重载', '系统重试']) {
      _test('320K 也失败后$action', (f) async {
        await f.failB();
        f.audio.failNextSetUrl = true;
        await f.run(f.quality());
        f.failed();
        if (action == '再次重载') await f.run(f.quality());
        await f.run(f.media.play());
        f.recovered(playing: true);
        expect(f.requests, (1, 1));
        expect(f.calls, (action == '再次重载' ? 4 : 5, 4, 2));
      });
    }
    for (final action in ['切128K', '重选B', '改选C']) {
      _test('320K 取链迟到，$action', (f) async {
        final words = f.lyricGate = Completer<void>();
        await f.failB();
        final link = f.linkGate = Completer<void>();
        final first = f.quality();
        await f.tester.pump();
        expect(f.urls.last, 'HB.320');
        switch (action) {
          case '切128K':
            await f.run(f.quality(AudioQuality.standard));
          case '重选B':
            f.linkGate = null;
            await f.run(f.p.playQueueAt(1));
          case '改选C':
            await f.run(f.p.playSong(c, queue: const [c]));
            f.check(c, quality: '320');
        }
        final before = f.calls;
        final sent = f.titles.length;
        link.complete();
        await f.run(first);
        words.complete();
        await f.tester.pump();
        if (action == '改选C') {
          f.check(c, quality: '320');
          expect(f.titles, hasLength(sent));
          expect(f.cache.writes, 0);
        } else if (action == '重选B') {
          f.recovered(playing: true);
        } else {
          f.check(b, index: 1, quality: '128', playing: false);
        }
        expect(f.requests, (1, 1));
        expect(f.calls, before);
        expect(f.audio.loadAttempts, hasLength(3));
      });
    }
    _test('重载已进入引擎，改选 C 后旧加载无发布权', (f) async {
      await f.failB();
      final gate = f.audio.nextLoad = Completer<void>();
      final old = f.quality();
      await f.tester.pump();
      expect(f.audio.loadAttempts.last, endsWith('/HB.320'));
      final latest = f.p.playSong(c, queue: const [c]);
      await f.tester.pump();
      gate.complete();
      await f.run(Future.wait([old, latest]).then((_) {}));
      f.check(c, quality: '320');
      expect(f.titles.where((s) => s.startsWith('HB:')), isEmpty);
      expect(f.commits, [_lines('A'), _lines('C')]);
      expect(f.calls, (4, 4, 2));
    });
  });

  group('P4-B 会话', () {
    _test('同来源原位置重选 B 失败后，系统重试加载当前歌词会话', (f) async {
      await f.run(f.p.playSong(b, queue: const [b]));
      f.check(b);
      f.audio.failNextSetUrl = true;
      await f.run(f.p.playQueueAt(0));
      expect(f.p.errorMessage, contains('load failed'));
      expect(f.p.lyrics, isEmpty);
      await f.run(f.media.play());
      f.check(b);
      expect(f.audio.loadAttempts, hasLength(3));
      expect(f.requests, (1, 1));
    });

    _test('B → C → 同对象 B，旧取链和旧歌词均在第二轮装入后返回', (f) async {
      final words = f.lyricGate = Completer<void>();
      f.result = '旧';
      await f.failB();
      final link = f.linkGate = Completer<void>();
      final old = f.quality();
      await f.tester.pump();
      expect(f.urls.last, 'HB.320');
      f.linkGate = null;
      await f.run(f.p.playSong(c, queue: const [c, b]));
      f.check(c, quality: '320');
      f.result = '新';
      await f.run(f.p.playQueueAt(1));
      f.check(b, index: 1, tag: '新', quality: '320');
      final sent = f.titles.length;
      final before = f.calls;
      link.complete();
      await f.run(old);
      words.complete();
      await f.tester.pump();
      f.check(b, index: 1, tag: '新', quality: '320');
      expect(f.requests, (2, 2));
      expect(f.cache.calls, (2, 0, 1));
      expect(f.calls, before);
      expect(f.titles, hasLength(sent));
      expect(f.audio.loadAttempts, hasLength(4));
    });

    for (final mode in ['同词', '异词', '新空', '旧失败', '新失败', '新缓存', '旧缓存']) {
      _test('B → C → B，第一轮 B 最后返回，$mode', (f) async {
        final gate = Completer<void>();
        f.result = mode == '同词' ? '新' : '旧';
        if (mode == '旧失败') f.reject = 'download';
        if (mode == '旧缓存') {
          await f.cache.seed('旧');
          f.cache.heldRead = gate;
        } else {
          f.lyricGate = gate;
        }
        await f.failB();
        expect(f.requests, mode == '旧缓存' ? (0, 0) : (1, 1));
        await f.run(f.p.playSong(c, queue: const [c, b]));
        f.check(c);
        if (mode == '新缓存') await f.cache.seed('新');
        if (mode == '旧缓存') await f.cache.remove(_key);
        f.result = mode == '新空' ? '' : '新';
        f.reject = mode == '新失败' ? 'download' : null;
        final second = Song.fromCache(b.toCache());
        expect(second, isNot(same(b)));
        await f.run(f.p.playSong(second, queue: [a, second]));
        final expected = mode == '新失败' ? '' : f.result;
        f.check(second, index: 1, tag: expected);
        final before = (
          f.calls,
          f.cache.calls,
          f.titles.length,
          f.queues.length,
          f.commits.length,
        );
        gate.complete();
        await f.tester.pump();
        f.check(second, index: 1, tag: expected);
        expect((
          f.calls,
          f.cache.calls,
          f.titles.length,
          f.queues.length,
          f.commits.length,
        ), before);
        expect(
          f.requests,
          mode.endsWith('缓存')
              ? (1, 1)
              : mode == '新空'
              ? (3, 1)
              : (2, 2),
        );
        expect(f.audio.loadAttempts, hasLength(4));
        expect(f.audio.playCallCount, 3);
      });
    }
    _test('同对象重选失败后调偏移和重发，保留上次发布的歌词', (f) async {
      await f.run(f.p.playSong(b, queue: const [b]));
      f.check(b);
      f.audio.failNextSetUrl = true;
      await f.run(f.p.playSong(b, queue: const [a, b]));
      expect(f.p.lyrics, isEmpty);
      await f.p.setLyricOffsetMs(500);
      f.p.setAppForeground(false);
      f.p.setAppForeground(true);
      await f.tester.pump(const Duration(seconds: 1));
      expect(f.media.mediaItem.value!.title, 'B 第一句');
      expect(f.media.playbackState.value.queueIndex, 0);
      await f.run(f.quality());
      f.recovered();
      expect(f.requests, (1, 1));
    });
    _test('补全来源换用新对象，旧对象仍是当前选曲，歌词与新索引一致', (f) async {
      final words = f.lyricGate = Completer<void>();
      await f.failB();
      final replacement = Song.fromCache(b.toCache());
      final gate = f.audio.nextLoad = Completer<void>();
      final reload = f.quality();
      await f.tester.pump();
      await f.p.addToQueue(x);
      expect(
        await f.p.replaceQueueIfMatches(
          expectedQueue: f.p.queue,
          newQueue: [c, a, replacement],
        ),
        isTrue,
      );
      words.complete();
      await f.tester.pump();
      expect(f.p.lyrics, isEmpty);
      gate.complete();
      await f.run(reload);
      expect(f.p.queue.last, same(replacement));
      f.check(b, index: 2, quality: '320', playing: false);
      expect(f.media.queue.value.map((i) => i.id), ['HC', 'HA', 'HB', 'HX']);
      expect(f.p.pendingSongs, [x]);
      expect(f.requests, (1, 1));
      expect(f.calls, (3, 3, 1));
    });
  });
  group('P4-B 缓存', () {
    for (final mode in [
      '空缓存',
      '网络空',
      '过期刷新',
      '过期离线',
      '读失败',
      '缺字段',
      '坏行',
      '坏 JSON',
      '写失败',
    ]) {
      _test(mode, (f) async {
        final disk = _FullDisk();
        switch (mode) {
          case '空缓存':
            await f.cache.seed('', lines: []);
          case '网络空':
            f.result = '';
          case '过期刷新':
          case '过期离线':
            await f.cache.seed('旧', stale: true);
            if (mode == '过期离线') f.reject = 'search';
          case '读失败':
            f.cache.failRead = true;
          case '缺字段':
            await f.cache.seed(
              '',
              lines: [
                {'timeMs': 0},
              ],
            );
          case '坏行':
            await f.cache.seed('', lines: ['broken']);
          case '坏 JSON':
            await (await SharedPreferences.getInstance()).setString(_key, '{');
          case '写失败':
            final old = SharedPreferencesStorePlatform.instance;
            SharedPreferencesStorePlatform.instance = disk;
            addTearDown(() => SharedPreferencesStorePlatform.instance = old);
        }
        await f.failB();
        await f.run(f.quality());
        final expected = mode.contains('空')
            ? ''
            : mode == '过期离线'
            ? '旧'
            : 'B';
        f.recovered(tag: expected);
        await f.run(f.media.play());
        await f.run(f.quality(AudioQuality.standard));
        f.check(b, index: 1, tag: expected, quality: '128');
        expect(f.requests, switch (mode) {
          '空缓存' => (0, 0),
          '网络空' => (2, 0),
          '过期离线' => (1, 0),
          _ => (1, 1),
        });
        expect(f.cache.calls, (
          1,
          mode == '空缓存' || mode.startsWith('过期') ? 1 : 0,
          mode == '空缓存' || mode == '过期离线' ? 0 : 1,
        ));
        expect(disk.failures, mode == '写失败' ? 1 : 0);
        if (mode == '网络空') {
          await f.run(f.p.playQueueAt(1));
          f.check(b, index: 1, tag: '', quality: '128');
          expect(f.requests, (2, 0));
          expect(f.cache.calls, (2, 1, 1));
        }
      });
    }
    _test('先恢复过期缓存，再收到有效新词', (f) async {
      await f.cache.seed('旧', stale: true);
      final words = f.lyricGate = Completer<void>();
      await f.failB();
      await f.run(f.quality());
      f.recovered(tag: '旧');
      await f.run(f.media.play());
      f.audio.emitPosition(const Duration(seconds: 35));
      await f.tester.pump();
      expect(f.systemLines.last, '旧 第二句');
      words.complete();
      await f.tester.pump();
      f.recovered(playing: true, line: 1);
      expect(f.systemLines.last, 'B 第二句');
      expect(f.commits, [_lines('A'), _lines('旧'), _lines('B')]);
      expect(f.requests, (1, 1));
      expect(f.cache.calls, (1, 1, 1));
    });
  });

  group('P4-B 意图', () {
    for (final action in ['应用暂停', '系统暂停', '断连', '失焦']) {
      _test('播放中重载，$action 先于加载成功', (f) async {
        final words = f.lyricGate = Completer<void>();
        await f.playA();
        await f.run(f.p.playQueueAt(1));
        final gate = Completer<void>();
        if (action == '应用暂停') {
          f.linkGate = gate;
        } else {
          f.audio.nextLoad = gate;
        }
        final reload = f.quality();
        await f.tester.pump();
        expect(f.audio.loadAttempts.length, action == '应用暂停' ? 2 : 3);
        switch (action) {
          case '应用暂停':
            await f.p.pause();
          case '系统暂停':
            await f.media.pause();
          case '断连':
            f.rig.session.noisy.add(null);
          case '失焦':
            f.rig.session.interruptions.add(
              AudioInterruptionEvent(true, AudioInterruptionType.pause),
            );
        }
        await f.tester.pump();
        gate.complete();
        await f.run(reload);
        words.complete();
        await f.tester.pump();
        f.recovered();
        if (action == '失焦' || action == '断连') await f.run(f.media.play());
        expect(f.audio.playCallCount, 2);
        if (action == '失焦') {
          await f.p.pause();
          f.rig.session.interruptions.add(
            AudioInterruptionEvent(false, AudioInterruptionType.pause),
          );
          await f.tester.pump(const Duration(milliseconds: 600));
          expect(f.audio.playing, isFalse);
        }
        await f.run(f.p.play());
        f.audio.emitPosition(const Duration(seconds: 31));
        f.recovered(playing: true, line: 1);
        expect(f.requests, (1, 1));
        expect(f.audio.playCallCount, 3);
        expect(f.audio.loadAttempts, hasLength(3));
      });
    }
    _test('待播 B 重载后在确认前系统暂停，主动继续只消费一次', (f) async {
      await f.run(f.p.playSong(a, queue: const [a, c]));
      await f.p.addToQueue(b);
      f.audio.failNextSetUrl = true;
      await f.run(f.p.next());
      expect(f.p.pendingSongs, [b]);
      await f.run(f.quality());
      final start = f.media.play();
      await f.tester.pump();
      expect(f.audio.playing, isTrue);
      expect(f.p.pendingSongs, [b]);
      await f.media.pause();
      await f.run(start);
      f.check(b, index: 1, quality: '320', playing: false);
      expect(f.p.pendingSongs, [b]);
      await f.run(f.media.play());
      expect(f.p.pendingSongs, isEmpty);
      await f.media.pause();
      await f.run(f.media.play());
      expect(f.p.pendingSongs, isEmpty);
      expect(f.audio.loadAttempts, hasLength(3));
      expect(f.audio.playCallCount, 4);
      expect(f.requests, (1, 1));
    });
    _test('重载超时重建后旧引擎迟到不改写歌词及队列', (f) async {
      await f.failB();
      final old = f.audio.nextLoad = Completer<void>();
      final reload = f.quality();
      await f.tester.pump();
      final retry = f.audio.nextLoad = Completer<void>();
      await f.tester.pump(MusicAudioHandler.defaultNetworkSourceLoadTimeout);
      expect(f.audio.stopCallCount, 1);
      expect(f.media.loadedSong, isNull);
      expect(f.media.publishedSong, a);
      await f.p.setLyricOffsetMs(50);
      expect(f.media.mediaItem.value!.title, 'A 第一句');
      retry.complete();
      await f.run(reload);
      await f.run(f.media.play());
      final sent = f.titles.length;
      old.completeError(StateError('old engine stopped'));
      await f.tester.pump();
      f.recovered(playing: true);
      expect(f.titles, hasLength(sent));
      expect(f.calls, (3, 4, 2));
      expect(f.requests, (1, 1));
    });
  });

  group('P4-B 生命周期', () {
    for (final failed in [false, true]) {
      _test('恢复预载失败=$failed，保留 35 秒，系统手动播放', (f) async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'playback.state_snapshot',
          jsonEncode({
            'queue': [b.toCache(), c.toCache()],
            'currentSong': b.toCache(),
          }),
        );
        await prefs.setString(
          'playback.current_position',
          '{"hash":"HB","ms":35000}',
        );
        expect(
          await advancePlayback(f.tester, f.p.restoreQueueState()),
          isTrue,
        );
        final selected = f.p.currentSong!;
        final gate = f.audio.nextLoad = Completer<void>();
        final prepare = f.p.prepareRestoredSong();
        await f.tester.pump();
        f.audio.failNextSetUrl = failed;
        gate.complete();
        await f.run(prepare);
        if (failed) {
          expect(f.media.loadedSong, isNull);
          expect(f.p.lyrics, isEmpty);
          await f.run(f.quality());
        }
        final q = failed ? '320' : 'flac';
        f.check(selected, quality: q, line: 1, playing: false);
        expect(f.audio.position.inSeconds, 35);
        await f.run(f.media.play());
        f.check(selected, quality: q, line: 1);
        expect(f.calls, failed ? (2, 2, 1) : (1, 1, 1));
        expect(f.requests, (1, 1));
      });
    }
    _test('仅选中未预载，首次加载是手动切音质', (f) async {
      await f.p.addToQueue(b);
      expect(f.requests, (0, 0));
      await f.run(f.quality());
      await f.run(f.media.play());
      f.check(b, quality: '320');
      expect(f.calls, (1, 1, 1));
      expect(f.requests, (1, 1));
    });
    _test('清空待播和来源只留 B，迟到歌词仍有效', (f) async {
      final gate = f.lyricGate = Completer<void>();
      await f.failB();
      await f.p.addToQueue(x);
      await f.run(f.quality());
      await f.p.clearUpcoming();
      gate.complete();
      await f.tester.pump();
      f.check(b, quality: '320', playing: false);
      expect(f.media.queue.value.single.id, 'HB');
      expect(f.p.pendingSongs, isEmpty);
      expect(f.calls, (3, 3, 1));
      expect(f.requests, (1, 1));
    });
    _test('销毁后不提交、不写缓存、不发布', (f) async {
      final gate = f.lyricGate = Completer<void>();
      await f.failB();
      await f.run(f.quality());
      f.recovered(tag: '');
      final before = f.titles.length;
      f.disposed = true;
      await f.rig.dispose();
      gate.complete();
      await f.tester.pump();
      expect(f.titles, hasLength(before));
      expect(f.requests, (1, 1));
      expect(f.cache.writes, 0);
      expect(f.commits, [_lines('A')]);
    });
  });

  group('P4-B 输出', () {
    for (final action in ['暂停', '切到 C', '销毁']) {
      _test('系统歌词注册迟到，重载后$action 不补发旧句', (f) async {
        await f.failB();
        await f.run(f.quality());
        await f.run(f.media.play());
        f.audio.emitPosition(const Duration(seconds: 31));
        await f.tester.pump();
        f.recovered(playing: true, line: 1);
        switch (action) {
          case '暂停':
            await f.media.pause();
          case '切到 C':
            await f.run(f.p.playSong(c, queue: const [c]));
            f.check(c, quality: '320');
          case '销毁':
            f.disposed = true;
            await f.rig.dispose();
        }
        expect(f.systemLines, isEmpty);
        f.registration!.complete();
        await f.tester.pump();
        expect(f.systemLines, action == '切到 C' ? ['C 第一句'] : isEmpty);
        expect(f.requests, (1, 1));
        expect(
          f.system.where((call) => call.method == 'registerPublisher'),
          hasLength(1),
        );
      }, delayRegistration: true);
    }

    _test('第二句切音质时，引擎归零不重发首句', (f) async {
      await f.p.setDesktopLyricsEnabled(true);
      f.p.setAppForeground(false);
      await f.playA();
      await f.run(f.p.playQueueAt(1));
      f.audio.emitPosition(const Duration(seconds: 31));
      await f.tester.pump();
      final sent = f.titles.length;
      final broadcasts = f.bluetooth.length;
      final desktop = f.desktop.length;
      expect(f.systemLines.last, 'B 第二句');
      await f.run(f.quality());
      f.recovered(playing: true, line: 1);
      expect(f.titles.skip(sent), isNotEmpty);
      expect(f.titles.skip(sent), everyElement('HB:B 第二句'));
      expect(f.systemLines, ['A 第一句', 'B 第一句', 'B 第二句']);
      expect(
        f.desktop
            .skip(desktop)
            .where((e) => e.method == 'updateLyrics')
            .map((e) => (e.arguments as Map)['current']),
        everyElement('B 第二句'),
      );
      expect(
        f.bluetooth
            .skip(broadcasts)
            .where((e) => e.method == 'broadcastMetaChanged')
            .map((e) => (e.arguments as Map)['lyric']),
        everyElement('B 第二句'),
      );
      expect(f.requests, (1, 1));
      expect(f.audio.seekCount, 1);
    });

    for (final moved in [false, true]) {
      _test('已备好歌词的首次媒体发布即带当前句，重载时定位=$moved', (f) async {
        await f.failB();
        final gate = f.audio.nextLoad = Completer<void>();
        final reload = f.quality();
        await f.tester.pump();
        if (moved) {
          await f.p.setLyricOffsetMs(500);
          await f.p.seek(const Duration(seconds: 31));
        }
        gate.complete();
        await f.run(reload);
        f.recovered(line: moved ? 1 : 0);
        final expected = moved ? 'B 第二句' : 'B 第一句';
        expect(
          f.titles.where((s) => s.startsWith('HB:')),
          everyElement('HB:$expected'),
        );
        expect(f.media.queue.value[1].title, 'B');
        expect(f.requests, (1, 1));
        expect(f.calls, (3, 3, 1));
      });
    }

    _test('标题同步开关、前后台、桌面歌词、会话重发、收藏和系统选曲', (f) async {
      await f.p.setDesktopLyricsEnabled(true);
      f.p.setAppForeground(false);
      await f.failB();
      expect(
        f.desktop.where((e) => e.arguments.toString().contains('B 第一句')),
        isEmpty,
      );
      await f.p.setBluetoothLyricsTitleSyncEnabled(false);
      await f.run(f.quality());
      await f.run(f.media.play());
      f.check(b, index: 1, quality: '320', sync: false);
      Map last(String method, List<MethodCall> calls) =>
          calls.lastWhere((call) => call.method == method).arguments as Map;
      final first = last('updateLyrics', f.desktop);
      expect(first['current'], 'B 第一句');
      expect(first['next'], 'B 第二句');
      f.audio.emitPosition(const Duration(seconds: 31));
      await f.tester.pump();
      expect(last('updateLyrics', f.desktop)['current'], 'B 第二句');
      expect(last('broadcastMetaChanged', f.bluetooth)['lyric'], 'B 第二句');
      await f.p.setBluetoothLyricsTitleSyncEnabled(true);
      f.recovered(playing: true, line: 1);
      await f.p.addToQueue(x);
      await f.tester.pump();
      final before = f.calls;
      final sent = f.titles.length;
      final queues = f.queues.length;
      f.media.resyncMediaSession();
      await f.tester.pump();
      expect(f.titles, hasLength(sent + 1));
      expect(f.queues, hasLength(queues + 1));
      f.p.setAppForeground(true);
      await f.tester.pump(const Duration(seconds: 1));
      expect(f.desktop.last.method, 'hide');
      f.check(b, index: 1, quality: '320', line: 1);
      final toggled = <Song>[];
      f.media.attachFavoriteControl(
        isFavorite: (_) => false,
        onToggle: (song) async => toggled.add(song),
      );
      await f.media.customAction('toggleFavorite');
      expect(toggled, [b]);
      expect(f.calls, before);
      expect(f.requests, (1, 1));
      expect(f.media.queue.value.map((m) => m.id), ['HA', 'HB', 'HX']);
      await f.run(f.media.skipToQueueItem(2));
      f.check(x, index: 2, quality: '320');
      expect(f.p.pendingSongs, isEmpty);
    });
    _test('播放页从失败切到歌词，调偏移和拖动进度后重定位', (f) async {
      final t = f.tester;
      t.view.physicalSize = const Size(412, 915);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final auth = AuthController(f.api, f.cache);
      addTearDown(auth.dispose);
      await f.failB();
      await t.pumpWidget(
        MaterialApp(
          home: PlayerPage(player: f.p, auth: auth),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('A 第一句', findRichText: true), findsNothing);
      await f.run(f.quality());
      await t.pumpAndSettle();
      expect(find.text('B 第一句', findRichText: true), findsOneWidget);
      await f.p.seek(const Duration(milliseconds: 30100));
      await t.pumpAndSettle();
      expect(find.text('B 第二句', findRichText: true), findsOneWidget);
      await f.p.setLyricOffsetMs(500);
      await t.pumpAndSettle();
      expect(find.text('B 第一句', findRichText: true), findsOneWidget);
      expect(f.audio.position.inMilliseconds, 30100);
      f.recovered();
      await t.drag(find.byType(PageView).first, const Offset(-340, 0));
      await t.pumpAndSettle();
      int activeLine() => t
          .widget<BlurredLyricView>(find.byType(BlurredLyricView))
          .controller
          .activeIndexNotifiter
          .value;
      expect(activeLine(), 0);
      await t.drag(find.byType(PageView).first, const Offset(340, 0));
      await t.pumpAndSettle();
      final rect = t.getRect(find.byType(Slider).hitTestable().first);
      final drag = await t.startGesture(rect.center);
      await drag.moveBy(Offset(rect.width * 0.2, 0));
      await t.pump();
      await drag.up();
      await t.pumpAndSettle();
      expect(f.audio.position.inSeconds, greaterThan(31));
      await t.drag(find.byType(PageView).first, const Offset(-340, 0));
      await t.pumpAndSettle();
      expect(activeLine(), 1);
      f.recovered(line: 1);
      expect(f.calls, (3, 3, 1));
      expect(f.requests, (1, 1));
    });
  });
  _test('P4-B B → C → 同一 B 对象，第一轮空搜索最后完成', (f) async {
    f.result = '';
    final gate = f.lyricGate = Completer<void>();
    await f.failB();
    expect(f.requests, (2, 0));
    f.lyricGate = null;
    await f.run(f.p.playSong(c, queue: const [c, b]));
    f.check(c);
    f.result = '新';
    await f.run(f.p.playQueueAt(1));
    f.check(b, index: 1, tag: '新');
    gate.complete();
    await f.tester.pump();
    f.check(b, index: 1, tag: '新');
    expect(f.requests, (3, 1));
    expect(f.cache.calls, (2, 0, 1));
    expect(f.audio.loadAttempts, hasLength(4));
  });

  test('P4-B 本地同名 LRC 不被同标识在线缓存或切档覆盖', () async {
    SharedPreferences.setMockInitialValues({
      'settings.bluetooth_lyrics_enabled': true,
    });
    final dir = await Directory.systemTemp.createTemp('ka-p4-lyrics-');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/track.wav').create();
    await File('${dir.path}/track.lrc').writeAsString(_lrc('本地'));
    final song = Song(
      id: file.path,
      title: '本地',
      artist: '歌手',
      hash: 'HB',
      source: SongSource.local,
    );
    final requests = <String>[];
    final client = ApiClient(
      client: MockClient((r) async {
        requests.add(r.url.path);
        return jsonResponse({});
      }),
    );
    addTearDown(client.close);
    final rig = PlaybackRig(MusicApi(client));
    addTearDown(rig.dispose);
    final cache = _Cache();
    await cache.seed('在线');
    final p = rig.player..cacheService = cache;
    await p.settingsRestored;
    final shown = Completer<void>();
    p.addListener(() {
      if (p.lyrics.isNotEmpty && !shown.isCompleted) shown.complete();
    });
    await p.playSong(song);
    await shown.future.timeout(const Duration(seconds: 2));
    await p.setAudioQuality(AudioQuality.high, reloadCurrent: true);
    expect(p.lyrics.map((l) => l.text), _lines('本地'));
    expect(rig.handler.mediaItem.value!.title, '本地 第一句');
    expect(rig.audio.loadAttempts, [file.path]);
    expect(rig.audio.playCallCount, 1);
    expect(cache.calls, (0, 0, 0));
    expect(requests.where((path) => path.contains('lyric')), isEmpty);
  });
}
