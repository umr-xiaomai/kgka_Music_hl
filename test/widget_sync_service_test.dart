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
        calls.add(call.method);
        return null;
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
          if (call.method == 'update') {
            updates.add(Map<Object?, Object?>.from(call.arguments as Map));
            if (!updateDone.isCompleted) updateDone.complete();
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
      player.setSong(const Song(
        id: 'song-a',
        hash: 'hash-a',
        title: '旧歌 A',
        artist: '歌手',
        coverUrl: 'content://media/external/audio/albumart/101',
      ));
      service.start();
      await firstArtStarted.future.timeout(const Duration(seconds: 2));
      expect(artCallCount, 1);
      expect(updates, isEmpty);

      // 封面仍在拉取时切到新歌 B。
      player.setSong(const Song(
        id: 'song-b',
        hash: 'hash-b',
        title: '新歌 B',
        artist: '歌手',
        coverUrl: 'content://media/external/audio/albumart/202',
      ));
      firstCoverCompleter.complete(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]));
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
}
