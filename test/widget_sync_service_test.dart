import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';

class _Player extends Fake with ChangeNotifier implements PlayerController {
  Song? _song;
  @override
  Song? get systemMediaSong => _song;
  void setSong(Song? value) {
    _song = value;
    notifyListeners();
  }

  @override
  bool get isPlaying => true;
  @override
  Duration get duration => Duration.zero;
  @override
  Duration get position => Duration.zero;
}

class _Auth extends Fake with ChangeNotifier implements AuthController {
  @override
  bool get isLoggedIn => false;
  @override
  bool isLiked(Song song) => false;
}

/// WidgetSyncService 通道契约测试。
///
/// 验证 Dart 侧通道名与原生 MainActivity 注册一致（kgka_music_hl/widget），
/// 避免 MissingPluginException 被静默吞掉导致小部件状态永远不更新。
void main() {
  for (final platform in [TargetPlatform.macOS, TargetPlatform.android]) {
    testWidgets('$platform 仅 Android 启动小部件同步和定时刷新', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      const channel = MethodChannel('kgka_music_hl/widget');
      final calls = <String>[];
      final player = _Player();
      final auth = _Auth();
      final service = WidgetSyncService(player: player, auth: auth);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'hasWidgets') return true;
        calls.add(call.method);
        return true;
      });
      try {
        service.start();
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump(const Duration(seconds: 15));
        await tester.pump(const Duration(milliseconds: 150));
        expect(
          calls,
          platform == TargetPlatform.android ? ['update', 'update'] : isEmpty,
        );
      } finally {
        service.dispose();
        player.dispose();
        auth.dispose();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  test('Android 小部件在拉取封面期间切歌时丢弃旧曲并推送新曲，支持 content:// 封面', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const widgetChannel = MethodChannel(WidgetSyncService.channelName);
    const localChannel = MethodChannel('kgka_music_hl/local_music');
    final tempDir = Directory.systemTemp.createTempSync('ka_widget_sync_');
    final updates = <Map<Object?, Object?>>[];
    final firstCoverCompleter = Completer<Uint8List?>();
    final firstArtStarted = Completer<void>();
    final updateDone = Completer<void>();
    var artCallCount = 0;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(widgetChannel, (call) async {
          if (call.method == 'hasWidgets') return true;
          if (call.method == 'update') {
            updates.add(Map<Object?, Object?>.from(call.arguments as Map));
            if (!updateDone.isCompleted) updateDone.complete();
            return true;
          }
          return null;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(localChannel, (call) async {
          if (call.method == 'getAlbumArt') {
            artCallCount++;
            if (artCallCount == 1) {
              if (!firstArtStarted.isCompleted) firstArtStarted.complete();
              return firstCoverCompleter.future;
            }
            return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
          }
          return null;
        });

    final player = _Player();
    final auth = _Auth();
    final service = WidgetSyncService(
      player: player,
      auth: auth,
      tempDirProvider: () async => tempDir,
    );
    try {
      player.setSong(
        const Song(
          id: 'song-a',
          hash: 'hash-a',
          title: '旧歌 A',
          artist: '歌手',
          coverUrl: 'content://media/external/audio/albumart/101',
        ),
      );
      service.start();
      await firstArtStarted.future.timeout(const Duration(seconds: 2));
      expect(artCallCount, 1);
      expect(updates, isEmpty);

      // 封面仍在拉取时切到新歌 B。
      player.setSong(
        const Song(
          id: 'song-b',
          hash: 'hash-b',
          title: '新歌 B',
          artist: '歌手',
          coverUrl: 'content://media/external/audio/albumart/202',
        ),
      );
      firstCoverCompleter.complete(
        Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
      );
      await updateDone.future.timeout(const Duration(seconds: 2));

      expect(updates, hasLength(1));
      expect(updates.single['title'], '新歌 B');
      final coverPath = updates.single['coverPath'] as String;
      expect(coverPath, isNotEmpty);
      expect(File(coverPath).existsSync(), isTrue);
    } finally {
      service.dispose();
      player.dispose();
      auth.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(widgetChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(localChannel, null);
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  Future<void> checkWidgetReAdd(
    WidgetTester tester, {
    required bool sawRemoval,
  }) async {
    const channel = MethodChannel(WidgetSyncService.channelName);
    final messenger = tester.binding.defaultBinaryMessenger;
    final first = Completer<bool>();
    final updates = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'hasWidgets') return true;
      if (call.method == 'update') {
        updates.add((call.arguments as Map)['title'] as String);
        if (updates.length == 1) return first.future;
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final player = _Player()
      ..setSong(const Song(id: '1', hash: 'a', title: 'A', artist: '歌手'));
    final auth = _Auth();
    final service = WidgetSyncService(player: player, auth: auth);
    addTearDown(player.dispose);
    addTearDown(auth.dispose);

    Future<void> presence(bool enabled) async {
      await messenger.handlePlatformMessage(
        WidgetSyncService.channelName,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('onWidgetsChanged', enabled),
        ),
        (_) {},
      );
      await tester.pump();
    }

    try {
      service.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(updates, ['A']);
      // 若 onDisabled 执行时新小部件已存在，原生只会通知 true。
      if (sawRemoval) await presence(false);
      await presence(true);
      first.complete(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(updates, ['A', 'A']);
      player.setSong(const Song(id: '2', hash: 'b', title: 'B', artist: '歌手'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(updates.last, 'B');
      await tester.pump(const Duration(seconds: 15));
      await tester.pump(const Duration(milliseconds: 200));
      expect(updates, ['A', 'A', 'B', 'B']);
    } finally {
      service.dispose();
    }
  }

  for (final sawRemoval in [true, false]) {
    testWidgets(
      '快速重新添加小部件后旧更新不能停止同步（收到移除通知 $sawRemoval）',
      (tester) => checkWidgetReAdd(tester, sawRemoval: sawRemoval),
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets('Android 无桌面小部件时零同步、零封面拉取与零临时文件；添加后立即恢复，移除后再次休眠', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const widgetChannel = MethodChannel(WidgetSyncService.channelName);
    const localChannel = MethodChannel('kgka_music_hl/local_music');
    final tempDir = Directory.systemTemp.createTempSync('ka_widget_idle_');
    final updateCalls = <Map<Object?, Object?>>[];
    final updateDone = Completer<void>();
    var artCalls = 0;

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      widgetChannel,
      (call) async {
        if (call.method == 'hasWidgets') return false;
        if (call.method == 'update') {
          updateCalls.add(Map<Object?, Object?>.from(call.arguments as Map));
          if (!updateDone.isCompleted) updateDone.complete();
          return true;
        }
        return null;
      },
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      localChannel,
      (call) async {
        if (call.method == 'getAlbumArt') {
          artCalls++;
          return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
        }
        return null;
      },
    );

    final player = _Player();
    final auth = _Auth();
    final service = WidgetSyncService(
      player: player,
      auth: auth,
      tempDirProvider: () async => tempDir,
    );
    try {
      player.setSong(
        const Song(
          id: 'idle-a',
          hash: 'hash-idle-a',
          title: '歌曲 A',
          artist: '歌手',
          coverUrl: 'content://media/external/audio/albumart/301',
        ),
      );
      service.start();
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));

      // 无小部件期间，即使切歌和经过多个 15s 周期也绝不发 update 或取封面。
      player.setSong(
        const Song(
          id: 'idle-b',
          hash: 'hash-idle-b',
          title: '歌曲 B',
          artist: '歌手',
          coverUrl: 'content://media/external/audio/albumart/302',
        ),
      );
      await tester.pump(const Duration(seconds: 20));
      expect(updateCalls, isEmpty);
      expect(artCalls, 0);
      expect(tempDir.listSync(), isEmpty);

      // 模拟用户在桌面添加小部件：原生回调 onWidgetsChanged(true) 后立即同步当前曲与封面。
      final enableBytes = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onWidgetsChanged', true),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        WidgetSyncService.channelName,
        enableBytes,
        (_) {},
      );
      await tester.pump(const Duration(milliseconds: 200));
      for (var i = 0; i < 20 && !updateDone.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(updateDone.isCompleted, isTrue);
      expect(updateCalls, hasLength(1));
      expect(updateCalls.single['title'], '歌曲 B');
      expect(artCalls, 1);

      // 模拟移除最后一个小部件：onWidgetsChanged(false) 后停止定时器和切歌同步。
      final disableBytes = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onWidgetsChanged', false),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        WidgetSyncService.channelName,
        disableBytes,
        (_) {},
      );
      player.setSong(
        const Song(
          id: 'idle-c',
          hash: 'hash-idle-c',
          title: '歌曲 C',
          artist: '歌手',
          coverUrl: 'content://media/external/audio/albumart/303',
        ),
      );
      await tester.pump(const Duration(seconds: 30));
      expect(updateCalls, hasLength(1));
      expect(artCalls, 1);
    } finally {
      service.dispose();
      player.dispose();
      auth.dispose();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        widgetChannel,
        null,
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        localChannel,
        null,
      );
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
