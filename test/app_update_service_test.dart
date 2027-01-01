import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/app_version.dart';
import 'package:kgka_music_hl/services/app_update_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/about_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';

import 'support/json_response.dart';

const _releases = 'https://github.com/umr-xiaomai/kgka_Music_hl/releases';
const _endpoint =
    'https://api.github.com/repos/umr-xiaomai/kgka_Music_hl/releases/latest';
const _page = '$_releases/tag/v5.10.0';

String _download(String name) => '$_releases/download/v5.10.0/$name';

Map<String, Object?> _release([List<String> files = const []]) => {
  'tag_name': 'v5.10.0',
  'name': 'KA Music v5.10.0',
  'body': '## 更新说明\n- 播放更流畅',
  'html_url': _page,
  'draft': false,
  'prerelease': false,
  'assets': [
    for (final name in files)
      {'name': name, 'browser_download_url': _download(name)},
  ],
};

MusicApi _api(MockClientHandler respond) {
  final client = ApiClient(client: MockClient(respond))
    ..sessionId = 'test-only';
  addTearDown(client.close);
  return MusicApi(client);
}

AppUpdateService _desktop(TargetPlatform platform, MockClientHandler respond) {
  final requests = <http.Request>[];
  final client = MockClient((request) {
    requests.add(request);
    return respond(request);
  });
  addTearDown(client.close);
  addTearDown(() {
    final request = requests.single;
    expect(request.method, 'GET');
    expect(request.url.toString(), _endpoint);
    expect(request.headers['Accept'], 'application/vnd.github+json');
    expect(request.headers['User-Agent'], isNotEmpty);
    expect(request.headers['X-Kg-Session-Id'], isNull);
  });
  return AppUpdateService(
    _api((_) async => fail('桌面端不应访问 Android 更新后端')),
    client: client,
    platform: platform,
    currentVersion: '5.2.0',
  );
}

void main() {
  test('Android 沿用原站内接口、版本码和强制升级字段', () async {
    final requests = <http.Request>[];
    final current = int.parse(AppConfig.appVersionCode);
    final api = _api((request) async {
      requests.add(request);
      return jsonResponse({
        'data': {
          'platform': 'android',
          'versionName': '1.0.0',
          'versionCode': current + (requests.length == 1 ? 1 : 0),
          'updateContent': '安卓升级说明',
          'downloadUrl': 'https://example.invalid/app.apk',
          'forceUpdate': 1,
        },
      });
    });
    final service = AppUpdateService(
      api,
      platform: TargetPlatform.android,
      client: MockClient((_) async => fail('Android 不应请求 GitHub')),
    );
    final version = await service.checkForUpdate();
    expect(version?.versionName, '1.0.0');
    expect(version?.versionCode, current + 1);
    expect(version?.updateContent, '安卓升级说明');
    expect(version?.downloadUrl, 'https://example.invalid/app.apk');
    expect(version?.forceUpdate, isTrue);
    expect(await service.checkForUpdate(manual: true), isNull);
    expect(requests, hasLength(2));
    for (final request in requests) {
      expect(request.method, 'GET');
      expect(request.url.path, '/mobile/app/versions/latest');
      expect(request.url.query, 'platform=android');
      expect(request.headers['X-Kg-Session-Id'], 'test-only');
    }
  });

  test('iOS 不发起静默或手动更新请求', () async {
    var requests = 0;
    Future<http.Response> respond(http.Request request) async {
      requests++;
      return jsonResponse(_release());
    }

    final service = AppUpdateService(
      _api(respond),
      client: MockClient(respond),
      platform: TargetPlatform.iOS,
    );
    expect(await service.checkForUpdate(), isNull);
    expect(await service.checkForUpdate(manual: true), isNull);
    expect(requests, 0);
  });

  const mac = 'kgmusic_macos_v5.10.0.dmg';
  const macZip = 'ka-darwin-arm64.zip';
  const windows = 'kgmusic_windows_x64_v5.10.0.zip';
  const linux = 'kgmusic_linux_x64_v5.10.0.tar.gz';
  const packages = [
    '$mac.sha256',
    '$windows.sha256',
    '$linux.sha256',
    'ka.msix',
    'ka.exe',
    'ka.deb',
    'ka.AppImage',
    macZip,
    windows,
    mac,
    linux,
  ];
  for (final (platform, expected) in [
    (TargetPlatform.macOS, mac),
    (TargetPlatform.windows, windows),
    (TargetPlatform.linux, linux),
  ]) {
    test('$platform 从 GitHub 按格式优先级选包，v5.10.0 高于 5.2.0', () async {
      final service = _desktop(
        platform,
        (_) async => jsonResponse(_release(packages)),
      );
      final version = await service.checkForUpdate();
      expect(version?.versionName, 'KA Music v5.10.0');
      expect(version?.updateContent, '## 更新说明\n- 播放更流畅');
      expect(version?.downloadUrl, _download(expected));
      expect(version?.forceUpdate, isFalse);
    });

    test('$platform 仅有校验文件、源码或其他平台安装包时回退发布页', () async {
      final release = _release([
        '$expected.sha256',
        'source.zip',
        'source.tar.gz',
        if (platform != TargetPlatform.windows) windows,
        if (platform != TargetPlatform.macOS) macZip,
      ]);
      final service = _desktop(platform, (_) async => jsonResponse(release));
      expect((await service.checkForUpdate())?.downloadUrl, _page);
    });
  }

  for (final (platform, files, expected) in [
    (TargetPlatform.macOS, [windows, macZip], macZip),
    (TargetPlatform.windows, [macZip, 'ka.msix', 'ka.exe'], 'ka.exe'),
    (TargetPlatform.windows, ['ka.msix'], 'ka.msix'),
    (TargetPlatform.linux, ['ka.deb', 'ka.AppImage'], 'ka.AppImage'),
    (TargetPlatform.linux, ['ka.deb'], 'ka.deb'),
  ]) {
    test('$platform 也支持 $expected', () async {
      final service = _desktop(
        platform,
        (_) async => jsonResponse(_release(files)),
      );
      expect(
        (await service.checkForUpdate())?.downloadUrl,
        _download(expected),
      );
    });
  }

  test('无 v 前缀时能按补丁版本升级，空标题回退到标签', () async {
    final service = _desktop(
      TargetPlatform.linux,
      (_) async => jsonResponse({
        ..._release(),
        'tag_name': '5.2.1',
        'name': ' ',
        'body': null,
      }),
    );
    final version = await service.checkForUpdate();
    expect(version?.versionName, '5.2.1');
    expect(version?.updateContent, '');
    expect(version?.downloadUrl, _page);
  });

  for (final change in [
    {'tag_name': 'v5.2.0'},
    {'tag_name': '5.1.99'},
    {'tag_name': '4.99.99'},
    {'draft': true},
    {'prerelease': true},
  ]) {
    test('同版、低版或非正式发布不更新 $change', () async {
      final service = _desktop(
        TargetPlatform.windows,
        (_) async => jsonResponse({..._release(), ...change}),
      );
      expect(await service.checkForUpdate(manual: true), isNull);
    });
  }

  for (final (label, respond) in <(String, MockClientHandler)>[
    for (final code in [201, 403, 500])
      ('HTTP $code', (_) async => jsonResponse(_release(), statusCode: code)),
    ('非法 JSON', (_) async => http.Response('{', 200)),
    ('错误结构', (_) async => jsonResponse([])),
    ('标签缺少补丁号', (_) async => jsonResponse({..._release(), 'tag_name': 'v6.0'})),
    (
      '预发布标签',
      (_) async => jsonResponse({..._release(), 'tag_name': 'v6.0.0-rc1'}),
    ),
    (
      '非网页链接',
      (_) async => jsonResponse({..._release(), 'html_url': 'file:///app'}),
    ),
    ('断网', (_) async => throw http.ClientException('offline')),
  ]) {
    test('自动检查静默处理 $label', () async {
      final service = _desktop(TargetPlatform.macOS, respond);
      expect(await service.checkForUpdate(), isNull);
    });
  }

  testWidgets('GitHub 一直无响应时自动检查按时结束', (tester) async {
    final response = Completer<http.Response>();
    final service = _desktop(TargetPlatform.windows, (_) => response.future);
    final update = service.checkForUpdate();
    await tester.pump(const Duration(seconds: 10));
    expect(await update, isNull);
  });

  testWidgets('关于页手动检查限流时提示重试，恢复后可从浏览器打开发布页', (tester) async {
    final theme = ThemeController();
    addTearDown(theme.dispose);
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final launches = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      launches.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final nextMajor = int.parse(AppConfig.appVersion.split('.').first) + 1;
    final tag = 'v$nextMajor.0.0';
    var requests = 0;
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: Toast.navigatorKey,
            home: AboutPage(api: _api((_) async => fail('不应请求站内接口'))),
          ),
        );
        await tester.pumpAndSettle();
        final check = find.text('通过 GitHub 检查');
        await tester.tap(check);
        await tester.pumpAndSettle();
        expect(find.text('暂时无法检查 GitHub 更新，请稍后重试'), findsOneWidget);
        expect(find.text('当前已是最新版本'), findsNothing);
        await tester.tap(check);
        await tester.pumpAndSettle();
        expect(requests, 2);
        expect(find.text('发现新版本 KA Music $tag'), findsOneWidget);
        expect(find.text('更新说明'), findsOneWidget);
        expect(launches, isEmpty);
        await tester.tap(find.text('立即更新'));
        await tester.pumpAndSettle();
        expect(launches.single.method, 'launch');
        expect(launches.single.arguments['url'], '$_releases/tag/$tag');
        expect(launches.single.arguments['useWebView'], isFalse);
        expect(launches.single.arguments['useSafariVC'], isFalse);
        expect(find.byType(AlertDialog), findsNothing);
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
      },
      () => MockClient((request) async {
        expect(request.url.toString(), _endpoint);
        if (++requests == 1) return http.Response('', 403);
        return jsonResponse({
          ..._release(),
          'name': 'KA Music $tag',
          'tag_name': tag,
          'html_url': '$_releases/tag/$tag',
        });
      }),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('downloadAndInstall 拒绝非 HTTPS、含 userInfo 及路径穿越链接，放行合法链接', (
    tester,
  ) async {
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final launches = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      launches.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    AppVersionInfo versionWithUrl(String url, {String platform = 'android'}) =>
        AppVersionInfo(
          platform: platform,
          versionName: 'v5.10.0',
          versionCode: 51000,
          updateContent: 'test',
          downloadUrl: url,
          forceUpdate: false,
        );

    final androidService = AppUpdateService(
      _api((_) async => fail('不应访问网络')),
      platform: TargetPlatform.android,
    );
    for (final invalidUrl in [
      'http://example.invalid/app.apk',
      'intent://scan/#Intent;scheme=zxing;package=com.example;end',
      'file:///etc/passwd',
      'tel:10086',
      'https://spoof@example.invalid/app.apk',
      'https://user:pass@example.invalid/app.apk',
      'https://@example.invalid/app.apk',
      'https:///no-host/app.apk',
      'https://example.invalid/releases/../evil.apk',
      'https://example.invalid/releases/%2e%2e/evil.apk',
      'https://example.invalid/releases/./app.apk',
    ]) {
      await expectLater(
        androidService.downloadAndInstall(versionWithUrl(invalidUrl)),
        throwsA(isA<StateError>()),
        reason: 'Android 应拒绝非法下载链接: $invalidUrl',
      );
    }
    expect(launches, isEmpty);

    await androidService.downloadAndInstall(
      versionWithUrl('https://example.invalid/app.apk'),
    );
    expect(launches, hasLength(1));
    expect(launches.single.arguments['url'], 'https://example.invalid/app.apk');

    final desktopService = AppUpdateService(
      _api((_) async => fail('不应访问网络')),
      platform: TargetPlatform.macOS,
    );
    for (final invalidDesktopUrl in [
      'https://example.invalid/app.dmg',
      'http://github.com/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
      'https://spoof@github.com/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
      'https://github.com:8443/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
      '$_releases/%2e%2e/evil',
    ]) {
      await expectLater(
        desktopService.downloadAndInstall(
          versionWithUrl(invalidDesktopUrl, platform: 'macos'),
        ),
        throwsA(isA<StateError>()),
        reason: '桌面端应拒绝非法下载链接: $invalidDesktopUrl',
      );
    }
    expect(launches, hasLength(1));

    await desktopService.downloadAndInstall(
      versionWithUrl(_page, platform: 'macos'),
    );
    expect(launches, hasLength(2));
    expect(launches.last.arguments['url'], _page);
  });

  for (final (label, badUrl) in [
    (
      'userInfo',
      'https://spoof@github.com/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
    ),
    (
      '空 userInfo @',
      'https://@github.com/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
    ),
    (
      '自定义端口 8443',
      'https://github.com:8443/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
    ),
    (
      '显式端口 443',
      'https://github.com:443/umr-xiaomai/kgka_Music_hl/releases/tag/v5.10.0',
    ),
    ('原始路径穿越 ..', '$_releases/../evil'),
    ('原始当前目录 .', '$_releases/./tag/v5.10.0'),
    ('百分号编码 %2e%2e 路径穿越', '$_releases/%2e%2e/evil'),
    ('大写百分号编码 %2E%2E 路径穿越', '$_releases/%2E%2E/evil'),
    ('编码斜杠路径穿越 %2f..%2f', '$_releases/tag%2f..%2f..%2fevil'),
  ]) {
    test('_releaseUrl 拒绝 $label 并在手动检查抛 FormatException', () async {
      final service = _desktop(
        TargetPlatform.macOS,
        (_) async => jsonResponse({..._release(), 'html_url': badUrl}),
      );
      await expectLater(
        service.checkForUpdate(manual: true),
        throwsA(isA<FormatException>()),
      );
    });

    test('资产链接含 $label 时跳过并回退合法发布页', () async {
      final service = _desktop(
        TargetPlatform.macOS,
        (_) async => jsonResponse({
          ..._release(),
          'assets': [
            {'name': mac, 'browser_download_url': badUrl},
          ],
        }),
      );
      final version = await service.checkForUpdate(manual: true);
      expect(version?.downloadUrl, _page);
    });
  }

  for (final (label, patch) in <(String, Map<String, Object?>)>[
    ('draft 非布尔', {'draft': 'false'}),
    ('prerelease 非布尔', {'prerelease': 1}),
    ('tag_name 缺失', {'tag_name': null}),
    ('tag_name 非字符串', {'tag_name': 510}),
    ('assets 非数组', {'assets': {}}),
    ('name 非字符串', {'name': 123}),
    ('body 非字符串', {'body': []}),
  ]) {
    test(
      '_checkDesktopRelease 遇到畸形字段($label)抛 FormatException 而非 TypeError',
      () async {
        final service = _desktop(
          TargetPlatform.macOS,
          (_) async => jsonResponse({..._release(), ...patch}),
        );
        await expectLater(
          service.checkForUpdate(manual: true),
          throwsA(isA<FormatException>()),
        );
      },
    );
  }
}
