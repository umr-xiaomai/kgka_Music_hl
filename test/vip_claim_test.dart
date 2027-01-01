import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/vip_background_task.dart';
import 'package:kgka_music_hl/ui/pages/vip_info_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';

String _today() => DateTime.now().toIso8601String().split('T').first;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('设备标识注册 (/register/dev)', () {
    test('手机号登录成功后先注册设备且携带已提交会话头，同会话签到不重复注册，切号重新注册', () async {
      final order = <String>[];
      final registerSessionHeaders = <String?>[];

      final client = ApiClient(
        client: MockClient((request) async {
          order.add(request.url.path);
          switch (request.url.path) {
            case '/login/cellphone':
              final code = request.body.contains('2222') ? 'B' : 'A';
              return jsonResponse(
                {
                  'status': 1,
                  'userid': code == 'A' ? '101' : '202',
                  'token': 'tok-$code',
                  't1': 't1-$code',
                },
                headers: {'x-kg-session-id': 'sess-$code'},
              );
            case '/register/dev':
              registerSessionHeaders.add(request.headers['x-kg-session-id']);
              return http.Response(
                'true',
                200,
                headers: {'content-type': 'application/json'},
              );
            case '/youth/month/vip/record':
              return jsonResponse({'status': 1, 'list': []});
            case '/youth/day/vip':
              return jsonResponse({'status': 1});
            case '/youth/day/vip/upgrade':
              return jsonResponse({'status': 1});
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

      await auth.login('13000000000', '1111');
      expect(registerSessionHeaders, ['sess-A']);
      expect(
        order.indexOf('/register/dev'),
        lessThan(order.indexOf('/user/detail')),
      );

      // 同一会话立即签到，应复用进程内已注册状态，不再重复打 /register/dev
      final claimed = await auth.vipClaim.claimNow(auth.session);
      expect(claimed, isTrue);
      expect(registerSessionHeaders, ['sess-A']);

      // 切换到另一个账号时，新会话必须独立注册一次设备
      await auth.login('13000000000', '2222');
      expect(registerSessionHeaders, ['sess-A', 'sess-B']);
    });

    test('扫码登录成功后注册设备，注册失败不阻断登录，且签到前会再次兜底重试', () async {
      var registerAttempts = 0;
      final claimSequence = <String>[];
      var recordClaims = false;

      final client = ApiClient(
        client: MockClient((request) async {
          if (recordClaims) claimSequence.add(request.url.path);
          switch (request.url.path) {
            case '/login/token':
              return jsonResponse(
                {
                  'status': 1,
                  'data': {'userid': '77', 'token': 'qr-fresh', 't1': 'qr-t1'},
                },
                headers: {'x-kg-session-id': 'qr-sess-77'},
              );
            case '/register/dev':
              registerAttempts++;
              // 第一次登录注册返回 false，第二次签到兜底注册成功返回 true
              return http.Response(
                registerAttempts == 1 ? 'false' : 'true',
                200,
                headers: {'content-type': 'application/json'},
              );
            case '/youth/month/vip/record':
              return jsonResponse({'status': 1, 'list': []});
            case '/youth/day/vip':
              return jsonResponse({'status': 1});
            case '/youth/day/vip/upgrade':
              return jsonResponse({'status': 1});
            default:
              return jsonResponse({'status': 1, 'data': {}});
          }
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
        const LoginSession(
          userId: '77',
          token: 'qr-raw',
          sessionId: 'qr-sess-77',
        ),
      );
      expect(auth.isLoggedIn, isTrue);
      expect(registerAttempts, 1);

      recordClaims = true;
      final ok = await auth.vipClaim.claimNow(auth.session);
      expect(ok, isTrue);
      expect(registerAttempts, 2);
      expect(
        claimSequence,
        containsAllInOrder([
          '/youth/month/vip/record',
          '/register/dev',
          '/youth/day/vip',
          '/youth/day/vip/upgrade',
        ]),
      );
    });

    test('老用户直接签到时在 /youth/day/vip 前补调 /register/dev；注册途中切号不触发领取', () async {
      final registerStarted = Completer<void>();
      final registerResponse = Completer<http.Response>();
      final requests = <String>[];

      final client = ApiClient(
        client: MockClient((request) async {
          requests.add(request.url.path);
          switch (request.url.path) {
            case '/youth/month/vip/record':
              return jsonResponse({'status': 1, 'list': []});
            case '/register/dev':
              if (!registerStarted.isCompleted) registerStarted.complete();
              return registerResponse.future;
            case '/youth/day/vip':
              return jsonResponse({'status': 1});
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client)
        ..setSession(
          const LoginSession(
            userId: '10',
            token: 'tok-10',
            sessionId: 'sess-10',
          ),
        );
      final task = VipBackgroundTask(api);
      addTearDown(task.dispose);

      final claimFuture = task.claimNow(
        const LoginSession(userId: '10', token: 'tok-10', sessionId: 'sess-10'),
      );
      await registerStarted.future;

      // 在 /register/dev 返回前切换账号
      api.setSession(
        const LoginSession(userId: '20', token: 'tok-20', sessionId: 'sess-20'),
      );
      task.onAccountChanged();
      registerResponse.complete(http.Response('true', 200));

      expect(await claimFuture, isFalse);
      expect(requests, ['/youth/month/vip/record', '/register/dev']);
      expect(task.lastStatus, VipClaimStatus.idle);
    });
  });

  group('签到 20028 风控识别与异常格式化', () {
    test(
      '复现 Issue #240：/youth/day/vip 返回 HTTP 400 + 20028 转为验证状态且不落完成键',
      () async {
        final client = ApiClient(
          client: MockClient((request) async {
            switch (request.url.path) {
              case '/youth/month/vip/record':
                return jsonResponse({'status': 1, 'list': []});
              case '/register/dev':
                return http.Response('true', 200);
              case '/youth/day/vip':
                return http.Response(
                  '{"ad_vip_num":0,"ad_vip_end_time":0,"status":0,"error_code":20028,"error_msg":"","data":[]}',
                  400,
                  headers: {'content-type': 'application/json'},
                );
              default:
                return jsonResponse({'status': 1});
            }
          }),
        );
        addTearDown(client.close);

        final api = MusicApi(client)
          ..setSession(
            const LoginSession(
              userId: '42',
              token: 'tok',
              sessionId: 'sess-42',
            ),
          );
        final task = VipBackgroundTask(api);
        addTearDown(task.dispose);

        final ok = await task.claimNow(
          const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
        );

        expect(ok, isFalse);
        expect(task.lastStatus, VipClaimStatus.verificationRequired);
        expect(task.needsVerification, isTrue);
        expect(task.lastErrorCode, 20028);
        expect(task.lastMessage, contains('20028'));
        expect(task.lastMessage, isNot(contains('ApiException')));
        expect(task.lastMessage, isNot(contains('ad_vip_num')));

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('settings.auto_claim_vip_last_run_key'), isNull);
      },
    );

    test('首次签到领到畅听 VIP 后升级遇 20028：转入验证状态、不写完成键且仍回调刷新会员状态', () async {
      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/youth/month/vip/record':
              return jsonResponse({'status': 1, 'list': []});
            case '/register/dev':
              return http.Response('true', 200);
            case '/youth/day/vip':
              return jsonResponse({'status': 1});
            case '/youth/day/vip/upgrade':
              return http.Response(
                '{"recharge_hours":0,"status":0,"error_code":20028,"error_msg":""}',
                400,
                headers: {'content-type': 'application/json'},
              );
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client)
        ..setSession(
          const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
        );
      final task = VipBackgroundTask(api);
      addTearDown(task.dispose);
      var claimSuccessNotifications = 0;
      task.onClaimSuccess = () => claimSuccessNotifications++;

      final ok = await task.claimNow(
        const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
      );

      expect(ok, isFalse);
      expect(task.lastStatus, VipClaimStatus.verificationRequired);
      expect(task.needsVerification, isTrue);
      expect(task.lastErrorCode, 20028);
      expect(task.lastMessage, contains('已领取畅听 VIP'));
      expect(task.lastMessage, contains('20028'));
      expect(claimSuccessNotifications, 1);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('settings.auto_claim_vip_last_run_key'), isNull);
    });

    test('已领畅听 VIP 升级时遇 20028 转为验证状态，不误报今日已领取', () async {
      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/youth/month/vip/record':
              return jsonResponse({
                'status': 1,
                'list': [
                  {'day': _today(), 'receive_vip': 1, 'vip_type': 'tvip'},
                ],
              });
            case '/register/dev':
              return http.Response('true', 200);
            case '/youth/day/vip/upgrade':
              return http.Response(
                '{"recharge_hours":0,"status":0,"error_code":20028,"error_msg":""}',
                400,
                headers: {'content-type': 'application/json'},
              );
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client)
        ..setSession(
          const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
        );
      final task = VipBackgroundTask(api);
      addTearDown(task.dispose);

      final ok = await task.claimNow(
        const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
      );

      expect(ok, isFalse);
      expect(task.lastStatus, VipClaimStatus.verificationRequired);
      expect(task.needsVerification, isTrue);
    });

    test('非 20028 的 HTTP 400 JSON 错误输出可读中文文案而非原始 JSON', () async {
      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/youth/month/vip/record':
              return jsonResponse({'status': 1, 'list': []});
            case '/register/dev':
              return http.Response('true', 200);
            case '/youth/day/vip':
              return http.Response(
                '{"status":0,"error_code":20017,"data":{"errmsg":"params invalid"}}',
                400,
                headers: {'content-type': 'application/json'},
              );
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client)
        ..setSession(
          const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
        );
      final task = VipBackgroundTask(api);
      addTearDown(task.dispose);

      final ok = await task.claimNow(
        const LoginSession(userId: '42', token: 'tok', sessionId: 'sess-42'),
      );

      expect(ok, isFalse);
      expect(task.lastStatus, VipClaimStatus.failed);
      expect(task.needsVerification, isFalse);
      expect(task.lastErrorCode, 20017);
      expect(task.lastMessage, '签到失败：params invalid（错误码：20017）');
    });
  });

  group('会员中心 20028 手动验证回退交互', () {
    testWidgets('点击立即签到遇 20028 弹出回退引导、保留卡片提示，手动领完后刷新同步为今日已领取', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var claimedInOfficialApp = false;
      var recordRequests = 0;

      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/user/vip/detail':
              return jsonResponse({
                'status': 1,
                'userid': '42',
                'is_vip': 1,
                'busi_vip': [
                  {
                    'busi_type': 'concept',
                    'product_type': 'svip',
                    'is_vip': 1,
                    'vip_end_time': '2026-12-31 12:15:53',
                  },
                ],
              });
            case '/youth/month/vip/record':
              recordRequests++;
              return jsonResponse({
                'status': 1,
                'month': _today().substring(0, 7),
                'list': claimedInOfficialApp
                    ? [
                        {'day': _today(), 'receive_vip': 1, 'vip_type': 'svip'},
                      ]
                    : [],
              });
            case '/register/dev':
              return http.Response('true', 200);
            case '/youth/day/vip':
              return http.Response(
                '{"ad_vip_num":0,"ad_vip_end_time":0,"status":0,"error_code":20028,"error_msg":"","data":[]}',
                400,
                headers: {'content-type': 'application/json'},
              );
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      await auth.vipClaim.setAutoEnabled(false);
      const session = LoginSession(
        userId: '42',
        token: 'tok-42',
        sessionId: 'sess-42',
      );
      auth.session = session;
      api.setSession(session);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          home: VipInfoPage(api: api, auth: auth),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('立即签到'), findsOneWidget);
      final recordsBeforeClaim = recordRequests;

      // 1. 点击「立即签到」触发 20028，弹出回退说明弹窗，不暴露原始 JSON，且不追加重复刷新
      await tester.tap(find.text('立即签到'));
      await tester.pumpAndSettle();

      expect(find.text('需要完成酷狗安全验证'), findsOneWidget);
      expect(find.textContaining('酷狗概念版'), findsWidgets);
      expect(find.textContaining('ApiException'), findsNothing);
      // 仅 claimNow 内部查过 1 次 record，未在 20028 后额外重复刷新
      expect(recordRequests, recordsBeforeClaim + 1);

      // 2. 关闭弹窗后，卡片仍保留 20028 持久化提示条与刷新按钮
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();

      expect(find.text('需要到官方酷狗概念版手动验证'), findsOneWidget);
      expect(find.text('刷新状态'), findsOneWidget);
      expect(find.text('处理说明'), findsOneWidget);

      // 3. 再次打开处理说明并在官方领完后直接点弹窗主按钮「我已验证，刷新状态」同步
      await tester.tap(find.text('处理说明'));
      await tester.pumpAndSettle();
      expect(find.text('我已验证，刷新状态'), findsOneWidget);

      claimedInOfficialApp = true;
      await tester.tap(find.text('我已验证，刷新状态'));
      await tester.pumpAndSettle();

      expect(find.text('今日已领取'), findsOneWidget);
      expect(find.text('需要到官方酷狗概念版手动验证'), findsNothing);
      expect(auth.vipClaim.needsVerification, isFalse);

      // 等待 Toast 定时清理，避免测试结束残留 Timer
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('首次签到领到畅听 VIP 但升级遇 20028 时，立即弹出升级验证引导弹窗', (tester) async {
      final client = ApiClient(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/user/vip/detail':
              return jsonResponse({'status': 1, 'userid': '42', 'is_vip': 0});
            case '/youth/month/vip/record':
              return jsonResponse({
                'status': 1,
                'month': _today().substring(0, 7),
                'list': [],
              });
            case '/register/dev':
              return http.Response('true', 200);
            case '/youth/day/vip':
              return jsonResponse({'status': 1});
            case '/youth/day/vip/upgrade':
              return http.Response(
                '{"recharge_hours":0,"status":0,"error_code":20028,"error_msg":""}',
                400,
                headers: {'content-type': 'application/json'},
              );
            default:
              return jsonResponse({'status': 1});
          }
        }),
      );
      addTearDown(client.close);

      final api = MusicApi(client);
      final auth = AuthController(api, CacheService(store: NoDiskStore()));
      addTearDown(auth.dispose);
      await auth.vipClaim.setAutoEnabled(false);
      const session = LoginSession(
        userId: '42',
        token: 'tok-42',
        sessionId: 'sess-42',
      );
      auth.session = session;
      api.setSession(session);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: Toast.navigatorKey,
          home: VipInfoPage(api: api, auth: auth),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('立即签到'));
      // 推进 dailyVip 成功后的 1 秒升级等待
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(find.text('需要完成酷狗安全验证'), findsOneWidget);
      expect(find.textContaining('今日畅听 VIP 已领取'), findsOneWidget);

      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已领取畅听 VIP'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
