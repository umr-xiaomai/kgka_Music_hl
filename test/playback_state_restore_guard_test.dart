import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/models/playback_state.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_state_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/playback.dart';

/// 冷启动恢复与落盘的边界测试。
///
/// 覆盖三条路径共用同一判断：
/// * 窗口/托盘退出走 `persistCurrentStateAndWait()`；
/// * dispose 走 `persistCurrentStateSync()`；
/// * 失焦保存走 `setAppForeground(false)`。
///
/// 恢复尚未完成且用户没有编辑时，磁盘上的旧队列与进度必须原样保留；
/// 恢复完成后照常保存；用户主动清空则必须保存清空后的状态。
class _Api extends MusicApi {
  _Api() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async {
    return PlayUrl(
      url: 'https://example.test/${song.hash}.mp3',
      hash: song.hash,
    );
  }

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];

  @override
  Future<SongClimax?> songClimax(String hash) async => null;

  Completer<List<Song>>? fmCompleter;

  @override
  Future<List<Song>> personalFm({
    String? hash,
    String? songId,
    int? playtime,
    bool isOverplay = false,
  }) {
    final completer = fmCompleter;
    if (completer != null) return completer.future;
    return super.personalFm(
      hash: hash,
      songId: songId,
      playtime: playtime,
      isOverplay: isOverplay,
    );
  }
}

const _a = Song(
  id: 'a',
  hash: 'HASH_A',
  title: 'A',
  artist: '歌手',
  source: SongSource.kugou,
);
const _b = Song(
  id: 'b',
  hash: 'HASH_B',
  title: 'B',
  artist: '歌手',
  source: SongSource.kugou,
);
const _c = Song(
  id: 'c',
  hash: 'HASH_C',
  title: 'C',
  artist: '歌手',
  source: SongSource.kugou,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory root;
  late _Api api;
  late PlaybackRig rig;
  late PlaybackStateStore store;

  Future<void> writeSavedState() async {
    await store.writeQueue(
      mode: PlaybackMode.playlistLoop,
      song: _a,
      queue: const [_a, _b],
      origin: null,
      navigation: const {},
    );
    await store.writePosition(
      jsonEncode({'hash': _a.hash, 'ms': 45000}),
    );
  }

  Future<void> expectSavedStateIntact() async {
    final snapshot = await store.readQueue();
    expect(snapshot.fromFile, isTrue);
    expect(snapshot.song?.hash, _a.hash);
    expect(snapshot.queue.map((song) => song.hash), ['HASH_A', 'HASH_B']);
    expect(await store.readPosition(_a.hash), const Duration(seconds: 45));
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('ka_restore_guard_');
    messenger.setMockMethodCallHandler(pathChannel, (call) async {
      return root.path;
    });
    api = _Api();
    rig = PlaybackRig(api);
    await rig.player.settingsRestored;
    store = PlaybackStateStore();
    addTearDown(() async {
      messenger.setMockMethodCallHandler(pathChannel, null);
      await rig.dispose();
      await root.delete(recursive: true);
    });
  });

  test('恢复被延迟时，退出等待保存不覆盖原队列与进度', () async {
    await writeSavedState();
    final gate = Completer<void>();
    messenger.setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getTemporaryDirectory') await gate.future;
      return root.path;
    });

    final restoring = rig.player.restoreQueueState();
    // 恢复还没完成（等价于 clearCache 被 getTemporaryDirectory 暂缓）。
    await rig.player.persistCurrentStateAndWait();

    await expectSavedStateIntact();

    gate.complete();
    expect(await restoring, isTrue);
    expect(rig.player.currentSong?.hash, _a.hash);
    expect(rig.player.position, const Duration(seconds: 45));
  });

  test('恢复被延迟时，失焦保存与 dispose 保存都不覆盖原状态', () async {
    await writeSavedState();
    final gate = Completer<void>();
    messenger.setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getTemporaryDirectory') await gate.future;
      return root.path;
    });

    final restoring = rig.player.restoreQueueState();
    rig.player.setAppForeground(false);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    rig.player.persistCurrentStateSync();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    await expectSavedStateIntact();

    gate.complete();
    expect(await restoring, isTrue);
  });

  test('恢复完成后退出保存正常写入新队列与进度', () async {
    await writeSavedState();
    expect(await rig.player.restoreQueueState(), isTrue);
    expect(rig.player.currentSong?.hash, _a.hash);

    await rig.player.playSong(_a, queue: const [_a, _b]);
    rig.audio.emitPosition(const Duration(seconds: 12));
    await rig.player.addToQueue(_c);
    await rig.player.persistCurrentStateAndWait();

    final saved = await store.readQueue();
    expect(saved.fromFile, isTrue);
    expect(saved.song?.hash, _a.hash);
    expect(saved.queue.map((song) => song.hash), ['HASH_A', 'HASH_B']);
    expect(saved.navigation['pending'], isNotEmpty);
    expect(await store.readPosition(_a.hash), const Duration(seconds: 12));
  });

  test('恢复完成后用户清空待播队列仍会保存', () async {
    await writeSavedState();
    expect(await rig.player.restoreQueueState(), isTrue);

    await rig.player.clearUpcoming();
    await rig.player.persistCurrentStateAndWait();

    final saved = await store.readQueue();
    expect(saved.fromFile, isTrue);
    expect(saved.song?.hash, _a.hash);
    expect(saved.queue.map((song) => song.hash), ['HASH_A']);
    expect(saved.navigation['pending'] ?? const [], isEmpty);
  });

  test('恢复尚未完成时用户主动清空，仍保存空状态并清除进度', () async {
    await writeSavedState();
    final gate = Completer<void>();
    messenger.setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getTemporaryDirectory') await gate.future;
      return root.path;
    });

    // 用户不等恢复完成就主动清空：这是有意的编辑，不能被「尚未恢复」跳过。
    await rig.player.clearUpcoming();
    await rig.player.persistCurrentStateAndWait();

    final saved = await store.readQueue();
    expect(saved.fromFile, isTrue);
    expect(saved.song, isNull);
    expect(saved.queue, isEmpty);
    expect(await store.readPosition(_a.hash), isNull);

    gate.complete();
  });

  test('私人 FM 请求在途（未产生新队列）时退出/失焦保存不覆盖原状态，失败后也不覆盖', () async {
    await writeSavedState();
    api.fmCompleter = Completer<List<Song>>();

    final fmFuture = rig.player.startPersonalFm();
    expect(rig.player.isLoadingPersonalFm, isTrue);

    // 请求还在路上：队列与当前曲仍是初始空值，不能当成「用户清空」写下去。
    await rig.player.persistCurrentStateAndWait();
    rig.player.setAppForeground(false);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    rig.player.persistCurrentStateSync();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await expectSavedStateIntact();

    // 网络失败返回后同样没有改变内存队列，保护依然有效。
    api.fmCompleter!.completeError(StateError('network down'));
    expect(await fmFuture, isFalse);
    expect(rig.player.isLoadingPersonalFm, isFalse);
    await rig.player.persistCurrentStateAndWait();
    await expectSavedStateIntact();
  });

  test('私人 FM 在途期间保留旧状态，成功产出新队列后正常落盘新状态', () async {
    await writeSavedState();
    api.fmCompleter = Completer<List<Song>>();

    final fmFuture = rig.player.startPersonalFm();
    await rig.player.persistCurrentStateAndWait();
    await expectSavedStateIntact();

    api.fmCompleter!.complete(const [_c]);
    expect(await fmFuture, isTrue);
    await rig.player.persistCurrentStateAndWait();

    final saved = await store.readQueue();
    expect(saved.fromFile, isTrue);
    expect(saved.song?.hash, _c.hash);
  });

  Future<void> expectSavedPosition(Duration expected) async {
    final elapsed = Stopwatch()..start();
    Duration? saved = await store.readPosition(_a.hash);
    while (saved != expected && elapsed.elapsed < const Duration(seconds: 2)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      saved = await store.readPosition(_a.hash);
    }
    expect(saved, expected);
  }

  test('退出落盘后引擎被动暂停与位置归零不覆盖已保存进度', () async {
    await rig.player.playSong(_a, queue: const [_a, _b]);
    rig.audio.emitPosition(const Duration(seconds: 27));
    await rig.player.persistCurrentStateAndWait();
    expect(await store.readPosition(_a.hash), const Duration(seconds: 27));

    // 模拟 audioPlayer.dispose() 触发引擎回落为暂停并把位置清零。
    rig.audio.emitPosition(Duration.zero);
    await rig.audio.pause();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(await store.readPosition(_a.hash), const Duration(seconds: 27));
  });

  test('正常手动暂停仍保存当前进度', () async {
    await rig.player.playSong(_a, queue: const [_a, _b]);
    rig.audio.emitPosition(const Duration(seconds: 18));
    await rig.audio.pause();

    await expectSavedPosition(const Duration(seconds: 18));
  });

  test('后台隐藏保存当前进度，后续手动暂停仍照常保存', () async {
    await rig.player.playSong(_a, queue: const [_a, _b]);
    rig.audio.emitPosition(const Duration(seconds: 15));
    rig.player.setAppForeground(false);
    await expectSavedPosition(const Duration(seconds: 15));

    rig.audio.emitPosition(const Duration(seconds: 22));
    await rig.audio.pause();
    await expectSavedPosition(const Duration(seconds: 22));
  });
}
