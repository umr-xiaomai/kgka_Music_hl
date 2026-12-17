import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';

/// WidgetSyncService 通道契约测试。
///
/// 验证 Dart 侧通道名与原生 MainActivity 注册一致（kgka_music_hl/widget），
/// 避免 MissingPluginException 被静默吞掉导致小部件状态永远不更新。
void main() {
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
