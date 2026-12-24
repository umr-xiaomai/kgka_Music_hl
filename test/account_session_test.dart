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
  Future<QrCheckResult> checkQrStatus(String key, {String? sessionId}) {
    checkQrCalls++;
    final completer = pollCompleter ?? Completer<QrCheckResult>();
    pollCompleter = completer;
    return completer.future;
  }
}

class _RecordingAuth extends Fake implements AuthController {
  int loginWithSessionCalls = 0;
  int cancelPendingLoginCalls = 0;

  @override
  bool get isLoading => false;

  @override
  bool get isLoggedIn => false;

  @override
  String? get errorMessage => null;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}

  @override
  void cancelPendingLogin() {
    cancelPendingLoginCalls++;
  }

  @override
  Future<void> loginWithSession(
    LoginSession session, {
    bool Function()? isCancelled,
  }) async {
    loginWithSessionCalls++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  group('AuthSession 持久化与 LoginPage 扫码代次隔离', () {
    for (final scanConfirmed in [false, true]) {
      testWidgets('从手机号切到扫码，扫码确认${scanConfirmed ? "后" : "前"}到达的旧登录结果无效', (
        tester,
      ) async {
        final theme = ThemeController();
        addTearDown(theme.dispose);
        final phone = Completer<http.Response>();
        final refresh = Completer<http.Response>();
        final paths = <String>[];
        final client = ApiClient(
          client: MockClient((request) async {
            paths.add(request.url.path);
            switch (request.url.path) {
              case '/login/cellphone':
                return phone.future;
              case '/login/qr/key':
                return jsonResponse({
                  'qrcode': 'scan',
                  'qrcode_img': 'https://example.invalid/qr.png',
                });
              case '/login/qr/check':
                return jsonResponse({
                  'status': 4,
                  'userid': '202',
                  'token': 'qr-token',
                });
              case '/login/token':
                return refresh.future;
              default:
                return jsonResponse({'status': 1, 'data': {}});
            }
          }),
        );
        addTearDown(client.close);
        final api = MusicApi(client);
        final auth = AuthController(api, CacheService(store: NoDiskStore()));
        addTearDown(auth.dispose);
        await auth.vipClaim.setAutoEnabled(false);
        await tester.pumpWidget(
          MaterialApp(
            home: ListenableBuilder(
              listenable: auth,
              builder: (_, _) => auth.isLoggedIn
                  ? const Scaffold(body: Text('已登录'))
                  : LoginPage(auth: auth, api: api),
            ),
          ),
        );
        await tester.enterText(find.byType(TextField).first, '13000000000');
        await tester.enterText(find.byType(TextField).last, '1234');
        await tester.ensureVisible(find.text('登录'));
        await tester.tap(find.text('登录'));
        await tester.pump();
        expect(paths, contains('/login/cellphone'));
        await tester.ensureVisible(find.text('扫码登录'));
        await tester.tap(find.text('扫码登录'));
        await tester.pump();
        if (scanConfirmed) {
          await tester.pump(const Duration(seconds: 2));
          expect(paths, contains('/login/token'));
        }
        phone.complete(
          jsonResponse(
            {
              'status': 1,
              'userid': '101',
              'token': 'phone-token',
              't1': 'phone',
            },
            headers: {'x-kg-session-id': 'phone-session'},
          ),
        );
        await tester.pump();
        final prefs = await SharedPreferences.getInstance();
        expect(auth.isLoggedIn, isFalse);
        expect(client.sessionId, isNull);
        expect(api.userId.value, isNull);
        expect(prefs.getString('ka_music_user_id'), isNull);
        expect(auth.isLoading, scanConfirmed);
        if (!scanConfirmed) await tester.pump(const Duration(seconds: 2));
        refresh.complete(
          jsonResponse(
            {'status': 1, 'userid': '202', 'token': 'fresh', 't1': 'qr'},
            headers: {'x-kg-session-id': 'qr-session'},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('已登录'), findsOneWidget);
        expect(auth.session?.userId, '202');
        expect(client.sessionId, 'qr-session');
        expect(api.userId.value, '202');
        expect(prefs.getString('ka_music_user_id'), '202');
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    test('手机号登录提交新账号后，原账号的普通响应不再更新请求头', () async {
      final early = Completer<http.Response>();
      final started = Completer<void>();
      final headers = <String?>[];
      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/user/detail':
              headers.add(request.headers['x-kg-session-id']);
              if (!started.isCompleted) {
                started.complete();
                return early.future;
              }
            case '/login/cellphone':
              return jsonResponse(
                {'status': 1, 'userid': '202', 'token': 'new', 't1': 'new-t1'},
                headers: {'x-kg-session-id': 'new-session'},
              );
          }
          return jsonResponse({'status': 1, 'data': {}});
        }),
      );
      addTearDown(client.close);
      final api = MusicApi(client);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      await auth.vipClaim.setAutoEnabled(false);
      const previous = LoginSession(
        userId: '101',
        token: 'old',
        sessionId: 'old-session',
      );
      auth.session = previous;
      api.setSession(previous);
      final reading = auth.refreshUserInfo();
      await started.future;
      await auth.login('13000000000', '1234');
      early.complete(
        jsonResponse(
          {'nickname': '旧账号'},
          headers: {'x-kg-session-id': 'old-rotated'},
        ),
      );
      await reading;
      expect(auth.profile?.nickname, isNot('旧账号'));
      expect(api.userId.value, '202');
      expect(client.sessionId, 'new-session');
      expect(
        (await SharedPreferences.getInstance()).getString(
          'ka_music_session_id',
        ),
        'new-session',
      );
      await api.userDetail();
      expect(headers, ['old-session', 'new-session', 'new-session']);
    });

    test('扫码与凭证刷新返回不同账号时不发布或保存任一账号', () async {
      final calls = <String>[];
      final client = ApiClient(
        client: MockClient((request) async {
          calls.add(request.url.path);
          return jsonResponse(
            {
              'status': 1,
              'data': {'userid': '8', 'token': 'refreshed', 't1': 'test'},
            },
            headers: {'x-kg-session-id': 'refreshed-session'},
          );
        }),
      );
      addTearDown(client.close);
      final auth = AuthController(
        MusicApi(client),
        CacheService(store: NoDiskStore()),
      );
      addTearDown(auth.dispose);
      final published = <String?>[];
      auth.addListener(() {
        if (auth.isLoggedIn) published.add(auth.session?.userId);
      });
      await auth.loginWithSession(const LoginSession(userId: '7', token: 'qr'));
      expect(auth.isLoggedIn, isFalse);
      expect(published, isEmpty);
      expect(auth.errorMessage, contains('账号'));
      expect(calls, ['/login/token']);
      expect(client.sessionId, isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('ka_music_user_id'), isNull);
      expect(prefs.getString('ka_music_token'), isNull);
    });

    for (final offline in [false, true]) {
      test('扫码刷新${offline ? "失败保留原凭据" : "成功保存同账号凭据"}', () async {
        final client = ApiClient(
          client: MockClient((request) async {
            if (request.url.path == '/login/token') {
              expect(request.headers['x-kg-session-id'], 'qr');
              if (offline) return http.Response('', 408);
              return jsonResponse({
                'status': 1,
                'data': {'userid': '7', 'token': 'fresh', 't1': 't1'},
              });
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
        await auth.vipClaim.setAutoEnabled(false);
        await auth.loginWithSession(
          const LoginSession(userId: '7', token: 'qr'),
        );
        expect(auth.session?.userId, '7');
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('ka_music_token'), offline ? 'qr' : 'fresh');
      });
    }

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

    testWidgets('扫码身份不一致时留在登录页，可刷新二维码重试', (tester) async {
      final theme = ThemeController();
      addTearDown(theme.dispose);
      final qrApi = _FakeQrApi();
      final client = ApiClient(
        client: MockClient(
          (_) async => jsonResponse({'token': 'fresh', 'userid': '8'}),
        ),
      );
      addTearDown(client.close);
      final auth = AuthController(
        MusicApi(client),
        CacheService(store: NoDiskStore()),
      );
      addTearDown(auth.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: LoginPage(auth: auth, api: qrApi),
        ),
      );
      await tester.tap(find.text('扫码登录'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      qrApi.pollCompleter!.complete(
        const QrCheckResult(status: 4, token: 'qr', userId: '7'),
      );
      await tester.pumpAndSettle();
      expect(find.text('登录失败'), findsOneWidget);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('刷新二维码'));
      await tester.tap(find.text('刷新二维码'));
      await tester.pump();
      expect(qrApi.getQrCalls, 2);
      await tester.pumpWidget(const SizedBox.shrink());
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

    for (final bFinishesFirst in [true, false]) {
      testWidgets(
        '连续扫码确认 A 与 B（${bFinishesFirst ? "B 先完成" : "A 先完成"}），卸载登录页后账号、偏好与请求头均属于 B',
        (tester) async {
          final theme = ThemeController();
          addTearDown(theme.dispose);

          var qrCount = 0;
          final tokenStartedA = Completer<void>();
          final tokenStartedB = Completer<void>();
          final tokenRefreshA = Completer<http.Response>();
          final tokenRefreshB = Completer<http.Response>();
          final detailSessionHeaders = <String?>[];
          final detailT1Headers = <String?>[];

          final client = ApiClient(
            client: MockClient((request) async {
              switch (request.url.path) {
                case '/login/qr/key':
                  qrCount++;
                  final tag = qrCount == 1 ? 'A' : 'B';
                  return jsonResponse(
                    {
                      'status': 1,
                      'data': {
                        'qrcode': 'qr-$tag',
                        'qrcode_img': 'https://example.invalid/$tag.png',
                      },
                    },
                    headers: {'x-kg-session-id': 'qr-key-$tag'},
                  );
                case '/login/qr/check':
                  final key = request.url.queryParameters['key'];
                  if (key == 'qr-A') {
                    expect(request.headers['x-kg-session-id'], 'qr-key-A');
                    return jsonResponse(
                      {
                        'status': 1,
                        'data': {
                          'status': 4,
                          'userid': '101',
                          'token': 'qr-tok-A',
                          'nickname': '用户A',
                        },
                      },
                      headers: {'x-kg-session-id': 'qr-check-A'},
                    );
                  }
                  expect(key, 'qr-B');
                  expect(request.headers['x-kg-session-id'], 'qr-key-B');
                  return jsonResponse(
                    {
                      'status': 1,
                      'data': {
                        'status': 4,
                        'userid': '202',
                        'token': 'qr-tok-B',
                        'nickname': '用户B',
                      },
                    },
                    headers: {'x-kg-session-id': 'qr-check-B'},
                  );
                case '/login/token':
                  final uid = request.url.queryParameters['userid'];
                  if (uid == '101') {
                    expect(request.headers['x-kg-session-id'], 'qr-check-A');
                    if (!tokenStartedA.isCompleted) tokenStartedA.complete();
                    return tokenRefreshA.future;
                  }
                  expect(uid, '202');
                  expect(request.headers['x-kg-session-id'], 'qr-check-B');
                  if (!tokenStartedB.isCompleted) tokenStartedB.complete();
                  return tokenRefreshB.future;
                case '/user/detail':
                  detailSessionHeaders.add(request.headers['x-kg-session-id']);
                  detailT1Headers.add(request.headers['t1']);
                  return jsonResponse({
                    'status': 1,
                    'data': {'nickname': '正式用户B'},
                  });
                default:
                  return jsonResponse({'status': 1, 'data': {}});
              }
            }),
          );
          addTearDown(client.close);

          final api = MusicApi(client);
          final auth = AuthController(api, CacheService(store: NoDiskStore()));
          addTearDown(auth.dispose);
          await auth.vipClaim.setAutoEnabled(false);

          final observedListeningUsers = <String?>[];
          api.userId.addListener(() {
            observedListeningUsers.add(api.userId.value);
          });

          await tester.pumpWidget(
            AnimatedBuilder(
              animation: auth,
              builder: (context, _) => MaterialApp(
                home: auth.isLoggedIn
                    ? const Scaffold(body: Text('已进入主页'))
                    : LoginPage(auth: auth, api: api),
              ),
            ),
          );

          // 1. 扫码确认账号 A，暂缓 /login/token
          await tester.tap(find.text('扫码登录'));
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          await tokenStartedA.future;
          await tester.pump();
          expect(client.sessionId, isNull);
          expect(auth.isLoggedIn, isFalse);

          // 2. 切到手机号页再返回扫码页，取消 A 的待确认流程并确认账号 B
          await tester.tap(find.text('手机号登录'));
          await tester.pump();
          expect(auth.isLoading, isFalse);

          await tester.tap(find.text('扫码登录'));
          await tester.pump();
          await tester.pump(const Duration(seconds: 2));
          await tokenStartedB.future;
          await tester.pump();
          expect(client.sessionId, isNull);
          expect(auth.isLoading, isTrue);

          final responseA = jsonResponse(
            {
              'status': 1,
              'data': {'userid': '101', 'token': 'tok-A', 't1': 't1-A'},
            },
            headers: {'x-kg-session-id': 'sess-A'},
          );
          final responseB = jsonResponse(
            {
              'status': 1,
              'data': {'userid': '202', 'token': 'tok-B', 't1': 't1-B'},
            },
            headers: {'x-kg-session-id': 'sess-B'},
          );

          // 3. 按两种顺序放行，登录成功后立即卸载 LoginPage
          if (bFinishesFirst) {
            tokenRefreshB.complete(responseB);
            await tester.pumpAndSettle();
            expect(find.text('已进入主页'), findsOneWidget);
            expect(find.byType(LoginPage), findsNothing);

            tokenRefreshA.complete(responseA);
            await tester.pumpAndSettle();
          } else {
            tokenRefreshA.complete(responseA);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            expect(auth.isLoggedIn, isFalse);
            expect(auth.isLoading, isTrue);
            expect(client.sessionId, isNull);
            expect(find.byType(LoginPage), findsOneWidget);

            tokenRefreshB.complete(responseB);
            await tester.pumpAndSettle();
            expect(find.text('已进入主页'), findsOneWidget);
            expect(find.byType(LoginPage), findsNothing);
          }

          // 4. 核对控制器、持久化、听歌账号及退出登录页后的下一次请求头全部属于 B
          expect(auth.isLoggedIn, isTrue);
          expect(auth.session?.userId, '202');
          expect(auth.session?.token, 'tok-B');
          expect(auth.session?.t1, 't1-B');
          expect(auth.session?.sessionId, 'sess-B');
          expect(api.userId.value, '202');
          expect(observedListeningUsers, ['202']);
          expect(client.sessionId, 'sess-B');

          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getString('ka_music_user_id'), '202');
          expect(prefs.getString('ka_music_token'), 'tok-B');
          expect(prefs.getString('ka_music_t1'), 't1-B');
          expect(prefs.getString('ka_music_session_id'), 'sess-B');

          expect(detailSessionHeaders, isNotEmpty);
          expect(detailSessionHeaders, everyElement('sess-B'));

          detailSessionHeaders.clear();
          detailT1Headers.clear();
          await auth.refreshUserInfo();
          expect(detailSessionHeaders, ['sess-B']);
          expect(detailT1Headers, ['t1-B']);

          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('扫码确认后在刷新返回前离开页面，迟到响应不发布会话也不写入请求头', (tester) async {
      final theme = ThemeController();
      addTearDown(theme.dispose);
      final tokenStarted = Completer<void>();
      final tokenRefresh = Completer<http.Response>();

      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/login/qr/key':
              return jsonResponse({
                'status': 1,
                'data': {'qrcode': 'qr-1', 'qrcode_img': 'https://example.com'},
              });
            case '/login/qr/check':
              return jsonResponse(
                {
                  'status': 1,
                  'data': {'status': 4, 'userid': '101', 'token': 'qr-tok'},
                },
                headers: {'x-kg-session-id': 'qr-sess'},
              );
            case '/login/token':
              tokenStarted.complete();
              return tokenRefresh.future;
            default:
              return jsonResponse({'status': 1, 'data': {}});
          }
        }),
      );
      addTearDown(client.close);
      final api = MusicApi(client);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: LoginPage(auth: auth, api: api),
        ),
      );
      await tester.tap(find.text('扫码登录'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tokenStarted.future;
      await tester.pump();

      // 卸载登录页后再放行 /login/token
      await tester.pumpWidget(const SizedBox.shrink());
      tokenRefresh.complete(
        jsonResponse(
          {
            'status': 1,
            'data': {'userid': '101', 'token': 'tok-101', 't1': 't1-101'},
          },
          headers: {'x-kg-session-id': 'sess-101'},
        ),
      );
      await tester.pumpAndSettle();

      expect(auth.isLoggedIn, isFalse);
      expect(api.userId.value, isNull);
      expect(client.sessionId, isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('ka_music_user_id'), isNull);
      expect(prefs.getString('ka_music_session_id'), isNull);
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
