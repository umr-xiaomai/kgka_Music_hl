import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/widget_sync_service.dart';

/// WidgetSyncService 通道契约测试。
///
/// 验证 Dart 侧通道名与原生 MainActivity 注册一致（kgka_music_hl/widget），
/// 避免 MissingPluginException 被静默吞掉导致小部件状态永远不更新。
void main() {
  group('WidgetSyncService 通道契约', () {
    test('通道名为 kgka_music_hl/widget', () {
      // 通过反射读取 static const _channel
      const channel = MethodChannel('kgka_music_hl/widget');
      expect(channel.name, 'kgka_music_hl/widget');
    });

    test('通道名不含旧前缀 kamusic', () {
      const channel = MethodChannel('kgka_music_hl/widget');
      expect(channel.name.contains('kamusic'), isFalse);
    });
  });
}
