import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/playback_stats_service.dart';

/// P2 埋点：预取命中与自动降档计数的持久化与不丢失。
void main() {
  group('PlaybackStats 音质埋点字段', () {
    test('默认全为 0，命中率返回 null', () {
      const stats = PlaybackStats();
      expect(stats.prefetchAttempts, 0);
      expect(stats.prefetchHits, 0);
      expect(stats.adaptiveDowngrades, 0);
      expect(stats.prefetchHitRate, isNull);
    });

    test('JSON 往返不丢字段', () {
      const stats = PlaybackStats(
        totalPlays: 3,
        prefetchAttempts: 10,
        prefetchHits: 7,
        adaptiveDowngrades: 2,
      );
      final restored = PlaybackStats.fromJson(stats.toJson());
      expect(restored.totalPlays, 3);
      expect(restored.prefetchAttempts, 10);
      expect(restored.prefetchHits, 7);
      expect(restored.adaptiveDowngrades, 2);
      expect(restored.prefetchHitRate, closeTo(0.7, 1e-9));
    });

    test('copyWith 只改目标字段，其余保持', () {
      const stats = PlaybackStats(
        totalPlays: 5,
        prefetchAttempts: 4,
        prefetchHits: 1,
        adaptiveDowngrades: 1,
      );
      final updated = stats.copyWith(adaptiveDowngrades: 3);
      expect(updated.adaptiveDowngrades, 3);
      expect(updated.totalPlays, 5);
      expect(updated.prefetchAttempts, 4);
      expect(updated.prefetchHits, 1);
    });

    test('旧版本 JSON（无新字段）兼容为 0', () {
      final restored = PlaybackStats.fromJson({'totalPlays': 2});
      expect(restored.totalPlays, 2);
      expect(restored.prefetchAttempts, 0);
      expect(restored.adaptiveDowngrades, 0);
    });
  });
}
