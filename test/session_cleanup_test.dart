import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Token 未返回时先展示同账号缓存，恢复不重复请求有效数据', () async {
    SharedPreferences.setMockInitialValues({
      'ka_music_user_id': '7',
      'ka_music_token': 'old',
      'settings.auto_claim_vip_enabled': false,
      'ka_music_liked_hashes': jsonEncode(['one']),
    });
    final cache = CacheService();
    await cache.write('cache_user_7', {'nickname': '离线资料'});
    await cache.write('cache_vip_7', {'userid': '7', 'is_vip': 1});
    await cache.write('cache_user_playlists_7', {
      'playlists': [
        const PlaylistSummary(
          id: 'L',
          title: '我喜欢',
          listId: '42',
          songCount: 1,
        ).toCache(),
      ],
    });
    final pending = Completer<http.Response>();
    final started = Completer<void>();
    final calls = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        calls.add(request.url.path);
        if (request.url.path == '/login/token') {
          started.complete();
          return pending.future;
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    final auth = AuthController(MusicApi(client), cache);
    addTearDown(auth.dispose);
    var displayed = false;
    auth.addListener(() {
      if (!pending.isCompleted &&
          auth.profile?.nickname == '离线资料' &&
          auth.likedPlaylist?.id == 'L') {
        displayed = true;
      }
    });
    final restoration = auth.restore();
    await started.future;
    await Future<void>.delayed(Duration.zero);
    pending.complete(http.Response('{"token":"new","userid":"7"}', 200));
    await restoration;
    expect(displayed, isTrue);
    expect(calls, ['/login/token']);
    expect(auth.isRestoring, isFalse);
    expect(auth.session?.token, 'new');
    expect(
      auth.isLiked(const Song(id: '1', hash: 'one', title: 'A', artist: 'B')),
      isTrue,
    );
    calls.clear();
    await auth.refreshUserInfo();
    expect(calls, ['/user/detail']);
    calls.clear();
    await auth.refreshImportedPlaylist(
      const PlaylistSummary(id: 'other', title: '导入'),
    );
    expect(calls, ['/user/playlist']);
  });

  test('恢复期间提交写操作，Token 返回其他账号时清空缓存且不发送写请求', () async {
    SharedPreferences.setMockInitialValues({
      'ka_music_user_id': '7',
      'ka_music_token': 'old',
    });
    final pending = Completer<http.Response>();
    final started = Completer<void>();
    final calls = <String>[];
    final client = ApiClient(
      client: MockClient((request) async {
        calls.add(request.url.path);
        if (request.url.path == '/login/token') {
          started.complete();
          return pending.future;
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    final cache = CacheService();
    await cache.write('cache_user_7', {'nickname': '账号 7'});
    final auth = AuthController(MusicApi(client), cache);
    addTearDown(auth.dispose);
    final restore = auth.restore();
    await started.future;
    expect(auth.profile?.nickname, '账号 7');
    final write = auth.createPlaylist('不允许跨账号新建');
    pending.complete(http.Response('{"token":"new","userid":"8"}', 200));
    await Future.wait([restore, write]);
    expect(auth.isLoggedIn, isFalse);
    expect(auth.profile, isNull);
    expect(auth.isRestoring, isFalse);
    expect(calls, ['/login/token']);
  });

  test('退出后不能用旧账号的最近收听或私人 FM 补充队列', () async {
    final pending = Completer<http.Response>();
    final client = ApiClient(client: MockClient((_) => pending.future));
    addTearDown(client.close);
    final api = MusicApi(client);
    final requests = [api.latestListenSongs(), api.personalFm()];
    final checks = requests
        .map((f) => expectLater(f, throwsA(isA<ApiException>())))
        .toList();
    api.setSession(null);
    pending.complete(http.Response('{}', 200));
    await Future.wait(checks);
  });

  test('退出后旧刷新结果不能重新写入内存会话或凭据', () async {
    SharedPreferences.setMockInitialValues({
      'ka_music_session_id': 'old',
      'ka_music_user_id': '7',
      'ka_music_token': 'oldToken',
    });
    final pending = Completer<http.Response>();
    final started = Completer<void>();
    final client = ApiClient(
      client: MockClient((request) async {
        if (request.url.path == '/login/token') {
          started.complete();
          return pending.future;
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    final auth = AuthController(MusicApi(client), CacheService());
    addTearDown(auth.dispose);
    final restoring = auth.restore();
    await started.future;
    await auth.logout();
    pending.complete(
      http.Response(
        '{"token":"late","userid":"7"}',
        200,
        headers: {'x-kg-session-id': 'late'},
      ),
    );
    await restoring;
    expect(client.sessionId, isNull);
    expect(auth.isLoggedIn, isFalse);
    expect(
      (await SharedPreferences.getInstance()).getString('ka_music_token'),
      isNull,
    );
  });

  test('刷新返回另一账号时清除旧会话和原账号镜像，冷启动不再复用', () async {
    SharedPreferences.setMockInitialValues({
      'ka_music_session_id': 'old',
      'ka_music_user_id': '7',
      'ka_music_token': 'oldToken',
      'ka_music_cached_playlists_7': '[]',
      'ka_music_playlist_empty_count_7': 1,
    });
    var requests = 0;
    final client = ApiClient(
      client: MockClient((request) async {
        requests++;
        return http.Response('{"token":"new","userid":"8"}', 200);
      }),
    );
    addTearDown(client.close);
    final auth = AuthController(MusicApi(client), CacheService());
    addTearDown(auth.dispose);
    await auth.restore();
    expect(auth.isLoggedIn, isFalse);
    expect(client.sessionId, isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
    await auth.restore();
    expect(requests, 1);
  });
}
