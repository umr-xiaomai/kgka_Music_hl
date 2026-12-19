import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/file_cache_store.dart';

/// 界面测试走隔离的 SharedPreferences，不访问宿主机目录。
class NoDiskStore extends Fake implements FileCacheStore {
  @override
  Future<bool> ensureReady() async => false;
}
