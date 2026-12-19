import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/vip_background_task.dart';
import 'package:kgka_music_hl/ui/pages/login_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

class _FakeQrApi extends Fake implements MusicApi {
  int getQrCalls = 0;
  int checkQrCalls = 0;
  Completer<QrCheckResult>? pollCompleter;

  @override
  Future<QrCodeInfo> getQrCode() async {
    getQrCalls++;
    return QrCodeInfo(
      key: 'qr-key-$getQrCalls',
      imageUrl: 'https://example.com',
    );
  }

  @override
  Future<QrCheckResult> checkQrStatus(String key) {
    checkQrCalls++;
    final completer = pollCompleter ?? Completer<QrCheckResult>();
    pollCompleter = completer;
    return completer.future;
  }
}

class _RecordingAuth extends Fake implements AuthController {
  int loginWithSessionCalls = 0;

  @override
  bool get isLoading => false;

  @override
  String? get errorMessage => null;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}

  @override
  Future<void> loginWithSession(LoginSession session) async {
    loginWithSessionCalls++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  group('AuthSession 持久化与 LoginPage 扫码代次隔离', () {
    test('refreshSession 持久化 _sessionIdKey', () async {
      final client = ApiClient(
        client: MockClient((request) async {
          expect(request.url.path, '/login/token');
          return jsonResponse(
            {
              'status': 1,
              'data': {'token': 'new-tok', 't1': 'new-t1', 'userid': '42'},
            },
            headers: {'x-kg-session-id': 'sess-999'},
          );
        }),
      );
      addTearDown(client.close);
      final auth = AuthController(
        MusicApi(client),
        CacheService(store: NoDiskStore()),
      )..session = const LoginSession(token: 'old-tok', userId: '42');
      addTearDown(auth.dispose);

      await auth.refreshSession();

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('ka_music_token'), 'new-tok');
      expect(prefs.getString('ka_music_t1'), 'new-t1');
      expect(prefs.getString('ka_music_session_id'), 'sess-999');
    });

    test('loginWithSession 在刷新 token 期间被登出后不再回写旧会话', () async {
      final refreshing = Completer<void>();
      final refreshCompleter = Completer<http.Response>();
      final client = ApiClient(
        client: MockClient((request) async {
          if (request.url.path == '/login/token') {
            refreshing.complete();
            return refreshCompleter.future;
          }
          return jsonResponse({'status': 1, 'data': {}});
        }),
      );
      addTearDown(client.close);
      final auth = AuthController(
        MusicApi(client),
        CacheService(store: NoDiskStore()),
      );
      addTearDown(auth.dispose);

      final loginFuture = auth.loginWithSession(
        const LoginSession(token: 'qr-tok', userId: '100'),
      );
      await refreshing.future;
      await auth.logout();

      refreshCompleter.complete(
        jsonResponse({
          'status': 1,
          'data': {
            'token': 'stale-refreshed',
            't1': 'stale-t1',
            'userid': '100',
          },
        }),
      );
      await loginFuture;

      expect(auth.isLoggedIn, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('ka_music_token'), isNull);
    });

    testWidgets('LoginPage 切回手机号登录时停止扫码轮询并忽略在途扫码成功', (tester) async {
      ThemeController();
      final qrApi = _FakeQrApi();
      final auth = _RecordingAuth();
      await tester.pumpWidget(
        MaterialApp(
          home: LoginPage(auth: auth, api: qrApi),
        ),
      );

      await tester.tap(find.text('扫码登录'));
      await tester.pump();
      expect(qrApi.getQrCalls, 1);

      // 推进 2 秒触发第一次轮询
      await tester.pump(const Duration(seconds: 2));
      expect(qrApi.checkQrCalls, 1);

      // 在途轮询未返回时切回手机号登录
      await tester.tap(find.text('手机号登录'));
      await tester.pump();

      // 在途轮询随后返回成功：不得触发 loginWithSession，也不得继续轮询
      qrApi.pollCompleter!.complete(
        const QrCheckResult(status: 4, token: 'qr-token', userId: '888'),
      );
      await tester.pump(const Duration(seconds: 5));

      expect(auth.loginWithSessionCalls, 0);
      expect(qrApi.checkQrCalls, 1);
    });
  });

  test('空 UID / 0 归一为 default 且登出按前缀清理所有歌单缓存键', () async {
    SharedPreferences.setMockInitialValues({
      'ka_music_cached_playlists_': '[]',
      'ka_music_cached_playlists_0': '[]',
      'ka_music_cached_playlists_42': '[]',
      'ka_music_playlist_empty_count_': 1,
      'ka_music_playlist_empty_count_42': 1,
    });
    final client = ApiClient(
      client: MockClient((_) async => jsonResponse({'status': 1})),
    );
    addTearDown(client.close);
    final auth = AuthController(
      MusicApi(client),
      CacheService(store: NoDiskStore()),
    )..session = const LoginSession(token: 'tok', userId: '');
    addTearDown(auth.dispose);

    await auth.logout();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('ka_music_cached_playlists_'), isNull);
    expect(prefs.getString('ka_music_cached_playlists_0'), isNull);
    expect(prefs.getString('ka_music_cached_playlists_42'), isNull);
    expect(prefs.getInt('ka_music_playlist_empty_count_'), isNull);
    expect(prefs.getInt('ka_music_playlist_empty_count_42'), isNull);
  });
  testWidgets('自动签到等待本地设置，切号后迟到的记录不会触发领取', (tester) async {
    SharedPreferences.setMockInitialValues({
      'settings.auto_claim_vip_enabled': false,
    });
    final requests = <String>[];
    final record = Completer<http.Response>();
    final client = ApiClient(
      client: MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path == '/youth/month/vip/record') return record.future;
        return jsonResponse({'status': 1});
      }),
    );
    addTearDown(client.close);
    final task = VipBackgroundTask(MusicApi(client));
    addTearDown(task.dispose);
    const account = LoginSession(userId: '1001', token: 'test-only');
    task.schedule(account);
    await task.ready;
    await tester.pump();
    expect(requests, isEmpty);

    await task.setAutoEnabled(true);
    var successes = 0;
    task.onClaimSuccess = () => successes++;
    task.schedule(account);
    await tester.pump();
    expect(task.isRunning, isTrue);
    expect(requests, ['/youth/month/vip/record']);
    task.onAccountChanged();
    record.complete(jsonResponse({'status': 1, 'items': []}));
    await tester.pump();
    expect(task.isRunning, isFalse);
    expect(task.lastStatus, VipClaimStatus.idle);
    expect(successes, 0);
    expect(requests, ['/youth/month/vip/record']);
  });
}
