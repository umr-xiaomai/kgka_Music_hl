import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/url_warm_cache.dart';

/// P2：下一首预取的地址预热缓存。
void main() {
  PlayUrl urlOf(String path) =>
      PlayUrl(url: 'https://cdn.example.com/$path', hash: 'H');

  group('UrlWarmCache', () {
    test('存入后可取出，且只能取一次（一次性签名）', () {
      final cache = UrlWarmCache();
      cache.store('H1', AudioQuality.high, urlOf('a.mp3'));

      final first = cache.take('H1', AudioQuality.high);
      expect(first, isNotNull);
      expect(first!.url, contains('a.mp3'));

      expect(cache.take('H1', AudioQuality.high), isNull);
    });

    test('不同档位互不影响', () {
      final cache = UrlWarmCache();
      cache.store('H1', AudioQuality.high, urlOf('a.mp3'));
      cache.store('H1', AudioQuality.lossless, urlOf('a.flac'));

      expect(cache.take('H1', AudioQuality.lossless)!.url, contains('a.flac'));
      expect(cache.take('H1', AudioQuality.high)!.url, contains('a.mp3'));
    });

    test('超过 TTL 的条目返回 null', () {
      final cache = UrlWarmCache(ttl: const Duration(seconds: 30));
      final t0 = DateTime(2026, 1, 1, 12, 0, 0);
      cache.store('H1', AudioQuality.high, urlOf('a.mp3'), now: t0);

      final fresh = cache.take(
        'H1',
        AudioQuality.high,
        now: t0.add(const Duration(seconds: 10)),
      );
      expect(fresh, isNotNull);

      cache.store('H2', AudioQuality.high, urlOf('b.mp3'), now: t0);
      final stale = cache.take(
        'H2',
        AudioQuality.high,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(stale, isNull);
    });

    test('超过 maxEntries 时淘汰最旧的一条', () {
      final cache = UrlWarmCache(maxEntries: 2);
      final t0 = DateTime(2026, 1, 1, 12, 0, 0);
      cache.store('A', AudioQuality.high, urlOf('a.mp3'), now: t0);
      cache.store(
        'B',
        AudioQuality.high,
        urlOf('b.mp3'),
        now: t0.add(const Duration(seconds: 1)),
      );
      cache.store(
        'C',
        AudioQuality.high,
        urlOf('c.mp3'),
        now: t0.add(const Duration(seconds: 2)),
      );

      expect(cache.length, 2);
      final now = t0.add(const Duration(seconds: 3));
      expect(cache.take('A', AudioQuality.high, now: now), isNull);
      expect(cache.take('C', AudioQuality.high, now: now), isNotNull);
    });

    test('空地址或空 hash 不入缓存', () {
      final cache = UrlWarmCache();
      cache.store('', AudioQuality.high, urlOf('a.mp3'));
      cache.store('H1', AudioQuality.high, const PlayUrl(url: '', hash: 'H1'));
      expect(cache.length, 0);
      expect(cache.take('H1', AudioQuality.high), isNull);
    });

    test('clear 清空全部', () {
      final cache = UrlWarmCache();
      cache.store('H1', AudioQuality.high, urlOf('a.mp3'));
      cache.clear();
      expect(cache.length, 0);
    });

    test('peekEntry 非破坏性读取并在过期时自动清理', () {
      final cache = UrlWarmCache(ttl: const Duration(seconds: 30));
      final t0 = DateTime(2026, 1, 1, 12, 0, 0);
      cache.store('H1', AudioQuality.high, urlOf('a.mp3'), now: t0);

      final peek1 = cache.peekEntry(
        'H1',
        AudioQuality.high,
        now: t0.add(const Duration(seconds: 5)),
      );
      expect(peek1, isNotNull);
      expect(peek1!.url.url, contains('a.mp3'));
      expect(peek1.at, t0);
      expect(cache.length, 1);

      // 二次 peek 与后续 take 仍可命中
      expect(
        cache.peekEntry(
          'H1',
          AudioQuality.high,
          now: t0.add(const Duration(seconds: 10)),
        ),
        isNotNull,
      );
      expect(
        cache.take(
          'H1',
          AudioQuality.high,
          now: t0.add(const Duration(seconds: 12)),
        ),
        isNotNull,
      );
      expect(cache.length, 0);

      // 过期项在 peekEntry 时会被清理
      cache.store('H2', AudioQuality.high, urlOf('b.mp3'), now: t0);
      expect(
        cache.peekEntry(
          'H2',
          AudioQuality.high,
          now: t0.add(const Duration(seconds: 31)),
        ),
        isNull,
      );
      expect(cache.length, 0);
    });

    test('remove 仅移除指定曲目和音质条目', () {
      final cache = UrlWarmCache();
      cache.store('H1', AudioQuality.standard, urlOf('s.mp3'));
      cache.store('H1', AudioQuality.high, urlOf('h.mp3'));

      cache.remove('H1', AudioQuality.standard);
      expect(cache.peekEntry('H1', AudioQuality.standard), isNull);
      expect(cache.peekEntry('H1', AudioQuality.high), isNotNull);
    });
  });
}
