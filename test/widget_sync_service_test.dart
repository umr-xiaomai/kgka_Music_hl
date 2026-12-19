import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';

class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  Song? get currentSong => null;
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
}

/// WidgetSyncService 通道契约测试。
///
/// 验证 Dart 侧通道名与原生 MainActivity 注册一致（kgka_music_hl/widget），
/// 避免 MissingPluginException 被静默吞掉导致小部件状态永远不更新。
void main() {
  for (final platform in [TargetPlatform.macOS, TargetPlatform.android]) {
    testWidgets('$platform 仅 Android 启动小部件同步和定时刷新', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      const channel = MethodChannel(WidgetSyncService.channelName);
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

  group('WidgetSyncService 通道契约', () {
    test('Dart 通道名与原生 MainActivity 注册一致', () {
      final kotlin = File(
        'android/app/src/main/kotlin/com/hoilai/mm/music/MainActivity.kt',
      ).readAsStringSync();
      expect(WidgetSyncService.channelName, 'kgka_music_hl/widget');
      expect(kotlin, contains('"${WidgetSyncService.channelName}"'));
    });
  });
}
