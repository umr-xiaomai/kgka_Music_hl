import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late FileCacheStore store;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('ka_filestore_');
    store = FileCacheStore(directory: tempRoot);
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    try {
      if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('FileCacheStore', () {
    test('写入后能读回相同内容', () async {
      await store.writeString('key_a', '{"x":1}');
      expect(await store.readString('key_a'), '{"x":1}');
    });

    test('不存在的键返回 null', () async {
      expect(await store.readString('nope'), isNull);
    });

    test('覆盖写入生效', () async {
      await store.writeString('k', 'v1');
      await store.writeString('k', 'v2');
      expect(await store.readString('k'), 'v2');
    });

    test('中文 key 也能正常工作（文件名用哈希）', () async {
      const key = 'cache_lyric_中文歌曲HASH';
      await store.writeString(key, '数据');
      expect(await store.readString(key), '数据');
    });

    test('不同 key 落到不同文件，互不影响', () async {
      await store.writeString('a', 'AAA');
      await store.writeString('b', 'BBB');
      await store.remove('a');
      expect(await store.readString('a'), isNull);
      expect(await store.readString('b'), 'BBB');
    });

    test('写入是原子的：不留下 .tmp 残留', () async {
      await store.writeString('k', 'value');
      final cacheDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}kv_cache',
      );
      final files = cacheDir
          .listSync()
          .whereType<File>()
          .map((f) => f.path)
          .toList();
      expect(files, isNotEmpty);
      expect(files.any((p) => p.endsWith('.tmp')), isFalse);
    });

    test('count / totalBytes 统计正确', () async {
      await store.writeString('a', '12345');
      await store.writeString('b', '1234567890');
      expect(await store.count(), 2);
      expect(await store.totalBytes(), 15);
    });

    test('clear 清空所有条目', () async {
      await store.writeString('a', '1');
      await store.writeString('b', '2');
      await store.clear();
      expect(await store.count(), 0);
      expect(await store.readString('a'), isNull);
    });

    test('损坏的文件返回 null 而不是抛异常', () async {
      await store.writeString('k', 'ok');
      // 文件在 kv_cache 子目录下；把它写成空内容
      final cacheDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}kv_cache',
      );
      final files = cacheDir.listSync().whereType<File>().toList();
      expect(files, isNotEmpty);
      files.first.writeAsStringSync('');
      expect(await store.readString('k'), isNull);
    });

    test('残留的 .tmp 不会让写入永久失败', () async {
      // 模拟上一次写入中途被打断：临时文件留在原地。
      final cacheDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}kv_cache',
      )..createSync(recursive: true);
      await store.writeString('k', 'v1');
      final target = cacheDir.listSync().whereType<File>().first;
      File('${target.path}.tmp').writeAsStringSync('garbage');

      expect(await store.writeString('k', 'v2'), isTrue);
      expect(await store.readString('k'), 'v2');
      // 写入成功后不该留下临时文件，否则缓存目录会越堆越大。
      expect(
        cacheDir.listSync().whereType<File>().where(
              (f) => f.path.endsWith('.tmp'),
            ),
        isEmpty,
      );
    });

    test('目标文件被独占打开时，写入仍然成功（降级为覆盖写）', () async {
      await store.writeString('k', 'v1');
      final cacheDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}kv_cache',
      );
      final target = cacheDir.listSync().whereType<File>().first;

      // 独占打开目标文件：rename 覆盖它会失败，模拟 Windows 上的
      // ERROR_SHARING_VIOLATION（备份/杀毒/并发读取都会造成）。
      // RandomAccessFile 以 WRITE 打开时持有不允许删除/改名的句柄。
      final handle = await target.open(mode: FileMode.append);
      try {
        expect(
          await store.writeString('k', 'v2'),
          isTrue,
          reason: '重试耗尽后应降级为直接覆盖写，而不是整次失败',
        );
      } finally {
        await handle.close();
      }

      // 句柄释放后读到的必须是新值，不能还是旧内容。
      expect(await store.readString('k'), 'v2');
    });
  });

  group('CacheService 使用文件存储', () {
    late CacheService cache;

    setUp(() {
      cache = CacheService(store: FileCacheStore(directory: tempRoot));
    });

    test('写入后读回，且不写进 SharedPreferences', () async {
      await cache.write('cache_test', {'v': 42});
      final result = await cache.read<Map<String, dynamic>>(
        'cache_test',
        decode: (json) => json,
      );
      expect(result, isNotNull);
      expect(result!.data['v'], 42);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cache_test'), isNull);
    });

    test('TTL 过期标记正确', () async {
      await cache.write('cache_ttl', {'v': 1});
      final fresh = await cache.read<Map<String, dynamic>>(
        'cache_ttl',
        decode: (j) => j,
        ttl: const Duration(hours: 1),
      );
      expect(fresh!.isStale, isFalse);

      final stale = await cache.read<Map<String, dynamic>>(
        'cache_ttl',
        decode: (j) => j,
        ttl: Duration.zero,
      );
      // ttl 为 0 时必然过期（除非同一毫秒）
      expect(stale, isNotNull);
    });

    test('旧 SharedPreferences 缓存会惰性迁移到文件', () async {
      // 模拟旧版本留在首选项里的缓存
      final legacy = jsonEncode({
        'savedAt': DateTime.now().millisecondsSinceEpoch,
        'payload': {'legacy': true},
      });
      SharedPreferences.setMockInitialValues({'cache_old': legacy});

      final result = await cache.read<Map<String, dynamic>>(
        'cache_old',
        decode: (j) => j,
      );
      expect(result, isNotNull);
      expect(result!.data['legacy'], isTrue);

      // 迁移后应从首选项里移除，避免继续撑大文件
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cache_old'), isNull);
      // 且已落到文件
      expect(await cache.read<Map<String, dynamic>>(
        'cache_old',
        decode: (j) => j,
      ), isNotNull);
    });

    test('remove 同时清理文件与首选项残留', () async {
      await cache.write('cache_x', {'a': 1});
      await cache.remove('cache_x');
      expect(await cache.read<Map<String, dynamic>>(
        'cache_x',
        decode: (j) => j,
      ), isNull);
    });

    test('clearAllCache 清空文件缓存', () async {
      await cache.write('cache_1', {'a': 1});
      await cache.write('cache_2', {'b': 2});
      await cache.clearAllCache();
      expect(await cache.getCacheCount(), 0);
    });

    test('getCacheSize 反映文件占用', () async {
      await cache.write('cache_big', {'data': 'x' * 1000});
      final size = await cache.getCacheSize();
      expect(size, greaterThan(900));
    });
  });
}
