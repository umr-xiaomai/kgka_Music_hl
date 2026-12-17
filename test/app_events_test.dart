import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/app_events.dart';

/// AppEvents 挂起请求消费测试。
void main() {
  group('AppEvents.requestOpenPlayer', () {
    test('挂起请求在 consumePendingOpenPlayer 时被消费', () {
      expect(AppEvents.consumePendingOpenPlayer(), isFalse);
      AppEvents.requestOpenPlayer();
      expect(AppEvents.consumePendingOpenPlayer(), isTrue);
      expect(AppEvents.consumePendingOpenPlayer(), isFalse);
    });

    test('多次请求只消费一次', () {
      AppEvents.requestOpenPlayer();
      AppEvents.requestOpenPlayer();
      expect(AppEvents.consumePendingOpenPlayer(), isTrue);
      expect(AppEvents.consumePendingOpenPlayer(), isFalse);
    });

    test('requestOpenPlayer 同时递增 openPlayerRequest', () {
      final before = AppEvents.openPlayerRequest.value;
      AppEvents.requestOpenPlayer();
      expect(AppEvents.openPlayerRequest.value, before + 1);
    });
  });
}
