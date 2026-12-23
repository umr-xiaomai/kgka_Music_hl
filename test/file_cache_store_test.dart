import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 定位某个命名空间的缓存目录。
Directory namespaceDir(Directory root, String namespace) => Directory(
  '${root.path}${Platform.pathSeparator}kv_cache'
  '${Platform.pathSeparator}$namespace',
);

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

  test('大缓存后台解析，业务读取仍在调用端，损坏内容按未命中处理', () async {
    final cache = CacheService(store: store);
    final text = '歌词' * 70000;
    await cache.write('cache_lyric_large', {'lyrics': text});
    final result = await cache.read(
      'cache_lyric_large',
      decode: (data) {
        expect(tempRoot.existsSync(), isTrue);
        return data['lyrics'];
      },
    );
    expect(result?.data, text);
    expect(result?.isStale, isFalse);
    await store.writeString('cache_lyric_large', text);
    expect(
      await cache.read('cache_lyric_large', decode: (data) => data),
      isNull,
    );
  });

  group('FileCacheStore 基础读写', () {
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

    test('中文 key 也能正常工作', () async {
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
      final files = namespaceDir(tempRoot, FileCacheStore.defaultNamespace)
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

    test('损坏（空）的文件返回 null 而不是抛异常', () async {
      await store.writeString('k', 'ok');
      final files = namespaceDir(tempRoot, FileCacheStore.defaultNamespace)
          .listSync()
          .whereType<File>()
          .toList();
      expect(files, isNotEmpty);
      files.first.writeAsStringSync('');
      expect(await store.readString('k'), isNull);
    });

    test('残留的 .tmp 不会让写入永久失败', () async {
      final cacheDir = namespaceDir(tempRoot, FileCacheStore.defaultNamespace)
        ..createSync(recursive: true);
      await store.writeString('k', 'v1');
      final target = cacheDir.listSync().whereType<File>().first;
      File('${target.path}.tmp').writeAsStringSync('garbage');

      expect(await store.writeString('k', 'v2'), isTrue);
      expect(await store.readString('k'), 'v2');
      expect(
        cacheDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.tmp')),
        isEmpty,
      );
    });

    test('目标文件被独占打开时，写入仍然成功（降级为覆盖写）', () async {
      await store.writeString('k', 'v1');
      final cacheDir = namespaceDir(tempRoot, FileCacheStore.defaultNamespace);
      final target = cacheDir.listSync().whereType<File>().first;

      // 独占打开目标文件：rename 覆盖它会失败，模拟 Windows 上的
      // ERROR_SHARING_VIOLATION（备份/杀毒/并发读取都会造成）。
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
      expect(await store.readString('k'), 'v2');
    });
  });

  group('命名空间隔离', () {
    test('clear 只清自己那一份，不波及其它命名空间', () async {
      final cacheStore = FileCacheStore(
        directory: tempRoot,
        namespace: 'cache',
      );
      final stateStore = FileCacheStore(
        directory: tempRoot,
        namespace: 'playback_state',
      );

      await cacheStore.writeString('cache_home', 'home');
      await stateStore.writeString('playback.state_snapshot', 'queue');
      await stateStore.writeString('playback.current_position', '120');

      // 用户在设置页点「清除缓存」：只应清数据缓存。
      await cacheStore.clear();

      expect(await cacheStore.readString('cache_home'), isNull);
      expect(
        await stateStore.readString('playback.state_snapshot'),
        'queue',
        reason: '清除数据缓存不应删掉播放队列快照',
      );
      expect(
        await stateStore.readString('playback.current_position'),
        '120',
        reason: '清除数据缓存不应删掉播放进度',
      );
    });

    test('同 key 在不同命名空间互不干扰', () async {
      final a = FileCacheStore(directory: tempRoot, namespace: 'a');
      final b = FileCacheStore(directory: tempRoot, namespace: 'b');
      await a.writeString('same_key', 'A');
      await b.writeString('same_key', 'B');
      expect(await a.readString('same_key'), 'A');
      expect(await b.readString('same_key'), 'B');
    });

    test('count / totalBytes 只统计本命名空间', () async {
      final a = FileCacheStore(directory: tempRoot, namespace: 'a');
      final b = FileCacheStore(directory: tempRoot, namespace: 'b');
      await a.writeString('k1', '12345');
      await b.writeString('k2', '1234567890');
      expect(await a.count(), 1);
      expect(await a.totalBytes(), 5);
      expect(await b.count(), 1);
      expect(await b.totalBytes(), 10);
    });
  });

  group('key 可枚举（登出按前缀清理）', () {
    test('keys() 能还原写入过的 key', () async {
      await store.writeString('cache_user_42', 'u');
      await store.writeString('cache_playlist_7', 'p');
      final keys = await store.keys();
      expect(keys, containsAll(<String>['cache_user_42', 'cache_playlist_7']));
    });

    test('中文 key 也能还原', () async {
      const key = 'cache_lyric_中文';
      await store.writeString(key, 'v');
      expect(await store.keys(), contains(key));
    });

    test('removeWhere 按前缀删除且不影响其它 key', () async {
      await store.writeString('cache_user_1', 'a');
      await store.writeString('cache_user_2', 'b');
      await store.writeString('cache_home', 'keep');
      await store.writeString('cache_vip_1', 'c');

      final removed = await store.removeWhere(
        (key) => key.startsWith('cache_user_') || key.startsWith('cache_vip_'),
      );

      expect(removed, 3);
      expect(await store.readString('cache_user_1'), isNull);
      expect(await store.readString('cache_user_2'), isNull);
      expect(await store.readString('cache_vip_1'), isNull);
      expect(await store.readString('cache_home'), 'keep');
    });

    test('removeWhere 匹配不到时删除 0 条', () async {
      await store.writeString('cache_home', 'keep');
      expect(await store.removeWhere((k) => k.startsWith('nope_')), 0);
      expect(await store.readString('cache_home'), 'keep');
    });
  });

  group('remove 返回时删除已生效（删后即读）', () {
    test('await remove 后立即读取不会命中旧文件', () async {
      await store.writeString('k', 'old');
      await store.remove('k');
      expect(
        await store.readString('k'),
        isNull,
        reason: 'remove 返回时删除必须已经生效',
      );
    });

    test('remove 后立即重写能读到新值', () async {
      await store.writeString('k', 'old');
      await store.remove('k');
      await store.writeString('k', 'new');
      expect(await store.readString('k'), 'new');
    });

    test('连续 remove 两次不抛异常', () async {
      await store.writeString('k', 'v');
      await store.remove('k');
      await store.remove('k');
      expect(await store.readString('k'), isNull);
    });
  });

  group('同一 key 并发写入串行化', () {
    test('并发写入同一 key 后文件内容完整（不是两者拼接）', () async {
      final big = 'x' * 200000;
      // 5 个并发写入：若共用同一个 .tmp，会互相截断。
      await Future.wait(<Future<bool>>[
        store.writeString('k', big),
        store.writeString('k', big),
        store.writeString('k', big),
        store.writeString('k', big),
        store.writeString('k', big),
      ]);
      final result = await store.readString('k');
      expect(result, isNotNull);
      expect(
        result!.length,
        big.length,
        reason: '并发写入不应产生截断或拼接的损坏内容',
      );
    });

    test('并发写入最终值是其中之一，且写入顺序被保留', () async {
      await Future.wait(<Future<bool>>[
        store.writeString('k', 'v1'),
        store.writeString('k', 'v2'),
        store.writeString('k', 'v3'),
      ]);
      expect(await store.readString('k'), 'v3');
    });

    test('写入与删除并发后状态一致（无残留临时文件）', () async {
      await store.writeString('k', 'v0');
      await Future.wait(<Future<void>>[
        store.writeString('k', 'v1'),
        store.remove('k'),
        store.writeString('k', 'v2'),
      ]);
      final leftovers = namespaceDir(tempRoot, FileCacheStore.defaultNamespace)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.tmp'))
          .toList();
      expect(leftovers, isEmpty);
      // 最终值必须是完整的 v2（串行化保证最后一次写入胜出）。
      expect(await store.readString('k'), 'v2');
    });
  });

  group('ensureReady 显式探测', () {
    test('目录可创建时返回 true', () async {
      expect(await store.ensureReady(), isTrue);
    });

    test('探测结果与读写方法的 null 无关', () async {
      // readString 对不存在的 key 返回 null，但这不代表存储不可用。
      expect(await store.readString('__probe__'), isNull);
      expect(
        await store.ensureReady(),
        isTrue,
        reason: '探测不能依赖 readString：它会吞掉目录异常',
      );
    });

    test('目录无法创建时返回 false 而不是抛异常', () async {
      // 让「kv_cache」这个目录名被一个同名文件占住：
      // _ensureDirectory 里 dir.create(recursive: true) 必然失败。
      final base = Directory(
        '${tempRoot.path}${Platform.pathSeparator}blocked_base',
      )..createSync(recursive: true);
      File('${base.path}${Platform.pathSeparator}kv_cache')
          .writeAsStringSync('x');

      final broken = FileCacheStore(directory: base);
      expect(await broken.ensureReady(), isFalse);
      expect(await broken.readString('k'), isNull);
      expect(await broken.writeString('k', 'v'), isFalse);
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
      expect(stale, isNotNull);
      expect(stale!.isStale, isTrue);
    });

    test('旧 SharedPreferences 缓存会惰性迁移到文件', () async {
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

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cache_old'), isNull);
      expect(
        await cache.read<Map<String, dynamic>>(
          'cache_old',
          decode: (j) => j,
        ),
        isNotNull,
      );
    });

    test('remove 后立即读取为 null（删后即读）', () async {
      await cache.write('cache_x', {'a': 1});
      await cache.remove('cache_x');
      expect(
        await cache.read<Map<String, dynamic>>(
          'cache_x',
          decode: (j) => j,
        ),
        isNull,
        reason: '收藏/歌单编辑依赖 await remove 后立刻读不到旧值',
      );
    });

    test('clearAllCache 清空文件缓存', () async {
      await cache.write('cache_1', {'a': 1});
      await cache.write('cache_2', {'b': 2});
      await cache.clearAllCache();
      expect(await cache.getCacheCount(), 0);
    });

    test('清数据缓存后旧歌单镜像与大小统计一致，保留会话和队列', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ka_music_cached_playlists_7', '[]');
      await prefs.setString('ka_music_session_id', 'active');
      await prefs.setString('ka_music_playback_queue', 'queue');
      await cache.clearAllCache();
      expect(await cache.getCacheSize(), 0);
      expect(prefs.containsKey('ka_music_cached_playlists_7'), isFalse);
      expect(prefs.getString('ka_music_session_id'), 'active');
      expect(prefs.getString('ka_music_playback_queue'), 'queue');
    });

    test('getCacheSize 反映文件占用', () async {
      await cache.write('cache_big', {'data': 'x' * 1000});
      final size = await cache.getCacheSize();
      expect(size, greaterThan(900));
    });
  });

  group('CacheService 登出按前缀清理', () {
    late CacheService cache;

    setUp(() {
      cache = CacheService(store: FileCacheStore(directory: tempRoot));
    });

    test('userId 为 null 时也按前缀清掉用户缓存', () async {
      await cache.write('cache_user_1', {'a': 1});
      await cache.write('cache_vip_1', {'b': 2});
      await cache.write('cache_playlist_9', {'c': 3});
      await cache.write('cache_album_9', {'d': 4});
      await cache.write('cache_artist_9', {'e': 5});
      await cache.write('cache_home', {'keep': true});

      // AuthController._clearSession() 调用的就是 null。
      await cache.clearUserCache(null);

      for (final key in <String>[
        'cache_user_1',
        'cache_vip_1',
        'cache_playlist_9',
        'cache_album_9',
        'cache_artist_9',
      ]) {
        expect(
          await cache.read<Map<String, dynamic>>(key, decode: (j) => j),
          isNull,
          reason: '$key 应在登出时被清理',
        );
      }
      expect(
        await cache.read<Map<String, dynamic>>(
          'cache_home',
          decode: (j) => j,
        ),
        isNotNull,
        reason: '首页缓存匿名可访问，登出不应清理',
      );
    });

    test('登出清理同时移除首选项里的历史残留', () async {
      SharedPreferences.setMockInitialValues({
        'cache_user_1': jsonEncode({
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'payload': {'a': 1},
        }),
        'cache_home': jsonEncode({
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'payload': {'keep': true},
        }),
      });
      final fresh = CacheService(store: FileCacheStore(directory: tempRoot));
      await fresh.clearUserCache(null);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cache_user_1'), isNull);
      expect(prefs.getString('cache_home'), isNotNull);
    });
  });

  test('CacheService 冷启动首次直接 remove 仍探测并删除磁盘缓存文件', () async {
    final writer = CacheService(store: store);
    await writer.write('cache_playlist_77', {'songs': []});

    // 模拟冷启动全新实例：未先调用 read/write，直接调用 remove
    final coldStart = CacheService(store: FileCacheStore(directory: tempRoot));
    await coldStart.remove('cache_playlist_77');

    final after = await coldStart.read<Map<String, dynamic>>(
      'cache_playlist_77',
      decode: (json) => json,
    );
    expect(after, isNull);
  });

  test('FileCacheStore.removeWhere 等待在途匹配写入完成后再删除', () async {
    await store.ensureReady();

    final writeFuture = store.writeString('cache_user_1', '{"v":1}');
    final removeFuture = store.removeWhere((k) => k.startsWith('cache_user_'));
    await Future.wait([writeFuture, removeFuture]);

    expect(await store.readString('cache_user_1'), isNull);
  });
}
